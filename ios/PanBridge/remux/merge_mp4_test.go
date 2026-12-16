package remux

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/Eyevinn/mp4ff/hevc"
	"github.com/Eyevinn/mp4ff/mp4"
)

type progressRecorder struct {
	fractions []float64
	cancelAt  int // cancel when len(fractions) reaches this 1-based count; 0 = never cancel
}

func (p *progressRecorder) OnProgress(fraction float64) bool {
	p.fractions = append(p.fractions, fraction)
	if p.cancelAt > 0 && len(p.fractions) >= p.cancelAt {
		return false
	}
	return true
}

// buildSyntheticFMP4 creates a valid fragmented MP4 using mp4ff for deterministic unit tests.
type synthTrackOpts struct {
	isVideo         bool
	sampleEntryName string // "avc1", "hev1", "hvc1", "dvhe", "av01", "mp4a"
	completeHvcC    bool
	doviProfile     byte // >0 adds DoViConfigurationBox (e.g. 5 -> dvcC, 8 -> dvvC)
	hdr10Colr       bool
	rot90           bool
	timescale       uint32
	movieTimescale  uint32
	tfdtOrigin      uint64
	elstEntries     []mp4.ElstEntry
	numFragments    int
	samplesPerFrag  int
	sampleDur       uint32
	sampleSize      int
	cttsPattern     []int32 // optional per-sample CTS offsets (may contain negative values)
	payloadFillByte byte
}

func buildSyntheticFMP4(t *testing.T, path string, opts synthTrackOpts) {
	t.Helper()
	if opts.movieTimescale == 0 {
		opts.movieTimescale = 1000
	}
	if opts.timescale == 0 {
		if opts.isVideo {
			opts.timescale = 30000
		} else {
			opts.timescale = 48000
		}
	}
	if opts.sampleDur == 0 {
		if opts.isVideo {
			opts.sampleDur = 1000
		} else {
			opts.sampleDur = 1024
		}
	}
	if opts.sampleSize == 0 {
		opts.sampleSize = 512
	}

	initSeg := mp4.CreateEmptyInit()
	initSeg.Moov.Mvhd.Timescale = opts.movieTimescale
	trackType := "audio"
	if opts.isVideo {
		trackType = "video"
	}
	initSeg.AddEmptyTrack(opts.timescale, trackType, "und")
	trak := initSeg.Moov.Trak

	if opts.rot90 {
		// 90-degree clockwise rotation matrix (16.16 fixed point)
		trak.Tkhd.Matrix = [9]int32{0, 0x00010000, 0, -0x00010000, 0, 0, 0, 0, 0x40000000}
	}
	if len(opts.elstEntries) > 0 {
		elst := &mp4.ElstBox{Entries: opts.elstEntries}
		edts := &mp4.EdtsBox{}
		edts.Elst = append(edts.Elst, elst)
		edts.AddChild(elst)
		trak.AddChild(edts)
	}

	stsd := trak.Mdia.Minf.Stbl.Stsd
	if opts.isVideo {
		entryName := opts.sampleEntryName
		if entryName == "" {
			entryName = "avc1"
		}
		var codecBox mp4.Box
		switch entryName {
		case "hev1", "hvc1", "dvhe", "dvh1":
			hvcc := &mp4.HvcCBox{
				DecConfRec: hevc.DecConfRec{
					ConfigurationVersion: 1,
					GeneralProfileIDC:    2,
					GeneralLevelIDC:      120,
					ChromaFormatIDC:      1,
					LengthSizeMinusOne:   3,
				},
			}
			if opts.completeHvcC {
				hvcc.NaluArrays = []hevc.NaluArray{
					hevc.NewNaluArray(true, hevc.NALU_VPS, [][]byte{{0x40, 0x01, 0x0c, 0x01}}),
					hevc.NewNaluArray(true, hevc.NALU_SPS, [][]byte{{0x42, 0x01, 0x01, 0x01}}),
					hevc.NewNaluArray(true, hevc.NALU_PPS, [][]byte{{0x44, 0x01, 0xc0, 0x73}}),
				}
			}
			codecBox = hvcc
		default:
			codecBox = &mp4.AvcCBox{}
		}
		vse := mp4.CreateVisualSampleEntryBox(entryName, 1280, 720, codecBox)
		if opts.doviProfile > 0 {
			compatID := byte(0)
			if opts.doviProfile == 8 {
				compatID = 1
			}
			vse.AddChild(mp4.CreateDoViConfigurationBox(1, 0, opts.doviProfile, 6, true, false, true, compatID))
		}
		if opts.hdr10Colr {
			vse.AddChild(&mp4.ColrBox{
				ColorType:               mp4.ColorTypeOnScreenColors,
				ColorPrimaries:          9,  // BT.2020
				TransferCharacteristics: 16, // SMPTE ST 2084 (PQ)
				MatrixCoefficients:      9,  // BT.2020 NCL
				FullRangeFlag:           false,
			})
		}
		stsd.AddChild(vse)
	} else {
		esds := mp4.CreateEsdsBox([]byte{0x11, 0x90}) // AAC-LC 48kHz stereo
		ase := mp4.CreateAudioSampleEntryBox("mp4a", 2, 16, uint16(opts.timescale), esds)
		stsd.AddChild(ase)
	}

	outFile, err := os.Create(path)
	if err != nil {
		t.Fatalf("create synthetic fmp4: %v", err)
	}
	defer outFile.Close()

	if err := initSeg.Encode(outFile); err != nil {
		t.Fatalf("encode init segment: %v", err)
	}

	payload := bytes.Repeat([]byte{opts.payloadFillByte}, opts.sampleSize)
	baseDts := opts.tfdtOrigin
	for fragIdx := 0; fragIdx < opts.numFragments; fragIdx++ {
		frag, err := mp4.CreateFragment(uint32(fragIdx+1), 1)
		if err != nil {
			t.Fatalf("create fragment: %v", err)
		}
		for sIdx := 0; sIdx < opts.samplesPerFrag; sIdx++ {
			flags := mp4.SyncSampleFlags
			if opts.isVideo && sIdx > 0 {
				flags = mp4.NonSyncSampleFlags
			}
			var cts int32
			if len(opts.cttsPattern) > 0 {
				cts = opts.cttsPattern[(fragIdx*opts.samplesPerFrag+sIdx)%len(opts.cttsPattern)]
			}
			frag.AddFullSample(mp4.FullSample{
				Sample: mp4.Sample{
					Flags:                 flags,
					Dur:                   opts.sampleDur,
					Size:                  uint32(len(payload)),
					CompositionTimeOffset: cts,
				},
				DecodeTime: baseDts,
				Data:       payload,
			})
			baseDts += uint64(opts.sampleDur)
		}
		if err := frag.Encode(outFile); err != nil {
			t.Fatalf("encode fragment %d: %v", fragIdx, err)
		}
	}
}

