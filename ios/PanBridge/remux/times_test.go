package remux

import (
	"bytes"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bluenviron/mediacommon/v2/pkg/formats/pmp4"
)

// joined converts parts of 75 pictures with sound and returns the decoding times of each track in seconds.
func joined(t *testing.T, parts ...[]byte) (path string, video, sound []float64) {
	t.Helper()
	dir := t.TempDir()
	src, path := filepath.Join(dir, "in.ts"), filepath.Join(dir, "out.mp4")
	if err := os.WriteFile(src, bytes.Join(parts, nil), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := RemuxTS(src, path); err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var pres pmp4.Presentation
	if err := pres.Unmarshal(f); err != nil {
		t.Fatal(err)
	}
	for _, tr := range pres.Tracks {
		at := int64(tr.TimeOffset)
		var times []float64
		for _, s := range tr.Samples {
			times = append(times, float64(at)/float64(tr.TimeScale))
			at += int64(s.Duration)
		}
		if tr.Codec.IsVideo() {
			video = times
		} else {
			sound = times
		}
	}
	return path, video, sound
}

// soundFirst moves the first sound packets of a part in front of its first picture, as some packagers do.
// With again set, the program tables come once more before the first picture.
func soundFirst(ts []byte, again bool) []byte {
	var head, sound, rest []byte
	starts := 0
	for i := 0; i < len(ts); i += tsPacketSize {
		p := ts[i : i+tsPacketSize]
		pid := int(p[1]&0x1f)<<8 | int(p[2])
		if pid == 0x101 && p[1]&0x40 != 0 {
			starts++
		}
		switch {
		case i < 3*tsPacketSize && pid != 0x100 && pid != 0x101:
			head = append(head, p...)
		case pid == 0x101 && starts == 1:
			sound = append(sound, p...)
		default:
			rest = append(rest, p...)
		}
	}
	head, sound = head[:len(head):len(head)], sound[:len(sound):len(sound)]
	if again {
		sound = append(sound, head...)
	}
	return append(append(head, sound...), rest...)
}

func partAt(t *testing.T, seconds float64) []byte {
	return encodeTS(t, sample{video: "libx264", audio: "aac", args: []string{"-output_ts_offset", fmt.Sprint(seconds)}})
}

func withoutSound(ts []byte) []byte {
	var out []byte
	for i := 0; i < len(ts); i += tsPacketSize {
		if p := ts[i : i+tsPacketSize]; p[1]&0x1f != 1 || p[2] != 1 {
			out = append(out, p...)
		}
	}
	return out
}

// Parts whose clock starts again, jumps or overlaps: the TS is kept, unless all pictures come out in
// order and the sound stays in step.
func TestRemuxTS_JoinedClocks(t *testing.T) {
	for _, tc := range []struct {
		name  string
		step  float64 // from the start of one part to the next
		early bool    // sound before the first picture
		keep  bool
	}{
		{"starts again", 0, false, true}, {"starts again, sound first", 0, true, true},
		{"jumps ahead", 500, false, true}, {"half the clock range", 47723, false, true},
		{"overlap of 1 s", 2, false, true}, {"overlap of 0.6 s", 2.4, true, true},
		{"overlap of 0.3 s", 2.7, false, true}, {"overlap of 0.3 s, sound first", 2.7, true, true},
		{"overlap of 0.12 s", 2.88, false, true}, {"overlap of 1 picture", 2.96, false, true}, {"overlap of 5 ms", 2.995, false, true},
		{"goes on", 3.08, false, false}, {"goes on, sound first", 3.08, true, false}, {"short pause", 5, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var parts [][]byte
			for i := range 3 {
				parts = append(parts, partAt(t, float64(i)*tc.step))
				if tc.early {
					parts[i] = soundFirst(parts[i], i%2 == 0)
				}
			}
			if tc.keep {
				checkRemux(t, true, 0, parts...)
				return
			}
			path, video, sound := joined(t, parts...)
			one, videoOne, soundOne := joined(t, parts[0])
			if got, want := pictures(t, path), strings.Repeat(strings.Join(pictures(t, one), " ")+" ", 3); strings.Join(got, " ")+" " != want {
				t.Errorf("wrong pictures or order (%d)", len(got))
			}
			end, endOne := video[len(video)-1]-sound[len(sound)-1], videoOne[len(videoOne)-1]-soundOne[len(soundOne)-1]
			if d := end - endOne; math.Abs(d) > 0.1 || len(sound) != 3*len(soundOne) {
				t.Errorf("sound is off by %.3f s, %d frames", d, len(sound))
			}
		})
	}
}

