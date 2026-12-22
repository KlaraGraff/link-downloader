#!/usr/bin/env bash
# The macOS and iOS pull request checks, run on a local Mac instead of a GitHub
# macOS runner. Commit first, then queue through mac-ci-turn:
#   mac-ci-turn --build apple/ci/mac_checks.sh corekit    # CoreKit unit tests
#   mac-ci-turn --build apple/ci/mac_checks.sh sideload   # unsigned IPA build and check
# Paste the last line of output into the pull request.
set -euo pipefail

mode="${1:-}"
[[ $mode == corekit || $mode == sideload ]] || { echo "Usage: $0 corekit|sideload" >&2; exit 2; }
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

[[ -z $(git status --porcelain) ]] || { echo "Error: commit or remove local changes first." >&2; exit 1; }
commit=$(git rev-parse HEAD)

xcode=$(xcodebuild -version)
echo "$xcode"
grep -qx 'Xcode 27.3' <<< "$xcode" || { echo "Error: Xcode 27.3 is required (select it with DEVELOPER_DIR)." >&2; exit 1; }

if [[ $mode == corekit ]]; then
  swift --version
  swift test --package-path ios/Packages/CoreKit -c debug --no-parallel --scratch-path ios/Build/CoreKit.noindex
else
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  # Device slice only, as an IPA needs nothing else. Rebuild without PAN_TARGET before simulator tests.
  PAN_TARGET=ios/arm64 ios/Scripts/build_pan.sh
  ios/Scripts/package_sideload.sh --no-update-source
  packages=()
  while IFS= read -r ipa; do packages+=("$ipa"); done \
    < <(find ios/Build -maxdepth 1 -name 'LinkDownloader-*-ios.*-unsigned.ipa' -newer "$tmp")
  [[ ${#packages[@]} -eq 1 ]] || { echo "Error: expected one new IPA, found ${#packages[@]}." >&2; exit 1; }
  unzip -q "${packages[0]}" -d "$tmp/ipa"
  app="$tmp/ipa/Payload/LinkDownloader.app"
  for bundle in "$app" "$app/PlugIns/ShareExtension.appex"; do
    test -f "$bundle/Info.plist"
    test ! -e "$bundle/embedded.mobileprovision"
    signature=$(codesign -dv --verbose=4 "$bundle" 2>&1 || true)
    if [[ $signature != *"not signed at all"* && $signature != *"Signature=adhoc"* ]]; then
      echo "Error: unexpected signing authority in sideload IPA." >&2
      exit 1
    fi
  done
fi

echo "Local Mac check passed: $mode at $commit (${xcode%%$'\n'*})"