func decodeMergedOutput(t *testing.T, path string) *mp4.File {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatalf("open merged output: %v", err)
	}
	defer f.Close()
	parsed, err := mp4.DecodeFile(f, mp4.WithDecodeMode(mp4.DecModeLazyMdat))
	if err != nil {
		t.Fatalf("decode merged output: %v", err)
	}
	return parsed
}

func TestMergeMP4_MetadataPreservationAndHEV1Normalization(t *testing.T) {
	dir := t.TempDir()
	videoPath := filepath.Join(dir, "video_hev1_dovi_hdr.m4s")
	audioPath := filepath.Join(dir, "audio_aac.m4s")
	outPath := filepath.Join(dir, "merged.mp4")

	// Video: hev1 + complete hvcC + Dolby Vision Profile 8 (dvvC) + HDR10 colr + 90-deg rotation + negative ctts v1 + elst
	buildSyntheticFMP4(t, videoPath, synthTrackOpts{
		isVideo:         true,
		sampleEntryName: "hev1",
		completeHvcC:    true,
		doviProfile:     8,
		hdr10Colr:       true,
		rot90:           true,
		timescale:       30000,
		movieTimescale:  1000,
		tfdtOrigin:      0,
		elstEntries: []mp4.ElstEntry{
			{SegmentDuration: 0, MediaTime: 2000, MediaRateInteger: 1},
		},
		numFragments:    4,
		samplesPerFrag:  30,
		sampleDur:       1000,
		sampleSize:      1024,
		cttsPattern:     []int32{2000, -1000, 1000, 0},
		payloadFillByte: 0xAB,
	})

	// Audio: AAC starting 0.5s later (tfdtOrigin = 24000 @ 48kHz) with different source movie timescale
	buildSyntheticFMP4(t, audioPath, synthTrackOpts{
		isVideo:         false,
		timescale:       48000,
		movieTimescale:  48000,
		tfdtOrigin:      24000, // +500ms offset relative to video
		numFragments:    4,
		samplesPerFrag:  47,
		sampleDur:       1024,
		sampleSize:      256,
		payloadFillByte: 0xCD,
	})

	rec := &progressRecorder{}
	if err := MergeMP4(videoPath, audioPath, outPath, rec); err != nil {
		t.Fatalf("MergeMP4 failed: %v", err)
	}

	if IsFragmentedMP4(outPath) {
		t.Fatalf("merged output must be standard progressive MP4, not fragmented")
	}

	out := decodeMergedOutput(t, outPath)
	if out.Moov == nil || len(out.Moov.Traks) != 2 {
		t.Fatalf("expected moov with 2 tracks, got %v", out.Moov)
	}
	if out.Moov.Mvex != nil {
		t.Fatalf("progressive output must not contain mvex")
	}

	vTrak := out.Moov.Traks[0]
	aTrak := out.Moov.Traks[1]
	if vTrak.Tkhd.TrackID != 1 || aTrak.Tkhd.TrackID != 2 {
		t.Fatalf("unexpected track IDs: video=%d audio=%d", vTrak.Tkhd.TrackID, aTrak.Tkhd.TrackID)
	}

	// Verify hev1 -> hvc1 normalization
	vStbl := vTrak.Mdia.Minf.Stbl
	vse := vStbl.Stsd.HvcX
	if vse == nil || vse.Type() != "hvc1" {
		t.Fatalf("expected hev1 normalized to hvc1, got %v", vse)
	}

	// Verify Dolby Vision dvvC box preserved
	if vse.DoViConfig == nil || vse.DoViConfig.Type() != "dvvC" || vse.DoViConfig.DVProfile != 8 {
		t.Fatalf("Dolby Vision dvvC box not preserved: %+v", vse.DoViConfig)
	}

	// Verify HDR10 colr box preserved
	var foundColr *mp4.ColrBox
	for _, c := range vse.Children {
		if colr, ok := c.(*mp4.ColrBox); ok {
			foundColr = colr
		}
	}
	if foundColr == nil || foundColr.ColorPrimaries != 9 || foundColr.TransferCharacteristics != 16 {
		t.Fatalf("HDR10 colr box not preserved: %+v", foundColr)
	}

	// Verify tkhd 90-deg rotation matrix preserved
	wantMatrix := [9]int32{0, 0x00010000, 0, -0x00010000, 0, 0, 0, 0, 0x40000000}
	if vTrak.Tkhd.Matrix != wantMatrix {
		t.Fatalf("tkhd rotation matrix lost: got %v want %v", vTrak.Tkhd.Matrix, wantMatrix)
	}

	// Verify ctts v1 (negative offsets) preserved
	if vStbl.Ctts == nil || vStbl.Ctts.Version != 1 {
		t.Fatalf("expected ctts version 1 for negative B-frame offsets, got %+v", vStbl.Ctts)
	}
	// Verify co64 used for both tracks (64-bit offsets, >4 GiB capable)
	if vStbl.Co64 == nil || vStbl.Stco != nil || aTrak.Mdia.Minf.Stbl.Co64 == nil || aTrak.Mdia.Minf.Stbl.Stco != nil {
		t.Fatalf("expected co64 (no stco) on both tracks")
	}
	// Verify stss marks the 4 fragment keyframes (1, 31, 61, 91)
	if vStbl.Stss == nil || len(vStbl.Stss.SampleNumber) != 4 || vStbl.Stss.SampleNumber[1] != 31 {
		t.Fatalf("unexpected stss sync samples: %+v", vStbl.Stss)
	}

	// Verify video elst preserved with resolved non-zero segment duration & MediaTime=2000
	if vTrak.Edts == nil || len(vTrak.Edts.Elst) == 0 || len(vTrak.Edts.Elst[0].Entries) != 1 {
		t.Fatalf("video elst lost: %+v", vTrak.Edts)
	}
	ve := vTrak.Edts.Elst[0].Entries[0]
	if ve.MediaTime != 2000 || ve.SegmentDuration == 0 {
		t.Fatalf("unexpected video elst entry: %+v", ve)
	}

	// Verify audio elst carries the 500ms empty alignment edit (MediaTime=-1, SegmentDuration=500)
	if aTrak.Edts == nil || len(aTrak.Edts.Elst) == 0 || len(aTrak.Edts.Elst[0].Entries) < 2 {
		t.Fatalf("expected synthesized audio alignment elst, got %+v", aTrak.Edts)
	}
	ae0 := aTrak.Edts.Elst[0].Entries[0]
	if ae0.MediaTime != -1 || ae0.SegmentDuration != 500 {
		t.Fatalf("unexpected audio empty edit: %+v", ae0)
	}

	// Verify sample payload bytes at co64 offsets match original fill bytes
	rawOut, err := os.Open(outPath)
	if err != nil {
		t.Fatalf("reopen merged: %v", err)
	}
	defer rawOut.Close()
	buf := make([]byte, 16)
	if _, err := rawOut.ReadAt(buf, int64(vStbl.Co64.ChunkOffset[0])); err != nil {
		t.Fatalf("read video chunk 0: %v", err)
	}
	if !bytes.Equal(buf, bytes.Repeat([]byte{0xAB}, 16)) {
		t.Fatalf("video payload corrupted at co64[0]: %x", buf)
	}
	if _, err := rawOut.ReadAt(buf, int64(aTrak.Mdia.Minf.Stbl.Co64.ChunkOffset[0])); err != nil {
		t.Fatalf("read audio chunk 0: %v", err)
	}
	if !bytes.Equal(buf, bytes.Repeat([]byte{0xCD}, 16)) {
		t.Fatalf("audio payload corrupted at co64[0]: %x", buf)
	}

	// Progress must have ended at 1.0
	if len(rec.fractions) == 0 || rec.fractions[len(rec.fractions)-1] != 1.0 {
		t.Fatalf("expected final progress 1.0, got %v", rec.fractions)
	}
}

