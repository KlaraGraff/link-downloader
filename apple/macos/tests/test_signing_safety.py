"""Exercise the release scripts with a private allowlisted PATH and dummy inputs."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest


MAC = Path(__file__).resolve().parents[1]
APP = "链接解析下载器.app"
DMG = "dist/LinkDownloader-1.2-mac.1-macos-arm64.dmg"

FAKE = r'''#!/bin/bash
set -eu
tool=${0##*/}
echo "$tool $*" >> "$LOG"
case "$tool" in
    security)
        case "$1" in
            -i)
                read -r command rest
                case "$command" in
                    '"create-keychain"') : > "$SIGNING_KEYCHAIN" ;;
                    '"import"') [[ $rest == *p12-secret* ]] ;;
                esac ;;
            list-keychains)
                if [[ $# == 3 ]]; then printf '"%s/login"\n' "$RUNNER_TEMP"; fi ;;
            find-identity)
                echo '1) 0123456789abcdef0123456789abcdef01234567 "Developer ID Application: Demo (TEAM)"' ;;
            delete-keychain) rm "$2" ;;
            set-keychain-settings) ;;
            *) exit 1 ;;
        esac ;;
    codesign)
        if [[ $1 == -dv ]]; then
            team=TEAM
            mode=${BAD_PLAYER:-}
            [[ ${!#} == */Helpers/LinkPlayer.app ]] || mode=${BAD_MAIN:-}
            if [[ $mode == team ]]; then team=OTHER; fi
            echo "TeamIdentifier=$team"
            echo 'Identifier=io.github.linkdownloader.mac.player'
            if [[ $mode != runtime ]]; then echo 'CodeDirectory v=20500 flags=0x10000(runtime)'; fi
            if [[ $mode != timestamp ]]; then echo 'Timestamp=Dec 21, 2026'; fi
            echo 'Authority=Developer ID Application: Demo (TEAM)'
        elif [[ $1 == -d && $2 == --entitlements && $3 == - ]]; then
            if [[ ${!#} == */Helpers/LinkPlayer.app ]]; then
                [[ ${BAD_PLAYER:-} == permissions ]] || exit 0
            else
                [[ ${BAD_MAIN:-} != permissions ]] || exit 0
            fi
            if [[ $4 == --xml ]]; then
                cat apple/macos/entitlements.plist
            else
                echo '[Dict]'
                echo '    [Key] com.apple.security.cs.allow-jit'
                echo '    [Value] [Bool] true'
            fi
        elif [[ $1 == --verify && ${!#} == */.release.* && -n ${BAD_COPY:-} ]]; then
            exit 18
        elif [[ $1 == --force && ${!#} == */Helpers/LinkPlayer.app && ${BAD_PLAYER:-} == failure ]]; then
            exit 17
        elif [[ $2 == --timestamp && ! -e retried ]]; then
            touch retried
            echo 'A timestamp was expected but was not found.' >&2
            exit 1
        fi ;;
    xcrun) if [[ $1 == notarytool ]]; then exec "$@"; fi ;;
    notarytool)
        if [[ $1 == store-credentials ]]; then
            read -r password
            [[ $password == apple-secret ]]
        else
            echo 'status: Accepted'
        fi ;;
    uuidgen) echo generated-secret ;;
    base64) cat ;;
    uname) echo arm64 ;;
    hdiutil)
        case $1 in
            create) touch "${!#}" ;;
            attach)
                image=${!#}
                cp -R "${image%/*}/dmg/链接解析下载器.app" "$6/"
                echo "$6" > disk
                printf '/dev/disk5\tGUID_partition_scheme\t\n/dev/disk5s1\tApple_HFS\t%s\n' "$6" ;;
            detach)
                # As on macOS: a busy eject still unmounts, so the mount path stops working.
                [[ -e disk ]] || exit 1
                if [[ $2 != /dev/disk5 && ( $2 != "$(cat disk)" || -e busy ) ]]; then
                    echo 'hdiutil: detach failed - No such file or directory' >&2
                    exit 1
                fi
                echo x >> busy
                if [[ $(grep -c x busy) -le ${BUSY:-0} ]]; then
                    if [[ -n ${CLOSES_LATE:-} ]]; then rm disk; fi
                    echo "hdiutil: couldn't eject \"disk5\" - Resource busy" >&2
                    exit 16
                fi
                rm disk ;;
            info)
                [[ -z ${BAD_INFO:-} ]] || exit 1
                if [[ -e disk ]]; then echo '/dev/disk5 GUID_partition_scheme'; fi ;;
        esac ;;
    ditto) if [[ $1 == *.app ]]; then cp -R "$1" "$2"; fi ;;
    swift)
        mkdir -p build/player
        if [[ -z ${NO_PLAYER:-} ]]; then touch build/player/LinkPlayer; fi
        echo build/player ;;
    file) if [[ ${!#} == */MacOS/LinkPlayer ]]; then echo Mach-O; fi ;;
    ffmpeg) echo ' ass ' ;;
    builder)
        case "$1" in
            -c) echo 1 ;;
            -m) app="dist/${LD_TEST_NAME:-链接解析下载器}.app/Contents"
                mkdir -p "$app"
                cp "$PLIST${LD_TEST_NAME:+.test}" "$app/Info.plist" ;;
        esac ;;
esac
'''


@unittest.skipUnless(sys.platform == "darwin", "macOS signing scripts")
class SigningSafetyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        tools = self.root / "bin"
        for folder in ("bin", "apple/macos", "apple/ci", "app", "ffmpeg", "pan"):
            (self.root / folder).mkdir(parents=True)
        for script in ("package.sh", "sign_and_notarize.sh", "ci_sign.sh", "entitlements.plist"):
            shutil.copy(MAC / script, self.root / "apple/macos")
        shutil.copy(MAC.parent / "ci/name_test_build.py", self.root / "apple/ci")
        self.plist = self.root / "main.plist"
        self.plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "io.github.linkdownloader.mac",
                                               "CFBundleShortVersionString": "1.2"}))
        Path(f"{self.plist}.test").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "io.github.linkdownloader.mac.test", "CFBundleShortVersionString": "1.2",
            "LDTestName": "链接解析下载器 测试版 1.2 (1)"}))
        (self.root / "app/__init__.py").write_text("APP_VERSION = '1.2'\n")
        (self.root / "apple/version.json").write_text('{"apple_release": 1}')
        (self.root / "login").touch()
        for name in "bash cp install mkdir mv rm awk grep find sed cat ln tee dirname basename mktemp touch".split():
            (tools / name).symlink_to(shutil.which(name, path="/bin:/usr/bin"))
        (tools / "python3").symlink_to(sys.executable)
        for name in ("security codesign xcrun notarytool uuidgen base64 uname ditto hdiutil "
                     "swift spctl iconutil builder go sleep file").split():
            tool = tools / name
            tool.write_text(FAKE)
            tool.chmod(0o700)
        for name in ("ffmpeg", "ffprobe"):
            (self.root / "ffmpeg" / name).symlink_to(tools / "builder")
        self.log = self.root / "argv"
        self.output = self.root / "output"
        self.app = self.root / "dist" / APP
        (self.app / "Contents").mkdir(parents=True)
        (self.root / "apple/macos/Player").mkdir()
        shutil.copy(MAC / "Player/Info.plist", self.root / "apple/macos/Player")
        shutil.copy(self.plist, self.app / "Contents/Info.plist")
        self.player = self.app / "Contents/Helpers/LinkPlayer.app"
        self.binary = self.player / "Contents/MacOS/LinkPlayer"
        self.binary.parent.mkdir(parents=True)
        self.binary.touch(mode=0o755)
        shutil.copy(MAC / "Player/Info.plist", self.player / "Contents")
        self.env = dict(PATH=str(tools), LOG=str(self.log), SIGN_ID="inherited", PY=str(tools / "builder"),
                        LD_RELEASE_BUILD="1", PLIST=str(self.plist))
        self.hosted = dict(GITHUB_ACTIONS="true", RUNNER_ENVIRONMENT="github-hosted",
                           RUNNER_TEMP=str(self.root), GITHUB_OUTPUT=str(self.output),
                           GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="1", GITHUB_EVENT_NAME="push",
                           GITHUB_REF="refs/tags/v1.2-apple.1", APPLE_TEAM_ID="TEAM",
                           APPLE_ID="fixture@example.invalid", APPLE_PASSWORD="apple-secret",
                           APPLE_CERTIFICATE="certificate-secret", APPLE_CERTIFICATE_PASSWORD="p12-secret")

    def invoke(self, script, *args, extra=None, success=True):
        result = subprocess.run(["bash", f"apple/macos/{script}.sh", *args], cwd=self.root,
                                env={**self.env, **(extra or {})}, capture_output=True, timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return result

    def test_missing_or_wrong_runner_refuses_both_modes(self):
        old = self.hosted.copy()
        del old["GITHUB_ACTIONS"], old["RUNNER_ENVIRONMENT"]
        for env in (old, *({**self.hosted, key: value} for key, value in (
                ("GITHUB_ACTIONS", "false"), ("RUNNER_ENVIRONMENT", "self-hosted"),
                ("RUNNER_TEMP", ""), ("RUNNER_TEMP", "."), ("GITHUB_EVENT_NAME", "pull_request"),
                ("GITHUB_REF", "refs/heads/apple"), ("GITHUB_REF", "refs/tags/v1-apple.bad")))):
            for mode in ("sign", "cleanup"):
                with self.subTest(mode=mode, ref=env["GITHUB_REF"]):
                    self.invoke("ci_sign", mode, extra=env, success=False)
                    self.assertFalse(self.log.exists())
                    self.assertFalse(self.output.exists())
                    self.assertFalse(list(self.root.glob("link-signing*")))

    def test_package_only_ad_hoc(self):
        self.invoke("package")
        self.assertIn(f"codesign --force --deep --sign - dist/{APP}", self.log.read_text())
        self.assertNotIn("inherited", self.log.read_text())

    def test_local_profile_and_timestamp_retry(self):
        binary = self.app / "Contents/lib.so"
        binary.touch()
        (self.app / "Contents/current").symlink_to("lib.so")
        self.invoke("sign_and_notarize")
        calls = self.log.read_text()
        self.assertIn("--keychain-profile linkdownloader-notary --wait", calls)
        self.assertNotIn("store-credentials", calls)
        self.assertNotIn("security ", calls)
        self.assertEqual(calls.count(str(binary)), 2)
        self.assertEqual(calls.count("codesign --force --timestamp"), 6)
        self.assertTrue((self.root / DMG).is_file())

    def test_reject_unstaged_and_linked_artifacts(self):
        outside = self.root / "installed.app"
        (outside / "Contents").mkdir(parents=True)
        self.invoke("sign_and_notarize", str(outside), success=False)
        for path, target in ((self.app / "Contents/escape", outside),
                             (self.root / DMG, self.root / "login")):
            path.symlink_to(target)
            self.invoke("sign_and_notarize", success=False)
            path.unlink()
        binary = self.app / "Contents/lib.so"
        binary.hardlink_to(self.root / "login")
        self.invoke("sign_and_notarize", success=False)
        binary.unlink()
        shutil.rmtree(self.app)
        self.app.symlink_to(outside)
        self.invoke("sign_and_notarize", success=False)
        self.assertEqual({line.split()[0] for line in self.log.read_text().splitlines()}, {"uname"})

    def test_local_package_is_a_test_build_and_cannot_be_released(self):
        del self.env["LD_RELEASE_BUILD"]
        self.invoke("package")
        name = "链接解析下载器 测试版 1.2 (1)"
        self.assertEqual({path.name for path in (self.root / "dist").iterdir()} - {".metadata_never_index"},
                         {name + ".app", Path(DMG).stem + "-test.dmg"})
        self.assertIn(f"codesign --force --deep --sign - dist/{name}.app", self.log.read_text())
        self.refuse_as_release(name)

    def test_failed_local_package_leaves_no_unmarked_app(self):
        del self.env["LD_RELEASE_BUILD"]
        self.invoke("package", extra={"NO_PLAYER": "1"}, success=False)
        name = "链接解析下载器 测试版 1.2 (1)"
        self.assertEqual([path.name for path in (self.root / "dist").glob("*.app")], [name + ".app"])
        self.assertIn("LDTestName", plistlib.loads((self.root / f"dist/{name}.app/Contents/Info.plist").read_bytes()))
        self.refuse_as_release(name)

    def refuse_as_release(self, name):
        # Neither the missing variable nor a renamed test build gets past the first checks.
        self.log.unlink()
        (self.root / f"dist/{name}.app").rename(self.app)
        self.assertIn(b"LD_RELEASE_BUILD=1", self.invoke("sign_and_notarize", success=False).stderr)
        self.assertFalse(self.log.exists())
        result = self.invoke("sign_and_notarize", extra={"LD_RELEASE_BUILD": "1"}, success=False)
        self.assertIn(b"test build", result.stderr)
        self.assertNotIn("codesign", self.log.read_text())

    def test_release_and_github_packages_are_plain(self):
        for extra in ({"LD_RELEASE_BUILD": "1"}, {"LD_RELEASE_BUILD": "", "GITHUB_ACTIONS": "true"}):
            with self.subTest(extra=extra):
                self.invoke("package", extra=extra)
                self.assertEqual({path.name for path in (self.root / "dist").iterdir()} - {".metadata_never_index"},
                                 {APP, Path(DMG).name})
                self.assertEqual((self.app / "Contents/Info.plist").read_bytes(), self.plist.read_bytes())

    def test_passwords_and_cleanup(self):
        del self.env["LD_RELEASE_BUILD"]  # GitHub does not set it.
        self.invoke("ci_sign", "sign", DMG, extra=self.hosted)
        state = self.output.read_text().strip().split("=")[1]
        directory = self.root / state.split(":")[0]
        before = self.log.read_text()
        cleanup = {**self.hosted, "SIGNING_STATE": state}
        for invalid in (state + "0", "../" + state):
            self.invoke("ci_sign", "cleanup", extra={**cleanup, "SIGNING_STATE": invalid}, success=False)
        swapped = directory.with_suffix(".moved")
        directory.rename(swapped)
        directory.symlink_to(swapped)
        self.invoke("ci_sign", "cleanup", extra=cleanup, success=False)
        directory.unlink()
        swapped.rename(directory)
        self.assertEqual(self.log.read_text(), before)
        self.invoke("ci_sign", "cleanup", extra=cleanup)
        calls = self.log.read_text()
        self.assertNotIn("-secret", calls)
        self.assertIn("notarytool store-credentials", calls)
        self.assertIn("--keychain-profile link-123-1 --keychain", calls)
        self.assertIn(f"security list-keychains -d user -s {self.root}/login\nsecurity delete-keychain", calls)
        self.assertFalse(directory.exists())

    def detaches(self):
        calls = self.log.read_text().splitlines()
        return [line for line in calls if line.startswith("hdiutil detach")]

    def test_busy_image_is_closed_by_device_and_copy_is_checked(self):
        self.invoke("sign_and_notarize", extra={"BUSY": "3"})
        self.assertEqual(self.detaches(), ["hdiutil detach /dev/disk5"] * 4)
        calls = self.log.read_text().splitlines()
        self.assertEqual([line for line in calls if line.startswith("sleep")][-3:],
                         ["sleep 2", "sleep 4", "sleep 6"])
        last_detach = len(calls) - 1 - calls[::-1].index("hdiutil detach /dev/disk5")
        self.assertTrue(any(line.startswith("codesign --verify") and "/.release." in line
                            for line in calls[last_detach:]))
        self.assertTrue((self.root / DMG).is_file())
        self.assertFalse(list((self.root / "dist").glob(".release.*")))

    def test_always_busy_image_fails_without_output(self):
        for extra in ({}, {"BAD_INFO": "1"}):
            with self.subTest(extra=extra):
                for name in ("argv", "busy", "disk"):
                    (self.root / name).unlink(missing_ok=True)
                result = self.invoke("sign_and_notarize", extra={"BUSY": "99", **extra}, success=False)
                self.assertIn(b"Could not close the disk image: /dev/disk5", result.stderr)
                self.assertEqual(len(self.detaches()), 12)  # Main path, then cleanup.
                self.assertFalse((self.root / DMG).exists())

    def test_image_that_closes_after_an_error_is_accepted(self):
        self.invoke("sign_and_notarize", extra={"BUSY": "1", "CLOSES_LATE": "1"})
        self.assertEqual(len(self.detaches()), 1)
        self.assertTrue((self.root / DMG).is_file())

    def test_bad_copy_still_fails_after_busy_image(self):
        result = self.invoke("sign_and_notarize", extra={"BUSY": "2", "BAD_COPY": "1"}, success=False)
        self.assertEqual(result.returncode, 18)
        self.assertEqual(len(self.detaches()), 3)
        self.assertFalse((self.root / DMG).exists())
