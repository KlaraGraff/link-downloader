"""Source checks only. Never launch a UI test or probe running apps here."""

from pathlib import Path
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

    def test_skipped_setup_cannot_claim_or_terminate_an_instance(self):
        base = (SOURCES / 'GuestAppTestCase.swift').read_text()
        setup, rest = base.split('func launchOwnedApp()')
        launch, teardown = rest.split('override func tearDownWithError()')
        self.assertIn('runningApplications(withBundleIdentifier: bundleID).isEmpty', setup)
        self.assertIn('throw XCTSkip("LinkDownloader is already running")', setup)
        self.assertLess(setup.index('try CookieLoginGuard.requireGuest()'), setup.index('try requireStopped()'))
        self.assertLess(setup.index('try requireStopped()'), setup.index('XCUIApplication(url:'))
        self.assertNotIn('child =', setup)
        self.assertLess(launch.index('try requireStopped()'), launch.index('try process.run()'))
        self.assertLess(launch.index('try process.run()'), launch.index('child = process'))
        self.assertIn('if let child, child.isRunning {\n            child.terminate()', teardown)
        self.assertNotIn('XCUIApplication', teardown)
        self.assertNotIn('runningApplications', teardown)
        self.assertEqual(base.count('.terminate()'), 1)
        for name in ('MenuBarCloseTests', 'QuitAndRevealTests'):
            tests = (SOURCES / f'{name}.swift').read_text()
            self.assertIn(f'class {name}: GuestAppTestCase', tests)
            self.assertIn('try launchOwnedApp()', tests)
            self.assertNotIn('.terminate()', tests)
            self.assertNotIn('.launch()', tests + base)
            self.assertNotIn('app.activate()', tests + base)
            self.assertNotIn('tearDownWithError', tests)
        menu = (SOURCES / 'MenuBarCloseTests.swift').read_text()
        cookie = menu.split('func testCookieLoginWindow()')[1]
        self.assertLess(cookie.rindex('throw XCTSkip'), cookie.index('try launchAppAndWaitForMainWindow'))
