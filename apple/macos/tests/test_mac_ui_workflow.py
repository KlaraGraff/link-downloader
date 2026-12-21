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
                self.assertEqual(self.run_guard(script, env, "VirtualMac2,1", "1"), allowed)
                self.assertEqual(output.exists(), allowed)
                if allowed:
                    self.assertEqual(output.read_text(), "LD_DISPOSABLE_MAC=1\n")

    @staticmethod
    def run_guard(script, env, model, guest):
        stub = """
        probe() {
            case "$2" in
                hw.model) echo "$MODEL" ;;
                kern.hv_vmm_present) echo "$GUEST" ;;
                *) exit 1 ;;
            esac
        }
        """
        script = stub + script.replace("/usr/sbin/sysctl", "probe")
        result = subprocess.run(
            ["/bin/bash", "-c", script], env=dict(env, MODEL=model, GUEST=guest), capture_output=True
        )
        return result.returncode == 0

    def test_shell_steps_require_preflight_and_leave_account_alone(self):
        self.assertNotIn("VideoDownloader", WORKFLOW)
        self.assertNotIn("rm -rf", WORKFLOW)
        env = dict(RUNNER_KIND="github-hosted", RUNNER_OS="macOS", GITHUB_ACTIONS="true", LD_DISPOSABLE_MAC="1")
        for step in STEPS:
            if "run: |" not in step:
                continue
            body = textwrap.dedent(step.split("run: |\n")[1])
            subprocess.run(["/bin/bash", "-n"], input=body, text=True, check=True)
            # Run only the probe prefix. Never execute the install, sudo or XCTest payload.
            lines = [line.strip() for line in body.splitlines()]
            self.assertEqual(lines[:4], [
                "set -euo pipefail",
                'model="$(/usr/sbin/sysctl -n hw.model)"',
                'guest="$(/usr/sbin/sysctl -n kern.hv_vmm_present)"',
                '[[ "$model" == VirtualMac* && "$guest" == 1 ]] || exit 1',
            ])
            if step != STEPS[0]:
                self.assertEqual(lines[4], '[[ "${LD_DISPOSABLE_MAC:-}" == 1 ]] || exit 1')
            guard = "\n".join(lines[:4 if step == STEPS[0] else 5])
            with self.subTest(step=step.splitlines()[0]):
                for model, guest in [("Mac16,1", "0"), ("Mac16,1", "1"), ("VirtualMac2,1", "0"), ("", "")]:
                    self.assertFalse(self.run_guard(guard, env, model, guest))
                self.assertTrue(self.run_guard(guard, env, "VirtualMac2,1", "1"))
        self.assertLess(WORKFLOW.index('verify_app "$APP_SRC"'), WORKFLOW.index('ditto "$APP_SRC"'))

    def test_older_app_ref_cannot_select_harness_or_publisher(self):
        checkouts = [step for step in STEPS if "uses: actions/checkout@" in step]
        self.assertEqual(WORKFLOW.count("inputs.ref"), 1)
        revisions = {}
        for checkout in checkouts:
            ref = checkout.split("ref: ")[1].splitlines()[0]
            path = checkout.split("path: ")[1].splitlines()[0]
            revisions[path] = {"${{ github.workflow_sha }}": "reviewed", "${{ inputs.ref || 'apple' }}": "744a6da"}[ref]
        self.assertEqual(revisions, {"harness": "reviewed", "app-under-test": "744a6da"})
        build, = [step for step in STEPS if "bash apple/macos/package.sh" in step]
        self.assertIn("working-directory: app-under-test", build)
        for command in ("xcodegen generate --spec", "-project", "find", "python3"):
            self.assertIn(f"{command} harness/apple/macos/uitests/", WORKFLOW)
        self.assertIn("python3 harness/apple/macos/uitests/summarize_xcresult.py", WORKFLOW)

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
        data = {"result": "Passed", "totalTestCount": 2, "passedTests": 1, "skippedTests": 1}
        case = {"nodeType": "Test Case", "nodeIdentifier": "MenuBarCloseTests/testCookieLoginWindow()",
                "result": "Skipped"}
        tests = {"testNodes": [{"children": [case]}]}
        options = dict(xcodebuild_outcome="success", tests=tests)
        self.assertFalse(results.evaluate_gate(data, fail_on_skip=False, **options))
        self.assertTrue(results.evaluate_gate(data, fail_on_skip=True, **options))
        self.assertTrue(results.evaluate_gate({}, fail_on_skip=False, **options))
        case["nodeIdentifier"] = "MenuBarCloseTests/testCloseToMenuBarReopenAndQuit()"
        self.assertTrue(results.evaluate_gate(data, fail_on_skip=False, **options))
        self.assertTrue(results.evaluate_gate(data, xcodebuild_outcome="success", fail_on_skip=False))

    def test_zero_passes_fails_even_when_browser_skip_is_allowed(self):
        for strict in (False, True):
            for skipped in (0, 6):
                data = {"result": "Passed", "totalTestCount": 6, "passedTests": 0, "skippedTests": skipped}
                errors = results.evaluate_gate(data, xcodebuild_outcome="success", fail_on_skip=strict)
                self.assertIn("No XCUITest passed.", errors)
            data = {"result": "Passed", "totalTestCount": 6, "passedTests": 6}
            self.assertFalse(results.evaluate_gate(data, xcodebuild_outcome="success", fail_on_skip=strict))
