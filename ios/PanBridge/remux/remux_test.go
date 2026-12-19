package remux

import (
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/bluenviron/mediacommon/v2/pkg/formats/fmp4"
	"github.com/bluenviron/mediacommon/v2/pkg/formats/pmp4"
)

func locateSampleTS(t *testing.T) string {
	t.Helper()
	wd, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	dir := wd
	for i := 0; i < 8; i++ {
		cand := filepath.Join(dir, "ios", "spikes", "remux", "samples", "h264_aac.ts")
		if _, err := os.Stat(cand); err == nil {
			return cand
		}
		cand2 := filepath.Join(dir, "spikes", "remux", "samples", "h264_aac.ts")
		if _, err := os.Stat(cand2); err == nil {
			return cand2
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	t.Fatalf("could not locate ios/spikes/remux/samples/h264_aac.ts from %s", wd)
	return ""
}

func trackDurationSeconds(samples []*pmp4.Sample, timeScale uint32) float64 {
	var total uint64
	for _, s := range samples {
		total += uint64(s.Duration)
	}
	return float64(total) / float64(timeScale)
}

func TestRemuxTS_PreservesMixedTracksOrFails(t *testing.T) {
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not installed", tool)
		}
	}
	for _, tc := range []struct {
		name, audio, videoFilter string
		wantError                bool
	}{
		{"unsupported audio", "eac3", "null", true},
		{"no video samples", "aac", "select=0", true},
		{"supported", "aac", "null", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			src, dst := filepath.Join(dir, "in.ts"), filepath.Join(dir, "out.mp4")
			runFFmpeg(t, "-nostdin", "-f", "lavfi", "-i", "color=c=blue:s=192x128:r=25:d=1.2",
				"-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "1.2",
				"-vf", tc.videoFilter, "-c:v", "libx264", "-bf", "0", "-c:a", tc.audio, "-f", "mpegts", src)
			checkTracks := func(path string) {
				t.Helper()
				streams := probeWithFFprobe(t, path).Streams
				if len(streams) != 2 || streams[0].CodecName != "h264" || streams[1].CodecName != tc.audio {
					t.Fatalf("expected H.264 + %s in %s, got %+v", tc.audio, path, streams)
				}
			}
			checkTracks(src)
			err := RemuxTS(src, dst)
			if tc.wantError {
				if err == nil {
					t.Fatal("remux succeeded despite a missing track")
				}
				if _, err := os.Stat(dst); !os.IsNotExist(err) {
					t.Fatalf("expected no output, stat error = %v", err)
				}
				checkTracks(src)
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			checkTracks(dst)
		})
	}
}

func TestRemuxTS_H264AACSample(t *testing.T) {
	inPath := locateSampleTS(t)
	outPath := filepath.Join(t.TempDir(), "out.mp4")

	if err := RemuxTS(inPath, outPath); err != nil {
		t.Fatalf("RemuxTS failed: %v", err)
	}

	if IsFragmentedMP4(outPath) {
		t.Fatalf("expected standard progressive MP4 for small sample, got fMP4")
	}

	f, err := os.Open(outPath)
	if err != nil {
		t.Fatalf("open output mp4: %v", err)
	}
	defer f.Close()

	var pres pmp4.Presentation
	if err := pres.Unmarshal(f); err != nil {
		t.Fatalf("pmp4.Unmarshal failed: %v", err)
	}

	if len(pres.Tracks) != 2 {
		t.Fatalf("expected 2 tracks (video + audio), got %d", len(pres.Tracks))
	}

	var videoDur, audioDur float64
	var sawVideo, sawAudio bool
	for _, tr := range pres.Tracks {
		if len(tr.Samples) == 0 {
			t.Fatalf("track %d has 0 samples", tr.ID)
		}
		dur := trackDurationSeconds(tr.Samples, tr.TimeScale)
		if tr.Codec.IsVideo() {
			sawVideo = true
			videoDur = dur
		} else {
			sawAudio = true
			audioDur = dur
		}
		t.Logf("track id=%d isVideo=%v timescale=%d samples=%d duration=%.3fs",
			tr.ID, tr.Codec.IsVideo(), tr.TimeScale, len(tr.Samples), dur)
	}

	if !sawVideo || !sawAudio {
		t.Fatalf("expected both video and audio tracks (sawVideo=%v sawAudio=%v)", sawVideo, sawAudio)
	}
	if videoDur < 0.5 || audioDur < 0.5 {
		t.Fatalf("unexpected short duration: video=%.3fs audio=%.3fs", videoDur, audioDur)
	}
	if diff := math.Abs(videoDur - audioDur); diff > 0.25 {
		t.Fatalf("audio/video duration mismatch: video=%.3fs audio=%.3fs diff=%.3fs", videoDur, audioDur, diff)
	}
}

func TestRemuxTS_LargeFileFallbackWritesFMP4(t *testing.T) {
	inPath := locateSampleTS(t)
	outPath := filepath.Join(t.TempDir(), "out_fmp4.mp4")

	// Trigger >4 GB fMP4 fallback with a small artificial threshold.
	wroteFMP4, err := remuxTSWithLimit(inPath, outPath, 1024)
	if err != nil {
		t.Fatalf("remuxTSWithLimit failed: %v", err)
	}
	if !wroteFMP4 {
		t.Fatalf("expected fMP4 fallback to activate")
	}
	if !IsFragmentedMP4(outPath) {
		t.Fatalf("expected IsFragmentedMP4=true for fMP4 output")
	}

	f, err := os.Open(outPath)
	if err != nil {
		t.Fatalf("open fmp4: %v", err)
	}
	defer f.Close()

	var init fmp4.Init
	if err := init.Unmarshal(f); err != nil {
		t.Fatalf("fmp4.Init.Unmarshal failed: %v", err)
	}
	if len(init.Tracks) != 2 {
		t.Fatalf("expected 2 tracks in fMP4 init, got %d", len(init.Tracks))
	}
}

func TestRemuxTS_RejectsMissingInput(t *testing.T) {
	outPath := filepath.Join(t.TempDir(), "should_not_exist.mp4")
	if err := RemuxTS(filepath.Join(t.TempDir(), "missing.ts"), outPath); err == nil {
		t.Fatalf("expected error for missing input")
	}
	if _, err := os.Stat(outPath); !os.IsNotExist(err) {
		t.Fatalf("output file should not exist on error")
	}
}
