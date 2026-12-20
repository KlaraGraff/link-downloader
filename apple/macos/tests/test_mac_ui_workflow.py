"""Exercise the hosted Mac UI workflow without running Xcode or any UI."""

from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

from apple.macos.uitests import summarize_xcresult as results


WORKFLOW = (Path(__file__).resolve().parents[3] / ".github/workflows/mac-ui-tests.yml").read_text()
STEPS = WORKFLOW.split("      - name: ")[1:]


class MacUIWorkflowTests(unittest.TestCase):
    def test_preflight_fails_closed(self):
        self.assertIn("RUNNER_KIND: ${{ runner.environment }}", STEPS[0])
        script = textwrap.dedent(STEPS[0].split("run: |\n")[1])
        for kind, os_name, actions, allowed in [
            ("", "macOS", "true", False),
            ("self-hosted", "macOS", "true", False),
            ("github-hosted", "Linux", "true", False),
            ("github-hosted", "macOS", "", False),
            ("github-hosted", "macOS", "true", True),
        ]:
            with self.subTest(kind=kind, os=os_name, actions=actions), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "env"
                env = dict(RUNNER_KIND=kind, RUNNER_OS=os_name, GITHUB_ACTIONS=actions, GITHUB_ENV=str(output))
                result = subprocess.run(["/bin/bash", "-c", script], env=env, capture_output=True)
                self.assertEqual(result.returncode == 0, allowed)
                self.assertEqual(output.exists(), allowed)
                if allowed:
                    self.assertEqual(output.read_text(), "LD_DISPOSABLE_MAC=1\n")

    def test_shell_steps_require_preflight_and_leave_account_alone(self):
        self.assertNotIn("VideoDownloader", WORKFLOW)
        self.assertNotIn("rm -rf", WORKFLOW)
        for step in STEPS[1:]:
            if "run: |" in step:
                body = textwrap.dedent(step.split("run: |\n")[1])
                self.assertEqual(body.splitlines()[1].strip(), '[[ "${LD_DISPOSABLE_MAC:-}" == 1 ]] || exit 1')
                subprocess.run(["/bin/bash", "-n"], input=body, text=True, check=True)
        self.assertLess(WORKFLOW.index('verify_app "$APP_SRC"'), WORKFLOW.index('ditto "$APP_SRC"'))

    def test_upload_is_failure_only_and_excludes_raw_bundle(self):
        export, = [step for step in STEPS if "xcresulttool export" in step]
        upload, = [step for step in STEPS if "upload-artifact" in step]
        for step in (export, upload):
            self.assertIn("steps.disposable.outcome == 'success'", step)
            self.assertIn("steps.run_tests.outcome == 'failure'", step)
        self.assertIn("export attachments --only-failures", export)
        self.assertIn("steps.export_failures.outcome == 'success'", upload)
        paths = textwrap.dedent(upload.split("path: |\n")[1].split("retention-days:")[0]).strip().splitlines()
        self.assertTrue(paths)
        for path in paths:
            self.assertTrue(path.startswith("${{ steps.export_failures.outputs.images }}/"))
            self.assertIn(path.split("/")[-1], ("*.png", "*.jpg", "*.jpeg", "*.heic"))
        self.assertNotIn(".xcresult", upload)

    def test_summary_does_not_publish_untrusted_details(self):
        data = {
            "result": "private",
            "environmentDescription": "private",
            "testFailures": [{"failureText": "private", "testName": "private"}],
            "totalTestCount": 3,
            "failedTests": 1,
        }
        options = dict(xcodebuild_outcome="failure", fail_on_skip=True)
        markdown = results.render_markdown(data, **options)
        errors = results.evaluate_gate(data, **options)
        self.assertIn("failed `1`", markdown)
        self.assertTrue(errors)
        self.assertNotIn("private", markdown + str(errors))

    def test_skip_gate_and_empty_result(self):
        data = {"result": "Passed", "totalTestCount": 2, "skippedTests": 1}
        self.assertFalse(results.evaluate_gate(data, xcodebuild_outcome="success", fail_on_skip=False))
        self.assertTrue(results.evaluate_gate(data, xcodebuild_outcome="success", fail_on_skip=True))
        self.assertTrue(results.evaluate_gate({}, xcodebuild_outcome="success", fail_on_skip=False))