func TestMergeMP4_IncompleteHEV1StaysHEV1AndDVHEBecomesDVH1(t *testing.T) {
	dir := t.TempDir()
	audioPath := filepath.Join(dir, "a.m4s")
	buildSyntheticFMP4(t, audioPath, synthTrackOpts{
		isVideo: false, numFragments: 1, samplesPerFrag: 10, sampleSize: 128, payloadFillByte: 0x11,
	})

	// Incomplete hvcC (no VPS/SPS/PPS) must NOT be rewritten to hvc1
	incompleteVideo := filepath.Join(dir, "hev1_incomplete.m4s")
	buildSyntheticFMP4(t, incompleteVideo, synthTrackOpts{
		isVideo: true, sampleEntryName: "hev1", completeHvcC: false,
		numFragments: 1, samplesPerFrag: 10, sampleSize: 256, payloadFillByte: 0x22,
	})
	out1 := filepath.Join(dir, "out_incomplete.mp4")
	if err := MergeMP4(incompleteVideo, audioPath, out1, nil); err != nil {
		t.Fatalf("MergeMP4 incomplete hev1 failed: %v", err)
	}
	parsed1 := decodeMergedOutput(t, out1)
	if got := parsed1.Moov.Traks[0].Mdia.Minf.Stbl.Stsd.HvcX.Type(); got != "hev1" {
		t.Fatalf("incomplete hev1 should remain hev1, got %s", got)
	}

	// Dolby Vision Profile 5 (dvhe + complete hvcC + dvcC) normalizes to dvh1
	dvheVideo := filepath.Join(dir, "dvhe_p5.m4s")
	buildSyntheticFMP4(t, dvheVideo, synthTrackOpts{
		isVideo: true, sampleEntryName: "dvhe", completeHvcC: true, doviProfile: 5,
		numFragments: 1, samplesPerFrag: 10, sampleSize: 256, payloadFillByte: 0x33,
	})
	out2 := filepath.Join(dir, "out_dvh1.mp4")
	if err := MergeMP4(dvheVideo, audioPath, out2, nil); err != nil {
		t.Fatalf("MergeMP4 dvhe failed: %v", err)
	}
	parsed2 := decodeMergedOutput(t, out2)
	vse2 := parsed2.Moov.Traks[0].Mdia.Minf.Stbl.Stsd.HvcX
	if vse2.Type() != "dvh1" || vse2.DoViConfig == nil || vse2.DoViConfig.Type() != "dvcC" {
		t.Fatalf("expected dvh1 + dvcC, got type=%s dovi=%+v", vse2.Type(), vse2.DoViConfig)
	}
}

