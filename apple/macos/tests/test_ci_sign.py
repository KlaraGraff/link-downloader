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
        for mode in ("success", "failure", "ERR", "TERM", "INT", "KILL"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                tools = root / "bin"
                tools.mkdir()
                for name in ("bash", "mkdir", "mv", "rm", "awk", "grep"):
                    (tools / name).symlink_to("/bin/" + name if name in ("bash", "mkdir", "mv", "rm")
                                              else "/usr/bin/" + name)
                (tools / "python3").symlink_to(sys.executable)
                for name, body in {
                    "uuidgen": "echo mock-password",
                    "base64": "read -r data || true",
                    "xcrun": "read -r password",
                    "security": r'''
case "$1" in
    -i) read -r command rest; echo "$command" >>calls ;;
    list-keychains)
        [[ "$2 $3" == "-d user" ]] || exit 1
        if [[ $# == 3 ]]; then
            echo snapshot >>calls
            printf '    "%s"\n' "/Users/test/Login Keychain" "/other"
        else
            [[ $4 == -s ]] || exit 1
            shift 4
            printf 'set' >>calls
            printf ' <%s>' "$@" >>calls
            echo >>calls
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
                           GITHUB_EVENT_NAME="push", GITHUB_REF="refs/tags/v1-apple.1",
                           GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1", APPLE_TEAM_ID="TEAM",
                           APPLE_CERTIFICATE="mock", APPLE_CERTIFICATE_PASSWORD="mock",
                           APPLE_ID="mock", APPLE_PASSWORD="mock")
                script = str(Path(__file__).resolve().parents[1] / "ci_sign.sh")
                # Signal only the child shell we start, after it sets the search list.
                if mode in ("TERM", "INT", "KILL"):
                    inner.write_text('kill -' + mode + ' "$SIGN_PID"\n')
                command = 'export SIGN_PID=$$; exec bash "$@"'
                result = subprocess.run(["bash", "-c", command, "_", script, "sign", "mock.dmg"],
                                        cwd=root, env=env, capture_output=True, timeout=15)
                self.assertEqual(result.returncode, dict(success=0, failure=1, ERR=9, TERM=143,
                                                        INT=130, KILL=-signal.SIGKILL)[mode])
                calls = root / "calls"
                before = calls.read_text().splitlines()
                subprocess.run(["bash", script, "cleanup"], cwd=root, env=env, check=True, timeout=5)
                events = calls.read_text().splitlines()
                original = " </Users/test/Login Keychain> </other>"
                self.assertEqual(events[:6], ['"create-keychain"', '"unlock-keychain"', '"import"',
                                              '"set-key-partition-list"', "snapshot",
                                              f"set <{tmp}/link-signing/release.keychain-db>" + original])
                self.assertEqual(events[6:], ["codesign"] * dict(success=5, failure=1).get(mode, 0)
                                 + ["set" + original])
                self.assertEqual(before, events[:-1] if mode == "KILL" else events)
