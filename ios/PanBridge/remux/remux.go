// Package remux converts MPEG-TS streams (such as HLS segments) into MP4 without re-encoding,
// using pure-Go bluenviron/mediacommon so iOS AVFoundation can open and play them without ffmpeg.
package remux

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"slices"

	"github.com/bluenviron/mediacommon/v2/pkg/codecs/ac3"
	"github.com/bluenviron/mediacommon/v2/pkg/codecs/h264"
	"github.com/bluenviron/mediacommon/v2/pkg/codecs/h265"
	"github.com/bluenviron/mediacommon/v2/pkg/codecs/mpeg1audio"
	"github.com/bluenviron/mediacommon/v2/pkg/codecs/mpeg4audio"
	"github.com/bluenviron/mediacommon/v2/pkg/formats/fmp4"
	mp4codecs "github.com/bluenviron/mediacommon/v2/pkg/formats/mp4/codecs"
	"github.com/bluenviron/mediacommon/v2/pkg/formats/mpegts"
	tscodecs "github.com/bluenviron/mediacommon/v2/pkg/formats/mpegts/codecs"
	"github.com/bluenviron/mediacommon/v2/pkg/formats/pmp4"
)

const (
	// mpegtsClock is the native 90 kHz MPEG-TS PCR/PTS/DTS timescale.
	mpegtsClock = 90000

	// maxPMP4PayloadBytes leaves safe headroom below MP4 32-bit stco/mdat limits (4 GiB).
	// Streams exceeding this threshold automatically emit fragmented MP4 (fMP4) for
	// AVFoundation or Muxer.remuxFragmentedMP4 to finalize.
	maxPMP4PayloadBytes int64 = 3_800_000_000

	// fmp4TargetPartBytes bounds each fMP4 moof+mdat fragment size to keep memory bounded.
	fmp4TargetPartBytes int64 = 4 * 1024 * 1024
)

// RemuxTS remuxes an MPEG-TS file at inputPath into an MP4 file at outputPath without re-encoding.
// Files whose media payload exceeds ~3.54 GiB automatically write fMP4 (readable directly by
// AVFoundation or convertible via Muxer.remuxFragmentedMP4).
func RemuxTS(inputPath, outputPath string) error {
	_, err := remuxTSWithLimit(inputPath, outputPath, maxPMP4PayloadBytes)
	return err
}

var errNoPair = errors.New("remux: one file has no pictures or the other has no sound")

// RemuxTSPair puts the pictures of one MPEG-TS file and the sound of another into one MP4 file. HLS streams
// with a separate sound playlist arrive this way. Both are read on one clock, so they stay in step.
func RemuxTSPair(videoPath, audioPath, outputPath string) error {
	if audioPath == "" {
		return errors.New("remux: audioPath is required")
	}
	_, err := remuxFiles(videoPath, audioPath, outputPath, maxPMP4PayloadBytes)
	return err
}

// IsFragmentedMP4 reports whether path contains a fragmented MP4 (i.e. has a top-level moof box).
func IsFragmentedMP4(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()

	var hdr [16]byte
	for {
		if _, err := io.ReadFull(f, hdr[:8]); err != nil {
			return false
		}
		size32 := binary.BigEndian.Uint32(hdr[0:4])
		boxType := string(hdr[4:8])
		if boxType == "moof" {
			return true
		}
		var boxSize int64
		var headerSize int64 = 8
		switch size32 {
		case 0:
			return false
		case 1:
			if _, err := io.ReadFull(f, hdr[8:16]); err != nil {
				return false
			}
			u64 := binary.BigEndian.Uint64(hdr[8:16])
			if u64 < 16 || u64 > math.MaxInt64 {
				return false
			}
			boxSize = int64(u64)
			headerSize = 16
		default:
			if size32 < 8 {
				return false
			}
			boxSize = int64(size32)
		}
		if _, err := f.Seek(boxSize-headerSize, io.SeekCurrent); err != nil {
			return false
		}
	}
}

