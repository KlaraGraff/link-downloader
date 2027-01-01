package remux

import (
	"bytes"
	"errors"

	"github.com/bluenviron/mediacommon/v2/pkg/codecs/mpeg4audio"
)

var (
	errParameterSetsChange = errors.New("remux: the video format changes in the middle of the stream")
	errAudioFormatChange   = errors.New("remux: the audio format changes in the middle of the stream")
)

// keepSet remembers the first parameter set. Our MP4 tracks hold only one, so frames that need another
// one would decode to garbage.
func keepSet(set *[]byte, nalu []byte) error {
	nalu = bytes.TrimRight(nalu, "\x00") // padding between NAL units
	if *set == nil {
		*set = append([]byte(nil), nalu...)
	} else if !bytes.Equal(*set, nalu) {
		return errParameterSetsChange
	}
	return nil
}

// cutADTS splits data into whole AAC frames and the start of a frame that ends in the next PES packet.
func cutADTS(data []byte) (frames mpeg4audio.ADTSPackets, rest []byte, err error) {
	for len(data) > 0 {
		if data[0] != 0xff || (len(data) > 1 && data[1]>>4 != 0x0f) {
			return nil, nil, errors.New("invalid ADTS")
		}
		if len(data) < 7 {
			break
		}
		size := int(data[3]&0x03)<<11 | int(data[4])<<3 | int(data[5]>>5)
		if size >= 7 && size > len(data) {
			break
		}
		if size < 7 {
			return nil, nil, errors.New("invalid ADTS")
		}
		if err := frames.Unmarshal(data[:size]); err != nil {
			return nil, nil, err
		}
		data = data[size:]
	}
	return frames, data, nil
}

// handleADTS does the work of Reader.OnDataMPEG4Audio, which hides the sample rate and channels of the
// frames: a joined part with another format would play at the wrong speed.
func (tb *trackBuilder) handleADTS(store *payloadStore, pts90 int64, data []byte) error {
	// A PES packet is stamped with the time of the first frame that starts in it.
	started, startPTS := 0, pts90
	frames, rest, err := cutADTS(append(tb.adtsRest, data...))
	if len(tb.adtsRest) > 0 {
		if err != nil { // the unfinished frame was cut off at a joint
			frames, rest, err = cutADTS(data)
		} else {
			started, startPTS = -1, tb.adtsRestPTS
		}
	}
	if err != nil {
		tb.adtsRest = nil
		return nil // not counted in tb.pes, so it counts as lost
	}
	tb.pes++
	tb.adtsRest = append([]byte(nil), rest...)
	if len(frames) == 0 {
		tb.adtsRestPTS = startPTS
		return nil
	}
	tb.adtsRestPTS = pts90 + int64(started+len(frames))*tb.audioFrameSamples*mpegtsClock/int64(tb.timeScale)
	aus := make([][]byte, len(frames))
	for i, f := range frames {
		if f.Type != tb.aac.Type || f.SampleRate != tb.aac.SampleRate || f.ChannelConfig != tb.aac.ChannelConfig {
			return errAudioFormatChange
		}
		aus[i] = f.AU
	}
	return tb.handleMPEG4Audio(store, startPTS, aus)
}
