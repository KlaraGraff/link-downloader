#!/bin/bash
set +x
set -euo pipefail
umask 077

dir="${RUNNER_TEMP:?}/link-signing"
export SIGNING_KEYCHAIN="$dir/release.keychain-db"
cert="$dir/developer.p12"
saved="$dir/user-search-list"
fail() { echo "::error::$1" >&2; exit 1; }

# Capture before create-keychain can affect the list. A JSON array also makes
# truncation at a complete line boundary detectable during crash recovery.
search_list() {
    python3 - "$1" "$saved" 2>/dev/null <<'PYTHON'
import json
import os
import re
import subprocess
import sys
from pathlib import Path

action, filename = sys.argv[1:]
temporary = os.environ["SIGNING_KEYCHAIN"]
snapshot = Path(filename)
command = ["security", "list-keychains", "-d", "user"]
if action == "save":
    # SecKeychainGetPath can skip an entry and report only on stderr, even on exit 0.
    result = subprocess.run(command, capture_output=True, check=True)
    if result.stderr:
        sys.exit(1)
    raw = result.stdout.decode("utf-8")
    paths = []
    for line in raw.splitlines(keepends=True):
        match = re.fullmatch(r'[ \t]*"([^"\r\n]+)"[ \t]*\n', line)
        if not match:
            sys.exit(1)
        paths.append(match[1])
else:
    paths = json.loads(snapshot.read_bytes())

if not isinstance(paths, list) or not paths or not all(
    isinstance(p, str) and Path(p).is_absolute() and Path(p).is_file()
    for p in paths
):
    sys.exit(1)
if temporary in paths:
    sys.exit(1)  # This runner-specific keychain must not exist before setup.
if action == "save":
    pending = Path(filename + ".tmp")
    pending.write_text(json.dumps(paths))
    pending.replace(snapshot)
else:
    if action == "prepend":
        if not Path(temporary).is_file():
            sys.exit(1)
        paths.insert(0, temporary)
    subprocess.run(command + ["-s", *paths], check=True, stdout=subprocess.DEVNULL)
PYTHON
}

restore_search_list() {
    [[ -e "$saved" ]] || return 0
    search_list restore || return 1
    rm -f "$saved"
}

if [[ $1 == cleanup ]]; then
    restore_failed=0
    cleanup_failed=0
    restore_search_list || restore_failed=1
    rm -f "$cert" "$saved.tmp" || cleanup_failed=1
    if [[ -e "$SIGNING_KEYCHAIN" ]]; then
        security delete-keychain "$SIGNING_KEYCHAIN" >/dev/null 2>&1 || cleanup_failed=1
    fi
    [[ $restore_failed == 0 ]] || fail "Cannot restore user keychain search list"
    [[ $cleanup_failed == 0 ]] || fail "Cannot remove temporary signing files or keychain"
    exit 0
fi

[[ $1 == sign && ${GITHUB_EVENT_NAME:-} == push && ${GITHUB_REF:-} == refs/tags/v*-apple.* ]] || exit 1
for key in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_ID APPLE_PASSWORD APPLE_TEAM_ID; do
    if [[ -z ${!key:-} ]]; then
        echo "::error::Missing Actions secret $key"
        exit 1
    fi
done