type storedSample struct {
	dts             int64 // in track timescale
	pts             int64 // in track timescale
	duration        uint32
	ptsOffset       int32
	isNonSyncSample bool
	payloadOffset   int64
	payloadSize     uint32
}

type trackBuilder struct {
	video              bool
	timeScale          uint32
	defaultSampleDur   uint32
	codec              mp4codecs.Codec
	samples            []storedSample
	pid                uint16
	pes                int // PES packets that arrived
	aac                mpeg4audio.AudioSpecificConfig
	adtsRest           []byte
	adtsRestPTS        int64
	clock              *fileClock
	started            bool
	last90             int64
	audioFrameSamples  int64
	h264SPS, h264PPS   []byte
	h265VPS            []byte
	h265SPS, h265PPS   []byte
	mpeg1AudioDetected bool
	mpeg1Layer         uint8
	ac3Detected        bool
	ac3Codec           mp4codecs.AC3
}

type payloadStore struct {
	file   *os.File
	bw     *bufio.Writer
	offset int64
	path   string
}

func newPayloadStore(dir string) (*payloadStore, error) {
	f, err := os.CreateTemp(dir, ".remux-payload-*.bin")
	if err != nil {
		return nil, err
	}
	return &payloadStore{
		file: f,
		bw:   bufio.NewWriterSize(f, 256<<10),
		path: f.Name(),
	}, nil
}

func (s *payloadStore) append(data []byte) (int64, uint32, error) {
	off := s.offset
	if len(data) > math.MaxUint32 {
		return 0, 0, fmt.Errorf("sample payload too large: %d bytes", len(data))
	}
	n, err := s.bw.Write(data)
	if err != nil {
		return 0, 0, err
	}
	s.offset += int64(n)
	return off, uint32(n), nil
}

func (s *payloadStore) flush() error {
	return s.bw.Flush()
}

func (s *payloadStore) readAt(offset int64, size uint32) ([]byte, error) {
	buf := make([]byte, size)
	if _, err := s.file.ReadAt(buf, offset); err != nil {
		return nil, err
	}
	return buf, nil
}

func (s *payloadStore) closeAndRemove() {
	if s.file != nil {
		_ = s.file.Close()
		s.file = nil
	}
	if s.path != "" {
		_ = os.Remove(s.path)
		s.path = ""
	}
}

