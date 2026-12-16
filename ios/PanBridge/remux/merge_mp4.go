package remux

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"math"
	"math/bits"
	"os"
	"path/filepath"
	"slices"

	"github.com/Eyevinn/mp4ff/hevc"
	"github.com/Eyevinn/mp4ff/mp4"
)

const mergeCopyBufSize, mergeProgressStepBytes = 256 * 1024, 16 * 1024 * 1024

var errMergeCancelled = errors.New("remux: merge cancelled")

// MergeProgressHandler receives periodic progress updates during MergeMP4.
// Returning false cancels the merge immediately and removes any temporary output.
type MergeProgressHandler interface {
	OnProgress(fraction float64) bool
}

type sampleRec struct {
	offset    uint64
	size, dur uint32
	cts       int32
	sdi       uint16
	nonSync   bool
}
type byteRange struct{ offset, size uint64 }
type mergedChunk struct {
	trackIdx         uint8
	sdi, nrSamples   uint32
	startTicks, size uint64
	ranges           []byteRange
}
type parsedTrack struct {
	trak                  *mp4.TrakBox
	movieTs, mediaTs      uint32
	origin, endDts, delay uint64
	samples               []sampleRec
}

// MergeMP4 merges a video MP4/fMP4 and an audio MP4/fMP4 into a standard progressive MP4
// in linear O(N) time with bounded memory (DecModeLazyMdat, 64-bit co64, hev1 -> hvc1).
func MergeMP4(videoPath, audioPath, outputPath string, cb MergeProgressHandler) error {
	if videoPath == "" || audioPath == "" || outputPath == "" {
		return errors.New("remux: videoPath, audioPath, and outputPath are required")
	}
	var files [2]*os.File
	var tracks [2]*parsedTrack
	for i, spec := range [2][2]string{{videoPath, "vide"}, {audioPath, "soun"}} {
		f, err := os.Open(spec[0])
		if err != nil {
			return fmt.Errorf("remux: open %s: %w", spec[1], err)
		}
		defer f.Close()
		files[i] = f
		if tracks[i], err = extractTrack(f, spec[1]); err != nil {
			return fmt.Errorf("remux: parse %s: %w", spec[1], err)
		}
	}
	if cb != nil && !cb.OnProgress(0) {
		return errMergeCancelled
	}
	vTrack, aTrack := tracks[0], tracks[1]
	normalizeHEVCStsd(vTrack.trak.Mdia.Minf.Stbl.Stsd)
	movieTs := vTrack.movieTs
	if movieTs == 0 {
		movieTs = 1000
	}
	vOrig, aOrig := rescaleDur(vTrack.origin, vTrack.mediaTs, movieTs), rescaleDur(aTrack.origin, aTrack.mediaTs, movieTs)
	vTrack.delay, aTrack.delay = vOrig-min(vOrig, aOrig), aOrig-min(vOrig, aOrig)
	chunkLists := [2][]*mergedChunk{buildTrackChunks(vTrack.samples, vTrack.mediaTs, 0), buildTrackChunks(aTrack.samples, aTrack.mediaTs, 1)}
	allChunks, totalPayload := interleaveChunks(chunkLists[0], chunkLists[1], vTrack.mediaTs, aTrack.mediaTs)
	cttsV1, movieDur := false, uint64(0)
	for i, tr := range tracks {
		v1, dur, err := finalizeTrackBox(tr, chunkLists[i], uint32(i+1), movieTs, i == 0)
		if err != nil {
			return fmt.Errorf("remux: finalize track %d: %w", i+1, err)
		}
		cttsV1, movieDur, tr.samples = cttsV1 || v1, max(movieDur, dur), nil
	}
	moov := mp4.NewMoovBox()
	moov.AddChild(&mp4.MvhdBox{Version: ver64(movieDur), Timescale: movieTs, Duration: movieDur, Rate: 0x00010000, Volume: 0x0100, Matrix: mp4.UnityMatrix(), NextTrackID: 3})
	moov.AddChild(vTrack.trak)
	moov.AddChild(aTrack.trak)
	brands := []string{"mp42", "isom", "iso2", "mp41"}
	if cttsV1 {
		brands = append(brands, "iso4")
	}
	ftyp := mp4.NewFtyp("mp42", 0, brands)
	mdatHdrSize := uint64(8) + 8*uint64(ver64(totalPayload+8))
	offset, co64s := ftyp.Size()+moov.Size()+mdatHdrSize, [2]*mp4.Co64Box{vTrack.trak.Mdia.Minf.Stbl.Co64, aTrack.trak.Mdia.Minf.Stbl.Co64}
	var ci [2]int
	for _, c := range allChunks {
		co64s[c.trackIdx].ChunkOffset[ci[c.trackIdx]], ci[c.trackIdx], offset = offset, ci[c.trackIdx]+1, offset+c.size
	}
	return writeMergedFile(outputPath, ftyp, moov, mdatHdrSize, totalPayload, allChunks, files, cb)
}

