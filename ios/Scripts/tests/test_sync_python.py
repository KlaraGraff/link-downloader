import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class StagingTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.script = self.root / "ios/Scripts/sync_python.sh"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).resolve().parents[1] / "sync_python.sh", self.script)
        self.build = self.root / "ios/Build"
        self.stage = self.build / "python"
        self.dest = self.build / "DerivedData/Build/Products/Debug-iphonesimulator/LinkDownloader.app/python"
        self.outside = self.root / "outside"
        for folder in ("src", "app_packages"):
            tree = self.outside / folder
            tree.mkdir(parents=True)
            (tree / "keep").write_text("keep")
        (self.outside / "src/ios_bridge.py").touch()
        for name in ("apple/shared", "android/app/src/main/python", "ios/LinkDownloader/Python"):
            (self.root / name).mkdir(parents=True)
        (self.root / "app").mkdir()
        (self.root / "app/example.py").touch()
        (self.root / "apple/shared/python_core_manifest.json").write_text('{"app_files":["example.py"]}')
        (self.root / "requirements.txt").write_text("yt-dlp==1\nyt-dlp-ejs==1\n")
        (self.root / "android/app/src/main/python/android_bridge.py").touch()
        for name in ("ios_bridge.py", "ios_help.py", "ios_results.py"):
            (self.root / "ios/LinkDownloader/Python" / name).touch()
        cache = self.root / "cache"
        for mod in "yt_dlp yt_dlp_ejs requests urllib3 idna charset_normalizer certifi segno".split():
            (cache / mod).mkdir(parents=True)
        self.trace = self.root / "trace"
        stub = self.root / "rsync"
        stub.write_text('#!/bin/bash\necho "$*" >> "$TRACE"\n')
        stub.chmod(0o700)
        self.env = {
            "PATH": f"{self.root}:{Path(sys.executable).parent}:/usr/bin:/bin",
            "TRACE": str(self.trace),
            "HOME": os.environ["HOME"],
            "PYTHON313_BIN": sys.executable,
            "PYIOS_APP_PACKAGES_CACHE": str(cache),
        }

    def invoke(self, *args, **env):
        return subprocess.run(
            ["bash", self.script, *args], env={**self.env, **env},
            capture_output=True, text=True, timeout=30,
        )

    def refused(self, *args, **env):
        result = self.invoke(*args, **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing unsafe", result.stderr)
        self.assertFalse(self.trace.exists())
        for folder in ("src", "app_packages"):
            self.assertEqual((self.outside / folder / "keep").read_text(), "keep")

    def test_forged_marker_and_destination_overrides(self):
        self.refused(SYNC_PYTHON_STAGE_ROOT=str(self.outside))
        self.refused("--dest", self.outside)
        self.refused(CODESIGNING_FOLDER_PATH=str(self.outside))
        self.refused("--dest", str(self.dest) + "/../../outside")
        self.refused("--dest", str(self.dest).replace("LinkDownloader.app", "Other.app"))
        self.assertFalse(self.build.exists())

    def test_symlinks_in_either_tree(self):
        for link in (self.build, self.stage, self.stage / "app_packages",
                     self.stage / "src", self.dest.parent, self.dest / "src",
                     self.dest / "app_packages/nested"):
            with self.subTest(link=link):
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(self.outside)
                self.refused("--dest", self.dest)
                link.unlink()

    def test_build_and_archive_products(self):
        archive = (self.build / "DerivedData-TestFlight/Build/Intermediates.noindex"
                   / "ArchiveIntermediates/LinkDownloader-TestFlight"
                   / "InstallationBuildProductsLocation/Applications/LinkDownloader.app/python")
        for dest in (self.dest, archive):
            result = self.invoke("--dest", dest)
            self.assertEqual(result.returncode, 0, result.stderr)
            deletes = [line for line in self.trace.read_text().splitlines() if "--delete" in line]
            self.assertEqual(len(deletes), 2)
            for line, folder in zip(deletes, ("src", "app_packages")):
                self.assertTrue(line.endswith(f" {dest}/{folder}/"))
            self.trace.unlink()