func TestMergeMP4_ProgressAndCancellation(t *testing.T) {
	dir := t.TempDir()
	videoPath := filepath.Join(dir, "large_v.m4s")
	audioPath := filepath.Join(dir, "large_a.m4s")

	// ~36 MB video + ~2 MB audio so 16 MB progress callback fires multiple times
	buildSyntheticFMP4(t, videoPath, synthTrackOpts{
		isVideo: true, numFragments: 18, samplesPerFrag: 2, sampleDur: 15000,
		sampleSize: 1024 * 1024, payloadFillByte: 0x55,
	})
	buildSyntheticFMP4(t, audioPath, synthTrackOpts{
		isVideo: false, numFragments: 18, samplesPerFrag: 4, sampleDur: 12000,
		sampleSize: 32 * 1024, payloadFillByte: 0x66,
	})

	// 1. Complete run: verify monotonic progress with >= 2 intermediate 16 MB callbacks + final 1.0
	fullOut := filepath.Join(dir, "full.mp4")
	rec := &progressRecorder{}
	if err := MergeMP4(videoPath, audioPath, fullOut, rec); err != nil {
		t.Fatalf("MergeMP4 full run failed: %v", err)
	}
	if len(rec.fractions) < 4 {
		t.Fatalf("expected >=4 progress callbacks (0, ~16MB, ~32MB, 1.0), got %v", rec.fractions)
	}
	for i := 1; i < len(rec.fractions); i++ {
		if rec.fractions[i] < rec.fractions[i-1] {
			t.Fatalf("progress went backwards: %v", rec.fractions)
		}
	}
	if rec.fractions[len(rec.fractions)-1] != 1.0 {
		t.Fatalf("expected final fraction 1.0, got %v", rec.fractions)
	}

	// 2. Cancel on 2nd callback (first 16 MB write step): verify immediate abort & temp cleanup
	cancelDir := filepath.Join(dir, "cancel_out")
	cancelOut := filepath.Join(cancelDir, "cancelled.mp4")
	cancelRec := &progressRecorder{cancelAt: 2}
	err := MergeMP4(videoPath, audioPath, cancelOut, cancelRec)
	if !errors.Is(err, errMergeCancelled) {
		t.Fatalf("expected errMergeCancelled, got %v", err)
	}
	if _, statErr := os.Stat(cancelOut); !os.IsNotExist(statErr) {
		t.Fatalf("cancelled output file must not exist")
	}
	entries, _ := os.ReadDir(cancelDir)
	if len(entries) != 0 {
		t.Fatalf("temp output files leaked after cancellation: %v", entries)
	}
}