func ver64(v uint64) byte {
	if v > math.MaxUint32 {
		return 1
	}
	return 0
}

func extractTrack(f *os.File, handlerType string) (*parsedTrack, error) {
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	mp4File, err := mp4.DecodeFile(f, mp4.WithDecodeMode(mp4.DecModeLazyMdat))
	if err != nil || mp4File.Moov == nil || mp4File.Moov.Mvhd == nil {
		return nil, errors.Join(err, errors.New("invalid mp4: missing moov/mvhd"))
	}
	var trak *mp4.TrakBox
	for _, c := range mp4File.Moov.Traks {
		if c.Mdia != nil && c.Mdia.Hdlr != nil && c.Mdia.Hdlr.HandlerType == handlerType {
			trak = c
			break
		}
	}
	if trak == nil || trak.Tkhd == nil || trak.Mdia.Mdhd == nil || trak.Mdia.Mdhd.Timescale == 0 ||
		trak.Mdia.Minf == nil || trak.Mdia.Minf.Stbl == nil || trak.Mdia.Minf.Stbl.Stsd == nil {
		return nil, fmt.Errorf("missing valid %q track", handlerType)
	}
	var trex *mp4.TrexBox
	if mp4File.Moov.Mvex != nil {
		for _, c := range mp4File.Moov.Mvex.Trexs {
			if c.TrackID == trak.Tkhd.TrackID {
				trex = c
			}
		}
	}
	pt := &parsedTrack{trak: trak, movieTs: mp4File.Moov.Mvhd.Timescale, mediaTs: trak.Mdia.Mdhd.Timescale}
	fileSize, started := uint64(info.Size()), false
	if stbl := trak.Mdia.Minf.Stbl; stbl.Stsz != nil && stbl.Stsz.GetNrSamples() > 0 {
		if stbl.Saiz != nil || stbl.Saio != nil {
			return nil, errors.New("encrypted progressive track not supported")
		}
		n := stbl.Stsz.GetNrSamples()
		samples, err := trak.GetSampleData(1, n)
		if err != nil {
			return nil, err
		}
		chunks, err := stbl.GetContainingChunks(1, n)
		if err != nil {
			return nil, err
		}
		getOff := stbl.Stco.GetOffset
		if stbl.Co64 != nil {
			getOff = stbl.Co64.GetOffset
		}
		pt.samples = make([]sampleRec, 0, n)
		for _, ch := range chunks {
			off, err := getOff(int(ch.ChunkNr))
			if err != nil {
				return nil, err
			}
			if _, err = appendTrackSamples(pt, samples[ch.StartSampleNr-1:min(ch.StartSampleNr-1+ch.NrSamples, n)], off, fileSize, max(stbl.Stsc.GetSampleDescriptionID(int(ch.ChunkNr)), 1)); err != nil {
				return nil, err
			}
		}
		started = true
	}
	for _, child := range mp4File.Children {
		if moof, ok := child.(*mp4.MoofBox); ok {
			for _, traf := range moof.Trafs {
				if traf.Tfhd != nil && traf.Tfhd.TrackID == trak.Tkhd.TrackID {
					if err := collectTrafSamples(pt, moof, traf, trex, fileSize, &started); err != nil {
						return nil, err
					}
				}
			}
		}
	}
	if len(pt.samples) == 0 {
		return nil, fmt.Errorf("%q track has no samples", handlerType)
	}
	return pt, nil
}

