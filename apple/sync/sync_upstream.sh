#!/bin/bash
# The LaunchAgent enters only this isolated, report-only path.
set +x
set -eu
unset CDPATH
umask 077
SCRIPT_DIR="$(cd -P "$(dirname "$0")" && pwd -P)"
if [[ $# == 1 && $1 == --watch ]]; then
exec python3 -I -B -S -c '
import datetime
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import secrets

def version(tag):
    if isinstance(tag, str) and re.fullmatch(r"v[0-9]{1,6}\.[0-9]{1,6}(\.[0-9]{1,6})?", tag):
        return tuple(map(int, tag[1:].split(".")))
    return ()


def report():
    state = Path(sys.argv[1]).with_name("last_synced.json")
    baseline = json.loads(state.read_text(encoding="utf-8"))["upstream_tag"]
    if not version(baseline):
        raise ValueError
    # No checkout config, inherited Git tracing, credential helpers or prompts.
    result = subprocess.run(
        ["git", "-c", "credential.helper=", "ls-remote", "--tags", "--refs",
         "https://github.com/MoyerZhang-Claude/link-downloader.git", "refs/tags/v*"],
        cwd="/", stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, check=True, timeout=60,
        env={"PATH": os.environ["PATH"], "GIT_CONFIG_NOSYSTEM": "1",
             "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
             "GIT_ALLOW_PROTOCOL": "https"},
    )
    tags = []
    for line in result.stdout.decode("ascii", errors="replace").splitlines():
        match = re.fullmatch(r"[0-9a-f]{40}\trefs/tags/(.+)", line)
        if match and version(match[1]):
            tags.append(match[1])
    latest = max(tags, key=version)
    status = "newer" if version(latest) > version(baseline) else "current"
    return f"last_synced={baseline} latest_upstream={latest} status={status}"


try:
    home = Path.home()
    if not home.is_absolute() or home.resolve(strict=True) != home:
        raise ValueError
    logs = home / ".link-upstream-watch"
    logs.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(logs, os.O_DIRECTORY | os.O_NOFOLLOW)
    info = os.fstat(fd)
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError
    # Exclusive creation prevents writes through existing links or log files.
    name = f"watch-{secrets.token_hex(12)}.log"
    output = os.open(name, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o600, dir_fd=fd)
    with os.fdopen(output, "w") as log:
        try:
            message = report()
            code = 0
        except Exception:
            message = "Upstream release check failed."
            code = 1
        log.write(f"{datetime.datetime.now(datetime.timezone.utc).isoformat()} {message}\n")
    print(message)
    sys.exit(code)
except Exception:
    sys.exit("Cannot create private watcher log. Check ~/.link-upstream-watch (0700).")
' "$SCRIPT_DIR/sync_upstream.sh"
fi

# Manual sync uses a provisioned environment and never runs under --watch.
for arg in "$@"; do
  if [[ "$arg" == --watch ]]; then
    echo "--watch must be used alone" >&2
    exit 2
  fi
done
if [[ -z "${PY:-}" ]]; then
  PY="$SCRIPT_DIR/../../.venv/bin/python"
  if [[ ! -x "$PY" ]]; then PY=python3; fi
fi
exec "$PY" -I -B - "$SCRIPT_DIR" "$@" <<'PYTHON'
import argparse
import datetime
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

sync = Path(sys.argv[1])
repo = sync.parents[1]
parser = argparse.ArgumentParser(prog="sync_upstream.sh", allow_abbrev=False)
target = parser.add_mutually_exclusive_group()
target.add_argument("--ref")
target.add_argument("--tag")
parser.add_argument("--base", default="HEAD")
parser.add_argument("--dry-run", action="store_true")
parser.add_argument("--skip-fetch", action="store_true")
parser.add_argument("--skip-ios", action="store_true")
parser.add_argument("--open-draft-pr", action="store_true")
try:
    # argparse diagnostics can include untrusted option values.
    import contextlib
    with open(os.devnull, "w") as sink, contextlib.redirect_stderr(sink):
        args = parser.parse_args(sys.argv[2:])
except SystemExit as exc:
    if exc.code:
        sys.exit("Invalid manual sync arguments. See --help.")
    raise

ref = args.tag or args.ref or "upstream/main"
tag = ref.split("/")[-1]
if (not all(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_./-]*", item) and ".." not in item
            for item in (ref, args.base, tag))
        or (args.tag is not None and not re.fullmatch(r"v\d+\.\d+(\.\d+)?", args.tag))):
    print("Invalid tag, ref or base.", file=sys.stderr)
    sys.exit(2)

# Keep credentials available to explicit Git/GitHub operations only.
for key in list(os.environ):
    if key.startswith(("GIT_TRACE", "GH_DEBUG")) or key in ("GIT_CURL_VERBOSE", "LD_HOST_BROWSER_TESTS"):
        del os.environ[key]
env = {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "LANG", "DEVELOPER_DIR",
       "GOPATH", "GOPROXY", "PYIOS_APP_PACKAGES_CACHE") if k in os.environ}
