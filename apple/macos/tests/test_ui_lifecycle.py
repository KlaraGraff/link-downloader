"""Static checks and isolated shell probes. Never launch a UI test or probe running apps here."""

from pathlib import Path
import subprocess
import unittest


UI = Path(__file__).resolve().parents[1] / 'uitests'
SOURCES = UI / 'Sources'


class GuestLifecycleTests(unittest.TestCase):
    def test_system_quit_refuses_before_registering_any_cleanup(self):
        script = (UI / 'vm_system_quit_check.sh').read_text()
        before_launch, after_launch = script.split('try child.run()')
        for check in ('VirtualMac', 'kern.hv_vmm_present', 'runningApplications(withBundleIdentifier: id).isEmpty',
                      'throw Failure.alreadyRunning'):
            self.assertIn(check, before_launch)
        self.assertLess(before_launch.index('throw Failure.alreadyRunning'), before_launch.index('let root ='))
        self.assertNotRegex(script, r'\b(pkill|killall|kill|pgrep|osascript|trap)\b')
        self.assertNotIn('.terminate()', before_launch)
        self.assertNotIn('sendEvent(', before_launch)
        self.assertEqual(script.count('.terminate()'), 1)
        self.assertIn('defer { if child.isRunning { child.terminate() } }', after_launch)
        self.assertIn('let pid = child.processIdentifier', after_launch)
        self.assertIn('targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid)', after_launch)

    def test_failed_guest_probes_refuse_even_with_guest_output(self):
        script = (UI / 'vm_system_quit_check.sh').read_text()
        guard, marker, _ = script.partition('# Keep the child handle')
        self.assertTrue(marker)
        self.assertNotIn('/usr/bin/swift', guard)
        fake = """
probe() {
    case "$2" in
        hw.model) echo VirtualMac2,1; return "$model_status" ;;
        kern.hv_vmm_present) echo 1; return "$vmm_status" ;;
        *) return 1 ;;
    esac
}
"""
        for model, vmm in ((0, 0), (0, 1), (1, 0), (1, 1)):
            with self.subTest(model=model, vmm=vmm):
                prefix = f'model_status={model}\nvmm_status={vmm}\n'
                result = subprocess.run(['/bin/bash', '-s'], capture_output=True, text=True,
                                        input=prefix + fake + guard.replace('/usr/sbin/sysctl', 'probe'))
                self.assertEqual(result.returncode, 2 if model or vmm else 0)
        for key in ('hw.model', 'kern.hv_vmm_present'):
            missing = guard.replace(f'/usr/sbin/sysctl -n {key}', '/nonexistent/hs3-probe')
            result = subprocess.run(['/bin/bash', '-s'], capture_output=True, text=True,
                                    input='model_status=0\nvmm_status=0\n' + fake +
                                    missing.replace('/usr/sbin/sysctl', 'probe'))
            self.assertEqual(result.returncode, 2)

    def test_skipped_setup_cannot_claim_or_terminate_an_instance(self):
        base = (SOURCES / 'GuestAppTestCase.swift').read_text()
        setup, rest = base.split('func launchOwnedApp()')
        launch, teardown = rest.split('override func tearDownWithError()')
        self.assertIn('runningApplications(withBundleIdentifier: bundleID).isEmpty', setup)
        self.assertIn('throw XCTSkip("LinkDownloader is already running")', setup)
        self.assertLess(setup.index('try CookieLoginGuard.requireGuest()'), setup.index('try requireStopped()'))
        self.assertLess(setup.index('try requireStopped()'), setup.index('XCUIApplication(url:'))
        self.assertNotIn('child =', setup)
        self.assertLess(launch.index('try requireStopped()'), launch.index('app.activate()'))
        self.assertLess(launch.index('guard app.state == .notRunning'), launch.index('app.activate()'))
        self.assertLess(launch.index('launch >= started'), launch.index('child = instance'))
        self.assertLess(launch.index('XCTWaiter.wait(for: [ready]'), launch.index('child = instance'))
        self.assertLess(launch.index('let proof = FixtureLaunch.read'), launch.index('let instances ='))
        self.assertLess(launch.index('proof.provesOwnership(of: instance.processIdentifier'), launch.index('child = instance'))
        self.assertNotIn('logs/app.log', launch)
        self.assertIn('let child, stillOwned(child)', launch)
        self.assertEqual(base.count('app.activate()'), 1)
        self.assertIn('activateOwnedApp { self.app.typeKey("q"', launch)
        self.assertIn('if let child, stillOwned(child) {\n            _ = child.forceTerminate()', teardown)
        self.assertNotIn('XCUIApplication', teardown)
        self.assertNotIn('runningApplications', teardown)
        self.assertEqual(base.count('.forceTerminate()'), 1)
        for name in ('MenuBarCloseTests', 'QuitAndRevealTests'):
            tests = (SOURCES / f'{name}.swift').read_text()
            self.assertIn(f'class {name}: GuestAppTestCase', tests)
            self.assertIn('try launchOwnedApp()', tests)
            self.assertNotIn('.terminate()', tests)
            self.assertNotIn('.launch()', tests + base)
            self.assertNotIn('app.activate()', tests)
            self.assertNotIn('typeKey("q"', tests)
            self.assertNotIn('tearDownWithError', tests)
        menu = (SOURCES / 'MenuBarCloseTests.swift').read_text()
        cookie = menu.split('func testCookieLoginWindow()')[1]
        self.assertLess(cookie.rindex('throw XCTSkip'), cookie.index('try launchAppAndWaitForMainWindow'))