func appendTrackSamples(pt *parsedTrack, samples []mp4.Sample, startOff, fileSize uint64, sdi uint32) (uint64, error) {
	if sdi > math.MaxUint16 {
		return 0, fmt.Errorf("sdi %d out of range", sdi)
	}
	cur := startOff
	for _, s := range samples {
		if cur > fileSize || uint64(s.Size) > fileSize-cur {
			return 0, errors.New("sample exceeds file size")
		}
		pt.samples = append(pt.samples, sampleRec{cur, s.Size, s.Dur, s.CompositionTimeOffset, uint16(sdi), mp4.DecodeSampleFlags(s.Flags).SampleIsNonSync})
		cur, pt.endDts = cur+uint64(s.Size), pt.endDts+uint64(s.Dur)
	}
	return cur, nil
}

func collectTrafSamples(pt *parsedTrack, moof *mp4.MoofBox, traf *mp4.TrafBox, trex *mp4.TrexBox, fileSize uint64, started *bool) error {
	if traf.Senc != nil || traf.UUIDSenc != nil || traf.Saiz != nil || traf.Saio != nil {
		return errors.New("encrypted fragment not supported")
	}
	tfhd := traf.Tfhd
	if traf.Tfdt != nil {
		d := traf.Tfdt.BaseMediaDecodeTime()
		if !*started || len(pt.samples) == 0 {
			pt.origin, pt.endDts = d, d
		} else if d < pt.endDts {
			return fmt.Errorf("overlapping fragment tfdt %d < %d", d, pt.endDts)
		} else if gap := d - pt.endDts; gap > 0 {
			if last := &pt.samples[len(pt.samples)-1]; gap > uint64(math.MaxUint32-last.dur) {
				return fmt.Errorf("tfdt gap %d overflows duration", gap)
			} else {
				last.dur, pt.endDts = last.dur+uint32(gap), d
			}
		}
	}
	*started = true
	baseOffset := int64(moof.StartPos)
	if tfhd.HasBaseDataOffset() {
		if tfhd.BaseDataOffset > math.MaxInt64 {
			return errors.New("base data offset overflow")
		}
		baseOffset = int64(tfhd.BaseDataOffset)
	} else if !tfhd.DefaultBaseIfMoof() && traf != moof.Trafs[0] {
		return errors.New("unsupported multi-traf implicit base data offset")
	}
	sdi := uint32(1)
	if tfhd.HasSampleDescriptionIndex() && tfhd.SampleDescriptionIndex != 0 {
		sdi = tfhd.SampleDescriptionIndex
	} else if trex != nil && trex.DefaultSampleDescriptionIndex != 0 {
		sdi = trex.DefaultSampleDescriptionIndex
	}
	nextOffset := baseOffset
	for _, trun := range traf.Truns {
		trun.AddSampleDefaultValues(tfhd, trex)
		runOffset := nextOffset
		if trun.HasDataOffset() {
			runOffset = baseOffset + int64(trun.DataOffset)
		}
		if runOffset < 0 {
			return fmt.Errorf("negative trun data offset %d", runOffset)
		}
		endOff, err := appendTrackSamples(pt, trun.Samples, uint64(runOffset), fileSize, sdi)
		if err != nil {
			return err
		}
		nextOffset = int64(endOff)
	}
	return nil
}

func normalizeHEVCStsd(stsd *mp4.StsdBox) {
	targets := map[string]string{"hev1": "hvc1", "dvhe": "dvh1"}
	for _, child := range stsd.Children {
		vse, ok := child.(*mp4.VisualSampleEntryBox)
		if !ok || vse.HvcC == nil || targets[vse.Type()] == "" {
			continue
		}
		var mask uint8
		for i := range vse.HvcC.NaluArrays {
			if a := &vse.HvcC.NaluArrays[i]; len(a.Nalus) > 0 && a.NaluType() >= hevc.NALU_VPS && a.NaluType() <= hevc.NALU_PPS {
				mask |= 1 << (a.NaluType() - hevc.NALU_VPS)
			}
		}
		if mask == 7 {
			vse.SetType(targets[vse.Type()])
		}
	}
}

