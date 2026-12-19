#!/bin/bash
# Run inside mac-ci-turn --build. Requires a fresh git archive under /tmp, local
# framework dependencies (Scripts/bootstrap.sh, Scripts/build_pan.sh), and cached SwiftPM repos.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "${1:?path to disposable ios/}"
[[ "$(pwd -P)" == /private/tmp/*/*.noindex/ios && -f Build/Pan.xcframework/Info.plist ]] || exit 1
export PYTHON313_BIN=${PYTHON313_BIN:?}
export PYIOS_APP_PACKAGES_CACHE="$PWD/Build/pure-cache"
mkdir -p "$PYIOS_APP_PACKAGES_CACHE"
for mod in yt_dlp yt_dlp_ejs requests urllib3 idna charset_normalizer certifi segno; do
    rsync -a --exclude '*.so' --exclude __pycache__ "$(dirname "$PYTHON313_BIN")/../lib/python3.13/site-packages/$mod" "$PYIOS_APP_PACKAGES_CACHE/"
done
cache="$HOME/Library/Caches/org.swift.swiftpm/repositories"
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="url.file://$cache/GRDB.swift-13fae8ab.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/groue/GRDB.swift.git"
export GIT_ALLOW_PROTOCOL=file
mkdir -p Build/Nuke
git --git-dir="$cache/Nuke-78e5c0cd" archive 14.0.0 | tar -xC Build/Nuke
sed -e 's|url: https://github.com/kean/Nuke.git|path: Build/Nuke|' -e '/exactVersion: 14.0.0/d' project.yml > perf.yml
cp "$here/PerfHostTests.swift" Tests/
cp "$here/PerfFlowTests.swift" UITests/
ffmpeg -loglevel error -y -f lavfi -i testsrc2=s=320x180:r=24 -t 6 -an -c:v libx264 -pix_fmt yuv420p UITests/silent.mp4
cp UITests/silent.mp4 Tests/
xcodegen generate --spec perf.yml
xcodebuild -quiet -scheme LinkDownloader -project LinkDownloader.xcodeproj -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$PWD/Build/Perf.noindex" \
    -skipPackageUpdates ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build-for-testing