// readTS reads all sound and picture tracks of one file into the store.
func readTS(inputPath string, clock *fileClock, store *payloadStore) ([]*trackBuilder, error) {
	inFile, err := os.Open(inputPath)
	if err != nil {
		return nil, fmt.Errorf("remux: open input: %w", err)
	}
	defer inFile.Close()

	watch := newTSWatch(inFile)
	reader := &mpegts.Reader{
		R: watch,
	}
	if err := reader.Initialize(); err != nil {
		return nil, fmt.Errorf("remux: initialize mpegts reader: %w", err)
	}
	reader.OnDecodeError(func(_ error) {})

	var builders []*trackBuilder

	for _, tsTrack := range reader.Tracks() {
		switch c := tsTrack.Codec.(type) {
		case *tscodecs.H264:
			tb := &trackBuilder{
				video:            true,
				pid:              tsTrack.PID,
				clock:            clock,
				timeScale:        mpegtsClock,
				defaultSampleDur: 3000, // 30 fps fallback for trailing sample
			}
			builders = append(builders, tb)
			reader.OnDataH264(tsTrack, func(pts, dts int64, au [][]byte) error {
				return tb.handleH264(store, pts, dts, au)
			})

		case *tscodecs.H265:
			tb := &trackBuilder{
				video:            true,
				pid:              tsTrack.PID,
				clock:            clock,
				timeScale:        mpegtsClock,
				defaultSampleDur: 3000,
			}
			builders = append(builders, tb)
			reader.OnDataH265(tsTrack, func(pts, dts int64, au [][]byte) error {
				return tb.handleH265(store, pts, dts, au)
			})

		case *tscodecs.MPEG4Audio:
			sr := c.Config.SampleRate
			if sr <= 0 {
				sr = 48000
			}
			frameSamples := int64(mpeg4audio.SamplesPerAccessUnit)
			if c.Config.FrameLengthFlag {
				frameSamples = 960
			}
			tb := &trackBuilder{
				pid:               tsTrack.PID,
				clock:             clock,
				aac:               c.Config,
				timeScale:         uint32(sr),
				defaultSampleDur:  uint32(frameSamples),
				codec:             &mp4codecs.MPEG4Audio{Config: c.Config},
				audioFrameSamples: frameSamples,
			}
			builders = append(builders, tb)
			// The MPEG-1 video callback hands over the PES payload as it is.
			reader.OnDataMPEG1Video(tsTrack, func(pts int64, data []byte) error {
				return tb.handleADTS(store, pts, data)
			})

		case *tscodecs.MPEG1Audio:
			tb := &trackBuilder{
				pid:              tsTrack.PID,
				clock:            clock,
				timeScale:        mpegtsClock,
				defaultSampleDur: 2160,
			}
			builders = append(builders, tb)
			reader.OnDataMPEG1Audio(tsTrack, func(pts int64, frames [][]byte) error {
				return tb.handleMPEG1Audio(store, pts, frames)
			})

		case *tscodecs.Opus:
			channels := c.ChannelCount
			if c.Desc != nil && c.Desc.ChannelConfigCode > 0 {
				channels = int(c.Desc.ChannelConfigCode)
			}
			if channels <= 0 {
				channels = 2
			}
			tb := &trackBuilder{
				pid:              tsTrack.PID,
				clock:            clock,
				timeScale:        48000,
				defaultSampleDur: 960,
				codec:            &mp4codecs.Opus{ChannelCount: channels},
			}
			builders = append(builders, tb)
			reader.OnDataOpus(tsTrack, func(pts int64, packets [][]byte) error {
				return tb.handleOpus(store, pts, packets)
			})

		case *tscodecs.AC3:
			sr := c.SampleRate
			if sr <= 0 {
				sr = 48000
			}
			tb := &trackBuilder{
				pid:              tsTrack.PID,
				clock:            clock,
				timeScale:        uint32(sr),
				defaultSampleDur: 1536,
				ac3Codec: mp4codecs.AC3{
					SampleRate:   sr,
					ChannelCount: c.ChannelCount,
				},
			}
			builders = append(builders, tb)
			reader.OnDataAC32(tsTrack, func(pts int64, frames [][]byte) error {
				return tb.handleAC3(store, pts, frames)
			})

		case *tscodecs.KLV, *tscodecs.DVBSubtitle:
			// Metadata and subtitles are outside the audio/video remux.
			continue

		default:
			if s, ok := watch.streams[tsTrack.PID]; ok && s.isData() {
				continue
			}
			// Unknown streams may carry audio or video. Keep the TS for fallback.
			return nil, fmt.Errorf("remux: unsupported MPEG-TS codec %T on PID %d", c, tsTrack.PID)
		}
	}

	if len(builders) == 0 {
		return nil, errors.New("remux: no supported audio or video tracks found in MPEG-TS")
	}

	for {
		err := reader.Read()
		if err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			return nil, fmt.Errorf("remux: read mpegts: %w", err)
		}
		if watch.err != nil {
			return nil, watch.err
		}
	}
	if err := watch.check(); err != nil {
		return nil, err
	}
	// The reader skips packets it cannot parse. A few damaged ones are normal in a recording; more than
	// that means that a part of the sound or picture is missing.
	for _, tb := range builders {
		total := watch.starts[tb.pid]
		if lost := total - tb.pes; lost > 2+min(total/100, 8) {
			return nil, fmt.Errorf("remux: %d of %d packets on PID %d could not be read", lost, total, tb.pid)
		}
	}

	return builders, nil
}

