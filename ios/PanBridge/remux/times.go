package remux

import (
	"errors"
	"slices"
	"sort"
)

const (
	// A longer hole in all tracks at once is a jump of the clock (the limit ffmpeg uses).
	maxHole90 int64 = 10 * mpegtsClock
	// Sound this late is out of step with the picture.
	maxLate90 int64 = mpegtsClock / 10
)

var errClock = errors.New("remux: the clock of the stream restarts or jumps")

// fileClock makes all tracks read the 33-bit clock from the same place. Otherwise a clock that starts
// again from zero between the first times of two tracks would put them a day apart.
type fileClock struct {
	started bool
	first   int64
}

// clockDiff is the way from b to a on the 33-bit clock.
func clockDiff(a, b int64) int64 {
	return (a - b) << 31 >> 31
}

func (tb *trackBuilder) decodeTime(ts90 int64) int64 {
	if !tb.clock.started {
		tb.clock.started, tb.clock.first = true, ts90
	}
	if !tb.started {
		tb.started, tb.last90 = true, tb.clock.first
	}
	tb.last90 += clockDiff(ts90, tb.last90)
	return tb.last90
}

// sourceTimes are the times of one track as they were read, before finalizeTracks makes them increase.
type sourceTimes struct {
	pts, dts []int64
}

func readTimes(builders []*trackBuilder) []sourceTimes {
	all := make([]sourceTimes, len(builders))
	for i, tb := range builders {
		for _, s := range tb.samples {
			all[i].pts, all[i].dts = append(all[i].pts, s.pts), append(all[i].dts, s.dts)
		}
	}
	return all
}

// checkTimes refuses a stream that would come out with pictures in the wrong order, sound out of step or a
// long freeze. That happens when the parts of a joined stream have their own clocks or overlap.
func checkTimes(tracks []*finalizedTrack, source []sourceTimes) error {
	var all []int64
	for t, track := range tracks {
		to90 := func(ts int64) int64 { return scaleTimestamp(ts, int64(track.timeScale), mpegtsClock) }
		read, video := source[t], track.codec.IsVideo()
		shown := read.pts[0]
		for i, s := range track.samples {
			// Frames of a file with sound only may move: all of them are still played one after another.
			if late := to90(s.pts - read.pts[i]); late > maxLate90 && (video || len(tracks) > 1) {
				return errClock
			}
			// The written times only go up, so a later part with an earlier clock cannot hide the hole.
			all = append(all, to90(s.dts))
			if i == 0 {
				continue
			}
			// All pictures before a key picture are shown before it.
			if video && !s.isNonSyncSample && read.pts[i] <= shown {
				return errClock
			}
			shown = max(shown, read.pts[i])
		}
		if video {
			order := make([]int, len(read.pts))
			for i := range order {
				order[i] = i
			}
			sort.SliceStable(order, func(a, b int) bool { return read.pts[order[a]] < read.pts[order[b]] })
			for i := 1; i < len(order); i++ {
				if track.samples[order[i]].pts <= track.samples[order[i-1]].pts {
					return errClock
				}
			}
		}
	}
	slices.Sort(all)
	for i := 1; i < len(all); i++ {
		if all[i]-all[i-1] > maxHole90 {
			return errClock
		}
	}
	return nil
}

// startTogether reports whether the tracks of two files begin at about the same time. If not, the files have
// clocks of their own and cannot be lined up.
func startTogether(tracks []*finalizedTrack) bool {
	for _, track := range tracks {
		if scaleTimestamp(int64(track.timeOffset), int64(track.timeScale), mpegtsClock) > maxHole90 {
			return false
		}
	}
	return true
}
