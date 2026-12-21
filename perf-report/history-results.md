# macOS History regression probe

Both views loaded the same first 150 records from a 10,000-record database. Each cell gives the median (minimum–maximum) of five runs per view.

| Measure | Legacy (flag 0) | Bounded (flag 1) |
| --- | ---: | ---: |
| First open (ms) | 1486.21 (1052.44–2058.51) | 793.66 (411.10–1679.60) |
| Search (ms) | 1968.32 (1049.80–2711.56) | 363.73 (224.57–517.88) |
| RSS before scrolling (MiB) | 250.36 (250.28–250.55) | 210.92 (191.23–220.94) |
| Timer ticks/s | 61.33 (49.22–62.45) | 50.52 (23.04–62.39) |
| Intervals over 33.33 ms out of 120 | 1 (0–9) | 11 (0–22) |
| Longest interval (ms) | 45.87 (21.16–110.51) | 120.82 (19.65–1115.76) |

The bounded view had lower median open time, search time and RSS in this guest. Its scroll timer also stalled more often, with a worst interval of 1.12 seconds. The wide ranges and overlapping open times make a general speedup claim unreliable. VM scheduling, background work and cache warming can affect these small samples.

**Use this as a first-page regression check only.** It excludes paging and full traversal of the 10,000 records. It cannot establish feature parity or predict interactive scrolling on a physical Mac.

## Reproduce

Run [history_probe.py](history_probe.py) from the repository root inside a macOS VM with the app’s Python dependencies, ffmpeg in `ffmpeg/` and pan-engine in `pan/bin/`.

```sh
PYTHONPATH=. QT_QPA_PLATFORM=offscreen python -Bu perf-report/history_probe.py --compare
```

The command prints ten JSON samples followed by per-flag summaries. Each pair reverses the preceding pair’s order, starting with `LD_BOUNDED_HISTORY=0` then `1`. Each sample uses a fresh process and temporary SQLite database. The runs shared one Tart guest (macOS 27.2.1, arm64, 6 vCPUs, 8 GiB RAM, Python 3.13.18, PySide6 6.12.0) on the app sources from `8b5715f`. No screen recording ran during measurement.

- First open starts at navigation to History, excluding app startup. Search starts when setting `fixture 09999` and includes debounce. Both end after the expected result appears and the viewport repaint returns.
- The probe checks the ordered first 150 keys on open, after clearing the single search result and after scrolling. It leaves “Show more” untouched and disconnects the bounded scrollbar’s automatic page request in the probe process. It samples process RSS after clearing search.
- Both scrollbars advance to the end of the loaded page in 120 proportional steps with synchronous repaints. The 16 ms Qt timer measures event-loop intervals, including repaint work. Its nominal ceiling is 62.5 ticks/s. These offscreen intervals cannot establish displayed frame rates.

## Earlier recordings

- [Before, flag unset](recordings/history-before.mp4)
- [After, flag set to 1](recordings/history-after.mp4)

These earlier, unmatched captures show History opening, scrolling to the last record, searching for `fixture 09999`, selecting the result, leaving multi-select and right-clicking the row. The original view suppresses its context menu in multi-select mode. For the before clip the recording driver requested 10,000 rows on entry to avoid repeated “Show more” rebuilds. The after clip uses automatic paging. Both clips cap gaps between captures at two seconds. They illustrate interactions only and contributed no timing samples. Each file contains one H.264 video stream and no audio.