func buildTrackChunks(samples []sampleRec, mediaTs uint32, trackIdx uint8) []*mergedChunk {
	var chunks []*mergedChunk
	var cur *mergedChunk
	var curDur, dts uint64
	for _, s := range samples {
		if cur == nil || cur.sdi != uint32(s.sdi) || (mediaTs > 0 && curDur >= uint64(mediaTs)) {
			cur = &mergedChunk{trackIdx: trackIdx, sdi: uint32(s.sdi), startTicks: dts}
			chunks, curDur = append(chunks, cur), 0
		}
		cur.nrSamples, cur.size = cur.nrSamples+1, cur.size+uint64(s.size)
		if s.size > 0 {
			if n := len(cur.ranges); n > 0 && cur.ranges[n-1].offset+cur.ranges[n-1].size == s.offset {
				cur.ranges[n-1].size += uint64(s.size)
			} else {
				cur.ranges = append(cur.ranges, byteRange{s.offset, uint64(s.size)})
			}
		}
		curDur, dts = curDur+uint64(s.dur), dts+uint64(s.dur)
	}
	return chunks
}

func interleaveChunks(vChunks, aChunks []*mergedChunk, vTs, aTs uint32) ([]*mergedChunk, uint64) {
	out, total := make([]*mergedChunk, 0, len(vChunks)+len(aChunks)), uint64(0)
	for vi, ai := 0, 0; vi < len(vChunks) || ai < len(aChunks); {
		pickV := ai >= len(aChunks)
		if !pickV && vi < len(vChunks) {
			hiV, loV := bits.Mul64(vChunks[vi].startTicks, uint64(aTs))
			hiA, loA := bits.Mul64(aChunks[ai].startTicks, uint64(vTs))
			pickV = hiV < hiA || (hiV == hiA && loV <= loA)
		}
		if pickV {
			out, total, vi = append(out, vChunks[vi]), total+vChunks[vi].size, vi+1
		} else {
			out, total, ai = append(out, aChunks[ai]), total+aChunks[ai].size, ai+1
		}
	}
	return out, total
}

func rlePush[T comparable](counts *[]uint32, vals *[]T, v T) {
	if n := len(*vals); n > 0 && (*vals)[n-1] == v {
		(*counts)[n-1]++
		return
	}
	*counts, *vals = append(*counts, 1), append(*vals, v)
}

