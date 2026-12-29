"""驗證模擬器選取與有限重試政策；不需要本機安裝 Xcode。"""
import unittest
import tempfile
import json
import threading
from pathlib import Path
from unittest.mock import patch
import run_ios_tests
from run_ios_tests import choose_device, retryable
from ci_test_summary import parse, render_markdown

HUNG = "Testing failed:\n xctest encountered an error (The test runner hung before establishing connection.)\n** TEST FAILED **"

class RunnerTests(unittest.TestCase):
    def test_resource_samples_aggregate_without_paths_or_other_programs(self):
        listing = "82.5 100 /private/one/swift-frontend\n20 50 swift-frontend\n4 60 /other/program\n"
        with patch.object(run_ios_tests, "probe", side_effect=[("used = 2.5M", "ok"), (listing, "ok")]):
            self.assertEqual(run_ios_tests.resource_totals(), {
                "swapUsed": "2.5M",
                "toolProcesses": {"swift-frontend": {"count": 2, "rssKiB": 150, "cpuPct": 102.5}}})

    def test_missing_test_result_and_test_timeout_cannot_turn_green(self):
        for stage, code, expected in (("build-for-testing", 0, 1),
                                      ("test-without-building", 124, 124)):
            with tempfile.TemporaryDirectory() as directory, patch.dict("os.environ", {}, clear=True), \
                 patch.object(run_ios_tests, "cleanup", return_value=True), patch("builtins.print"):
                folder = Path(directory) / "attempt-1"
                folder.mkdir()
                run_ios_tests.save(folder, dict(target="ExampleTests", tsan=False, stage=stage, exit=code))
                with patch("sys.argv", ["runner", "ExampleTests", directory, "--phase", "cleanup"]):
                    self.assertEqual(run_ios_tests.main(), expected)
                result = json.loads((folder / "state.json").read_text())
                self.assertFalse(result["retry"])
                self.assertEqual(result["exit"], expected)

    def test_stall_requires_fresh_failures_and_silence(self):
        watch = run_ios_tests.Watchdog()
        bad = {"simctl": "timeout"}
        for now in (60, 120):
            watch.observe(bad, now)
        self.assertFalse(watch.stalled(600, 125))
        watch.observe(bad, 180)
        self.assertFalse(watch.stalled(299, 185))
        self.assertTrue(watch.stalled(300, 185))
        self.assertFalse(watch.stalled(600, 280))
        watch.observe({"simctl": "ok", "deviceState": "Booted"}, 240)
        self.assertFalse(watch.stalled(600, 245))

    def test_stall_stops_only_current_process_group_and_preserves_124(self):
        import subprocess
        import signal
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(run_ios_tests.subprocess, "Popen") as spawn, \
             patch.object(run_ios_tests.os, "killpg", create=True) as terminate, \
             patch.object(signal, "SIGKILL", 9, create=True), \
             patch.object(run_ios_tests.time, "monotonic", side_effect=[0, 0, 305]), \
             patch.object(run_ios_tests.Watchdog, "stalled", return_value=True), patch("builtins.print"):
            spawn.return_value.pid = 4321
            spawn.return_value.wait.side_effect = [subprocess.TimeoutExpired("build", 30), 1]
            log = Path(directory) / "build.log"
            self.assertEqual(run_ios_tests.run(["xcodebuild", "build-for-testing"], 1500, log), 124)
            terminate.assert_called_once_with(4321, signal.SIGTERM)
            self.assertIn("stall stage=build-for-testing", (log.parent / "watchdog.log").read_text())

    def test_preflight_rejects_wrong_device_and_limits_retries(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(run_ios_tests.time, "sleep"), \
             patch("builtins.print"):
            def fake(command, timeout, path):
                path.write_text(json.dumps({"devices": {"iOS": [{"udid": "other", "state": "Booted"}]}}))
                return 0
            with patch.object(run_ios_tests, "stage_run", side_effect=fake) as stage:
                with self.assertRaises(run_ios_tests.StageFailure):
                    run_ios_tests.devices(Path(directory), "test", "target")
                self.assertEqual(stage.call_count, 2)

    def test_separate_invocations_reuse_device_derived_data_and_tsan_filter(self):
        with tempfile.TemporaryDirectory() as directory:
            commands = []
            def fake(command, timeout, log):
                commands.append(command)
                data = "ok"
                if command[:3] == ["xcrun", "simctl", "list"]:
                    runtime = "com.apple.iOS-27"
                    data = json.dumps({"devices": {runtime: [{"name": "iPhone", "isAvailable": True,
                        "deviceTypeIdentifier": "phone", "udid": "UUID-A", "state": "Booted"}]},
                        "runtimes": [{"identifier": runtime, "version": "27.0", "isAvailable": True}]})
                elif command[0] == "xcodebuild":
                    data = "Test Suite 'OutgoingStreamTests' passed"
                log.write_text(data, encoding="utf-8")
                return 0
            with patch.object(run_ios_tests, "run", side_effect=fake), \
                 patch.object(run_ios_tests.subprocess, "check_output", return_value="UUID-A") as create, \
                 patch.dict("os.environ", {}, clear=True), patch("builtins.print"):
                for phase in run_ios_tests.PHASES:
                    argv = ["runner", "HaishinKitTSan", directory, "--tsan", "--phase", phase]
                    with patch("sys.argv", argv):
                        self.assertEqual(run_ios_tests.main(), 0)
                    self.assertEqual(any(c[2:3] == ["delete"] for c in commands), phase == "cleanup")
            self.assertEqual(create.call_count, 1)
            build, test = [c for c in commands if c[0] == "xcodebuild"]
            for c in (build, test):
                self.assertIn("platform=iOS Simulator,id=UUID-A", c)
                self.assertIn("-only-testing:HaishinKitTests/OutgoingStreamTests", c)
                self.assertIn("-enableThreadSanitizer", c)
            self.assertEqual(build[build.index("-derivedDataPath")+1], test[test.index("-derivedDataPath")+1])
            self.assertEqual((Path(directory) / "exit-code").read_text().strip(), "0")


    def test_health_event_matches_saved_log(self):
        stop = threading.Event()
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(run_ios_tests, "runner_snapshot", return_value={"simctl": "timeout"}), \
             patch.object(stop, "wait", side_effect=lambda seconds: stop.set()), \
             patch("builtins.print") as emit:
            folder = Path(directory) / "attempt-1"
            folder.mkdir()
            run_ios_tests.monitor_runner(stop, folder / "test.log", "test-without-building", "target")
            line = (folder / "runner-health.log").read_text(encoding="utf-8").strip()
            emit.assert_called_once_with("[CI health] " + line, flush=True)
            self.assertEqual(json.loads(line), {"stage": "test-without-building",
                                                "attempt": "attempt-1", "simctl": "timeout"})

    def test_health_snapshot_uses_second_cpu_sample_and_only_target_device(self):
        cpu = "CPU usage: 95% idle\nCPU usage: 10% user, 24.5% sys, 65.5% idle\n"
        devices = json.dumps({"devices": {"iOS": [
            {"udid": "unrelated", "state": "Shutdown"},
            {"udid": "target", "state": "Booted"}]}})
        with patch.object(run_ios_tests, "probe", side_effect=[
                (cpu, "ok"), ("2\n", "ok"), (devices, "ok")]):
            sample = run_ios_tests.runner_snapshot(Path.cwd(), "target", threading.Event())
        self.assertEqual(sample["cpuBusyPct"], 34.5)
        self.assertEqual(sample["pressureLevelRaw"], 2)
        self.assertEqual(sample["deviceState"], "Booted")
        self.assertNotIn("unrelated", json.dumps(sample))

    def test_health_probe_failures_are_not_zero_measurements(self):
        with patch.object(run_ios_tests, "probe", return_value=("", "timeout")), \
             patch.object(run_ios_tests.shutil, "disk_usage", side_effect=OSError):
            sample = run_ios_tests.runner_snapshot(Path.cwd(), "target", threading.Event())
        self.assertEqual(sample["simctl"], "timeout")
        for key in ("cpuBusyPct", "pressureLevelRaw", "diskFreeGiB", "deviceState"):
            self.assertIsNone(sample[key])

    def test_finished_stage_does_not_launch_simctl(self):
        stop = threading.Event()
        stop.set()
        with patch.object(run_ios_tests, "probe", return_value=("", "unavailable")) as probe:
            self.assertIsNone(run_ios_tests.runner_snapshot(Path.cwd(), "target", stop))
        self.assertFalse(any("simctl" in call.args[0] for call in probe.call_args_list))

    def test_progress_reports_only_new_lines_and_quiet_time(self):
        with tempfile.TemporaryDirectory() as directory, patch("builtins.print") as emit:
            log = Path(directory) / "test.log"
            log.write_text("private arguments\nTest Case example started\n", encoding="utf-8")
            size, changed = run_ios_tests.report_progress(log, 0, 0, 0, 30, 660)
            self.assertEqual(changed, 30)
            self.assertIn("Test Case example", str(emit.call_args_list))
            self.assertNotIn("private arguments", str(emit.call_args_list))
            emit.reset_mock()
            run_ios_tests.report_progress(log, 0, size, changed, 60, 660)
            self.assertIn("quiet=30s", str(emit.call_args_list))
            self.assertNotIn("Test Case example", str(emit.call_args_list))
            emit.assert_called_once()

    def test_failure_tail_before_cleanup_and_json_exclusion(self):
        with tempfile.TemporaryDirectory() as directory, patch("builtins.print") as emit:
            log = Path(directory) / "build.log"
            log.write_text("error: build interrupted", encoding="utf-8")
            with patch.object(run_ios_tests, "run", return_value=124):
                self.assertEqual(run_ios_tests.stage_run([], 1500, log), 124)
            self.assertIn("[CI failure] error: build interrupted", str(emit.call_args_list))
            emit.reset_mock()
            devices = Path(directory) / "devices.json"
            devices.write_text("Test Case hidden", encoding="utf-8")
            run_ios_tests.report_progress(devices, 0, 0, 0, 30, 60)
            self.assertNotIn("hidden", str(emit.call_args_list))

    def test_only_runner_hang_is_retryable(self):
        self.assertTrue(retryable(HUNG))
        self.assertFalse(retryable("error: compile failed"))
        self.assertFalse(retryable("[Runner infrastructure] boot failed"))

    def test_assertion_failure_prevents_retry(self):
        self.assertFalse(retryable('✘ Test "example" failed after 1 second.\n' + HUNG))
        self.assertFalse(retryable('✘ Test "example" recorded an issue\n' + HUNG))
        self.assertFalse(retryable("Test Case '-[Example testOne]' failed (1 seconds).\n" + HUNG))
        self.assertFalse(retryable("/tmp/a.swift:1:2: error: bad type\n" + HUNG))

    def test_hang_has_separate_summary(self):
        result = parse(HUNG)
        self.assertEqual(len(result["runner_errors"]), 1)
        self.assertEqual(result["errors"], [])
        self.assertIn("Runner／環境失敗 | 1", render_markdown(result))
        self.assertIn("❌ 失敗", render_markdown(result))

    def test_assertion_failure_is_not_runner_infrastructure(self):
        with tempfile.TemporaryDirectory() as directory:
            def fake_run(command, timeout, log):
                if command[:4] == ["xcrun", "simctl", "list", "devices"]:
                    content = json.dumps({"devices": {"com.apple.iOS-27": [{"name": "iPhone", "isAvailable": True, "deviceTypeIdentifier": "phone", "udid": "UUID-B" if log.parent.name == "attempt-2" else "UUID-A", "state": "Booted"}]}})
                elif command[:4] == ["xcrun", "simctl", "list", "runtimes"]:
                    content = json.dumps({"runtimes": [{"identifier": "com.apple.iOS-27", "version": "27.0", "isAvailable": True}]})
                elif command[:2] == ["xcodebuild", "test-without-building"]:
                    content = '✘ Test "example" failed after 1 second.\n** TEST FAILED **'
                else:
                    content = "ok"
                log.write_text(content, encoding="utf-8")
                return 65 if content.startswith("✘") else 0
            with patch.object(run_ios_tests, "run", side_effect=fake_run), \
                 patch.object(run_ios_tests.subprocess, "check_output", return_value="UUID-A"), \
                 patch("sys.argv", ["runner", "ExampleTests", directory]), \
                 patch.dict("os.environ", {}, clear=True), patch("builtins.print"):
                self.assertEqual(run_ios_tests.main(), 65)
            text = (Path(directory) / "ios-tests.log").read_text(encoding="utf-8")
            self.assertIn('✘ Test "example" failed', text)
            self.assertNotIn("[Runner infrastructure]", text)

    def test_retry_retains_attempts_and_uses_new_device(self):
        with tempfile.TemporaryDirectory() as directory:
            calls = []
            def fake_run(command, timeout, log):
                calls.append(command)
                if command[:4] == ["xcrun", "simctl", "list", "devices"]:
                    content = json.dumps({"devices": {"com.apple.iOS-27": [{"name": "iPhone", "isAvailable": True, "deviceTypeIdentifier": "phone", "udid": "UUID-B" if log.parent.name == "attempt-2" else "UUID-A", "state": "Booted"}]}})
                elif command[:4] == ["xcrun", "simctl", "list", "runtimes"]:
                    content = json.dumps({"runtimes": [{"identifier": "com.apple.iOS-27", "version": "27.0", "isAvailable": True}]})
                elif command[:2] == ["xcodebuild", "test-without-building"]:
                    content = HUNG if log.parent.name == "attempt-1" else "✔ Test example passed after 1 second."
                else:
                    content = "ok"
                log.write_text(content, encoding="utf-8")
                return 65 if content == HUNG else 0
            with patch.object(run_ios_tests, "run", side_effect=fake_run), \
                 patch.object(run_ios_tests.subprocess, "check_output", side_effect=["UUID-A", "UUID-B"]), \
                 patch("sys.argv", ["runner", "ExampleTests", directory]), \
                 patch.dict("os.environ", {}, clear=True), patch("builtins.print"):
                self.assertEqual(run_ios_tests.main(), 0)
            root = Path(directory)
            self.assertIn(HUNG, (root / "attempt-1/test.log").read_text(encoding="utf-8"))
            self.assertIn("passed", (root / "ios-tests.log").read_text(encoding="utf-8"))
            self.assertTrue((root / "attempt-2/destination.txt").exists())
            builds = [c for c in calls if c[:2] == ["xcodebuild", "build-for-testing"]]
            tests = [c for c in calls if c[:2] == ["xcodebuild", "test-without-building"]]
            self.assertEqual(len(builds), 1)
            self.assertEqual(len(tests), 2)
            self.assertEqual(builds[0][builds[0].index("-derivedDataPath") + 1],
                             tests[1][tests[1].index("-derivedDataPath") + 1])
            deleted = [c[-1] for c in calls if c[:3] == ["xcrun", "simctl", "delete"]]
            self.assertEqual(deleted, ["UUID-A", "UUID-B"])

    def test_build_timeout_does_not_start_or_retry_tests(self):
        with tempfile.TemporaryDirectory() as directory:
            commands = []
            def fake_run(command, timeout, log):
                commands.append(command)
                if command[:4] == ["xcrun", "simctl", "list", "devices"]:
                    content = json.dumps({"devices": {"com.apple.iOS-27": [{"name": "iPhone", "isAvailable": True, "deviceTypeIdentifier": "phone", "udid": "UUID-B" if log.parent.name == "attempt-2" else "UUID-A", "state": "Booted"}]}})
                elif command[:4] == ["xcrun", "simctl", "list", "runtimes"]:
                    content = json.dumps({"runtimes": [{"identifier": "com.apple.iOS-27", "version": "27.0", "isAvailable": True}]})
                else:
                    content = "** BUILD INTERRUPTED **" if command[0] == "xcodebuild" else "ok"
                log.write_text(content, encoding="utf-8")
                return 124 if command[0] == "xcodebuild" else 0
            with patch.object(run_ios_tests, "run", side_effect=fake_run), \
                 patch.object(run_ios_tests.subprocess, "check_output", return_value="UUID-A"), \
                 patch("sys.argv", ["runner", "ExampleTests", directory]), \
                 patch.dict("os.environ", {}, clear=True), patch("builtins.print"):
                self.assertEqual(run_ios_tests.main(), 124)
            text = (Path(directory) / "ios-tests.log").read_text(encoding="utf-8")
            self.assertIn("stage=build-for-testing exit=124", text)
            self.assertIn("tests not started", text)
            self.assertEqual(len([c for c in commands if c[0] == "xcodebuild"]), 1)
            self.assertFalse((Path(directory) / "attempt-2").exists())

    def test_boot_timeout_retries_only_when_service_responds(self):
        for responsive in (True, False):
            with self.subTest(responsive=responsive), tempfile.TemporaryDirectory() as directory:
                calls = []
                def fake_run(command, timeout, log):
                    calls.append(command)
                    code = 0
                    if command[:4] == ["xcrun", "simctl", "list", "devices"]:
                        content = json.dumps({"devices": {"com.apple.iOS-27": [{"name": "iPhone", "isAvailable": True, "deviceTypeIdentifier": "phone", "udid": "UUID-B" if log.parent.name == "attempt-2" else "UUID-A", "state": "Booted"}]}})
                        if log.name == "devices-after.json" and not responsive:
                            code = 124
                    elif command[:4] == ["xcrun", "simctl", "list", "runtimes"]:
                        content = json.dumps({"runtimes": [{"identifier": "com.apple.iOS-27", "version": "27.0", "isAvailable": True}]})
                    else:
                        content = "ok"
                    if log.name.startswith("bootstatus") and log.parent.name == "attempt-1":
                        content = "waiting for simulator services"
                        code = 124
                    log.write_text(content, encoding="utf-8")
                    return code
                with patch.object(run_ios_tests, "run", side_effect=fake_run), \
                     patch.object(run_ios_tests.subprocess, "check_output", side_effect=["UUID-A", "UUID-B"]) as create, \
                     patch("sys.argv", ["runner", "ExampleTests", directory]), \
                     patch.dict("os.environ", {}, clear=True), patch("builtins.print"):
                    self.assertEqual(run_ios_tests.main(), 0 if responsive else 124)
                self.assertEqual(create.call_count, 2 if responsive else 1)
                root = Path(directory)
                metadata = json.loads((root / "attempt-1/bootstatus.log.status.json").read_text())
                self.assertEqual(metadata["exit"], 124)
                self.assertEqual(metadata["limitSeconds"], 300)
                if not responsive:
                    text = (root / "ios-tests.log").read_text()
                    self.assertIn("stage=bootstatus exit=124", text)
                    self.assertIn("waiting for simulator services", text)
                    self.assertFalse(any(c[2] in ("shutdown", "delete") for c in calls if c[0] == "xcrun"))

    def test_runtime_does_not_silently_upgrade(self):
        runtimes = [{"identifier": "com.apple.iOS-27-1", "version": "27.1", "isAvailable": True}]
        devices = {"com.apple.iOS-27-1": [{"name": "iPhone", "isAvailable": True, "deviceTypeIdentifier": "phone"}]}
        with self.assertRaises(RuntimeError):
            choose_device(devices, runtimes)
        self.assertEqual(choose_device(devices, runtimes, "27.1"), ("iPhone", "phone", "com.apple.iOS-27-1"))

    def test_selects_matching_available_runtime(self):
        runtimes = [{"identifier": "com.apple.iOS-27", "version": "27.0", "isAvailable": True},
                    {"identifier": "com.apple.iOS-27-1", "version": "27.1", "isAvailable": False}]
        devices = {"com.apple.iOS-27": [{"name": "iPhone 17", "isAvailable": True, "deviceTypeIdentifier": "phone"}]}
        self.assertEqual(choose_device(devices, runtimes), ("iPhone 17", "phone", "com.apple.iOS-27"))
        with self.assertRaises(RuntimeError):
            choose_device({}, runtimes)

    def test_prefers_standard_iphone_over_unusual_models(self):
        runtimes = [{"identifier": "com.apple.iOS-27", "version": "27.0", "isAvailable": True}]
        devices = {"com.apple.iOS-27": [
            {"name": "iPhone Air", "isAvailable": True, "deviceTypeIdentifier": "air"},
            {"name": "iPhone 17 Pro", "isAvailable": True, "deviceTypeIdentifier": "pro"},
            {"name": "iPhone 17", "isAvailable": True, "deviceTypeIdentifier": "standard"},
        ]}
        self.assertEqual(choose_device(devices, runtimes), ("iPhone 17", "standard", "com.apple.iOS-27"))

if __name__ == "__main__":
    unittest.main()




