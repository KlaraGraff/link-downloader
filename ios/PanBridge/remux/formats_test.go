package remux

import (
	"bytes"
	"encoding/binary"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bluenviron/mediacommon/v2/pkg/formats/pmp4"
)

type sample struct {
	size, video, audio string // audio "" = no sound
	args               []string
}

func encodeTS(t *testing.T, s sample) []byte {
	t.Helper()
	path := filepath.Join(t.TempDir(), "part.ts")
	args := []string{"-nostdin", "-f", "lavfi", "-i", "testsrc=s=" + s.size + ":r=25:d=3"}
	if s.audio != "" {
		args = append(args, "-f", "lavfi", "-i", "sine=440:r=48000:d=3", "-c:a", s.audio)
	}
	args = append(args, "-c:v", s.video, "-preset", "veryfast", "-bf", "3", "-pix_fmt", "yuv420p")
	if s.video == "libx265" {
		args = append(args, "-x265-params", "log-level=error")
	}
	runFFmpeg(t, append(append(args, s.args...), "-f", "mpegts", path)...)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// pictures decodes a whole file and returns one checksum per picture in display order.
func pictures(t *testing.T, path string) []string {
	t.Helper()
	var stderr bytes.Buffer
	cmd := exec.Command("ffmpeg", "-nostdin", "-v", "error", "-i", path, "-map", "0:v", "-fps_mode", "passthrough", "-enc_time_base", "1:90000", "-f", "framemd5", "-")
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil || (stderr.Len() > 0 && strings.HasSuffix(path, ".mp4")) {
		t.Fatalf("decode %s: %v %s", path, err, stderr.String())
	}
	var sums []string
	for _, line := range strings.Split(string(out), "\n") {
		if line != "" && line[0] != '#' {
			sums = append(sums, line[strings.LastIndex(line, " ")+1:])
		}
	}
	return sums
}

// checkRemux converts parts joined into one file. With keep set, the TS must be kept. Otherwise the MP4
// must hold every picture of every part in order, and sound of the same length.
func checkRemux(t *testing.T, keep bool, tracks int, parts ...[]byte) {
	t.Helper()
	dir := t.TempDir()
	src, dst := filepath.Join(dir, "in.ts"), filepath.Join(dir, "out.mp4")
	if err := os.WriteFile(src, bytes.Join(parts, nil), 0o644); err != nil {
		t.Fatal(err)
	}
	err := RemuxTS(src, dst)
	if keep {
		if err == nil {
			t.Fatal("remux reported success for a stream that the MP4 cannot hold completely")
		}
		if left, _ := filepath.Glob(filepath.Join(dir, "*")); len(left) != 1 {
			t.Fatalf("files left behind: %v", left)
		}
		return
	}
	if err != nil {
		t.Fatal(err)
	}
	var want []string
	for _, p := range parts {
		one := filepath.Join(dir, "one.ts")
		if err := os.WriteFile(one, p, 0o644); err != nil {
			t.Fatal(err)
		}
		want = append(want, pictures(t, one)...)
	}
	if got := pictures(t, dst); strings.Join(got, " ") != strings.Join(want, " ") {
		t.Errorf("the MP4 shows other pictures than the source (%d, want %d)", len(got), len(want))
	}
	if out, err := exec.Command("ffmpeg", "-nostdin", "-v", "error", "-i", dst, "-fps_mode", "passthrough", "-enc_time_base", "1:90000", "-f", "null", "-").CombinedOutput(); err != nil || len(out) > 0 {
		t.Errorf("decode: %v %s", err, out)
	}
	f, err := os.Open(dst)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var pres pmp4.Presentation
	if err := pres.Unmarshal(f); err != nil {
		t.Fatal(err)
	}
	if len(pres.Tracks) != tracks {
		t.Errorf("%d tracks, want %d", len(pres.Tracks), tracks)
	}
	for _, tr := range pres.Tracks {
		if d, want := trackDurationSeconds(tr.Samples, tr.TimeScale), 3*float64(len(parts)); math.Abs(d-want) > 0.25 {
			t.Errorf("track %d lasts %.3f s, want %.0f s", tr.ID, d, want)
		}
	}
}

func needFFmpeg(t *testing.T) {
	t.Helper()
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not installed", tool)
		}
	}
}

