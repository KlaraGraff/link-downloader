# Repeating the measurements

Run from a clean checkout containing the report. Product sources are from `bb56c0c`. The scripts use assertion checks, so leave Python optimization off. All generated app data belongs in a fresh temporary directory. The scripts assume the team Mac's cached dependencies, an available build slot and the shared simulator and VM rules. No host GUI is needed.

## Host probes

```bash
set -e
export P=/Users/OA/Creation/link/.venv/bin/python
export PATH=/Users/OA/Creation/link/.toolchain/go/bin:$PATH
export GOPATH=/Users/OA/Creation/link/.toolchain/gopath
export GOPROXY=file:///Users/OA/Creation/.goproxy,https://proxy.golang.org,direct
export PYIOS_SUPPORT_TGZ="$HOME/Library/Caches/link-ios-build/Python-3.13-iOS-support.b19.tar.gz"
export PYTHON313_BIN="$P"
T=$(mktemp -d /tmp/linkperf.XXXXXXXX)
test -d "$T" && test ! -L "$T"
mkdir -p "$T/src.noindex" "$T/mac.noindex"/{perf-report,ffmpeg,pan/bin}
git archive bb56c0c ios app apple pan android/app/src/main/python android/app/build.gradle.kts requirements.txt constraints.txt | tar -xC "$T/src.noindex"
"$P" -uB perf-report/core.py
"$P" -uB perf-report/session.py
"$P" -uB perf-report/controls.py
"$P" -uB perf-report/chunked.py
mac-ci-turn --build bash perf-report/go.sh
(cd "$T/src.noindex/pan" && mac-ci-turn --build go build -mod=readonly -o "$T/mac.noindex/pan/bin/pan-engine" ./cmd/pan-engine)
"$P" -uB perf-report/engine.py "$T/mac.noindex/pan/bin/pan-engine"
```

[core.py](core.py) generates a silent 640 × 360 H.264 file and serves it from memory. The generic extractor hits an in-process loopback HTTP server with byte ranges. A socket guard rejects other connections. The measurement starts inside `Parser._run`, after any executor wait. The first sample follows `preload`. FastDL uses a urllib transport. The merge uses the app's ffmpeg runner for two copies of that video with stream copy, no audio and faststart. It represents local I/O and mux overhead. Network, dual-track A/V sync, transcode, and long transfers remain outside this test.

[session.py](session.py) times creation and close of a fresh downloader. A temporary in-process mock caches only the default extractor name order, validates the downloader's full key order and discards each session. This isolates the cost of name resolution. Any production implementation needs to account for plugins, configuration, thread safety and runtime changes.

The worker uses `/tmp/ld-perf-*` for HOME, APPDATA and downloads, before importing the app. [fixtures.py](fixtures.py) creates a real SQLite history and synthetic paused video tasks with one format each. [controls.py](controls.py) replays the list membership and completion tests from `app/gui.py` on those objects without importing Qt. It compares the result with building a dictionary and scanning once. [chunked.py](chunked.py) checks the final bytes after each atomic write. Memory uses separate tracemalloc passes. It represents incremental Python allocations during encoding, excluding the input and native buffers.

[go.sh](go.sh) runs only benchmarks in a temporary module copy with the project's existing isolation TestMain. No go.mod or go.sum change is required. [engine.py](engine.py) launches the CLI with disposable directories, an ephemeral random key and paused fixture tasks. It times process creation to the ready event, request to last response byte, JSON decode, and stdin close to exit. Go's benchmark fixture paths are longer than the CLI's. pprof combines microbenchmarks with different iteration counts, so the sample shares describe that workload only.

## Instruments

```bash
xcrun xctrace record --template 'Time Profiler' --time-limit 10s --output "$T/core.trace" --launch -- "$P" -B "$PWD/perf-report/trace.py"
xcrun xctrace export --input "$T/core.trace" --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' > "$T/times.xml"
"$P" perf-report/summarize.py "$T/times.xml"
xcrun xctrace export --input "$T/core.trace" --xpath '/trace-toc/run[@number="1"]/data/table[@schema="potential-hangs"]' > "$T/hangs.xml"
xcrun xctrace record --template Allocations --time-limit 6s --output "$T/alloc.trace" --launch -- "$P" -B "$PWD/perf-report/trace.py"
```

