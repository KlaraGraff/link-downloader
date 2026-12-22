#!/usr/bin/env bash
# The macOS and iOS pull request checks, run on a local Mac instead of a GitHub
# macOS runner. Commit first, then queue through mac-ci-turn:
#   mac-ci-turn --build apple/ci/mac_checks.sh corekit    # CoreKit unit tests
#   mac-ci-turn --build apple/ci/mac_checks.sh sideload   # unsigned IPA build and check
# Tests HEAD merged with the current apple branch, in a separate worktree that keeps
# only its build cache between runs. Paste the last line of output into the pull request.
set -euo pipefail

mode="${1:-}"
[[ $mode == corekit || $mode == sideload ]] || { echo "Usage: $0 corekit|sideload" >&2; exit 2; }
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

require_clean() {
  local changes
  changes=$(git -C "$1" status --porcelain --untracked-files=all) || { echo "Error: git status failed in $1." >&2; exit 1; }
  [[ -z $changes ]] || { printf 'Error: %s\n%s\n' "$2" "$changes" >&2; exit 1; }
}

require_clean . "commit or remove local changes first."
head=$(git rev-parse HEAD)
git fetch --quiet origin refs/heads/apple
base=$(git rev-parse FETCH_HEAD)

tree="$PWD/ios/Build/mac-checks.noindex"
if [[ ! -e $tree/.git ]]; then
  rm -rf "$tree"
  git worktree add --quiet --force --detach "$tree" "$head"
fi
git -C "$tree" reset --quiet --hard "$head"
git -C "$tree" clean -ffdxq -e /ios/Build/
git -C "$tree" -c user.name=mac-checks -c user.email=mac-checks@localhost \
  -c commit.gpgsign=false -c core.hooksPath=/dev/null merge --quiet --no-edit "$base" ||
  { echo "Error: $head does not merge cleanly with apple $base." >&2; exit 1; }
cmp -s apple/ci/mac_checks.sh "$tree/apple/ci/mac_checks.sh" ||
  { echo "Error: apple has a different version of this script; merge apple first." >&2; exit 1; }
merged=$(git -C "$tree" rev-parse HEAD)
require_clean "$tree" "the merged worktree is not clean."
cd "$tree"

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

require_clean "$tree" "the tested files changed during the run."
[[ $(git -C "$tree" rev-parse HEAD) == "$merged" ]] || { echo "Error: the tested commit changed during the run." >&2; exit 1; }
echo "Local Mac check passed: $mode at $head merged with apple $base (${xcode%%$'\n'*})"