func TestRemuxTS_JoinedStreams(t *testing.T) {
	needFFmpeg(t)
	goOn := []string{"-output_ts_offset", "3.08"} // the clock goes on, without an overlap
	for _, video := range []string{"libx264", "libx265"} {
		for _, tc := range []struct {
			name          string
			first, second sample
			keep          bool
		}{
			{"same format", sample{audio: "aac"}, sample{audio: "aac", args: goOn}, false},
			{"same format, no sound", sample{}, sample{args: goOn}, false},
			{"same format, MP3", sample{audio: "libmp3lame"}, sample{audio: "libmp3lame", args: goOn}, false},
			{"same format, AC-3", sample{audio: "ac3"}, sample{audio: "ac3", args: goOn}, false},
			{"other picture size", sample{audio: "aac"}, sample{audio: "aac", size: "320x240"}, true},
			{"other picture size, no sound", sample{}, sample{size: "320x240"}, true},
			{"other sample rate", sample{audio: "aac"}, sample{audio: "aac", args: []string{"-ar", "44100"}}, true},
			{"other channels", sample{audio: "aac"}, sample{audio: "aac", args: []string{"-ac", "2"}}, true},
			{"other MP3 sample rate", sample{audio: "libmp3lame"}, sample{audio: "libmp3lame", args: []string{"-ar", "44100"}}, true},
			{"other AC-3 channels", sample{audio: "ac3"}, sample{audio: "ac3", args: []string{"-ac", "2"}}, true},
			{"other sound codec", sample{audio: "aac"}, sample{audio: "libmp3lame"}, true},
			{"sound appears later", sample{}, sample{audio: "aac"}, true},
			{"other PIDs", sample{audio: "aac"}, sample{audio: "aac", args: []string{"-mpegts_start_pid", "0x200"}}, true},
		} {
			t.Run(video+"/"+tc.name, func(t *testing.T) {
				t.Parallel()
				tracks := 1
				if tc.first.audio != "" {
					tracks = 2
				}
				var parts [][]byte
				for _, s := range []sample{tc.first, tc.second} {
					s.video = video
					if s.size == "" {
						s.size = "192x128"
					}
					parts = append(parts, encodeTS(t, s))
				}
				checkRemux(t, tc.keep, tracks, parts...)
			})
		}
	}
	t.Run("H.264 then H.265", func(t *testing.T) {
		checkRemux(t, true, 0, encodeTS(t, sample{size: "192x128", video: "libx264"}), encodeTS(t, sample{size: "192x128", video: "libx265"}))
	})
}

// withDataStream adds a stream to every program map that ffmpeg wrote (PID 0x1000), and some packets of it.
func withDataStream(t *testing.T, ts []byte, kind byte, payload []byte) []byte {
	t.Helper()
	const pid = 0x102
	var out []byte
	for ; len(ts) >= tsPacketSize; ts = ts[tsPacketSize:] {
		p := append([]byte(nil), ts[:tsPacketSize]...)
		if uint16(p[1]&0x1f)<<8|uint16(p[2]) != 0x1000 {
			out = append(out, p...)
			continue
		}
		size := int(p[6]&0x0f)<<8 | int(p[7])
		section := append([]byte(nil), p[5:5+3+size-4]...)
		section = append(section, kind, 0xe0|pid>>8, pid&0xff, 0xf0, 0)
		section[2] = byte(len(section) + 1)
		n := copy(p[5:], binary.BigEndian.AppendUint32(section, crc32MPEG(section)))
		copy(p[5+n:], bytes.Repeat([]byte{0xff}, tsPacketSize))
		data := append([]byte{0x47, 0x40 | pid>>8, pid & 0xff, 0x10 | byte(len(out)/tsPacketSize)&0x0f}, payload...)
		out = append(append(out, p...), append(data, bytes.Repeat([]byte{0xff}, tsPacketSize-len(data))...)...)
	}
	return out
}

func TestRemuxTS_DataStreams(t *testing.T) {
	needFFmpeg(t)
	part := encodeTS(t, sample{size: "192x128", video: "libx264", audio: "aac"})
	later := encodeTS(t, sample{size: "192x128", video: "libx264", audio: "aac", args: []string{"-output_ts_offset", "3.08"}})
	id3 := []byte("\x00\x00\x01\xbd\x00\x12\x84\x80\x05\x21\x00\x07\xd8\x61ID3\x04\x00\x00\x00\x00\x00\x00")
	scte35 := []byte("\x00\xfc\x30\x11\x00\x00\x00\x00\x00\x00\x00\xff\xf0\x00\x00\x00\x00\x7a\x4f\xbf\xff")
	checkRemux(t, false, 2, withDataStream(t, part, 0x15, id3))
	checkRemux(t, false, 2, withDataStream(t, part, 0x86, scte35))
	checkRemux(t, false, 2, part, withDataStream(t, later, 0x15, id3)) // only in the second part
	checkRemux(t, true, 0, withDataStream(t, part, 0x06, id3))         // could be sound
}

func TestRemuxTS_LostPackets(t *testing.T) {
	needFFmpeg(t)
	part := encodeTS(t, sample{size: "192x128", video: "libx264", audio: "aac", args: []string{"-pes_payload_size", "0"}})
	damaged := append([]byte(nil), part...)
	for i := 0; i < len(damaged); i += tsPacketSize {
		if p := damaged[i : i+tsPacketSize]; i > len(damaged)/2 && p[1] == 0x41 && p[2] == 0x01 {
			pes := bytes.Index(p, []byte{0, 0, 1})
			p[pes+9+int(p[pes+8])] = 0 // no AAC frame starts here any more
		}
	}
	checkRemux(t, true, 0, damaged)
	checkRemux(t, false, 2, part)
}