The Time Profiler workload seeds 10k rows and performs 12 save/load cycles. The native stacks complement cProfile. Hangs tracks a 250 ms threshold in this template. The Python target has no UI event loop, so a zero count cannot rule out UI hangs. Allocations could not attach here. Raw traces stay local because they include machine details. The committed summaries exclude device names, paths and IDs.

## Mac GUI in Tart only

```bash
D="$T/mac.noindex"
cp -R "$T/src.noindex/app" "$T/src.noindex/apple" "$D/"
cp perf-report/{fixtures,mac}.py "$D/perf-report/"
cp -R /Users/OA/.local/share/uv/python/cpython-3.13.18-macos-aarch64-none "$D/py"
cp -R /Users/OA/Creation/link/.venv/lib/python3.13/site-packages/ "$D/py/lib/python3.13/site-packages/"
cp -L "$(command -v ffmpeg)" "$D/ffmpeg/"
bash perf-report/mac.sh "$D"
```

[mac.sh](mac.sh) queues a headless, silent, disposable clone of the team base image. Its read-only mount transports a tar archive to preserve symlinks. The guest uses a local copy and a fresh validated directory for every process. [mac.py](mac.py) sets an in-memory test key, disables updates, suppresses the first-run tour, and uses the source entry point. The bundled ffmpeg file satisfies the presence check only. No playback or download runs in the VM. The timer starts immediately before spawning Python. The usable marker requires a Qt exposed window, completion of initial task restoration, and synchronous repaint. Quit starts before calling the normal Quit handler and ends when the process exits. UI wrappers only time calls in this process.

## iOS Simulator

```bash
(cd "$T/src.noindex/ios" && mac-ci-turn --build bash -ec './Scripts/bootstrap.sh && ./Scripts/build_pan.sh')
mac-ci-turn --build bash perf-report/ios.sh "$T/src.noindex/ios"
bash perf-report/run-ios.sh "$T/src.noindex/ios"
```

Use only verified cached framework archives and local package mirrors per the machine download limit. [ios.sh](ios.sh) supplies local cached Nuke 14.0.0 sources in the temporary XcodeGen spec and installs measurement files only into the disposable test targets. [run-ios.sh](run-ios.sh) uses the generated test plan with the isolation flag and runs only the two probes. The simulator is left booted. The generated clip is silent H.264 and the app's UI isolation flag mutes AVPlayer. The app is terminated on exit. Keep the same derived data for test retries. Remove the disposable staging directory when all probes finish.

To reproduce the direct launch and simulator trace samples, pass the booted test phone's UDID from `xcrun simctl list devices booted`. The trace script launches Home five times. The report combines two such sets. The first profile attached during fixture setup and ended before the large Pan event. The committed script targets the second interval, starting after the 1k scroll. It prints the temporary directory for the trace and log. Replace `D` below with that output.

```bash
bash perf-report/ios-trace.sh "$T/src.noindex/ios" "$phone"
xcrun xctrace export --input "$D/ios.trace" --xpath '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]' > "$D/times.xml"
"$P" perf-report/summarize.py "$D/times.xml"
xcrun xctrace export --input "$D/ios.trace" --xpath '/trace-toc/run[@number="1"]/data/table[@schema="potential-hangs"]'
```

The separate Allocations check used `simctl launch` with `-LD_UITEST_ISOLATED`, followed by `xcrun xctrace record --device "$phone" --template Allocations --attach LinkDownloader --time-limit 6s --output "$T/ios-alloc.trace"`. Always terminate the test app with `xcrun simctl terminate "$phone" io.github.klaragraff.linkdownloader` on completion or failure. Only the exported table inventory is available in [the summary](raw/instruments.txt).