func remuxTSWithLimit(inputPath, outputPath string, pmp4LimitBytes int64) (bool, error) {
	return remuxFiles(inputPath, "", outputPath, pmp4LimitBytes)
}

// remuxFiles takes the sound from audioPath if there is one.
func remuxFiles(inputPath, audioPath, outputPath string, pmp4LimitBytes int64) (bool, error) {
	if inputPath == "" || outputPath == "" {
		return false, errors.New("remux: inputPath and outputPath are required")
	}

	outDir := filepath.Dir(outputPath)
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return false, fmt.Errorf("remux: create output directory: %w", err)
	}

	store, err := newPayloadStore(outDir)
	if err != nil {
		return false, fmt.Errorf("remux: create temp payload store: %w", err)
	}
	defer store.closeAndRemove()

	clock := &fileClock{}
	builders, err := readTS(inputPath, clock, store)
	if err != nil {
		return false, err
	}
	if audioPath != "" {
		sound, err := readTS(audioPath, clock, store)
		if err != nil {
			return false, err
		}
		// The file with the pictures may have sound too. The separate sound is the one that was chosen.
		builders = slices.DeleteFunc(builders, func(tb *trackBuilder) bool { return !tb.video })
		sound = slices.DeleteFunc(sound, func(tb *trackBuilder) bool { return tb.video })
		if len(builders) == 0 || len(sound) == 0 {
			return false, errNoPair
		}
		builders = append(builders, sound...)
	}

	if err := store.flush(); err != nil {
		return false, fmt.Errorf("remux: flush payload store: %w", err)
	}

	source := readTimes(builders)
	active := finalizeTracks(builders)
	// Each source audio/video track has one builder. Missing samples or
	// codec parameters must not turn a partial MP4 into a successful remux.
	if len(active) != len(builders) {
		return false, fmt.Errorf("remux: only %d of %d MPEG-TS tracks have usable samples and codec parameters", len(active), len(builders))
	}

	if err := checkTimes(active, source); err != nil {
		return false, err
	}
	if audioPath != "" && !startTogether(active) {
		return false, errClock
	}

	tmpOut, err := os.CreateTemp(outDir, ".remux-out-*.mp4")
	if err != nil {
		return false, fmt.Errorf("remux: create temp output: %w", err)
	}
	tmpPath := tmpOut.Name()
	success := false
	defer func() {
		if tmpOut != nil {
			_ = tmpOut.Close()
		}
		if !success {
			_ = os.Remove(tmpPath)
		}
	}()

	useFMP4 := store.offset > pmp4LimitBytes
	if useFMP4 {
		if err := writeFMP4(tmpOut, active, store); err != nil {
			return false, fmt.Errorf("remux: write fmp4: %w", err)
		}
	} else {
		bw := bufio.NewWriterSize(tmpOut, 256<<10)
		if err := writePMP4(bw, active, store); err != nil {
			return false, fmt.Errorf("remux: write pmp4: %w", err)
		}
		if err := bw.Flush(); err != nil {
			return false, fmt.Errorf("remux: flush mp4: %w", err)
		}
	}

	if err := tmpOut.Close(); err != nil {
		tmpOut = nil
		return false, fmt.Errorf("remux: close temp output: %w", err)
	}
	tmpOut = nil

	if err := os.Rename(tmpPath, outputPath); err != nil {
		return false, fmt.Errorf("remux: rename output: %w", err)
	}
	success = true
	return useFMP4, nil
}