func TestMergeMP4_ErrorCases(t *testing.T) {
	dir := t.TempDir()
	validA := filepath.Join(dir, "a.m4s")
	buildSyntheticFMP4(t, validA, synthTrackOpts{isVideo: false, numFragments: 1, samplesPerFrag: 5})

	// Missing input
	out1 := filepath.Join(dir, "out1.mp4")
	if err := MergeMP4(filepath.Join(dir, "missing.m4s"), validA, out1, nil); err == nil {
		t.Fatalf("expected error for missing video input")
	}

	// Non-MP4 garbage
	badFile := filepath.Join(dir, "garbage.bin")
	_ = os.WriteFile(badFile, []byte("not an mp4 file at all"), 0o644)
	if err := MergeMP4(badFile, validA, out1, nil); err == nil {
		t.Fatalf("expected error for non-MP4 input")
	}

	// Wrong handler type (audio passed as videoPath)
	if err := MergeMP4(validA, validA, out1, nil); err == nil {
		t.Fatalf("expected error when videoPath has no video track")
	}

	if _, err := os.Stat(out1); !os.IsNotExist(err) {
		t.Fatalf("no output file should exist on error")
	}
}

func runFFmpeg(t *testing.T, args ...string) {
	t.Helper()
	cmd := exec.Command("ffmpeg", append([]string{"-hide_banner", "-loglevel", "error", "-y"}, args...)...)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("ffmpeg %v failed: %v\n%s", args, err, string(out))
	}
}