env["QT_QPA_PLATFORM"] = "offscreen"
env["PATH"] = os.pathsep.join([str(Path(sys.executable).parent), env["PATH"]])
if os.getenv("GO_BIN_DIR"):
    env["PATH"] = os.environ["GO_BIN_DIR"] + os.pathsep + env["PATH"]


def run(*cmd, cwd=repo, check=True, capture=False, environment=None):
    return subprocess.run(cmd, cwd=cwd, env=environment, check=check,
                          stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          stdout=subprocess.PIPE if capture else subprocess.DEVNULL)


def validate(wt, results):
    def suite(name, *cmd, cwd=wt):
        print("Checking", name, flush=True)
        result = run("mac-ci-turn", "--build", *cmd, cwd=cwd, environment=env, check=False)
        results[name] = "pass" if result.returncode == 0 else "fail"

    # The Mac suite includes contracts, updates and offscreen UI unit tests.
    py = sys.executable
    suite("boundary", py, "apple/patches/check_upstream_boundary.py", "--working-tree",
          "--base", ref, "--strict-no-pending", "--check-budgets")
    suite("contracts", py, "-m", "compileall", "-q", "app", "android/app/src/main/python", "tools", "apple")
    suite("mac_tests", py, "-m", "apple.macos.tests.test_host_safety", "--suite")
    if results["mac_tests"] != "pass":
        results["contracts"] = "fail"

    guarded = """
import subprocess, sys
from apple.macos.tests.host_guard import guarded_children
with guarded_children() as child:
    subprocess.run([sys.executable, sys.argv[1]], env=child, check=True)
"""
    suite("ios_bridge", py, "-c", guarded, "ios/LinkDownloader/Python/test_ios_bridge.py")
    suite("ios_results", py, "-c", guarded, "ios/LinkDownloader/Python/test_ios_results.py")
    if args.dry_run:
        return
    suite("python_offline", py, "-c", guarded, "tools/test_core_offline.py")
    suite("app_update", py, "-c", guarded, "tools/test_app_update.py")
    suite("go_pan", "/bin/bash", "-ec",
          'files=$(gofmt -l .) && test -z "$files" && go vet -tags nowebtorrent,purego_utp ./... '
          '&& go test -tags nowebtorrent,purego_utp ./...', cwd=wt / "pan")
    if not args.skip_ios:
        for variant in ("sideload", "testflight"):
            suite("ios_" + variant, "ios/Scripts/build_local.sh", "--distribution", variant,
                  "--skip-tests", "--skip-archive")