func (tb *trackBuilder) handleH264(store *payloadStore, pts90, dts90 int64, au [][]byte) error {
	tb.pes++
	filtered := make([][]byte, 0, len(au))
	isRandomAccess := false

	for _, nalu := range au {
		if len(nalu) == 0 {
			continue
		}
		typ := h264.NALUType(nalu[0] & 0x1F)
		switch typ {
		case h264.NALUTypeSPS:
			if err := keepSet(&tb.h264SPS, nalu); err != nil {
				return err
			}
			continue
		case h264.NALUTypePPS:
			if err := keepSet(&tb.h264PPS, nalu); err != nil {
				return err
			}
			continue
		case h264.NALUTypeAccessUnitDelimiter:
			continue
		case h264.NALUTypeIDR:
			isRandomAccess = true
		}
		filtered = append(filtered, nalu)
	}

	if len(filtered) == 0 {
		return nil
	}

	avcc, err := h264.AVCC(filtered).Marshal()
	if err != nil {
		return err
	}

	off, sz, err := store.append(avcc)
	if err != nil {
		return err
	}

	dts := tb.decodeTime(dts90)
	pts := dts + clockDiff(pts90, dts90)

	tb.samples = append(tb.samples, storedSample{
		dts:             dts,
		pts:             pts,
		isNonSyncSample: !isRandomAccess,
		payloadOffset:   off,
		payloadSize:     sz,
	})
	return nil
}

func (tb *trackBuilder) handleH265(store *payloadStore, pts90, dts90 int64, au [][]byte) error {
	tb.pes++
	filtered := make([][]byte, 0, len(au))
	isRandomAccess := false

	for _, nalu := range au {
		if len(nalu) < 2 {
			continue
		}
		typ := h265.NALUType((nalu[0] >> 1) & 0x3F)
		switch typ {
		case h265.NALUType_VPS_NUT:
			if err := keepSet(&tb.h265VPS, nalu); err != nil {
				return err
			}
			continue
		case h265.NALUType_SPS_NUT:
			if err := keepSet(&tb.h265SPS, nalu); err != nil {
				return err
			}
			continue
		case h265.NALUType_PPS_NUT:
			if err := keepSet(&tb.h265PPS, nalu); err != nil {
				return err
			}
			continue
		case h265.NALUType_AUD_NUT:
			continue
		case h265.NALUType_IDR_W_RADL, h265.NALUType_IDR_N_LP, h265.NALUType_CRA_NUT:
			isRandomAccess = true
		}
		filtered = append(filtered, nalu)
	}

	if len(filtered) == 0 {
		return nil
	}

	avcc, err := h264.AVCC(filtered).Marshal()
	if err != nil {
		return err
	}

	off, sz, err := store.append(avcc)
	if err != nil {
		return err
	}

	dts := tb.decodeTime(dts90)
	pts := dts + clockDiff(pts90, dts90)

	tb.samples = append(tb.samples, storedSample{
		dts:             dts,
		pts:             pts,
		isNonSyncSample: !isRandomAccess,
		payloadOffset:   off,
		payloadSize:     sz,
	})
	return nil
}

func (tb *trackBuilder) handleMPEG4Audio(store *payloadStore, pts90 int64, aus [][]byte) error {
	basePTS90 := tb.decodeTime(pts90)
	baseSampleTS := scaleTimestamp(basePTS90, mpegtsClock, int64(tb.timeScale))

	for i, au := range aus {
		if len(au) == 0 {
			continue
		}
		off, sz, err := store.append(au)
		if err != nil {
			return err
		}
		ts := baseSampleTS + int64(i)*tb.audioFrameSamples
		tb.samples = append(tb.samples, storedSample{
			dts:             ts,
			pts:             ts,
			isNonSyncSample: false,
			payloadOffset:   off,
			payloadSize:     sz,
		})
	}
	return nil
}

