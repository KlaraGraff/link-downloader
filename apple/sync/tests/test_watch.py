import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


SYNC = Path(__file__).resolve().parents[1]


class WatchTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.logs = self.home / ".link-upstream-watch"
        self.script = self.home / "sync_upstream.sh"
        self.script.write_bytes((SYNC / self.script.name).read_bytes())
        self.state = self.home / "last_synced.json"
        self.state.write_text('{"upstream_tag":"v2.9.0","upstream_remote":"SECRET"}')
        self.git = self.home / "git"
        self.git.write_text(
            "#!/bin/bash\n"
            '[[ "$*" == "-c credential.helper= ls-remote --tags --refs '
            'https://github.com/MoyerZhang-Claude/link-downloader.git refs/tags/v*" ]] || exit 2\n'
            '[[ "$PWD" == / && "$GIT_CONFIG_GLOBAL" == /dev/null && "$GIT_CONFIG_NOSYSTEM" == 1 '
            '&& "$GIT_TERMINAL_PROMPT" == 0 && -z "$GH_TOKEN$GIT_TRACE" ]] || exit 3\n'
            "echo SECRET >&2\n"
            "echo https://SECRET@example.com\n"
            'for tag in v2.9.0 v2.10.1 v99.9-SECRET; do\n'
            '  printf "%040d\\trefs/tags/%s\\n" 1 "$tag"\n'
            "done\n"
        )
        self.git.chmod(0o700)

    def invoke(self, *args):
        before = {p: p.read_bytes() for p in self.home.iterdir() if p.is_file()}
        result = subprocess.run(
            ["/bin/bash", self.script, *args], cwd=self.home, capture_output=True,
            text=True, timeout=10, env={
                "HOME": str(self.home),
                "PATH": f"{self.home}:{Path(sys.executable).parent}:/usr/bin:/bin",
                "GH_TOKEN": "SECRET", "GIT_TRACE": str(self.home / "trace"),
            },
        )
        self.assertEqual(before, {p: p.read_bytes() for p in self.home.iterdir() if p.is_file()})
        self.assertNotIn("SECRET", result.stdout + result.stderr)
        return result

    def test_new_release_only_reports(self):
        result = self.invoke("--watch")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.logs.stat().st_mode & 0o777, 0o700)
        log, = self.logs.iterdir()
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)
        self.assertIn("latest_upstream=v2.10.1 status=newer", log.read_text())
        self.assertNotIn("SECRET", log.read_text())

    def test_remote_and_state_failures_are_private(self):
        self.git.write_text("#!/bin/bash\necho SECRET >&2\nexit 1\n")
        self.assertNotEqual(self.invoke("--watch").returncode, 0)
        self.state.write_text('{"upstream_tag":"SECRET"}')
        self.assertNotEqual(self.invoke("--watch").returncode, 0)
        self.assertEqual(len(list(self.logs.iterdir())), 2)
        for log in self.logs.iterdir():
            self.assertIn("check failed", log.read_text())
            self.assertNotIn("SECRET", log.read_text())

    def test_refuse_link_or_shared_directory(self):
        outside = self.home / "outside"
        outside.mkdir(mode=0o700)
        self.logs.symlink_to(outside)
        self.assertNotEqual(self.invoke("--watch").returncode, 0)
        self.assertEqual(list(outside.iterdir()), [])
        self.logs.unlink()
        self.logs.mkdir()
        self.logs.chmod(0o755)
        self.assertNotEqual(self.invoke("--watch").returncode, 0)
        self.assertEqual(list(self.logs.iterdir()), [])

    def test_mixed_watch_actions_rejected_and_template_inert(self):
        for args in (("--dry-run", "--watch"), ("--watch", "--open-draft-pr"), ("--tag", "SECRET")):
            self.assertEqual(self.invoke(*args).returncode, 2)
        self.assertFalse(self.logs.exists())
        plist = plistlib.loads(next(SYNC.glob("*.plist")).read_bytes())
        self.assertEqual(plist["ProgramArguments"][2:], ["--watch"])
        self.assertIn("REPLACE", plist["ProgramArguments"][1])
        for key in ("WorkingDirectory", "StandardOutPath", "StandardErrorPath"):
            self.assertNotIn(key, plist)