func finalizeTrackBox(tr *parsedTrack, chunks []*mergedChunk, newTrackID, movieTs uint32, isVideo bool) (bool, uint64, error) {
	if uint64(len(tr.samples)) > math.MaxUint32 {
		return false, 0, fmt.Errorf("too many samples: %d", len(tr.samples))
	}
	stts, stss := &mp4.SttsBox{}, &mp4.StssBox{}
	stsz := &mp4.StszBox{SampleNumber: uint32(len(tr.samples)), SampleSize: make([]uint32, len(tr.samples))}
	cttsCounts, cttsOffsets := []uint32(nil), []int32(nil)
	anyCts, negCts, mediaDur := false, false, tr.endDts-tr.origin
	compEnd, dts := mediaDur, uint64(0)
	for i, s := range tr.samples {
		rlePush(&stts.SampleCount, &stts.SampleTimeDelta, s.dur)
		rlePush(&cttsCounts, &cttsOffsets, s.cts)
		anyCts, negCts, stsz.SampleSize[i] = anyCts || s.cts != 0, negCts || s.cts < 0, s.size
		if !s.nonSync {
			stss.SampleNumber = append(stss.SampleNumber, uint32(i+1))
		}
		if end := int64(dts) + int64(s.cts) + int64(s.dur); end > 0 && uint64(end) > compEnd {
			compEnd = uint64(end)
		}
		dts += uint64(s.dur)
	}
	var ctts *mp4.CttsBox
	if anyCts {
		ctts = &mp4.CttsBox{}
		if negCts {
			ctts.Version = 1
		}
		_ = ctts.AddSampleCountsAndOffset(cttsCounts, cttsOffsets)
	}
	stsc, lastSdi := &mp4.StscBox{}, uint32(0)
	for i, c := range chunks {
		if n := len(stsc.Entries); n == 0 || stsc.Entries[n-1].SamplesPerChunk != c.nrSamples || lastSdi != c.sdi {
			_ = stsc.AddEntry(uint32(i+1), c.nrSamples, c.sdi)
			lastSdi = c.sdi
		}
	}
	stbl, stsd := tr.trak.Mdia.Minf.Stbl, tr.trak.Mdia.Minf.Stbl.Stsd
	*stbl = mp4.StblBox{}
	for _, b := range []mp4.Box{stsd, stts, ctts, stsc, stsz, stss, &mp4.Co64Box{ChunkOffset: make([]uint64, len(chunks))}} {
		if (b == ctts && ctts == nil) || (b == stss && len(stss.SampleNumber) == len(tr.samples)) {
			continue
		}
		stbl.AddChild(b)
	}
	presDur, err := rebaseAndRescaleEdits(tr, mediaDur, compEnd, movieTs)
	if err != nil {
		return false, 0, err
	}
	mdhd, tkhd := tr.trak.Mdia.Mdhd, tr.trak.Tkhd
	mdhd.Duration, mdhd.Version = mediaDur, ver64(mediaDur)
	tkhd.TrackID, tkhd.Flags, tkhd.Duration, tkhd.Version = newTrackID, tkhd.Flags|0x000003, presDur, ver64(presDur)
	if !isVideo && tkhd.Volume == 0 {
		tkhd.Volume = 0x0100
	}
	return ctts != nil && ctts.Version == 1, presDur, nil
}

func rebaseAndRescaleEdits(tr *parsedTrack, mediaDur, compEnd uint64, movieTs uint32) (uint64, error) {
	trak := tr.trak
	var elst *mp4.ElstBox
	if trak.Edts != nil && len(trak.Edts.Elst) > 0 {
		elst = trak.Edts.Elst[0]
		if len(elst.Entries) == 1 && tr.delay == 0 && elst.Entries[0] == (mp4.ElstEntry{MediaRateInteger: 1}) {
			trak.Children, trak.Edts = slices.DeleteFunc(trak.Children, func(b mp4.Box) bool { return b == mp4.Box(trak.Edts) }), nil
			return rescaleDur(mediaDur, tr.mediaTs, movieTs), nil
		}
		for i := range elst.Entries {
			e := &elst.Entries[i]
			if e.SegmentDuration > 0 && tr.movieTs > 0 && tr.movieTs != movieTs {
				e.SegmentDuration = rescaleDur(e.SegmentDuration, tr.movieTs, movieTs)
			}
			if e.MediaTime >= 0 {
				if e.MediaTime > 0 && uint64(e.MediaTime) < tr.origin {
					return 0, fmt.Errorf("invalid elst media time %d for origin %d", e.MediaTime, tr.origin)
				}
				if uint64(e.MediaTime) >= tr.origin {
					e.MediaTime -= int64(tr.origin)
				}
			} else if e.MediaTime != -1 {
				return 0, fmt.Errorf("invalid elst media time %d", e.MediaTime)
			}
		}
		if n := len(elst.Entries); n > 0 && elst.Entries[n-1].SegmentDuration == 0 && elst.Entries[n-1].MediaTime >= 0 && uint64(elst.Entries[n-1].MediaTime) < compEnd {
			elst.Entries[n-1].SegmentDuration = rescaleDur(compEnd-uint64(elst.Entries[n-1].MediaTime), tr.mediaTs, movieTs)
		}
	}
	if tr.delay > 0 {
		empty := mp4.ElstEntry{SegmentDuration: tr.delay, MediaTime: -1, MediaRateInteger: 1}
		if elst == nil {
			elst = &mp4.ElstBox{Entries: []mp4.ElstEntry{empty, {SegmentDuration: rescaleDur(compEnd, tr.mediaTs, movieTs), MediaRateInteger: 1}}}
			trak.AddChild(&mp4.EdtsBox{Elst: []*mp4.ElstBox{elst}, Children: []mp4.Box{elst}})
		} else if len(elst.Entries) > 0 && elst.Entries[0].MediaTime == -1 {
			elst.Entries[0].SegmentDuration += tr.delay
		} else {
			elst.Entries = append([]mp4.ElstEntry{empty}, elst.Entries...)
		}
	}
	if elst == nil || len(elst.Entries) == 0 {
		return rescaleDur(mediaDur, tr.mediaTs, movieTs), nil
	}
	var presDur uint64
	for _, e := range elst.Entries {
		presDur += e.SegmentDuration
		if e.SegmentDuration > math.MaxUint32 || e.MediaTime > math.MaxInt32 || e.MediaTime < math.MinInt32 {
			elst.Version = 1
		}
	}
	return presDur, nil
}