func (tb *trackBuilder) handleMPEG1Audio(store *payloadStore, pts90 int64, frames [][]byte) error {
	tb.pes++
	basePTS90 := tb.decodeTime(pts90)
	var offset90 int64
	for _, frame := range frames {
		if len(frame) == 0 {
			continue
		}
		var h mpeg1audio.FrameHeader
		frameDur90 := int64(tb.defaultSampleDur)
		if err := h.Unmarshal(frame); err == nil {
			if !tb.mpeg1AudioDetected {
				tb.mpeg1AudioDetected = true
				channels := 2
				if h.ChannelMode == mpeg1audio.ChannelModeMono {
					channels = 1
				}
				tb.codec = &mp4codecs.MPEG1Audio{
					SampleRate:   h.SampleRate,
					ChannelCount: channels,
				}
				tb.mpeg1Layer = h.Layer
			} else if c := tb.codec.(*mp4codecs.MPEG1Audio); h.SampleRate != c.SampleRate || h.Layer != tb.mpeg1Layer ||
				(h.ChannelMode == mpeg1audio.ChannelModeMono) != (c.ChannelCount == 1) {
				return errAudioFormatChange
			}
			if h.SampleRate > 0 {
				frameDur90 = int64(h.SampleCount()) * mpegtsClock / int64(h.SampleRate)
				if frameDur90 > 0 {
					tb.defaultSampleDur = uint32(frameDur90)
				}
			}
		}

		off, sz, err := store.append(frame)
		if err != nil {
			return err
		}
		ts := basePTS90 + offset90
		offset90 += frameDur90
		tb.samples = append(tb.samples, storedSample{
			dts:             ts,
			pts:             ts,
			isNonSyncSample: false,
			payloadOffset:   off,
			payloadSize:     sz,
		})
	}
	return nil
}

func (tb *trackBuilder) handleOpus(store *payloadStore, pts90 int64, packets [][]byte) error {
	tb.pes++
	basePTS90 := tb.decodeTime(pts90)
	baseTS := scaleTimestamp(basePTS90, mpegtsClock, int64(tb.timeScale))
	for i, pkt := range packets {
		if len(pkt) == 0 {
			continue
		}
		off, sz, err := store.append(pkt)
		if err != nil {
			return err
		}
		ts := baseTS + int64(i)*int64(tb.defaultSampleDur)
		tb.samples = append(tb.samples, storedSample{
			dts:             ts,
			pts:             ts,
			isNonSyncSample: false,
			payloadOffset:   off,
			payloadSize:     sz,
		})
	}
	return nil
}

func (tb *trackBuilder) handleAC3(store *payloadStore, pts90 int64, frames [][]byte) error {
	tb.pes++
	basePTS90 := tb.decodeTime(pts90)
	baseTS := scaleTimestamp(basePTS90, mpegtsClock, int64(tb.timeScale))
	for i, frame := range frames {
		if len(frame) == 0 {
			continue
		}
		var si ac3.SyncInfo
		if err := si.Unmarshal(frame); err == nil {
			var bsi ac3.BSI
			if tb.ac3Detected {
				if si.SampleRate() != tb.ac3Codec.SampleRate ||
					(bsi.Unmarshal(frame[5:]) == nil && bsi.ChannelCount() != tb.ac3Codec.ChannelCount) {
					return errAudioFormatChange
				}
			} else {
				tb.ac3Detected = true
				tb.ac3Codec = mp4codecs.AC3{
					SampleRate:   si.SampleRate(),
					ChannelCount: tb.ac3Codec.ChannelCount,
					BitRateCode:  si.Frmsizecod >> 1,
				}
				if tb.ac3Codec.ChannelCount <= 0 {
					tb.ac3Codec.ChannelCount = 2
				}
				tb.codec = &tb.ac3Codec
			}
		}
		off, sz, err := store.append(frame)
		if err != nil {
			return err
		}
		ts := baseTS + int64(i)*1536
		tb.samples = append(tb.samples, storedSample{
			dts:             ts,
			pts:             ts,
			isNonSyncSample: false,
			payloadOffset:   off,
			payloadSize:     sz,
		})
	}
	return nil
}