type ffprobeResult struct {
	Streams []struct {
		CodecType   string `json:"codec_type"`
		CodecName   string `json:"codec_name"`
		CodecTagStr string `json:"codec_tag_string"`
		Duration    string `json:"duration"`
		NbFrames    string `json:"nb_frames"`
	} `json:"streams"`
}

func probeWithFFprobe(t *testing.T, path string) ffprobeResult {
	t.Helper()
	cmd := exec.Command("ffprobe", "-v", "error", "-show_streams", "-of", "json", path)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("ffprobe %s failed: %v\n%s", path, err, string(out))
	}
	var res ffprobeResult
	if err := json.Unmarshal(out, &res); err != nil {
		t.Fatalf("parse ffprobe json: %v\n%s", err, string(out))
	}
	return res
}

func checkAVFoundationPlayable(t *testing.T, path string) (bool, error) {
	t.Helper()
	if runtime.GOOS != "darwin" {
		return true, nil
	}
	swiftBin, err := exec.LookPath("swift")
	if err != nil {
		return true, nil
	}
	script := `
import AVFoundation
import Foundation
let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
let sem = DispatchSemaphore(value: 0)
var ok = false
Task {
    let playable = (try? await asset.load(.isPlayable)) ?? false
    let tracks = (try? await asset.load(.tracks)) ?? []
    let dur = (try? await asset.load(.duration)) ?? .zero
    ok = playable && tracks.count == 2 && dur.seconds > 1.0
    print("AVFOUNDATION playable=\(playable) tracks=\(tracks.count) dur=\(String(format: "%.2f", dur.seconds))")
    sem.signal()
}
sem.wait()
exit(ok ? 0 : 2)
`
	cmd := exec.Command(swiftBin, "-", path)
	cmd.Stdin = strings.NewReader(script)
	out, err := cmd.CombinedOutput()
	t.Logf("%s", strings.TrimSpace(string(out)))
	if err != nil {
		return false, fmt.Errorf("%v: %s", err, string(out))
	}
	return true, nil
}

