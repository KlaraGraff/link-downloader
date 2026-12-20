# macOS History with 10,000 entries

Enabling `LD_BOUNDED_HISTORY` reduced first open from 740 to 172 ms and search from 429 to 225 ms in this run. Both runs reached the probe’s 16 ms timer limit with no frames over 33 ms.

| Flag | First open (ms) | Search (ms) | Scroll FPS | Frames >33 ms | Worst frame (ms) | Idle RSS (MiB) | Rows loaded at end |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 740.36 | 428.81 | 62.36 | 0/120 | 20.36 | 306.44 | 150 |
| On | 172.45 | 224.99 | 62.37 | 0/120 | 23.34 | 276.73 | 3,600 |

## Method

Ran [history_probe.py](history_probe.py) at `5abf6fb` in one Tart guest running macOS 27.2.1 on arm64 with 6 vCPUs, 8 GiB RAM, Python 3.13.18 and PySide6 6.12.0. Each case used a fresh GUI process and temporary SQLite database with 10,000 synthetic video parse records. The guest used ffmpeg and pan-engine from the packaged build at `810fb75`. The probe ran once per flag value, 0 then 1, without recording. Cache warming and VM load can affect individual samples.

The probe searches for `fixture 09999`, clears the search, samples RSS and advances the scrollbar for 120 timer ticks. It measures tick intervals, including repaint work. The original view needs an explicit “Show more” click, while the bounded view loads more rows automatically. The two runs therefore cover different numbers of rows. The timings do not measure a full traversal.

## Recordings

- [Before, flag unset](recordings/history-before.mp4)
- [After, flag set to 1](recordings/history-after.mp4)

Separate Qt window and popup captures show History opening, scrolling to the last record, searching for `fixture 09999`, selecting the result, leaving multi-select and right-clicking the row. The original view suppresses its context menu in multi-select mode. For the before clip the recording driver requested 10,000 rows on entry to avoid repeated “Show more” rebuilds. The after clip uses automatic paging. Both clips cap gaps between captures at two seconds, so use the table for timings. Each file contains one H.264 video stream and no audio.
