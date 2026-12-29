#!/usr/bin/env python3
"""在專用模擬器分段建置與測試。僅針對開機或 XCTest 連線前故障重試一次。"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import uuid

from ci_test_summary import parse


PREFERRED_DEVICE_PREFIXES = (
    "iPhone 17", "iPhone 16", "iPhone 15", "iPhone 14", "iPhone 13", "iPhone SE")


def choose_device(devices, runtimes, requested="27.0"):
    """優先常見 iPhone 機型；回傳名稱、device type 與明確 runtime，無匹配即失敗。"""
    choices = []
    for runtime in runtimes:
        if not runtime.get("isAvailable") or ".iOS-" not in runtime["identifier"]:
            continue
        if runtime["version"] != requested and runtime["identifier"] != requested:
            continue
        version = tuple(int(part) for part in runtime["version"].split("."))
        for device in devices.get(runtime["identifier"], []):
            name = device.get("name", "")
            if not device.get("isAvailable") or not name.startswith("iPhone") or not device.get("deviceTypeIdentifier"):
                continue
            rank = next((i for i, prefix in enumerate(PREFERRED_DEVICE_PREFIXES) if name.startswith(prefix)),
                        len(PREFERRED_DEVICE_PREFIXES))
            choices.append((rank, name, device["deviceTypeIdentifier"], runtime["identifier"], version))
    if not choices:
        raise RuntimeError("找不到指定 runtime 的可用 iPhone 模擬器")
    _, name, device_type, runtime, _ = min(choices, key=lambda item: (item[0], item[1], item[3]))
    return name, device_type, runtime


def retryable(text):
    """只重試明確的 runner 連線前卡住；已有測試 issue／失敗或編譯錯誤則不重試。"""
    result = parse(text)
    return ("The test runner hung before establishing connection." in text
            and not any(result[key] for key in ("errors", "other_errors", "tests_failed", "suites_failed", "issues"))
            and not ("Test Case" in text and " failed" in text))


def test_failure_reported(text):
    """測試本身失敗（斷言／Swift Testing）不是 runner 啟動失敗。"""
    if "test runner hung before establishing connection" in text:
        return False
    result = parse(text)
    return bool(result["tests_failed"]
                or result["issues"]
                or result["testing_failed"]
                or "** TEST FAILED **" in text
                or ("Test Case '" in text and " failed" in text))


def probe(command):
    """限時唯讀查詢。不可將完整的 top 或其他模擬器清單寫進日誌。"""
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=5,
                                env={**os.environ, "LC_ALL": "C"}, check=True)
        return result.stdout, "ok"
    except subprocess.TimeoutExpired:
        return "", "timeout"
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return "", "unavailable"


def runner_snapshot(folder, udid, stop):
    sample = {"utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "logicalCPUs": os.cpu_count(), "cpuBusyPct": None, "diskFreeGiB": None,
              "pressureLevelRaw": None, "deviceState": None}
    try:
        sample["diskFreeGiB"] = round(shutil.disk_usage(folder).free / 2**30, 2)
    except OSError:
        pass
    # top 的第二筆涵蓋一秒取樣區間；不以系統負載平均值替代 CPU 使用率。
    cpu, _ = probe(["/usr/bin/top", "-l", "2", "-s", "1", "-n", "0"])
    idle = re.findall(r"CPU usage:.*?(\d+(?:\.\d+)?)% idle", cpu)
    if len(idle) >= 2 and 0 <= float(idle[-1]) <= 100:
        sample["cpuBusyPct"] = round(100 - float(idle[-1]), 2)
    pressure, _ = probe(["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"])
    if pressure.strip().isdigit():
        sample["pressureLevelRaw"] = int(pressure.strip())
    if stop.is_set():
        return None
    start = time.monotonic()
    devices, status = probe(["xcrun", "simctl", "list", "devices", "--json"])
    sample["simctlMs"] = round((time.monotonic() - start) * 1000)
    sample["simctl"] = status
    if status == "ok":
        try:
            groups = json.loads(devices)["devices"].values()
            sample["deviceState"] = next((d.get("state") for group in groups
                                           for d in group if d.get("udid") == udid), None)
        except (ValueError, KeyError, TypeError, AttributeError):
            sample["simctl"] = "invalid-json"
    return sample


def resource_totals():
    """Keep only aggregate RSS/CPU for the toolchain, never paths or arguments."""
    swap, _ = probe(["/usr/sbin/sysctl", "-n", "vm.swapusage"])
    used = re.search(r"used\s*=\s*([\d.]+[KMGTP])", swap)
    listing, status = probe(["/bin/ps", "-axo", "pcpu=,rss=,comm="])
    groups = {}
    for line in listing.splitlines():
        fields = line.split(None, 2)
        if len(fields) != 3:
            continue
        cpu, rss, path = fields
        name = Path(path).name
        if name not in ("xcodebuild", "swift-frontend", "CoreSimulatorService",
                        "com.apple.CoreSimulator.CoreSimulatorService", "Simulator", "xctest"):
            continue
        if not rss.isdigit() or not re.fullmatch(r"\d+(?:\.\d+)?", cpu):
            continue
        group = groups.setdefault(name, {"count": 0, "rssKiB": 0, "cpuPct": 0.0})
        group["count"] += 1
        group["rssKiB"] += int(rss)
        group["cpuPct"] += float(cpu)
    return {"swapUsed": used.group(1) if used else None,
            "toolProcesses": groups if status == "ok" else None}


class Watchdog:
    """Monitor thread publishes an immutable snapshot. Silence alone is not a hang."""
    health = (0, 0.0)

    def observe(self, sample, now):
        count, previous = self.health
        bad = sample.get("simctl") != "ok" or sample.get("deviceState") != "Booted"
        self.health = ((count if now - previous <= 120 else 0) + 1 if bad else 0, now)

    def stalled(self, quiet, now):
        count, last = self.health
        return quiet >= 300 and count >= 3 and now - last <= 90


def monitor_runner(stop, log, stage, udid, watchdog=None):
    while not stop.is_set():
        started = time.monotonic()
        try:
            sample = runner_snapshot(log.parent, udid, stop)
            if sample is None or stop.is_set():
                return
            if watchdog:
                watchdog.observe(sample, time.monotonic())
                sample["consecutiveUnhealthy"] = watchdog.health[0]
                sample.update(resource_totals())
                if stop.is_set():
                    return
            sample.update(stage=stage, attempt=log.parent.name)
            line = json.dumps(sample, separators=(",", ":"))
            print(f"[CI health] {line}", flush=True)
            with log.with_name("runner-health.log").open("a", encoding="utf-8") as output:
                output.write(line + "\n")
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"[CI health] unavailable={type(error).__name__}", flush=True)
        stop.wait(max(1, 60 - (time.monotonic() - started)))


def report_progress(log, started, previous, changed, now, timeout):
    """只讀新輸出的最後 8 KiB，不將 simctl JSON 或完整命令印到 Actions。"""
    size = log.stat().st_size
    delta = size - previous
    if delta:
        changed = now
    print(f"[CI progress] {log.parent.name}/{log.name} elapsed={now-started:.0f}s "
          f"limit={timeout}s bytes={size} delta={delta:+d} quiet={now-changed:.0f}s", flush=True)
    if delta > 0 and log.name in ("build.log", "test.log"):
        with log.open("rb") as source:
            source.seek(max(previous, size - 8192))
            lines = source.read(8192).decode("utf-8", errors="replace").splitlines()
        markers = ("Test Case ", "Test Suite ", "Test session", "Testing ", "SwiftCompile ",
                   "CompileSwift ", "SwiftEmitModule ", "Ld ", "✔", "✘", "◇", "error:")
        recent = [line.strip() for line in lines if line.strip().startswith(markers)
                  or ": error:" in line]
        for line in recent[-3:]:
            print(f"[CI recent] {line[:300]}", flush=True)
    return size, changed


def run(command, timeout, log):
    """有界執行並保存完整輸出；逾時終止該命令程序群，不影響其他 job。"""
    with log.open("w", encoding="utf-8") as output:
        process = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        stop = threading.Event()
        try:
            started = changed = time.monotonic()
            deadline = started + timeout
            watchdog = Watchdog()
            warned = False
            if sys.platform == "darwin" and command[0] == "xcodebuild":
                destination = next((str(arg) for arg in command if str(arg).startswith("platform=iOS Simulator,id=")), "")
                if destination:
                    try:
                        threading.Thread(target=monitor_runner, daemon=True,
                                         args=(stop, log, command[1], destination.split("id=", 1)[1], watchdog)).start()
                    except RuntimeError:
                        print("[CI health] monitor unavailable", flush=True)
            previous = 0
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired(command, timeout)
                try:
                    return process.wait(timeout=min(30, remaining))
                except subprocess.TimeoutExpired:
                    now = time.monotonic()
                    previous, changed = report_progress(log, started, previous, changed, now, timeout)
                    if command[0] != "xcodebuild":
                        continue
                    quiet = now - changed
                    stalled = watchdog.stalled(quiet, now)
                    if quiet < 180:
                        warned = False
                    elif not warned or stalled:
                        warned = True
                        event = "stall" if stalled else "quiet"
                        message = (f"[CI watchdog] {event} stage={command[1]} quiet={quiet:.0f}s "
                                   f"consecutiveUnhealthy={watchdog.health[0]} bytes={previous}")
                        print("::warning::" + message, flush=True)
                        with log.with_name("watchdog.log").open("a", encoding="utf-8") as report:
                            report.write(message + "\n")
                    if stalled:
                        raise subprocess.TimeoutExpired(command, now - started)
        except subprocess.TimeoutExpired:
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(process.pid, sig)
                    process.wait(timeout=10)
                    break
                except ProcessLookupError:
                    break
                except subprocess.TimeoutExpired:
                    continue
            output.seek(0, os.SEEK_END)
            output.write("\n[Runner infrastructure] command timed out\n")
            return 124
        finally:
            stop.set()


class StageFailure(RuntimeError):
    """保留原始失敗階段與退出碼，避免逾時 124 被泛化成 1。"""
    def __init__(self, stage, code):
        self.stage = stage
        self.code = code
        super().__init__(f"stage={stage} exit={code}")


def stage_run(command, timeout, log):
    """保存每階段耗時與退出碼；中繼資料獨立保存，不污染 simctl JSON。"""
    started = time.monotonic()
    print(f"[CI begin] {log.parent.name}/{log.name} limit={timeout}s", flush=True)
    try:
        code = run(command, timeout, log)
    except (OSError, subprocess.SubprocessError) as error:
        code = 1
        with log.open("a", encoding="utf-8") as output:
            output.write(f"\n[Runner infrastructure] {error}\n")
    result = {"stage": log.stem, "exit": code,
              "elapsedSeconds": round(time.monotonic() - started, 3), "limitSeconds": timeout}
    log.with_name(log.name + ".status.json").write_text(json.dumps(result), encoding="utf-8")
    print(f"[CI stage] {log.parent.name} {result}", flush=True)
    if code and log.name in ("build.log", "test.log"):
        with log.open("rb") as source:
            source.seek(max(0, log.stat().st_size - 8192))
            for line in source.read(8192).decode("utf-8", errors="replace").splitlines()[-12:]:
                print(f"[CI failure] {line[:300]}", flush=True)
    return code


PHASES = ("simulator", "build", "test", "cleanup")


def checked(stage, command, limit, log):
    code = stage_run(command, limit, log)
    if code:
        raise StageFailure(stage, code)


def devices(folder, phase, udid=None):
    """Bounded preflight. A responsive list alone does not prove our device is booted."""
    code = 1
    for n in (1, 2):
        path = folder / f"devices-{phase}-{n}.json"
        code = stage_run(["xcrun", "simctl", "list", "devices", "--json"], 20, path)
        if not code:
            try:
                groups = json.loads(path.read_text(encoding="utf-8"))["devices"]
                if isinstance(groups, dict) and (not udid or any(
                    d.get("udid") == udid and d.get("state") == "Booted"
                    for group in groups.values() for d in group
                )):
                    return groups
            except (ValueError, TypeError, KeyError, AttributeError):
                pass
            code = 1
        print(f"::warning::CoreSimulator {phase} check {n}/2 failed exit={code}", flush=True)
        if n == 1:
            time.sleep(3)
    raise StageFailure(f"preflight-{phase}", code)


def setup(args, folder, state):
    available = devices(folder, "simulator")
    checked("list-runtimes", ["xcrun", "simctl", "list", "runtimes", "--json"], 60, folder / "runtimes.json")
    runtimes = json.loads((folder / "runtimes.json").read_text(encoding="utf-8"))["runtimes"]
    model, kind, runtime = choose_device(available, runtimes, args.runtime)
    name = f"ci-{args.target}-{uuid.uuid4().hex[:8]}"
    udid = subprocess.check_output(["xcrun", "simctl", "create", name, kind, runtime],
                                   text=True, timeout=90).strip()
    if not udid:
        raise StageFailure("create", 1)
    state.update(udid=udid, device=f"{model} ({kind}) @ {runtime}")
    save(folder, state)
    (folder / "destination.txt").write_text(
        f"name={model}\ntype={kind}\nruntime={runtime}\nUDID={udid}\n", encoding="utf-8")
    checked("boot", ["xcrun", "simctl", "boot", udid], 120, folder / "boot.log")
    checked("bootstatus", ["xcrun", "simctl", "bootstatus", udid, "-b"], 300, folder / "bootstatus.log")


def xcode(args, folder, state, phase):
    build = phase == "build"
    udid = state["udid"]
    devices(folder, phase, udid)
    if build and state["built"]:
        (folder / "build.log").write_text("Reusing successful build from attempt-1\n", encoding="utf-8")
        return
    stage = "build-for-testing" if build else "test-without-building"
    target = "HaishinKitTests/OutgoingStreamTests" if args.tsan else args.target
    command = ["xcodebuild", stage, "-scheme", "HaishinKit-Package",
               "-derivedDataPath", state["derived"],
               "-clonedSourcePackagesDirPath", str(Path.cwd() / ".build" / "SourcePackages"),
               "-destination", f"platform=iOS Simulator,id={udid}",
               "-destination-timeout", "60", "-parallel-testing-enabled", "NO",
               f"-only-testing:{target}"]
    if args.tsan:
        command.extend(["-enableThreadSanitizer", "YES"])
    command.extend(["-resultBundlePath", str(folder / ("Build.xcresult" if build else "Tests.xcresult"))])
    checked(stage, command, 1500 if build else 660, folder / f"{phase}.log")
    if build:
        state["built"] = True
    elif args.tsan and not re.search(r"(?:Test (?:Suite|Case)|Suite |Testing |Test suite).*OutgoingStreamTests",
                                     read(folder / "test.log")):
        raise StageFailure("tsan-no-matching-tests", 1)


def read(path):
    return path.read_text(encoding="utf-8", errors="replace") if path.exists() else ""


def save(folder, state):
    path = folder / "state.json"
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(state), encoding="utf-8")
    temp.replace(path)


def cleanup(folder, state):
    udid = state.get("udid")
    if not udid:
        return False
    # Never operate on a device other than the one created for this attempt.
    for _ in range(2):
        if not stage_run(["xcrun", "simctl", "list", "devices", "--json"], 20, folder / "devices-after.json"):
            break
    else:
        return False
    if stage_run(["xcrun", "simctl", "shutdown", udid], 60, folder / "shutdown.log") == 124:
        return False
    return stage_run(["xcrun", "simctl", "delete", udid], 60, folder / "delete.log") == 0


def finish(args, folder, state):
    status = state["exit"]
    stage = state["stage"]
    service_ok = cleanup(folder, state)
    text = read(folder / "build.log") + "\n" + read(folder / "test.log")
    if state.get("udid") and not service_ok:
        print("::warning::CoreSimulator cleanup failed; no retry", flush=True)
        text += f"\n[Runner infrastructure] cleanup incomplete; no retry; retained UDID={state['udid']}\n"
    if stage == "build-for-testing" and status:
        text += "\n[CI stage] tests not started: build failed\n"
    if status and not ((stage == "build-for-testing" and status != 124)
                       or (stage == "test-without-building" and test_failure_reported(text))):
        text += f"\n[Runner infrastructure] stage={stage} exit={status}\n"
    for name in ("simulator.log", "boot.log", "bootstatus.log", "watchdog.log"):
        path = folder / name
        if path.exists():
            tail = "\n".join(read(path).splitlines()[-40:]) or "(no output)"
            text += f"\n[CI diagnostic] {name}\n{tail}\n"
    (args.output / "ios-tests.log").write_text(text, encoding="utf-8")
    (args.output / "exit-code").write_text(str(status) + "\n", encoding="utf-8")
    detail = (f"- Attempt {args.attempt}: device={state.get('device', 'unselected')}; "
              f"exit={status}; stage={stage}; serviceResponsive={service_ok}; artifacts: {folder.name}/")
    print(f"[CI attempt] {detail}", flush=True)
    with (args.output / "attempts.md").open("a", encoding="utf-8") as out:
        out.write(detail + "\n")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
            out.write(f"\n### {args.target} iOS\n\n{detail}\n")
    # Never retry a suspected stall, failed preflight, assertion, compile error or hard timeout.
    retry = (args.attempt == 1 and service_ok and status != 0 and
             (stage in ("boot", "bootstatus") or
              (stage == "test-without-building" and status != 124 and retryable(text))))
    state.update(retry=retry, cleaned=True)
    save(folder, state)
    return status


def phase_run(args, phase):
    folder = args.output / f"attempt-{args.attempt}"
    folder.mkdir(parents=True, exist_ok=True)
    if phase == "simulator":
        if (folder / "state.json").exists():
            raise RuntimeError("Refusing to overwrite a previous attempt")
        derived = args.output.resolve().parent / f"ios-derived-{uuid.uuid4().hex}"
        state = dict(target=args.target, tsan=args.tsan, derived=str(derived), built=False)
        if args.attempt == 2:
            previous = json.loads(read(args.output / "attempt-1/state.json"))
            if not previous["retry"] or previous["target"] != args.target or previous["tsan"] != args.tsan:
                raise RuntimeError("Invalid retry")
            state.update(derived=previous["derived"], built=previous["built"])
        else:
            for name in ("summary.md", "failures.md", "attempts.md"):
                (args.output / name).write_text("", encoding="utf-8")
    else:
        state = json.loads(read(folder / "state.json"))
        if state["target"] != args.target or state["tsan"] != args.tsan or state.get("cleaned"):
            raise RuntimeError("Invalid iOS attempt state")
        if phase == "cleanup":
            if not state["exit"] and state["stage"] != "test-without-building":
                state.update(exit=1, stage="interrupted")
            return finish(args, folder, state)
        required = "simulator" if phase == "build" else "build-for-testing"
        if state["exit"] or state["stage"] != required:
            raise RuntimeError(f"{phase} requires successful {required}")
    # Leave a failure marker even if the shell is killed before stage_run returns.
    state.update(stage=phase, exit=1)
    save(folder, state)
    try:
        if phase == "simulator":
            setup(args, folder, state)
        else:
            xcode(args, folder, state, phase)
            state["stage"] = "build-for-testing" if phase == "build" else "test-without-building"
        state["exit"] = 0
    except (RuntimeError, subprocess.SubprocessError, OSError, ValueError, KeyError) as error:
        if isinstance(error, StageFailure):
            state.update(stage=error.stage, exit=error.code)
        elif isinstance(error, subprocess.TimeoutExpired):
            state.update(stage="create", exit=124)
        print(f"::error::{phase}: {error}", flush=True)
        with (folder / f"{phase}.log").open("a", encoding="utf-8") as output:
            output.write(f"\n[CI failure] {error}\n")
    save(folder, state)
    return state["exit"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("target")
    parser.add_argument("output", type=Path)
    parser.add_argument("--runtime", default=os.environ.get("IOS_TEST_RUNTIME", "27.0"))
    parser.add_argument("--phase", choices=PHASES)
    parser.add_argument("--attempt", type=int, choices=(1, 2), default=1)
    parser.add_argument("--tsan", action="store_true")
    args = parser.parse_args()
    if args.phase:
        return phase_run(args, args.phase)
    for args.attempt in (1, 2):
        for phase in PHASES[:-1]:
            if phase_run(args, phase):
                break
        status = phase_run(args, "cleanup")
        if not json.loads(read(args.output / f"attempt-{args.attempt}/state.json"))["retry"]:
            return status


if __name__ == "__main__":
    sys.exit(main())