def analyze(wt, folder, results, previous, merged):
    statuses = folder / "results.json"
    statuses.write_text(json.dumps(results))
    # Capture analyzer JSON in memory. Never persist raw filenames, release notes,
    # dependency strings, refs, diagnostics or subprocess output in a report.
    data = json.loads(run(
        sys.executable, "-I", "-B", sync / "analyze_sync.py", "--repo", wt,
        "--old-ref", previous["upstream_commit"], "--new-ref", ref,
        "--old-tag", previous["upstream_tag"], "--new-tag", tag,
        "--results-json", statuses, "--report-out", os.devnull, "--json-out", "/dev/stdout",
        *(["--dry-run"] if args.dry_run else []), capture=True, environment=env,
    ).stdout)
    eligible = merged and data["auto_pr_eligible"] is True and all(v == "pass" for v in results.values())
    changes = data["changes"]
    drift = data["android_bridge_drift"]
    manifest = data["sync_python_manifest"]
    anchors = data["prepare_pan_anchors"]
    lines = ["# Upstream sync validation", "",
             f"- Dry run: {args.dry_run}", f"- Merge succeeded: {merged}",
             f"- Eligible for draft: {eligible}", f"- Conflicts: {len(data['conflicts'])}",
             f"- Changed files: {int(changes['counts']['total'])}",
             f"- Dependency changes: {len(changes['req_changes'])}",
             f"- Release note items: {len(changes['feature_items'])}",
             f"- Pan anchors: {int(anchors['matched'])}/{int(anchors['total'])}"]
    for key in ("added", "removed", "signature_changed", "signature_extended"):
        lines.append(f"- Bridge {key}: {len(drift[key])}")
    for key in ("missing_in_manifest", "extra_in_manifest"):
        lines.append(f"- {key}: {len(manifest[key])}")
    lines.extend(["", "## Checks", ""] + [f"- {k}: {v}" for k, v in results.items()])
    report = folder / "report.md"
    with report.open("x") as stream:
        stream.write("\n".join(lines) + "\n")
    return eligible


def manual():
    home = Path.home()
    if not home.is_absolute() or home.resolve(strict=True) != home:
        raise ValueError
    root = home / ".link-upstream-sync"
    root.mkdir(mode=0o700, exist_ok=True)
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError
    folder = Path(tempfile.mkdtemp(prefix="sync-", dir=root))
    print("Run directory: ~/.link-upstream-sync/" + folder.name, flush=True)
    wt = folder / "worktree"
    previous = json.loads((sync / "last_synced.json").read_text())
    if not args.dry_run and not args.skip_fetch:
        run("git", "fetch", "upstream", "--tags")
    branch = "sync/upstream-" + tag
    mode = ["--detach"] if args.dry_run else ["-b", branch]
    run("git", "worktree", "add", *mode, wt, args.base)
    cleanup = args.dry_run
    try:
        merged = run("git", "-c", "rerere.enabled=true", "merge", "--no-ff", "--no-commit",
                     ref, cwd=wt, check=False).returncode == 0
        results = dict.fromkeys(("boundary", "contracts", "python_offline", "app_update",
                                 "mac_tests", "go_pan", "ios_bridge", "ios_sideload", "ios_testflight"), "skipped")
        if merged:
            if not (wt / "ffmpeg").exists() and not (wt / "ffmpeg").is_symlink():
                (wt / "ffmpeg").mkdir()
                for tool in ("ffmpeg", "ffprobe"):
                    source = repo / "ffmpeg" / tool
                    if source.is_file():
                        (wt / "ffmpeg" / tool).symlink_to(source)
            validate(wt, results)
        eligible = analyze(wt, folder, results, previous, merged)
        print("Saved report.md. Eligible for draft:", eligible)
        if args.dry_run:
            return
        if not merged:
            sys.exit("Merge failed. Worktree retained for inspection.")
        if not args.open_draft_pr or not eligible:
            print("Worktree retained. Nothing published.")
            return
        commit = run("git", "rev-parse", "--verify", ref + "^{commit}", cwd=wt, capture=True).stdout.decode().strip()
        if not re.fullmatch("[a-f0-9]{40}", commit):
            raise ValueError
        state = wt / "apple/sync/last_synced.json"
        if state.resolve() != state:
            raise ValueError
        current = json.loads(state.read_text())
        current.update(upstream_commit=commit, upstream_tag=tag,
                       synced_at=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
        state.write_text(json.dumps(current, indent=2) + "\n")
        title = "sync: merge upstream " + tag
        run("git", "add", "apple/sync/last_synced.json", cwd=wt)
        run("git", "commit", "-m", title, cwd=wt)
        run("git", "push", "-u", "origin", branch, cwd=wt)
        run("gh", "pr", "create", "--draft", "--repo", "KlaraGraff/link-downloader",
            "--base", "apple", "--head", branch, "--title", title, "--body-file", folder / "report.md", cwd=wt)
        print("Draft opened against apple.")
        cleanup = True
    finally:
        if cleanup:
            run("git", "worktree", "remove", "--force", wt)


try:
    manual()
except Exception:
    sys.exit("Manual sync failed. Check private directory permissions, refs, branch availability and tooling.")
PYTHON
