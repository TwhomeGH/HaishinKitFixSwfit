"""Check the real iOS workflow shell steps without Xcode or a simulator."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest


WORKFLOW = (Path(__file__).resolve().parents[1] / "workflows/swift-tests.yml").read_text(encoding="utf-8")
SUITES = ("RTCHaishinKit", "RTMP", "HaishinKit")


def steps(name):
    start = WORKFLOW.index(f"      - name: Run {name} tests\n")
    end = WORKFLOW.index("      - name: Upload ", start)
    return WORKFLOW[start:end].split("      - name: ")[1:]


class IOSWorkflowTests(unittest.TestCase):
    def test_runner_allocation_and_failure_isolation(self):
        self.assertEqual(WORKFLOW.count("runs-on: xcode-27"), 3)
        self.assertNotIn("strategy:", WORKFLOW)
        self.assertEqual(WORKFLOW.count("needs: core-tests"), 2)
        self.assertIn("needs.core-tests.outputs.compiled == 'success'", WORKFLOW)
        for name in ("RTMP", "HaishinKit"):
            self.assertIn("!cancelled() && steps.scripts.outcome == 'success'", steps(name)[0])
        for platform in ("macOS", "iOS"):
            step = WORKFLOW.split("Thread Sanitizer on " + platform + "\n", 1)[1].split("      - name:", 1)[0]
            self.assertIn("!cancelled() && steps.ready.outcome == 'success'", step)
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

    def test_shell_preserves_runner_exit_before_any_summary(self):
        bash = os.environ.get("CI_TEST_BASH") or shutil.which("bash")
        if not bash:
            self.skipTest("Bash unavailable")
        for name in SUITES:
            run, _, *reports = steps(name)
            for step in [run, *reports]:
                script = textwrap.dedent(step.split("run: |\n", 1)[1])
                subprocess.run([bash, "-n"], input=script, text=True, check=True, timeout=15)
            script = textwrap.dedent(run.split("run: |\n", 1)[1])
            # Substitute only the producer and colorizer, preserving the real pipeline.
            script = 'python3() { return "$TEST_EXIT"; }\nbash() { cat; }\n' + script
            path = re.search(r"(\.build/[\w-]+/exit-code)", run).group(1)
            with tempfile.TemporaryDirectory() as folder:
                for code in (0, 65, 124):
                    result = subprocess.run([bash, "-e", "-o", "pipefail"], input=script,
                                            cwd=folder, text=True, capture_output=True,
                                            env={**os.environ, "TEST_EXIT": str(code)}, timeout=15)
                    self.assertEqual(result.returncode, code, result.stderr)
                    self.assertEqual((Path(folder) / path).read_text().strip(), str(code))