# Feed one command to security's stdin parser. Never put its password in argv.
private_security() {
    local arg
    for arg in "$@"; do
        [[ "$arg" != *$'\n'* && "$arg" != *$'\r'* ]] || return 1
    done
    {
        for arg in "$@"; do
            arg=${arg//\\/\\\\}
            printf '"%s" ' "${arg//\"/\\\"}"
        done
        printf '\n'
    } | security -i >/dev/null 2>&1
}

# Keep credentials out of unrelated child environments.
export -n APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_PASSWORD APPLE_ID
mkdir "$dir"
search_list save || fail "Cannot read or validate user keychain search list"
trap 'restore_search_list || fail "Cannot restore user keychain search list"' EXIT
trap 'exit $?' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
password=$(uuidgen)
echo "::add-mask::$password"
printf %s "$APPLE_CERTIFICATE" | base64 -D > "$cert" 2>/dev/null || fail "Invalid base64 APPLE_CERTIFICATE"
unset APPLE_CERTIFICATE
private_security create-keychain -p "$password" "$SIGNING_KEYCHAIN" || fail "Cannot create signing keychain"
security set-keychain-settings -lut 7200 "$SIGNING_KEYCHAIN"
private_security unlock-keychain -p "$password" "$SIGNING_KEYCHAIN" || fail "Cannot unlock signing keychain"
private_security import "$cert" -k "$SIGNING_KEYCHAIN" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign \
    || fail "Cannot import Developer ID .p12. Check certificate and password."
rm -f "$cert"
unset APPLE_CERTIFICATE_PASSWORD
private_security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$SIGNING_KEYCHAIN" \
    || fail "Cannot grant codesign access to private key"
unset password

search_list prepend || fail "Cannot add signing keychain to user search list"

# Select by fingerprint and use explicit --keychain throughout, leaving login defaults alone.
identity=$(security find-identity -v -p codesigning "$SIGNING_KEYCHAIN" |
    awk -F '"' -v team="$APPLE_TEAM_ID" '$2 ~ /^Developer ID Application: / && $2 ~ ("\\(" team "\\)$") {print}')
SIGN_ID=$(awk '{print $2}' <<< "$identity")
[[ $SIGN_ID =~ ^[A-Fa-f0-9]{40}$ ]] || fail "Expected one valid Developer ID Application identity for APPLE_TEAM_ID"
echo "::add-mask::$SIGN_ID"
export SIGN_ID
export NOTARY_PROFILE="link-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
# With Apple ID and team specified, omitting --password reads the secure prompt from stdin.
printf '%s\n' "$APPLE_PASSWORD" | xcrun notarytool store-credentials "$NOTARY_PROFILE" --keychain "$SIGNING_KEYCHAIN" \
    --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" \
    >/dev/null 2>&1 || fail "Cannot validate Apple notarization credentials"
unset APPLE_ID APPLE_PASSWORD
# Credential setup is finished. Keep tool diagnostics visible, including the
# failing path, but redact fingerprints and Developer ID certificate names.
redact() {
    SIGNING_SUBJECT="$identity" python3 -u -c '
import os, re, sys
subject = os.environ["SIGNING_SUBJECT"].partition("\"")[2].rpartition("\"")[0]
name = subject.removeprefix("Developer ID Application: ").rsplit(" (", 1)[0]
for line in sys.stdin:
    line = re.sub(r"[0-9a-f]{40,}|Developer ID Application:.*", "***", line, flags=re.I)
    if name:
        line = re.sub(re.escape(name), "***", line, flags=re.I)
    line = line.replace(os.environ["APPLE_TEAM_ID"], "***")
    sys.stdout.write(line)
'
}
bash apple/macos/sign_and_notarize.sh 2>&1 | redact || {
    if [[ $? == 42 ]]; then fail "Apple notarization failed or was not Accepted. No draft created."; fi
    fail "Developer ID signing, stapling or Gatekeeper verification failed. No draft created."
}
for item in dist/链接解析下载器.app "$2"; do
    codesign --verify --strict "$item" 2>&1 | redact || fail "codesign verify failed ($?) for $item"
    info=$(codesign -dv --verbose=4 "$item" 2>&1) || {
        rc=$?
        printf '%s\n' "$info" | redact >&2
        fail "codesign display failed ($rc) for $item"
    }
    grep -Fxq "TeamIdentifier=$APPLE_TEAM_ID" <<< "$info" || fail "Wrong signing team"
    grep -q '^Authority=Developer ID Application:' <<< "$info" || fail "Wrong certificate type"
done
