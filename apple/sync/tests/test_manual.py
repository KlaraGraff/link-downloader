import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SYNC = Path(__file__).resolve().parents[1]


class ManualSyncTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.logs = self.home / ".link-upstream-sync"
        self.sync = self.home / "repo/apple/sync"
        self.sync.mkdir(parents=True)
        for name in ("sync_upstream.sh", "analyze_sync.py", "last_synced.json"):
            shutil.copy(SYNC / name, self.sync)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.trace = self.home / "trace"
        self.stub("git", r"""
echo "git $*" >> "$HOME/trace"
echo SECRET >&2
case "$1 $2" in
  "worktree add")
    wt="${@: -2:1}"
    mkdir -p "$wt"/{apple/{patches,sync,shared},pan/cmd/pan-engine,发布说明}
    echo '{}' > "$wt/apple/patches/patches.json"
    echo '{}' > "$wt/apple/shared/python_core_manifest.json"
    cp apple/sync/last_synced.json "$wt/apple/sync/"
    printf 'func main() {\nflag.Parse()\nos.Exit(2)\nbufio.NewWriter(os.Stdout)\nbufio.NewReaderSize(os.Stdin, 1<<20)\n\t"flag"\n' > "$wt/pan/cmd/pan-engine/main.go"
    echo '- SECRET' > "$wt/发布说明/2.9.3.md"
    ;;
  "worktree remove") echo removed >> "$HOME/trace" ;;
  "-c rerere.enabled=true") ! test -f "$HOME/conflict" ;;
  "-c core.quotepath=false")
    if [[ "$3" == diff && "$5" != --diff-filter=U ]]; then echo SECRET; fi
    if [[ "$3" == show && -f "$HOME/drift" && "$4" == *:android/app/src/main/python/android_bridge.py && "$4" != v2.9.3:* ]]; then
      echo 'def SECRET(): pass'
    fi
    ;;
  "rev-parse --verify") printf '%040d\n' 1 ;;
  *) echo SECRET ;;
esac
""")
        self.stub("gh", 'echo "gh $*" >> "$HOME/trace"; echo SECRET >&2')
        self.stub("mac-ci-turn", r"""
echo "queue $*" >> "$HOME/trace"
echo SECRET
echo SECRET >&2
[[ -z "$GH_TOKEN$LD_HOST_BROWSER_TESTS$GIT_TRACE" && "$QT_QPA_PLATFORM" == offscreen ]] || exit 2
if [[ "$*" == *test_host_safety* && -f "$HOME/fail" ]]; then exit 1; fi
""")

    def stub(self, name, body):
        file = self.bin / name
        file.write_text("#!/bin/bash\nset -e\n" + body)
        file.chmod(0o700)

    def invoke(self, *args, code=0):
        result = subprocess.run(
            ["/bin/bash", self.sync / "sync_upstream.sh", *args],
            cwd=self.home, text=True, capture_output=True, timeout=30,
            env={"HOME": str(self.home), "PATH": f"{self.bin}:/bin:/usr/bin",
                 "PY": sys.executable, "GH_TOKEN": "SECRET", "GIT_TRACE": "SECRET"},
        )
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertNotIn("SECRET", result.stdout + result.stderr)
        return self.trace.read_text() if self.trace.exists() else ""

    def report(self):
        self.assertEqual(self.logs.stat().st_mode & 0o777, 0o700)
        folder, = self.logs.iterdir()
        self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
        report = folder / "report.md"
        self.assertEqual(report.stat().st_mode & 0o777, 0o600)
        self.assertNotIn("SECRET", report.read_text())
        return report.read_text()

    def test_dry_run_is_detached_and_unconditionally_local(self):
        trace = self.invoke("--dry-run", "--open-draft-pr", "--ref", "upstream/main", "--base", "apple")
        self.assertIn("worktree add --detach", trace)
        self.assertIn("worktree remove", trace)
        self.assertIn("apple.macos.tests.test_host_safety --suite", trace)
        self.assertIn("guarded_children", trace)
        for command in ("fetch", "push", "gh pr", "branch -D", "build_local.sh", "go test"):
            self.assertNotIn(command, trace)
        self.assertIn("ios_sideload: skipped", self.report())

    def test_full_validation_does_not_authorize_push(self):
        trace = self.invoke("--tag", "v2.9.3")
        self.assertIn("git fetch upstream --tags", trace)
        self.assertIn("go test", trace)
        for variant in ("sideload", "testflight"):
            self.assertIn(f"--distribution {variant} --skip-tests --skip-archive", trace)
        self.assertNotIn("git push", trace)
        self.assertNotIn("gh pr", trace)
        self.assertIn("Eligible for draft: True", self.report())

    def test_draft_requires_explicit_option(self):
        trace = self.invoke("--tag", "v2.9.3", "--open-draft-pr", "--skip-fetch")
        self.assertNotIn("git fetch", trace)
        self.assertIn("git push -u origin sync/upstream-v2.9.3", trace)
        self.assertIn("gh pr create --draft", trace)
        self.assertIn("--base apple", trace)
        self.assertIn("Release note items: 1", self.report())
        state, = self.logs.glob("*/worktree/apple/sync/last_synced.json")
        self.assertEqual(json.loads(state.read_text())["upstream_tag"], "v2.9.3")

    def blocked(self, *args, code=0):
        trace = self.invoke("--tag", "v2.9.3", "--open-draft-pr", *args, code=code)
        for command in ("git push", "gh pr", "worktree remove"):
            self.assertNotIn(command, trace)
        self.assertIn("Eligible for draft: False", self.report())
        return trace

    def test_guard_failure_blocks_publication(self):
        (self.home / "fail").touch()
        self.blocked()

    def test_conflict_skips_validation(self):
        (self.home / "conflict").touch()
        self.assertNotIn("queue", self.blocked(code=1))

    def test_interface_drift_blocks_publication(self):
        (self.home / "drift").touch()
        self.blocked()

    def test_skip_ios_blocks_publication(self):
        self.assertNotIn("build_local.sh", self.blocked("--skip-ios"))

    def test_shared_or_linked_logs_refused_before_git(self):
        self.logs.mkdir()
        self.logs.chmod(0o755)
        self.assertEqual(self.invoke("--dry-run", code=1), "")
        self.logs.rmdir()
        self.logs.symlink_to(self.home)
        self.assertEqual(self.invoke("--dry-run", code=1), "")
