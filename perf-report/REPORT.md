# Link Downloader performance audit · 19 December 2026

Release `v2.9.2-apple.1` at [bb56c0c](https://github.com/KlaraGraff/link-downloader/tree/bb56c0c). All probes and comparisons live in this directory. [Reproduction steps](REPRODUCE.md) include isolation boundaries and tool versions.

**Start with the desktop lists.** With 10,000 paused tasks and 10,000 history entries, the Mac took **50.5 seconds** to become usable. Searching after expanding history to 750 rows took **35.9 seconds**. The same one-hit query took under a millisecond in isolation. On iOS, a 10,000-row netdisk status event occupied the main thread for **1.85 seconds**. These are deliberately large stress cases. There is evidence for 100× improvements in individual loops, with no basis for a 100× claim across either app.

## How to read these numbers

Apple M5 Pro, 64 GiB, macOS 27.3, Xcode 27.3, Python 3.13.18, Go 1.27.5. This was a shared machine. Component times use medians of raw trials unless stated. A 60 Hz frame allows 16.7 ms. Comparisons are isolated harness experiments. Targets below are estimates that need validation in a product build. Avoid adding savings across different processes, paths or overlapping intervals.

## Ranked opportunities

### 1. Build only the Mac task rows that can be seen

**Measured** · At 10k, [restore](raw/mac.txt) took 48.31 s. The `TaskView` constructors alone used 23.25 s. At 1k those numbers were 1.13 s and 871 ms. The app creates a full card even with Downloads hidden. Switching to that page later took another 4.66 s. Idle RSS rose from 338 MiB to 1,813 MiB.

**Cause and fix** · [gui.py](../app/gui.py) schedules `_restore_tasks` on the first event-loop turn. Each callback constructs and inserts a [TaskView](../app/task_views.py) at index zero. Hidden rows enter `_stale_views` and `_flush_stale` refreshes them all on navigation. Keep task state in the manager, render only a viewport plus a short buffer, and reuse cards keyed by task identity. Preserve offscreen completion, cancellation and keyboard focus. Start with deferring hidden rows, then bound the visible set before enabling it.

**Expected** · Recover 20–23 s of 10k startup construction and target under 500 ms for page entry. Aim to save at least 500 MiB idle, subject to separating task state from widget memory. **L · high risk · needs maple** for view recycling, focus and scroll behaviour. The 9.12 s quit coincides with the app's 9 s forced-exit timer. Verify shutdown durability independently before claiming a quit win.

### 2. Stop rebuilding expanded Mac history

**Measured** · In the 10k stress run, showing 150 → 450 → 750 rows took 2.02 → 10.71 → 26.32 s per action. The next search returned one row but took 35.89 s, including 34.40 s inside `_apply_history`. At 1k the same search took 2.86 s. The [raw UI timings](raw/mac.txt) include both history and paused tasks at the same scale. They do not isolate the cost of hidden task widgets.

**Cause and fix** · [history_page.py](../app/history_page.py) raises the limit by 300, fetches the prefix again, removes every previous widget and separator one at a time and creates a new [HistoryRow](../app/history_rows.py) per result. Even a one-hit search must dismantle the previous 750. The query runs off thread. Keep an ordered ID list and append the next page on stable results. Batch replacements and limit live rows to the viewport. Invalidate on deletes, reordering and filter changes. Preserve the generation check for stale replies and the 200 ms debounce.

**Expected** · Aim for under 1 s on More and under 600 ms on one-hit search after 750, saving 25–35 s in this combined stress case. Recheck with hidden task cards removed first. **L · high risk · needs maple** for changes to list rendering, selection and scroll position.

### 3. Restore paused Mac tasks as one batch

**Measured** · The [in-process timer](raw/mac.txt) attributed 19.46 s of 10k restore to `_check_all_done`, up from 53 ms at 1k. A [headless control](raw/controls.txt) measured membership plus completion scans at 5,573 ms versus 4.20 ms for an index and a single scan on the host. The comparison demonstrates the algorithmic opportunity independently of Qt.

**Cause and fix** · [manager.py](../app/core/manager.py) appends and signals each task. [gui.py](../app/gui.py) scans for membership. [task_events.py](../app/task_events.py) treats each newly seen paused task as a status change and triggers a scan of the growing queue before checking whether a batch completed. Prepopulate status state during restore, validate membership by identity in constant time, then schedule one save and one summary check. Keep ordinary live event semantics.

**Expected** · Cut at least 15 s from this 10k VM restore, with a target below 100 ms for the checks. **M · medium risk** around late updates, notifications and duplicate save scheduling. This is the first implementation candidate because it avoids a UI rewrite.

### 4. Index iOS netdisk rows during status bursts

**Measured** · A single synthetic Pause All event for 1k running tasks used 20.6 ms of main-thread CPU. At 10k it used **1,850 ms**. A [comparison](raw/ios.txt) built an ID dictionary and performed the reverse transition on the same rows in **9.33 ms**. This is a burst stress test with a fake engine. Real batch sizes depend on activity and coalescing.

**Cause and fix** · [LivePanEngine.swift](../ios/Packages/PanKit/Sources/PanKit/Implementation/LivePanEngine.swift) coalesces changed IDs. [TasksViewModel.swift](../ios/LinkDownloader/Features/Tasks/TasksViewModel.swift) handles them on the main actor, calling `rows.first(where:)` per updated ID. With 10k existing rows touched once that is about 50 million comparisons. Build one index per batch or maintain one alongside ordered rows. Update it on removals, retain existing observable objects and preserve source-prefixed IDs.

**Expected** · Target 10–30 ms for merging a 10k event, about 60–185× on this path. The comparison excludes delivery, total-speed reduction and rendering. **M · medium risk** around mixed video and Pan IDs, stale references and removal order.

### 5. Bound the cost of writing desktop task snapshots

**Measured** · At 10k, [cProfile](raw/python.txt) counted 2,280,001 text writer calls in a save. The unprofiled JSON write took 262 ms, versus 1.01 ms for a plain warm byte write. [Encoding 128 records at a time](raw/chunks.txt) produced the same 10,855,560 bytes in 38.6 ms with 0.69 MB of incremental Python allocation peak. A [single write](raw/controls.txt) needed 53.2 MB at peak.

**Cause and fix** · [task_store.py](../app/task_store.py) snapshots synchronously even on the async path. [config.py](../app/config.py) and [fsutil.py](../app/fsutil.py) stream JSON tokens through a wrapped temporary file. Encode bounded chunks for the tasks array inside the same atomic writer. Preserve write guards, crash recovery, generation ordering, redaction, retries and replacement. Avoid a global change to unrelated JSON formats.

**Expected** · Save roughly 220 ms per 10k write. A synchronous 300 ms save could approach 70–100 ms with a cached snapshot. The 32 ms caller snapshot remains. **S · medium risk** because resumability depends on complete, compatible files.

### 6. Read the iOS recovery store once

**Measured** · After loading 10k records, resetting interrupted tasks with zero changes took 91.1 ms and fetching the records again took 92.9 ms (separate medians). At 1k these took 9.4 and 11.0 ms. [Raw store results](raw/ios.txt).

**Cause and fix** · [LiveDownloadQueue.recoverAfterLaunch](../ios/Packages/CoreKit/Sources/CoreKit/Queue/LiveDownloadQueue.swift) calls reset then fetch. [GRDBDownloadStore](../ios/Packages/CoreKit/Sources/CoreKit/Queue/GRDBDownloadStore.swift) runs the same ordered full-table read and converts every row in both methods. Return an ordered recovered snapshot from one transaction, preserving existing callers' changed-row contract. No schema change is required.

**Expected** · Save 70–95 ms at 10k on the background path before queue and Pan readiness. **M · medium risk** around interrupted downloads, saved output and background handoff. The initial home frame is independent of this work.

### 7. Apply sparse iOS progress updates by ID

**Measured** · With one active row at 10k, the median main-thread CPU per tick was 0.659 ms checking active count plus 1.372 ms applying the dirty snapshot. The [lookup-only control](raw/ios.txt) took 0.026 ms and omitted aggregate work. Both scales delivered nine ticks in about 2.4 s. The current throttle works.

**Cause and fix** · [LiveProgressStore.swift](../ios/Packages/CoreKit/Sources/CoreKit/Queue/LiveProgressStore.swift) already returns changed keys. [TasksViewModel.swift](../ios/LinkDownloader/Features/Tasks/TasksViewModel.swift) filters all rows to count active tasks, checks every row for a match and then reduces all rows for speed. Reuse the index from item 4 and maintain active count and speed deltas across status changes. Handle both raw and qualified keys.

**Expected** · Target under 0.25 ms for a single change, saving about 1.8 ms per nonempty tick at 10k. **M · medium risk** of stale totals after pause, completion or deletion. Keep 4 Hz.

### 8. Avoid repeated default extractor selection

**Measured** · [Warm session construction](raw/session.txt) fell from 15.43 to 1.21 ms with a benchmark-only cache of the default extractor order. All 1,755 keys matched. [Warm local parsing](raw/python.txt) took 17.61 ms in a separate run. cProfile points to yt-dlp's `orderedSet_from_options` during registration.

**Cause and fix** · [session.py](../app/core/session.py) creates fresh sessions and [extractors.py](../app/extractors.py) resolves the full default order each time. Prefer a maintained upstream fix or a version-guarded immutable order cache keyed by enabled names. Invalidate on runtime, plugin or option changes. Keep sessions, credentials, headers and extractor instances private to each request.

**Expected** · Save 10–14 ms per warm default parse. Network latency will dominate many real URLs. **M · medium risk** of drift across yt-dlp versions and custom extractors.

## Mac UI measurements

[Raw guest timings and scroll intervals](raw/mac.txt) · [Probe](mac.py)

One macOS 27.2.1 Tart guest ran the release **source** because the installed host app was 2.8.1. First launch means the first GUI process in that guest after staging and fixture preparation. Warm means the median of the following three fresh GUI processes. No cache purge or packaged launch was attempted. The guest was headless, with audio and clipboard disabled. The cold sample includes first-use effects. Both scale runs used the same number of paused tasks and history entries, with one process per size. Other shared work, including simulator testing during the 10k run, can affect absolute times.

| Time or process RSS | First empty | Warm empty | 1k | 10k |
|---|---:|---:|---:|---:|
| Return from window show | 7.63 s | 1.06 s | 0.90 s | 1.94 s |
| Exposed, restored and repainted | 7.90 s | 1.16 s | 2.14 s | 50.50 s |
| Idle 2.5 s later | 315 MiB | 338 MiB | 551 MiB | 1,813 MiB |
| Quit request to process exit | 379 ms | 243 ms | 1.19 s | 9.12 s |

The usable marker is a responsiveness proxy. It includes Python startup and the first event-loop turn but excludes network and account initialization. The timing wrapper counts wall time in row constructors and completion checks, including any GC in those calls. A normal process exit code cannot distinguish orderly cleanup from the [9 s fallback](../app/gui.py). The measurement provides no evidence that recovery data was lost.

| Action or scroll cadence | 1k | 10k |
|---|---:|---:|
| History, first 150 rows | 492 ms | 2,018 ms |
| More, to 450 rows | 2,767 ms | 10,705 ms |
| More, to 750 rows | 6,329 ms | 26,322 ms |
| Search after 750, one hit | 2,864 ms | 35,886 ms |
| Enter Downloads and repaint | 290 ms | 4,658 ms |
| History scroll p95 / max | 17.8 / 18.2 ms | 17.7 / 57.7 ms |
| Tasks scroll p95 / max | 18.6 / 47.7 ms | 20.1 / 1,801 ms |

History opens and searches end on the repaint following the asynchronous result. Downloads has no dedicated task search field. The global search panel queries history, sections and parses. Each scroll drives 100 offsets of 90 px on a precise 16 ms timer with viewport repaint. The 1,801 ms outlier is the **first** callback after opening 10k tasks. Four of 100 task intervals exceeded 25 ms at 10k. The probe measures event-loop intervals. GPU presentation times remain unknown. Only the first 9,000 px were exercised.

## iOS Simulator measurements

[Timings and XCTest results](raw/ios.txt) · [Time Profiler](raw/ios-profile.txt) · [Host probe](PerfHostTests.swift) · [Route probe](PerfFlowTests.swift)

The warm pool initially had no booted phone. An iPhone 18 Pro on iOS 27.2 was booted, warmed and left running. All three targeted probes passed. This is Debug on a simulator with isolated storage, in-memory secrets and fake services. The store probe uses an actual temporary GRDB database. Numbers exclude real accounts, live Python/Pan startup and network throughput.

| Path | 1k | 10k |
|---|---:|---:|
| GRDB reset / subsequent read | 9.4 / 11.0 ms | 91.1 / 92.9 ms |
| Initial task model reload, main CPU | 1.43 ms | 8.50 ms |
| First list layout observed | 305 ms | 175 ms |
| Scroll callback p95 / max | 17 / 17 ms | 17 / 18 ms |
| One active row, count + dirty apply | 0.065 + 0.148 ms | 0.659 + 1.372 ms |
| 220 callbacks supplied, observed ticks | 9 in 2.37 s | 9 in 2.41 s |
| All-row netdisk event, main CPU | 20.64 ms | 1,850.07 ms |
| Indexed reverse transition | 0.98 ms | 9.33 ms |

- **Launch** · Ten direct process launches on the warm simulator reached [RootView.onAppear](../ios/LinkDownloader/App/RootView.swift) in 1,543 ms median (1,407–1,918 ms). The median from didFinishLaunching was 165 ms. Most elapsed time precedes that marker. The logs alone cannot attribute it to specific frameworks or predict device launch time.
- **Navigation** · XCTest measured tap to navigation-bar confirmation at 2.09 s Downloads, 2.09 s History, 1.96 s Netdisk, 1.97 s Telegram and 1.76 s Settings. These are automation upper bounds with event synthesis, idle waits and about 1 s of existence polling per check. Each destination used a fresh isolated launch. The app uses pushed screens and a settings sheet. Home launch to the menu button was 5.00 s median under XCTest. No sub-frame route or transition conclusion follows from these waits.
- **Player** · Direct presentation of the real [MediaPlayerSheet](../ios/LinkDownloader/Features/Library/MediaPlayerSheet.swift) with a muted local silent clip reached `AVPlayerViewController.isReadyForDisplay` in 441 ms first, then 54 and 94 ms, polling at 10 ms. Full relaunch to the player accessibility element took 5.05 s under XCTest. This is a separate endpoint.
- **List** · The real SwiftUI TasksView received synthetic tasks. Layout time ends at the first observation of a collection taller than 12,000 points. First use and order confound the 1k versus 10k results. A 60 Hz display link moved the collection by 44 points per callback. All 120 measured intervals per size were below 25 ms. This covers the first screenfuls with scripted offsets and no live downloads. It does not establish GPU smoothness under network load.
- **Progress** · Main-thread CPU uses `CLOCK_THREAD_CPUTIME_ID` on the main actor, including any intervening work while suspended. The 30 per-size dirty trials target a single active row. Ticker and list probes are separate. The indexed control re-applies a consumed value with an existing lookup table and excludes speed aggregation. It is a lower bound. The Pan event test includes the real observation and merge path, with all tasks active to stress Pause All.
- **Trace check** · A separate 10k burst consumed 1,863 ms main CPU. Of 3,467 resolved samples, 1,861 included `handlePanEvent`, 1,860 included `upsertPanRow`, and 1,746 included `Sequence.first(where:)`. These are overlapping counts. Instruments warned about a table with no known input and exported no potential-hang rows. The app watchdog reported stalls. The CPU timer and resolved call stacks are the basis for ranking. The simulator Allocations trace recorded successfully but exposed no heap table in the [CLI export](raw/instruments.txt).

## Core measurements

| Path | 1,000 | 10,000 | What was timed |
|---|---:|---:|---|
| Desktop history open | 0.093 ms | 0.093 ms | Reopen an existing SQLite database |
| Recent downloads | 0.50 ms | 4.20 ms | Fetch 100, including row mapping |
| Search for one hit | 0.098 ms | 0.776 ms | SQLite query only |
| Read task file | 0.050 ms | 0.449 ms | Warm filesystem read |
| Decode JSON | 4.39 ms | 48.44 ms | Includes read |
| Restore Python task objects | 24.01 ms | 369.17 ms | Includes decode, excludes Qt |
| Snapshot with cached slim info | 2.62 ms | 31.87 ms | Collected on caller before async writing |
| JSON atomic write | 26.10 ms | 262.00 ms | 1.08 and 10.86 MB |
| Synchronous save | 29.03 ms | 300.11 ms | Paused tasks, including snapshot |
| Go queue open | 1.48 ms | 14.27 ms | Read, validate and reconstruct paused tasks |
| Go list / list with JSON | 0.052 / 0.49 ms | 0.50 / 5.12 ms | No pipe transit |
| Go marshal under lock | 0.45 ms | 4.53 ms | Lock held while encoding |
| Go atomic I/O | 4.00 ms | 4.95 ms | Pre-encoded file |
| Go dirty save | 4.17 ms | 10.11 ms | `writeLatest` |

[Python and cProfile](raw/python.txt) · [Time Profiler](raw/instruments.txt) · [Go benchmarks and pprof](raw/go.txt) · [CLI samples](raw/engine.txt)

- Five fresh Python processes took 140.7 ms through exit, including about 36 ms for adapters/core and 67 ms for yt-dlp preload. The first loopback MP4 parsed in 180.7 ms after preload, then 17.6 ms warm (seven trials).
- A 1,454,488-byte silent loopback FastDL transfer took 1.58 ms wall and 1.38 ms process CPU, including the in-process server. Python peak RSS was 75.4 MiB by that point. A two-part stream-copy concat took 40.9 ms wall, 25.6 ms child CPU, 1.84 ms parent CPU and 13.5 MiB standalone ffmpeg peak RSS in the last trial. Python reached 76.5 MiB. The child high-water column in the log also includes earlier subprocesses. This small local workload does not predict internet throughput or long transcoding jobs.
- In the 8,991 resolved native Python samples, GC appeared on 2,127 stacks (23.7%). cProfile attributes 0.245 of 0.738 profiled seconds on load to `TaskFiles.__init__`, including realpath and lock setup. Profile overhead is substantial. Recheck before changing lifecycle or recovery guarantees. Instruments Allocations failed to attach to Python. The memory controls use tracemalloc and process RSS.
- The first empty Go process took 405 ms to ready once. The next four took 9.6–14.4 ms. At 10k the median was 33.9 ms to ready, 10.2 ms to receive a 2.65 MB `listTasks` reply, 12.3 ms for Python decode and 26.7 ms to exit. In [pan/internal/queue/manager.go](../pan/internal/queue/manager.go) the saver already coalesces writes and releases the queue lock for I/O. In the mixed pprof run, `readSaved` accounted for 13.5% cumulative CPU samples and JSON marshal for 17.0%. The observed costs put Go rewrites below the list and recovery work.

## Suggested batch plan

Re-run the affected probe after each small PR. Use identical row counts and report both endpoint latency and the specific component being changed. The line estimates below cover production code. Keep each PR at or below 500 production lines.

| Order | One goal per PR | Estimated lines | Acceptance test |
|---|---|---:|---|
| 1 | Batch desktop restoration and remove repeated queue scans | 150–250 | 10k completion checks below 100 ms, identical paused/failed state, notifications and save order |
| 2 | Index iOS Pan event merges | 100–200 | 10k event below 30 ms, row identity, mixed-source collisions and removals covered |
| 3 | Chunk the desktop tasks array within the atomic writer | 60–140 | Byte parity, bad-file protection, disk-full recovery and concurrent saves |
| 4 | Recover the iOS queue from one transaction | 150–300 | Interrupted, finishing and background records survive restart with the same ordering |
| 5 | Maintain iOS progress aggregates and use the index | 150–250 | 4 Hz ceiling, no stale speed on pause, cancellation or deletion |
| 6 | Separate Mac task state from card lifetime behind an off-by-default flag | 200–350 | Background tasks still finish and report errors with zero mounted cards |
| 7 | **needs maple** · Reuse visible task cards and enable after review | 350–500 | Cold and warm launch, first scroll, keyboard actions, accessibility and graceful quit well before 9 s |
| 8 | **needs maple** · Render history through a bounded list model | 350–500 | Search, selection, focus and context actions remain correct, including stale results |
| 9 | **needs maple** · Append history pages incrementally | 150–300 | No duplicate or missing IDs across deletes and concurrent inserts, stable scroll position |
| 10 | Guard default extractor-order reuse or adopt the upstream equivalent | 100–200 | Fresh isolated sessions, identical key order, plugin changes, runtime upgrades and custom options |

Start with PRs 1 and 2. Re-baseline the combined Mac stress case after PRs 1 and 7 before committing to the history targets. Validate on signed release builds and a physical iPhone before setting product-wide speed expectations.
