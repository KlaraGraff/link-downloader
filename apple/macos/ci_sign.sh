#!/bin/bash
set +x
set -euo pipefail
umask 077

dir="${RUNNER_TEMP:?}/link-signing"
export SIGNING_KEYCHAIN="$dir/release.keychain-db"
cert="$dir/developer.p12"
if [[ $1 == cleanup ]]; then
    rm -f "$cert"
    if [[ -e "$SIGNING_KEYCHAIN" ]]; then
        security delete-keychain "$SIGNING_KEYCHAIN"
    fi
    exit 0
fi

[[ $1 == sign && ${GITHUB_EVENT_NAME:-} == push && ${GITHUB_REF:-} == refs/tags/v*-apple.* ]] || exit 1
for key in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_ID APPLE_PASSWORD APPLE_TEAM_ID; do
    if [[ -z ${!key:-} ]]; then
        echo "::error::Missing Actions secret $key"
        exit 1
    fi
done

fail() { echo "::error::$1" >&2; exit 1; }
mkdir "$dir"
password=$(uuidgen)
echo "::add-mask::$password"
printf %s "$APPLE_CERTIFICATE" | base64 -D > "$cert" 2>/dev/null || fail "Invalid base64 APPLE_CERTIFICATE"
unset APPLE_CERTIFICATE
security create-keychain -p "$password" "$SIGNING_KEYCHAIN"
security set-keychain-settings -lut 7200 "$SIGNING_KEYCHAIN"
security unlock-keychain -p "$password" "$SIGNING_KEYCHAIN"
security import "$cert" -k "$SIGNING_KEYCHAIN" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign \
    >/dev/null 2>&1 || fail "Cannot import Developer ID .p12. Check certificate and password."
rm -f "$cert"
unset APPLE_CERTIFICATE_PASSWORD
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$SIGNING_KEYCHAIN" >/dev/null 2>&1 \
    || fail "Cannot grant codesign access to private key"
unset password

# Select by fingerprint and use explicit --keychain throughout, leaving login defaults alone.
SIGN_ID=$(security find-identity -v -p codesigning "$SIGNING_KEYCHAIN" |
    awk -F '"' -v team="$APPLE_TEAM_ID" '$2 ~ /^Developer ID Application: / && $2 ~ ("\\(" team "\\)$") {print $1}' |
    awk '{print $2}')
[[ $SIGN_ID =~ ^[A-Fa-f0-9]{40}$ ]] || fail "Expected one valid Developer ID Application identity for APPLE_TEAM_ID"
echo "::add-mask::$SIGN_ID"
export SIGN_ID
export NOTARY_PROFILE="link-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
xcrun notarytool store-credentials "$NOTARY_PROFILE" --keychain "$SIGNING_KEYCHAIN" \
    --apple-id "$APPLE_ID" --password "$APPLE_PASSWORD" --team-id "$APPLE_TEAM_ID" \
    >/dev/null 2>&1 || fail "Cannot validate Apple notarization credentials"
unset APPLE_ID APPLE_PASSWORD
# Credential setup is finished. Keep tool diagnostics visible, including the
# failing path, but redact fingerprints and Developer ID certificate names.
redact() {
    sed -E 's/[[:xdigit:]]{40}/***/g; s/Developer ID Application: [^(]*\([^)]*\)/Developer ID Application: ***/g'
}
bash apple/macos/sign_and_notarize.sh 2>&1 | redact || {
    if [[ $? == 42 ]]; then fail "Apple notarization failed or was not Accepted. No draft created."; fi
    fail "Developer ID signing, stapling or Gatekeeper verification failed. No draft created."
}
for item in dist/链接解析下载器.app "$2"; do
    codesign --verify --strict "$item" 2>&1 | redact || fail "Invalid release signature"
    info=$(codesign -dv --verbose=4 "$item" 2>&1)
    grep -Fxq "TeamIdentifier=$APPLE_TEAM_ID" <<< "$info" || fail "Wrong signing team"
    grep -q '^Authority=Developer ID Application:' <<< "$info" || fail "Wrong certificate type"
done