type finalizedTrack struct {
	id         int
	timeScale  uint32
	timeOffset int32
	codec      mp4codecs.Codec
	samples    []storedSample
}

func finalizeTracks(builders []*trackBuilder) []*finalizedTrack {
	var valid []*trackBuilder
	for _, tb := range builders {
		if len(tb.samples) == 0 {
			continue
		}
		if tb.codec == nil {
			switch {
			case tb.h264SPS != nil && tb.h264PPS != nil:
				tb.codec = &mp4codecs.H264{SPS: tb.h264SPS, PPS: tb.h264PPS}
			case tb.h265VPS != nil && tb.h265SPS != nil && tb.h265PPS != nil:
				tb.codec = &mp4codecs.H265{VPS: tb.h265VPS, SPS: tb.h265SPS, PPS: tb.h265PPS}
			default:
				continue
			}
		}
		valid = append(valid, tb)
	}
	if len(valid) == 0 {
		return nil
	}

	// Find earliest DTS across all tracks in 90 kHz ticks so A/V tracks stay aligned.
	minStart90 := int64(math.MaxInt64)
	for _, tb := range valid {
		start90 := scaleTimestamp(tb.samples[0].dts, int64(tb.timeScale), mpegtsClock)
		if start90 < minStart90 {
			minStart90 = start90
		}
	}

	result := make([]*finalizedTrack, 0, len(valid))
	for i, tb := range valid {
		samples := tb.samples
		start90 := scaleTimestamp(samples[0].dts, int64(tb.timeScale), mpegtsClock)
		offsetInScale := scaleTimestamp(start90-minStart90, mpegtsClock, int64(tb.timeScale))
		if offsetInScale < math.MinInt32 {
			offsetInScale = math.MinInt32
		} else if offsetInScale > math.MaxInt32 {
			offsetInScale = math.MaxInt32
		}

		// Ensure monotonic DTS and compute durations + PTS offsets.
		lastDur := tb.defaultSampleDur
		if lastDur == 0 {
			lastDur = 1
		}
		prevDTS := samples[0].dts
		for j := 0; j < len(samples); j++ {
			if j > 0 && samples[j].dts <= prevDTS {
				samples[j].dts = prevDTS + int64(lastDur)
			}
			prevDTS = samples[j].dts
			if samples[j].pts < samples[j].dts {
				samples[j].pts = samples[j].dts
			}
			ptsOff := samples[j].pts - samples[j].dts
			if ptsOff > math.MaxInt32 {
				ptsOff = math.MaxInt32
			}
			samples[j].ptsOffset = int32(ptsOff)

			if j+1 < len(samples) {
				delta := samples[j+1].dts - samples[j].dts
				if delta > 0 && delta <= math.MaxUint32 {
					samples[j].duration = uint32(delta)
					lastDur = uint32(delta)
				} else {
					samples[j].duration = lastDur
				}
			} else {
				samples[j].duration = lastDur
			}
		}

		// The MP4 ends after the sum of the durations. Reordered pictures are shown later than they are
		// decoded, so without this the last ones would be cut off.
		last := &samples[len(samples)-1]
		end := last.dts + int64(last.duration)
		for _, s := range samples[max(0, len(samples)-32):] {
			end = max(end, s.pts+int64(lastDur))
		}
		last.duration = uint32(min(end-last.dts, math.MaxUint32))

		result = append(result, &finalizedTrack{
			id:         i + 1,
			timeScale:  tb.timeScale,
			timeOffset: int32(offsetInScale),
			codec:      tb.codec,
			samples:    samples,
		})
	}

	return result
}

