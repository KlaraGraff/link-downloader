"""Run ci_sign.sh in a temporary directory with no Apple tools on PATH."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "darwin", "macOS Bash signing wrapper")
class SigningSearchListTests(unittest.TestCase):
    def test_search_list_lifetime(self):
        invalid = ("empty", "blank", "temporary", "partial", "garbled", "missing", "relative",
                   "partial_stderr")
        for mode in ("success", "failure", "ERR", "TERM", "INT", "KILL",
                     "restore_failure", "corrupt_saved", *invalid):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                first = root / "Login Keychain"
                second = root / "other"
                first.touch()
                second.touch()
                output = root / "output"
                tools = root / "bin"
                tools.mkdir()
                for name in ("bash", "mkdir", "mv", "rm", "awk", "grep", "mktemp"):
                    (tools / name).symlink_to("/bin/" + name if name in ("bash", "mkdir", "mv", "rm")
                                              else "/usr/bin/" + name)
                (tools / "python3").symlink_to(sys.executable)
                for name, body in {
                    "uuidgen": "echo mock-password",
                    "base64": "read -r data || true",
                    "xcrun": "read -r password",
                    "security": r'''
case "$1" in
    -i) read -r command rest; echo "$command" >>calls
        if [[ "$command" == '"create-keychain"' ]]; then : >"$SIGNING_KEYCHAIN"; fi ;;
    delete-keychain)
        [[ $2 == "$SIGNING_KEYCHAIN" && -f $2 ]]
        echo delete >>calls
        rm "$2" ;;
    list-keychains)
        [[ "$2 $3" == "-d user" ]] || exit 1
        if [[ $# == 3 ]]; then
            echo snapshot >>calls
            case $MODE in
                empty) exit 0 ;;
                blank) printf '   \n'; exit 0 ;;
                temporary) printf '"%s"\n' "$SIGNING_KEYCHAIN"; exit 0 ;;
            esac
            printf '    "%s"\n' "$RUNNER_TEMP/Login Keychain"
            case $MODE in
                partial_stderr) echo "SecKeychainGetPath: cannot read $RUNNER_TEMP/other" >&2; exit 0 ;;
                partial) printf '"%s"' "$RUNNER_TEMP/other" ;;
                garbled) echo '"unfinished' ;;
                missing) printf '"%s"\n' "$RUNNER_TEMP/missing" ;;
                relative) echo '"other"' ;;
                *) printf '    "%s"\n' "$RUNNER_TEMP/other" ;;
            esac
        else
            [[ $4 == -s ]] || exit 1
            shift 4
            printf 'set' >>calls
            printf ' <%s>' "$@" >>calls
            echo >>calls
            if [[ $MODE == restore_failure && $1 != "$SIGNING_KEYCHAIN" ]]; then exit 1; fi
        fi ;;
    find-identity)
        [[ $MODE != ERR ]] || exit 9
        echo '1) 0123456789abcdef0123456789abcdef01234567 "Developer ID Application: Demo (TEAM)"' ;;
    set-keychain-settings) : ;;
    *) exit 1 ;;
esac
''',
                    "codesign": r'''
echo codesign >>calls
if [[ $1 == -dv ]]; then
    echo 'TeamIdentifier=TEAM'
    echo 'Authority=Developer ID Application: Demo (TEAM)'
elif [[ $MODE == failure ]]; then
    exit 8
fi
''',
                }.items():
                    tool = tools / name
                    tool.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
                    tool.chmod(0o700)
                inner = root / "apple/macos/sign_and_notarize.sh"
                inner.parent.mkdir(parents=True)
                inner.write_text('codesign --sign "$SIGN_ID" mock.app\n')
                env = dict(PATH=str(tools), RUNNER_TEMP=tmp, MODE=mode,
                           GITHUB_ACTIONS="true", RUNNER_ENVIRONMENT="github-hosted",
                           GITHUB_OUTPUT=str(output), GITHUB_EVENT_NAME="push", GITHUB_REF="refs/tags/v1-apple.1",
                           GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1", APPLE_TEAM_ID="TEAM",
                           APPLE_CERTIFICATE="mock", APPLE_CERTIFICATE_PASSWORD="mock",
                           APPLE_ID="mock", APPLE_PASSWORD="mock")
                script = str(Path(__file__).resolve().parents[1] / "ci_sign.sh")
                # Signal only the child shell we start, after it sets the search list.
                if mode == "corrupt_saved":
                    inner.write_text('printf "[" >"${SIGNING_KEYCHAIN%/*}/user-search-list"\n')
                if mode in ("TERM", "INT", "KILL"):
                    inner.write_text('kill -' + mode + ' "$SIGN_PID"\n')
                command = 'export SIGN_PID=$$; exec bash "$@"'
                result = subprocess.run(["bash", "-c", command, "_", script, "sign", "mock.dmg"],
                                        cwd=root, env=env, capture_output=True, timeout=15)
                env["SIGNING_STATE"] = output.read_text().strip().split("=", 1)[1]
                directory = root / env["SIGNING_STATE"].split(":")[0]
                keychain = directory / "release.keychain-db"
                snapshot = directory / "user-search-list"
                expected = dict(success=0, ERR=9, TERM=143, INT=130, KILL=-signal.SIGKILL)
                self.assertEqual(result.returncode, expected.get(mode, 1))
                calls = root / "calls"
                before = calls.read_text().splitlines()
                cleanup_error = mode in ("restore_failure", "corrupt_saved")
                if cleanup_error:
                    (directory / "developer.p12").touch()
                cleanup = subprocess.run(["bash", script, "cleanup"], cwd=root, env=env,
                                         capture_output=True, timeout=10)
                self.assertEqual(cleanup.returncode, int(cleanup_error))
                self.assertFalse(keychain.exists())
                self.assertFalse((directory / "developer.p12").exists())
                self.assertEqual(snapshot.exists(), cleanup_error)
                events = calls.read_text().splitlines()
                if mode in invalid:
                    self.assertEqual(events, ["snapshot"])
                    self.assertIn(b"Cannot read or validate", result.stderr)
                    self.assertNotIn(b"SecKeychainGetPath", result.stdout + result.stderr)
                    self.assertNotIn(tmp.encode(), result.stderr)
                    continue
                original = f" <{first}> <{second}>"
                self.assertEqual(events[:6], ["snapshot", '"create-keychain"', '"unlock-keychain"',
                                              '"import"', '"set-key-partition-list"',
                                              f"set <{keychain}>" + original])
                if cleanup_error:
                    self.assertIn(b"Cannot restore", cleanup.stderr)
                signatures = dict(success=7, failure=1, restore_failure=7, corrupt_saved=6)
                restores = dict(restore_failure=2, corrupt_saved=0)
                self.assertEqual(events[6:], ["codesign"] * signatures.get(mode, 0)
                                 + ["set" + original] * restores.get(mode, 1) + ["delete"])
                deferred = mode in ("KILL", "restore_failure")
                self.assertEqual(before, events[:-2] if deferred else events[:-1])
