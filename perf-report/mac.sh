#!/bin/bash
# Pass a fresh temporary staging directory containing app/, apple/, perf-report/{mac,fixtures}.py,
# py/ (relocatable CPython + installed dependencies), pan/bin/pan-engine and ffmpeg/ffmpeg.
set -euo pipefail
stage="$(cd "${1:?stage required}" && pwd -P)"
[[ "$stage" == /private/tmp/*/*.noindex && -f "$stage/perf-report/mac.py" ]] || exit 1
vm="ld-perf-$$"
if [[ "${2:-}" != queued ]]; then
    COPYFILE_DISABLE=1 tar -C "$stage" -cf "$stage/fixture.tar" py app apple ffmpeg pan perf-report
    exec mac-ci-turn --vm --vm-name "$vm" bash "$0" "$stage" queued "$vm"
fi
vm=$3
[[ $vm == ld-perf-* ]] || exit 1
tart clone maple-ci-moments "$vm"
cleanup() {
    tart stop "$vm" 2>/dev/null || true
    wait "$pid" || true
    tart delete "$vm"
}
tart run "$vm" --no-audio --no-graphics --no-clipboard --dir="ldperf:$stage:ro" >"$stage/../tart.log" 2>&1 &
pid=$!
trap cleanup EXIT
remote="${VM_SSH:-$HOME/agy-dispatch/bin/vm-ssh}"
for ((i=0;i<75;i++)); do
    kill -0 "$pid" || exit 1
    if "$remote" "$vm" 'test -d "/Volumes/My Shared Files/ldperf/py"' 2>/dev/null; then
        "$remote" "$vm" 'set -e; d=$(mktemp -d /tmp/ld-run.XXXXXXXX); cd "$d"; tar -xf "/Volumes/My Shared Files/ldperf/fixture.tar"; sw_vers; ./py/bin/python3.13 -uB perf-report/mac.py'
        exit
    fi
    sleep 2
done
exit 1
