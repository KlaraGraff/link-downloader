#!/bin/bash
# Run after ios.sh. Reuse this DerivedData and never shut down a pool phone.
set -euo pipefail
cd "${1:?path to disposable ios/}"
[[ "$(pwd -P)" == /private/tmp/*/*.noindex/ios ]] || exit 1
runs=(Build/Perf.noindex/Build/Products/LinkDownloader_*.xctestrun)
[[ ${#runs[@]} -eq 1 && -f "${runs[0]}" ]] || exit 1
python3 -c '
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    spec = plistlib.load(f)
targets = [t for c in spec.get("TestConfigurations", []) for t in c["TestTargets"]]
host = next((t for t in targets if t["BlueprintName"] == "LinkDownloaderTests"), spec.get("LinkDownloaderTests"))
assert host is not None
host["CommandLineArguments"] = ["-LD_UITEST_ISOLATED"]
with open(p, "wb") as f:
    plistlib.dump(spec, f)
' "${runs[0]}"
booted=$(xcrun simctl list devices booted)
phone=$(echo "$booted" | awk -F '[()]' '/iPhone.*Booted/{print $2; exit}')
if [[ -z "$phone" ]]; then
    count=$(echo "$booted" | awk '/Booted/{n++} END{print n+0}')
    [[ $count -lt 2 ]] || exit 1
    phone=$(xcrun simctl list devices available | awk -F '[()]' '/iPhone 18 Pro \(/{print $2; exit}')
    [[ -n "$phone" ]] || exit 1
    xcrun simctl boot "$phone"
fi
xcrun simctl bootstatus "$phone" -b
bundle=io.github.klaragraff.linkdownloader
terminate() { xcrun simctl terminate "$phone" "$bundle" 2>/dev/null || true; }
trap terminate EXIT
start=$(date '+%Y-%m-%d %H:%M:%S')
xcodebuild test-without-building -xctestrun "${runs[0]}" -destination "platform=iOS Simulator,id=$phone" \
    -parallel-testing-enabled NO -only-testing:LinkDownloaderTests/PerfHostTests \
    -only-testing:LinkDownloaderUITests/PerfFlowTests
terminate
xcrun simctl spawn "$phone" log show --start "$start" --style compact \
    --predicate 'subsystem == "io.github.klaragraff.linkdownloader" AND category == "Startup"' | grep 'Cold start' || true
mdfind 'kMDItemFSName == "LinkDownloader.app" || kMDItemFSName == "链接解析下载器.app"'
