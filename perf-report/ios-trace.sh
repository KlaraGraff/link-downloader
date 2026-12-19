#!/bin/bash
# Repeat just the scaling test with an attached profiler after run-ios.sh.
set -euo pipefail
cd "${1:?disposable ios directory}"
[[ "$(pwd -P)" == /private/tmp/*/*.noindex/ios ]] || exit 1
phone=${2:?booted test phone}
xcrun simctl list devices booted | grep -F "$phone" >/dev/null
runs=(Build/Perf.noindex/Build/Products/LinkDownloader_*.xctestrun)
grep -q LD_UITEST_ISOLATED "${runs[0]}"
bundle=io.github.klaragraff.linkdownloader
terminate() { xcrun simctl terminate "$phone" "$bundle" 2>/dev/null || true; }
trap terminate EXIT
start=$(date '+%Y-%m-%d %H:%M:%S')
for trial in 1 2 3 4 5; do
    xcrun simctl launch "$phone" "$bundle" -LD_UITEST_ISOLATED >/dev/null
    sleep 2
    terminate
done
xcrun simctl spawn "$phone" log show --start "$start" --style compact \
    --predicate 'subsystem == "io.github.klaragraff.linkdownloader" AND category == "Startup"' | grep 'Cold start' || true
out=$(mktemp -d /tmp/ld-profile.XXXXXXXX)
[[ "$out" == /tmp/ld-profile.???????? && ! -L "$out" ]] || exit 1
echo "$out"
xcodebuild test-without-building -xctestrun "${runs[0]}" -destination "platform=iOS Simulator,id=$phone" \
    -parallel-testing-enabled NO -only-testing:LinkDownloaderTests/PerfHostTests/testScale > "$out/test.log" 2>&1 &
runner=$!
for ((i=0;i<240;i++)); do
    if grep -q 'PERF scroll_y' "$out/test.log"; then
        xcrun xctrace record --template 'Time Profiler' --device "$phone" --attach LinkDownloader \
            --time-limit 30s --output "$out/ios.trace" || true
        break
    fi
    kill -0 "$runner" || break
    sleep 0.25
done
wait "$runner"
