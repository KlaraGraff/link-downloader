"""Exercise nested signing using the same isolated, allowlisted tools as release safety tests."""
import unittest

if __package__:
    from . import test_signing_safety as safety
else:
    import test_signing_safety as safety


@unittest.skipUnless(safety.sys.platform == "darwin", "macOS signing scripts")
class PlayerSigningTests(unittest.TestCase):
    setUp = safety.SigningSafetyTests.setUp
    invoke = safety.SigningSafetyTests.invoke

    def test_package_requires_built_binary(self):
        self.invoke("package", extra={"NO_PLAYER": "1"}, success=False)
        self.assertNotIn("codesign", self.log.read_text())

    def test_package_signs_inside_out(self):
        self.invoke("package")
        calls = self.log.read_text().splitlines()
        app = self.app.relative_to(self.root)
        player = self.player.relative_to(self.root)
        self.assertLess(calls.index(f"codesign --force --sign - {player}"),
                        calls.index(f"codesign --force --deep --sign - {app}"))
        self.assertIn(f"codesign --verify --deep --strict {app}", calls)

    def test_missing_or_substituted_helper_stops_before_signing(self):
        self.binary.unlink()
        self.invoke("sign_and_notarize", success=False)
        self.binary.symlink_to(self.player / "Contents/Info.plist")
        self.invoke("sign_and_notarize", success=False)
        self.assertNotIn("codesign", self.log.read_text())

    def test_both_passes_isolate_player_permissions(self):
        (self.root / "retried").touch()
        self.invoke("sign_and_notarize", extra={"SIGNING_KEYCHAIN": "mock chain"})
        calls = self.log.read_text().splitlines()
        signed = [line for line in calls if line.startswith("codesign --force")]
        prefix = "codesign --force --timestamp --options runtime"
        identity = "--sign inherited --keychain mock chain"
        self.assertEqual(signed[:3], [
            f"{prefix} {identity} {self.binary}",
            f"{prefix} {identity} {self.player}",
            f"{prefix} --entitlements {self.root}/apple/macos/entitlements.plist {identity} {self.app}",
        ])
        self.assertEqual(len(signed), 4)
        reads = [line for line in calls if line.startswith("codesign -d --entitlements")]
        self.assertEqual(len(reads), 4)  # Main app and helper, staged and installed.
        for line in reads:
            self.assertTrue(line.startswith("codesign -d --entitlements - --xml "), line)
        self.assertIn("hdiutil attach -readonly", self.log.read_text())
        self.assertEqual(sum(line.startswith("codesign --verify --deep --strict") for line in calls), 2)

    def test_bad_signatures_never_reach_notary(self):
        for target in ("BAD_PLAYER", "BAD_MAIN"):
            for problem in ("team", "runtime", "timestamp", "permissions"):
                with self.subTest(target=target, problem=problem):
                    self.invoke("sign_and_notarize", extra={target: problem}, success=False)
                    self.assertNotIn("notarytool", self.log.read_text())

    def test_player_sign_failure_propagates_without_retry(self):
        result = self.invoke("sign_and_notarize", extra={"BAD_PLAYER": "failure"}, success=False)
        self.assertEqual(result.returncode, 17)
        self.assertNotIn("notarytool", self.log.read_text())
        self.assertEqual(self.log.read_text().count(f"--sign inherited {self.player}\n"), 1)