func TestMergeMP4_RealCodecsFFprobeAndAVFoundation(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg not installed")
	}
	if _, err := exec.LookPath("ffprobe"); err != nil {
		t.Skip("ffprobe not installed")
	}

	dir := t.TempDir()
	audioFrag := filepath.Join(dir, "audio_aac_frag.m4s")
	audioProg := filepath.Join(dir, "audio_aac_prog.m4a")
	runFFmpeg(t, "-f", "lavfi", "-i", "sine=f=440:d=3", "-c:a", "aac", "-b:a", "128k",
		"-movflags", "+frag_keyframe+empty_moov+default_base_moof", "-f", "mp4", audioFrag)
	runFFmpeg(t, "-f", "lavfi", "-i", "sine=f=440:d=3", "-c:a", "aac", "-b:a", "128k", audioProg)

	cases := []struct {
		name          string
		ffArgs        []string
		audioPath     string
		wantCodec     string
		wantTag       string
		checkPlayable bool
	}{
		{
			name: "H264_BFrames_fMP4_AAC_fMP4",
			ffArgs: []string{
				"-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "3",
				"-c:v", "libx264", "-bf", "2", "-g", "30", "-pix_fmt", "yuv420p", "-an",
				"-movflags", "+frag_keyframe+empty_moov+default_base_moof",
			},
			audioPath:     audioFrag,
			wantCodec:     "h264",
			wantTag:       "avc1",
			checkPlayable: true,
		},
		{
			name: "HEVC_hvc1_fMP4_AAC_fMP4",
			ffArgs: []string{
				"-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "3",
				"-c:v", "libx265", "-tag:v", "hvc1", "-x265-params", "log-level=error:keyint=30",
				"-pix_fmt", "yuv420p", "-an",
				"-movflags", "+frag_keyframe+empty_moov+default_base_moof",
			},
			audioPath:     audioFrag,
			wantCodec:     "hevc",
			wantTag:       "hvc1",
			checkPlayable: true,
		},
		{
			name: "HEVC_hev1_Bilibili_NormalizedTo_hvc1",
			ffArgs: []string{
				"-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "3",
				"-c:v", "libx265", "-tag:v", "hev1", "-x265-params", "log-level=error:keyint=30",
				"-pix_fmt", "yuv420p", "-an",
				"-movflags", "+frag_keyframe+empty_moov+default_base_moof",
			},
			audioPath:     audioFrag,
			wantCodec:     "hevc",
			wantTag:       "hvc1",
			checkPlayable: true,
		},
		{
			name: "H264_Progressive_AAC_Progressive",
			ffArgs: []string{
				"-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "3",
				"-c:v", "libx264", "-bf", "2", "-g", "30", "-pix_fmt", "yuv420p", "-an",
			},
			audioPath:     audioProg,
			wantCodec:     "h264",
			wantTag:       "avc1",
			checkPlayable: true,
		},
	}

	// Add AV1 if libsvtav1 is available in local ffmpeg.
	if encs, err := exec.Command("ffmpeg", "-hide_banner", "-encoders").CombinedOutput(); err == nil && bytes.Contains(encs, []byte("libsvtav1")) {
		cases = append(cases, struct {
			name          string
			ffArgs        []string
			audioPath     string
			wantCodec     string
			wantTag       string
			checkPlayable bool
		}{
			name: "AV1_fMP4_AAC_fMP4",
			ffArgs: []string{
				"-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24", "-t", "2",
				"-c:v", "libsvtav1", "-preset", "12", "-g", "24", "-pix_fmt", "yuv420p", "-an",
				"-movflags", "+frag_keyframe+empty_moov+default_base_moof",
			},
			audioPath:     audioFrag,
			wantCodec:     "av1",
			wantTag:       "av01",
			checkPlayable: false, // macOS/simulator AV1 playability depends on hardware decoder
		})
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			vPath := filepath.Join(dir, tc.name+"_v.mp4")
			outPath := filepath.Join(dir, tc.name+"_merged.mp4")
			runFFmpeg(t, append(tc.ffArgs, vPath)...)

			if err := MergeMP4(vPath, tc.audioPath, outPath, nil); err != nil {
				t.Fatalf("MergeMP4(%s) failed: %v", tc.name, err)
			}

			probe := probeWithFFprobe(t, outPath)
			if len(probe.Streams) != 2 {
				t.Fatalf("expected 2 streams, got %d: %+v", len(probe.Streams), probe.Streams)
			}
			vStream, aStream := probe.Streams[0], probe.Streams[1]
			if vStream.CodecType != "video" || vStream.CodecName != tc.wantCodec || vStream.CodecTagStr != tc.wantTag {
				t.Fatalf("unexpected video stream: %+v (want codec=%s tag=%s)", vStream, tc.wantCodec, tc.wantTag)
			}
			if aStream.CodecType != "audio" || aStream.CodecName != "aac" {
				t.Fatalf("unexpected audio stream: %+v", aStream)
			}

			// Verify ffmpeg can decode every frame without errors (validates stts/ctts/co64/stss/hvcC)
			runFFmpeg(t, "-v", "error", "-i", outPath, "-f", "null", "-")

			if tc.checkPlayable {
				ok, err := checkAVFoundationPlayable(t, outPath)
				if !ok || err != nil {
					t.Fatalf("AVFoundation playability check failed for %s: %v", tc.name, err)
				}
			}
		})
	}
}