// shortPictures leaves out the second half of the pictures, so the sound goes on alone.
func shortPictures(ts []byte) []byte {
	var out []byte
	starts := 0
	for i := 0; i < len(ts); i += tsPacketSize {
		p := ts[i : i+tsPacketSize]
		video := p[1]&0x1f == 1 && p[2] == 0
		if video && p[1]&0x40 != 0 {
			starts++
		}
		if !video || starts <= 37 {
			out = append(out, p...)
		}
	}
	return out
}

func soundOnly(t *testing.T, seconds float64) []byte {
	return encodeTS(t, sample{video: "libx264", audio: "aac", args: []string{"-vn", "-output_ts_offset", fmt.Sprint(seconds)}})
}

// Sound and pictures that stop at different places do not hide a jump, nor does a later part that fills it.
func TestRemuxTS_JumpWithUnevenEnds(t *testing.T) {
	first, second := shortPictures(partAt(t, 0)), partAt(t, 500)
	for i, parts := range [][][]byte{
		{first, second},
		{first, withoutSound(second)},
		{first, withoutSound(second), partAt(t, 503.08)},
		{withoutSound(partAt(t, 0)), second},
		{soundOnly(t, 0), soundOnly(t, 8), soundOnly(t, 24), soundOnly(t, 0), soundOnly(t, 12)},
	} {
		src := filepath.Join(t.TempDir(), "in.ts")
		if err := os.WriteFile(src, bytes.Join(parts, nil), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := RemuxTS(src, src+".mp4"); !errors.Is(err, errClock) {
			t.Errorf("case %d: %v", i, err)
		}
	}
}

// earlier moves all times back on the 33-bit clock.
func earlier(ts []byte, by int64) []byte {
	ts = append([]byte(nil), ts...)
	for i := 0; i < len(ts); i += tsPacketSize {
		p := ts[i : i+tsPacketSize]
		pes := bytes.Index(p, []byte{0, 0, 1})
		if p[1]&0x40 == 0 || p[1]&0x1f != 1 || pes < 0 {
			continue
		}
		for at := pes + 9; at < pes+9+int(p[pes+8]); at += 5 {
			b := p[at:]
			v := int64(b[0]&0x0e)<<29 | int64(b[1])<<22 | int64(b[2]&0xfe)<<14 | int64(b[3])<<7 | int64(b[4])>>1
			v = (v - by) & (1<<33 - 1)
			b[0], b[1], b[2], b[3], b[4] = b[0]&0xf1|byte(v>>29)&0x0e, byte(v>>22), byte(v>>14)|1, byte(v>>7), byte(v<<1)|1
		}
	}
	return ts
}

// A long pause in the sound alone is no jump, and sound without pictures may overlap.
func TestRemuxTS_ClocksThatAreFine(t *testing.T) {
	quiet := func(seconds float64) []byte { return withoutSound(partAt(t, seconds)) }
	_, video, sound := joined(t, partAt(t, 0), quiet(3.08), quiet(6.16), quiet(9.24), quiet(12.32), partAt(t, 15.4))
	if v, s := video[len(video)-1], sound[len(sound)-1]; math.Abs(v-18.4) > 0.15 || math.Abs(s-18.4) > 0.15 {
		t.Errorf("pictures end at %.2f s, sound at %.2f s", v, s)
	}
	// The 33-bit clock starts again from zero: between the first times of a picture, between the first
	// sound and the first picture, and in the middle.
	part := partAt(t, 0)
	path, video, sound := joined(t, part)
	want := strings.Join(pictures(t, path), " ")
	for start := int64(126000 - 9000); start < 126000+12000; start += 1500 {
		path, v, s := joined(t, earlier(part, start))
		if strings.Join(pictures(t, path), " ") != want || math.Abs(v[0]-video[0]) > 0.01 || math.Abs(s[0]-sound[0]) > 0.01 {
			t.Errorf("clock %d: wrong order, or pictures start at %.2f s, sound at %.2f s", start, v[0], s[0])
		}
	}
	path, _, _ = joined(t, earlier(part, 126000+90000))
	if strings.Join(pictures(t, path), " ") != want {
		t.Error("wrong order after the clock starts from zero in the middle")
	}
	_, _, one := joined(t, soundOnly(t, 0))
	_, _, sound = joined(t, soundOnly(t, 0), soundOnly(t, 2.7), soundOnly(t, 5.4))
	if len(sound) != 3*len(one) || math.Abs(sound[len(sound)-1]-9) > 0.2 {
		t.Errorf("%d frames up to %.2f s, want %d", len(sound), sound[len(sound)-1], 3*len(one))
	}
}
