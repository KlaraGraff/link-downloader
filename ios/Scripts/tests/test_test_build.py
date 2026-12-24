import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
ID = "io.example.app"


def load(path):
    return plistlib.loads(path.read_bytes())


class TestBuildTests(unittest.TestCase):
    """Run the real scripts in a scratch copy, with stubs in place of Xcode."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        for name in ("ios/Scripts", "ios/Config", "ios/LinkDownloader/Resources", "ios/ShareExtension",
                     "apple/release", "apple/shared"):
            shutil.copytree(REPO / name, self.root / name)
        (self.root / "app").mkdir()
        for name in ("app/__init__.py", "apple/version.json", "ios/altstore-source.json"):
            shutil.copyfile(REPO / name, self.root / name)
        (self.root / "ios/Config/Local.xcconfig").write_text(f"APP_BUNDLE_IDENTIFIER = {ID}\n")
        (self.root / "ios/Build/cache/Nuke-14.0.0-mirror.git/objects").mkdir(parents=True)
        self.app = self.root / "ios/Build/made.app"
        self.make_app()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub(self.root / "ios/Scripts/bootstrap.sh", "")
        # The scripts put Homebrew first in PATH, which would hide these stubs on a Mac.
        for script in (self.root / "ios/Scripts").glob("*.sh"):
            lines = script.read_text().splitlines(keepends=True)
            script.write_text("".join(line for line in lines if not line.startswith("export PATH=")))
        self.stub(self.bin / "xcodegen", "")
        self.stub(self.bin / "xcrun", "")
        self.stub(self.bin / "xcodebuild", f'''touch "{self.root}/built"
while [ $# -gt 0 ]; do
  if [ "$1" = -archivePath ]; then
    mkdir -p "$2/Products/Applications" && cp -R "{self.app}" "$2/Products/Applications/LinkDownloader.app"
  fi
  shift
done''')
        self.stub(self.bin / "stat", 'wc -c < "$2" | tr -d " "')
        self.stub(self.bin / "zip", f'"{sys.executable}" -m zipfile -c "$2" "$3"')
        self.source = self.root / "ios/altstore-source.json"

    def stub(self, path, body):
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def make_app(self):
        """Use the real Info.plist files and name translations, with the build settings filled in."""
        settings = {"$(PRODUCT_BUNDLE_IDENTIFIER)": ID, "$(APP_BUNDLE_IDENTIFIER)": ID, "$(LD_DISTRIBUTION)": "sideload",
                    "$(MARKETING_VERSION)": "1.2.3", "$(CURRENT_PROJECT_VERSION)": "45"}
        resources = REPO / "ios/LinkDownloader/Resources"
        share = settings | {"$(PRODUCT_BUNDLE_IDENTIFIER)": ID + ".ShareExtension"}
        for bundle, source, values in ((self.app, resources, settings),
                                       (self.app / "PlugIns/ShareExtension.appex", REPO / "ios/ShareExtension", share)):
            bundle.mkdir(parents=True)
            text = (source / "Info.plist").read_text()
            for key, value in values.items():
                text = text.replace(key, value)
            (bundle / "Info.plist").write_bytes(plistlib.dumps(plistlib.loads(text.encode()), fmt=plistlib.FMT_BINARY))
            for lang in ("en", "zh-Hans"):
                (bundle / f"{lang}.lproj").mkdir()
                (bundle / f"{lang}.lproj/InfoPlist.strings").write_bytes(plistlib.dumps(
                    {"CFBundleDisplayName": "Link", "NSCameraUsageDescription": "Scan"}, fmt=plistlib.FMT_BINARY))

    def run_script(self, name, *args, **env):
        base = {key: value for key, value in os.environ.items() if key not in ("LD_RELEASE_BUILD", "GITHUB_ACTIONS")}
        for key in ("BUNDLE_ID", "APP_BUNDLE_IDENTIFIER", "DISPLAY_NAME", "APP_DISPLAY_NAME", "APP_GROUP"):
            base.pop(key, None)
        base |= {"PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}", "HOME": str(self.root)} | env
        return subprocess.run(["bash", self.root / "ios/Scripts" / name, *args], env=base, text=True, capture_output=True)

    def package(self, **env):
        before = self.source.read_bytes()
        done = self.run_script("package_sideload.sh", **env)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        [ipa] = (self.root / "ios/Build").glob("LinkDownloader-*.ipa")
        out = self.root / "unpacked"
        shutil.unpack_archive(ipa, out, "zip")
        return ipa.name, out / "Payload/LinkDownloader.app", self.source.read_bytes() != before

    def test_local_package_is_a_separate_test_app(self):
        name, app, source_changed = self.package()
        self.assertTrue(name.endswith("-test-unsigned.ipa"), name)
        self.assertFalse(source_changed)
        share = app / "PlugIns/ShareExtension.appex"
        for bundle, bundle_id in ((app, ID + ".test"), (share, ID + ".test.ShareExtension")):
            info = load(bundle / "Info.plist")
            self.assertEqual(info["CFBundleIdentifier"], bundle_id)
            self.assertEqual(info["CFBundleDisplayName"], "链接测试版")
            self.assertEqual(info["LDTestName"], "链接解析下载器 测试版 1.2.3 (45)")
            for lang in ("en", "zh-Hans"):
                self.assertEqual(load(bundle / f"{lang}.lproj/InfoPlist.strings"),
                                 {"CFBundleDisplayName": "链接测试版", "CFBundleName": "链接测试版",
                                  "NSCameraUsageDescription": "Scan"})
        info = load(app / "Info.plist")
        self.assertEqual([kind["CFBundleURLSchemes"] for kind in info["CFBundleURLTypes"]], [["linkdl-test"]])
        self.assertNotIn("CFBundleDocumentTypes", info)
        for task in info["BGTaskSchedulerPermittedIdentifiers"]:
            self.assertTrue(task.startswith(ID + ".test."), task)
        self.assertEqual(load(share / "Info.plist")["LSApplicationQueriesSchemes"], ["linkdl-test"])

    def test_release_packages_are_unchanged(self):
        for env in ({"LD_RELEASE_BUILD": "1"}, {"GITHUB_ACTIONS": "true"}):
            with self.subTest(env):
                name, app, source_changed = self.package(**env)
                self.assertTrue(source_changed)
                self.assertNotIn("test", name)
                for path in ("Info.plist", "en.lproj/InfoPlist.strings", "PlugIns/ShareExtension.appex/Info.plist"):
                    self.assertEqual((app / path).read_bytes(), (self.app / path).read_bytes())
                shutil.rmtree(self.root / "unpacked")
                shutil.copyfile(REPO / "ios/altstore-source.json", self.source)

    def test_a_release_refuses_a_test_identity(self):
        for env in ({"BUNDLE_ID": ID + ".test"}, {"DISPLAY_NAME": "链接测试版"}):
            for script in ("package_sideload.sh", "archive_testflight.sh"):
                with self.subTest(env, script=script):
                    done = self.run_script(script, LD_RELEASE_BUILD="1", **env)
                    self.assertEqual(done.returncode, 1)
                    self.assertIn("name or bundle ID of a test build", done.stderr)
        self.assertFalse((self.root / "built").exists())

    def build_local(self, **env):
        return self.run_script("build_local.sh", "--skip-tests", "--skip-pan", SIMULATOR_UDID="none", **env)

    def test_build_local(self):
        for env, suffix, bundle_id in (({}, "-test", ID + ".test"), ({"LD_RELEASE_BUILD": "1"}, "", ID)):
            with self.subTest(env):
                done = self.build_local(**env)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                [ipa] = (self.root / "ios/Build").glob("LinkDownloader-*.ipa")
                self.assertEqual(ipa.name.endswith("-test-unsigned.ipa"), bool(suffix), ipa.name)
                app = self.root / "ios/Build/LinkDownloader.xcarchive/Products/Applications/LinkDownloader.app"
                self.assertEqual(load(app / "Info.plist")["CFBundleIdentifier"], bundle_id)
                ipa.unlink()

    def test_build_local_release_refuses_a_built_test_identity(self):
        """Xcode reads Local.xcconfig here, so only the built app shows a wrong name or ID."""
        path = self.app / "Info.plist"
        good = path.read_bytes()
        for change in ({"CFBundleIdentifier": ID + ".test"}, {"CFBundleDisplayName": "链接测试版"}):
            with self.subTest(change):
                path.write_bytes(plistlib.dumps(plistlib.loads(good) | change))
                done = self.build_local(LD_RELEASE_BUILD="1")
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                self.assertIn("name or bundle ID of a test build", done.stderr)
                self.assertEqual(list((self.root / "ios/Build").glob("*.ipa")), [])

    def test_testflight_needs_the_release_variable(self):
        for env in ({}, {"GITHUB_ACTIONS": "true"}):
            done = self.run_script("archive_testflight.sh", **env)
            self.assertEqual(done.returncode, 1)
            self.assertIn("Set LD_RELEASE_BUILD=1", done.stderr)
        # With it, the script gets as far as asking for the signing profiles.
        done = self.run_script("archive_testflight.sh", LD_RELEASE_BUILD="1")
        self.assertIn("TESTFLIGHT_APP_PROFILE", done.stderr)
        self.assertFalse((self.root / "built").exists())

    def test_altstore_source_refuses_a_test_build(self):
        subprocess.run([sys.executable, self.root / "ios/Scripts/name_test_build.py", self.app], check=True,
                       capture_output=True)
        before = self.source.read_bytes()
        done = subprocess.run([sys.executable, self.root / "apple/release/update_altstore_source.py", "--source",
                               self.source, "--plist", self.app / "Info.plist", "--size", "1"], text=True, capture_output=True)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("this is a test build", done.stderr)
        self.assertEqual(self.source.read_bytes(), before)


if __name__ == "__main__":
    unittest.main()