func rescaleDur(dur uint64, from, to uint32) uint64 {
	if from == 0 || from == to {
		return dur
	}
	return (dur/uint64(from))*uint64(to) + ((dur%uint64(from))*uint64(to)+uint64(from)/2)/uint64(from)
}

func writeMergedFile(outputPath string, ftyp *mp4.FtypBox, moov *mp4.MoovBox, mdatHdrSize, totalPayload uint64, chunks []*mergedChunk, srcFiles [2]*os.File, cb MergeProgressHandler) (retErr error) {
	outDir := filepath.Dir(outputPath)
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return fmt.Errorf("remux: mkdir: %w", err)
	}
	tmpFile, err := os.CreateTemp(outDir, ".merge-mp4-*.tmp")
	if err != nil {
		return fmt.Errorf("remux: create temp: %w", err)
	}
	defer func() {
		if retErr != nil {
			_ = tmpFile.Close()
			_ = os.Remove(tmpFile.Name())
		}
	}()
	bw := bufio.NewWriterSize(tmpFile, mergeCopyBufSize)
	if err := errors.Join(ftyp.Encode(bw), moov.Encode(bw), mp4.EncodeHeaderWithSize("mdat", totalPayload+mdatHdrSize, mdatHdrSize == 16, bw)); err != nil {
		return fmt.Errorf("remux: encode header: %w", err)
	}
	copyBuf, written, nextProgressAt := make([]byte, mergeCopyBufSize), uint64(0), uint64(mergeProgressStepBytes)
	for _, c := range chunks {
		src := srcFiles[c.trackIdx]
		for _, r := range c.ranges {
			if _, err := src.Seek(int64(r.offset), io.SeekStart); err != nil {
				return fmt.Errorf("remux: seek sample: %w", err)
			}
			for rem := r.size; rem > 0; {
				step := min(rem, uint64(mergeProgressStepBytes))
				if n, err := io.CopyBuffer(bw, io.LimitReader(src, int64(step)), copyBuf); err != nil || uint64(n) != step {
					return fmt.Errorf("remux: copy sample (%d/%d): %w", n, step, err)
				}
				rem, written = rem-step, written+step
				if cb != nil && written >= nextProgressAt {
					if !cb.OnProgress(min(float64(written)/float64(max(totalPayload, 1)), 0.999)) {
						return errMergeCancelled
					}
					nextProgressAt = written + mergeProgressStepBytes
				}
			}
		}
	}
	if err := errors.Join(bw.Flush(), tmpFile.Close()); err != nil {
		return fmt.Errorf("remux: finish output: %w", err)
	}
	if err := os.Rename(tmpFile.Name(), outputPath); err != nil {
		return fmt.Errorf("remux: rename output: %w", err)
	}
	if cb != nil {
		cb.OnProgress(1.0)
	}
	return nil
}