func writePMP4(w io.Writer, tracks []*finalizedTrack, store *payloadStore) error {
	pTracks := make([]*pmp4.Track, 0, len(tracks))
	for _, ft := range tracks {
		samples := make([]*pmp4.Sample, len(ft.samples))
		for i, s := range ft.samples {
			off := s.payloadOffset
			sz := s.payloadSize
			samples[i] = &pmp4.Sample{
				Duration:        s.duration,
				PTSOffset:       s.ptsOffset,
				IsNonSyncSample: s.isNonSyncSample,
				PayloadSize:     sz,
				GetPayload: func() ([]byte, error) {
					return store.readAt(off, sz)
				},
			}
		}
		pTracks = append(pTracks, &pmp4.Track{
			ID:         ft.id,
			TimeScale:  ft.timeScale,
			TimeOffset: ft.timeOffset,
			Codec:      ft.codec,
			Samples:    samples,
		})
	}

	pres := pmp4.Presentation{Tracks: pTracks}
	return pres.Marshal(w)
}

func writeFMP4(w io.WriteSeeker, tracks []*finalizedTrack, store *payloadStore) error {
	initTracks := make([]*fmp4.InitTrack, 0, len(tracks))
	for _, ft := range tracks {
		initTracks = append(initTracks, &fmp4.InitTrack{
			ID:        ft.id,
			TimeScale: ft.timeScale,
			Codec:     ft.codec,
		})
	}

	init := fmp4.Init{Tracks: initTracks}
	if err := init.Marshal(w); err != nil {
		return err
	}

	cursors := make([]int, len(tracks))
	baseTimes := make([]uint64, len(tracks))
	for i, ft := range tracks {
		if ft.timeOffset > 0 {
			baseTimes[i] = uint64(ft.timeOffset)
		}
	}

	seqNum := uint32(1)
	for {
		partTracks := make([]*fmp4.PartTrack, 0, len(tracks))
		var partBytes int64
		anyRemaining := false

		// Interleave samples in chronological order until target fragment size is reached.
		perTrackSamples := make([][]*fmp4.Sample, len(tracks))
		perTrackStartBase := make([]uint64, len(tracks))
		copy(perTrackStartBase, baseTimes)

		for partBytes < fmp4TargetPartBytes {
			bestIdx := -1
			var bestTime90 int64
			for i, ft := range tracks {
				if cursors[i] >= len(ft.samples) {
					continue
				}
				t90 := scaleTimestamp(int64(baseTimes[i]), int64(ft.timeScale), mpegtsClock)
				if bestIdx == -1 || t90 < bestTime90 {
					bestIdx = i
					bestTime90 = t90
				}
			}
			if bestIdx == -1 {
				break
			}
			anyRemaining = true

			s := tracks[bestIdx].samples[cursors[bestIdx]]
			payload, err := store.readAt(s.payloadOffset, s.payloadSize)
			if err != nil {
				return err
			}
			perTrackSamples[bestIdx] = append(perTrackSamples[bestIdx], &fmp4.Sample{
				Duration:        s.duration,
				PTSOffset:       s.ptsOffset,
				IsNonSyncSample: s.isNonSyncSample,
				Payload:         payload,
			})
			cursors[bestIdx]++
			baseTimes[bestIdx] += uint64(s.duration)
			partBytes += int64(len(payload))
		}

		if !anyRemaining {
			break
		}

		for i, ft := range tracks {
			if len(perTrackSamples[i]) == 0 {
				continue
			}
			partTracks = append(partTracks, &fmp4.PartTrack{
				ID:       ft.id,
				BaseTime: perTrackStartBase[i],
				Samples:  perTrackSamples[i],
			})
		}

		part := fmp4.Part{
			SequenceNumber: seqNum,
			Tracks:         partTracks,
		}
		if err := part.Marshal(w); err != nil {
			return err
		}
		seqNum++
	}

	return nil
}

func scaleTimestamp(ts, fromScale, toScale int64) int64 {
	if fromScale == toScale || fromScale <= 0 {
		return ts
	}
	secs := ts / fromScale
	rem := ts % fromScale
	return secs*toScale + (rem*toScale)/fromScale
}