// TestMergeMP4_BenchmarkLargeFMP4 runs a 2+ GB, 3,600-fragment fMP4 merge benchmark when
// MERGE_MP4_BENCH=1 is set, mirroring the investigation's 2-hour 2.5 GB Bilibili fMP4 stress test.
func TestMergeMP4_BenchmarkLargeFMP4(t *testing.T) {
	if os.Getenv("MERGE_MP4_BENCH") != "1" {
		t.Skip("set MERGE_MP4_BENCH=1 to run 2.5 GB / 3,600-moof stress benchmark")
	}

	benchDir := os.Getenv("MERGE_MP4_BENCH_DIR")
	if benchDir == "" {
		var err error
		benchDir, err = os.MkdirTemp("", "merge-mp4-bench-*.noindex")
		if err != nil {
			t.Fatalf("mkdtemp: %v", err)
		}
		defer os.RemoveAll(benchDir)
	}

	videoPath := filepath.Join(benchDir, "bench_video_2h.m4s")
	audioPath := filepath.Join(benchDir, "bench_audio_2h.m4s")
	outPath := filepath.Join(benchDir, "bench_merged_2h.mp4")

	// 2 hours = 7,200 s: 3,600 moof fragments (2 s each), 60 frames/frag = 216,000 video samples (~2.32 GB)
	// + 3,600 audio fragments, 94 frames/frag = 338,400 audio samples (~173 MB) -> ~2.50 GB total.
	genStart := time.Now()
	buildSyntheticFMP4(t, videoPath, synthTrackOpts{
		isVideo:         true,
		sampleEntryName: "hev1",
		completeHvcC:    true,
		timescale:       30000,
		numFragments:    3600,
		samplesPerFrag:  60,
		sampleDur:       1000,
		sampleSize:      11500, // 216,000 * 11,500 B ≈ 2.484 GB
		cttsPattern:     []int32{2000, -1000, 1000, 0},
		payloadFillByte: 0xAA,
	})
	buildSyntheticFMP4(t, audioPath, synthTrackOpts{
		isVideo:         false,
		timescale:       48000,
		numFragments:    3600,
		samplesPerFrag:  94,
		sampleDur:       1024,
		sampleSize:      512, // 338,400 * 512 B ≈ 173 MB
		payloadFillByte: 0xBB,
	})
	t.Logf("generated 2.66 GB 3,600-moof synthetic fMP4 pair in %v", time.Since(genStart))

	runtime.GC()
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)

	rec := &progressRecorder{}
	mergeStart := time.Now()
	if err := MergeMP4(videoPath, audioPath, outPath, rec); err != nil {
		t.Fatalf("MergeMP4 2.5+ GB benchmark failed: %v", err)
	}
	elapsed := time.Since(mergeStart)

	runtime.ReadMemStats(&after)
	outInfo, err := os.Stat(outPath)
	if err != nil {
		t.Fatalf("stat merged output: %v", err)
	}
	t.Logf("BENCHMARK RESULT: output=%.2f GB, elapsed=%v, progressCallbacks=%d, heapAlloc=%.1f MB, heapInuse=%.1f MB, heapSys=%.1f MB",
		float64(outInfo.Size())/(1024*1024*1024),
		elapsed,
		len(rec.fractions),
		float64(after.HeapAlloc)/(1024*1024),
		float64(after.HeapInuse)/(1024*1024),
		float64(after.HeapSys)/(1024*1024),
	)

	if IsFragmentedMP4(outPath) {
		t.Fatalf("expected non-fragmented output")
	}
	parsed := decodeMergedOutput(t, outPath)
	vStbl := parsed.Moov.Traks[0].Mdia.Minf.Stbl
	aStbl := parsed.Moov.Traks[1].Mdia.Minf.Stbl
	if vStbl.Stsz.GetNrSamples() != 216000 || aStbl.Stsz.GetNrSamples() != 338400 {
		t.Fatalf("unexpected sample counts: video=%d audio=%d", vStbl.Stsz.GetNrSamples(), aStbl.Stsz.GetNrSamples())
	}
	if vStbl.Stsd.HvcX.Type() != "hvc1" {
		t.Fatalf("expected hvc1 in benchmark output, got %s", vStbl.Stsd.HvcX.Type())
	}
	if math.Abs(float64(outInfo.Size())-float64(216000*11500+338400*512)) > 20*1024*1024 {
		t.Fatalf("unexpected merged output size: %d", outInfo.Size())
	}
}
