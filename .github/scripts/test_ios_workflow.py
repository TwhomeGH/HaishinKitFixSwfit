"""Check the real iOS workflow shell steps without Xcode or a simulator."""
from pathlib import Path
import os
import json
import sys
import tempfile
import shutil
import subprocess
import textwrap
import unittest


WORKFLOW = (Path(__file__).resolve().parents[1] / "workflows/swift-tests.yml").read_text(encoding="utf-8")
SUITES = ("RTCHaishinKit", "RTMP", "HaishinKit")


def steps(name):
    start = WORKFLOW.index(f"      - name: Finish {name} iOS tests\n")
    end = WORKFLOW.index("      - name: Upload ", start)
    return WORKFLOW[start:end].split("      - name: ")[1:]


ACTIONS = Path(__file__).resolve().parents[1] / "actions"
PHASE = (ACTIONS / "ios-phase/action.yml").read_text(encoding="utf-8")
FINISH = (ACTIONS / "ios-suite/action.yml").read_text(encoding="utf-8")
RETRY = (ACTIONS / "ios-attempt/action.yml").read_text(encoding="utf-8")


class IOSWorkflowTests(unittest.TestCase):
    def test_runner_allocation_and_failure_isolation(self):
        self.assertEqual(WORKFLOW.count("runs-on: xcode-27"), 3)
        self.assertNotIn("strategy:", WORKFLOW)
        self.assertEqual(WORKFLOW.count("needs: core-tests"), 2)
        self.assertIn("needs.core-tests.outputs.compiled == 'success'", WORKFLOW)
        for name in ("RTMP", "HaishinKit"):
            self.assertIn("!cancelled() && steps.scripts.outcome == 'success'", WORKFLOW.split(f'- name: {name} iOS Simulator')[1].split('- name:')[0])
        for platform in ("macOS", "iOS"):
            step = WORKFLOW.split("Thread Sanitizer on " + platform + "\n", 1)[1].split("      - name:", 1)[0]
            if platform == "macOS":
                self.assertIn("!cancelled() && steps.ready.outcome == 'success'", step)
            else:
                self.assertIn("steps.tsan_simulator.outcome != 'skipped'", step)
            self.assertIn("uses: ./.github/actions/tsan", step)
            self.assertIn("platform: " + platform, step)

    def test_diagnostics_are_bounded_and_do_not_decide_test_success(self):
        for name in SUITES:
            run, save, *reports = steps(name)
            self.assertNotIn("continue-on-error", run)
            self.assertNotIn("grep ", run)
            self.assertIn("actions/upload-artifact", save)
            self.assertIn("/attempt-*/*.log", save)
            self.assertTrue(reports)
            for step in [save, *reports]:
                self.assertIn("if: always()", step)
                self.assertIn("continue-on-error: true", step)
                self.assertRegex(step, r"timeout-minutes: [12]\n")

    def test_phases_checkpoint_before_next_command(self):
        for suite, key in zip((*SUITES, "TSan"), ("rtc", "rtmp", "haishinkit", "tsan")):
            section = WORKFLOW.split(f"      - name: {suite} iOS Simulator\n")[1]
            phases = section.split("      - name: ")[:4]
            for step, phase in zip(phases, ("simulator", "build", "test")):
                self.assertIn("uses: ./.github/actions/ios-phase", step)
                self.assertIn(f"phase: {phase}\n", step)
                self.assertIn("timeout-minutes:", step)
            self.assertIn(f"steps.{key}_simulator.outcome == 'success'", phases[1])
            self.assertIn(f"steps.{key}_build_ios.outcome == 'success'", phases[2])
            self.assertIn(f"steps.{key}_test.outcome", phases[3])
            self.assertIn("uses: ./.github/actions/ios-suite", phases[3])
            self.assertNotIn("continue-on-error", phases[3])
        self.assertIn("if: always()", PHASE)
        self.assertIn("uses: actions/upload-artifact", PHASE)
        for field in ("inputs.target", "inputs.phase", "github.run_attempt", "inputs.attempt"):
            self.assertIn(field, PHASE.split("name: ${{")[1].splitlines()[0])
        self.assertEqual(RETRY.count("uses: ./.github/actions/ios-phase"), 4)
        self.assertIn("steps.decide.outcome == 'success'", FINISH)
        self.assertIn("inputs.tested != 'success'", FINISH)

    def test_finish_propagates_original_failure_unless_retry_is_authorized(self):
        code = textwrap.dedent(FINISH.split("<<'PY'\n", 1)[1].split("\n        PY", 1)[0])
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            for status, retry, expected in ((65, False, 65), (124, False, 124),
                                            (65, True, 0), (0, False, 1)):
                state.write_text(json.dumps({"exit": status, "retry": retry}))
                result = subprocess.run([sys.executable, "-", str(state)], input=code,
                                        text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_shell_preserves_runner_exit_before_any_summary(self):
        bash = os.environ.get("CI_TEST_BASH") or shutil.which("bash")
        if not bash:
            self.skipTest("Bash unavailable")
        for name in SUITES:
            _, _, *reports = steps(name)
            for step in reports:
                script = textwrap.dedent(step.split("run: |\n", 1)[1])
                subprocess.run([bash, "-n"], input=script, text=True, check=True, timeout=15)
        script = textwrap.dedent(PHASE.split("run: |\n")[1].split("    - name:")[0])
        script = 'python3() { return "$TEST_EXIT"; }\nbash() { cat; }\n' + script
        for code in (0, 65, 124):
            result = subprocess.run([bash, "-e", "-o", "pipefail"], input=script,
                                    text=True, capture_output=True,
                                    env={**os.environ, "TEST_EXIT": str(code)}, timeout=15)
            self.assertEqual(result.returncode, code, result.stderr)
