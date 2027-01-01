package remux

import (
	"bytes"
	"errors"
	"io"
	"slices"
)

const tsPacketSize = 188

var (
	errStreamsChange = errors.New("remux: the audio or video streams change in the middle of the file")
	errNotTS         = errors.New("remux: a part of the file is not MPEG-TS")
)

type tsStream struct {
	kind        byte
	descriptors []byte
	bluray      bool
}

// isData reports whether the stream never holds audio or video: private sections, timed metadata
// (ID3 in HLS) or SCTE-35 ad markers. Blu-ray uses the SCTE-35 number for DTS sound.
func (s tsStream) isData() bool {
	return s.kind == 0x05 || s.kind == 0x15 || (s.kind == 0x86 && !s.bluray)
}

// tsWatch passes the packets on to the MPEG-TS reader. The reader follows the first program map only and
// drops what it cannot parse without saying on which track, so both are checked here.
type tsWatch struct {
	r        io.Reader
	raw      []byte // read, not yet checked
	ready    []byte // checked
	passed   int    // part of ready that was passed on
	counters map[uint16]*tsCounter
	sections map[uint16][]byte // unfinished program map per PID
	lastPMT  []byte
	streams  map[uint16]tsStream // from the first program map
	starts   map[uint16]int      // payloads that started, per PID
	pes      map[uint16]int      // those that are PES packets
	skipped  int                 // bytes that belong to no packet
	err      error
}

// tsCounter is the continuity counter of one PID, as read and as passed on.
type tsCounter struct {
	in, out byte
	start   [tsPacketSize]byte // last packet that started a payload
}

func newTSWatch(r io.Reader) *tsWatch {
	return &tsWatch{r: r, counters: map[uint16]*tsCounter{}, sections: map[uint16][]byte{}, starts: map[uint16]int{}, pes: map[uint16]int{}}
}

func (w *tsWatch) Read(p []byte) (int, error) {
	for w.passed == len(w.ready) {
		w.ready, w.passed = w.ready[:0], 0
		kept := len(w.raw)
		w.raw = slices.Grow(w.raw, 256<<10)[:kept+256<<10]
		n, err := w.r.Read(w.raw[kept:])
		w.raw = w.raw[:kept+n]
		data := w.raw
		for len(data) >= tsPacketSize {
			if data[0] != 0x47 {
				data = data[1:]
				w.skipped++
				continue
			}
			if !w.packet(data[:tsPacketSize]) {
				w.ready = append(w.ready, data[:tsPacketSize]...)
			}
			data = data[tsPacketSize:]
		}
		w.raw = w.raw[:copy(w.raw, data)]
		if len(w.ready) == 0 && err != nil {
			return 0, err
		}
	}
	n := copy(p, w.ready[w.passed:])
	w.passed += n
	return n, nil
}

// count closes the jump of the continuity counter where a new payload starts. Each part of a joined
// stream counts from its own start, and the reader would throw away the picture before the jump.
// A jump inside a payload is a real loss and stays. It reports whether p repeats the packet before it.
func (w *tsWatch) count(pid uint16, p []byte, start bool) (repeated bool) {
	in := p[3] & 0x0f
	c := w.counters[pid]
	if c == nil {
		c = &tsCounter{in: in, out: in}
		w.counters[pid] = c
	} else if !start {
		c.out += in - c.in
	} else if in == c.in && bytes.Equal(p, c.start[:]) {
		repeated = true
	} else {
		c.out++
	}
	c.in = in
	if start {
		copy(c.start[:], p)
	}
	p[3] = p[3]&0xf0 | c.out&0x0f
	return repeated
}

// check says, at the end of the file, whether the reader could miss a part of it. A cut-off packet at a
// joint or a stray packet is not a part.
func (w *tsWatch) check() error {
	if w.err != nil {
		return w.err
	}
	if w.skipped > 5*tsPacketSize {
		return errNotTS
	}
	for pid, n := range w.pes {
		if _, known := w.streams[pid]; !known && n > 2 && w.streams != nil {
			return errStreamsChange
		}
	}
	return nil
}

// packet looks at one packet and reports whether it only repeats the one before it.
func (w *tsWatch) packet(p []byte) (repeated bool) {
	pid, start := uint16(p[1]&0x1f)<<8|uint16(p[2]), p[1]&0x40 != 0
	pos := 4
	if p[3]&0x20 != 0 {
		pos += 1 + int(p[4])
	}
	if p[3]&0x10 == 0 {
		return false
	}
	if w.count(pid, p, start) {
		return true
	}
	if pos >= len(p) {
		return false
	}
	payload := p[pos:]
	if start {
		delete(w.sections, pid)
		w.starts[pid]++
		if bytes.HasPrefix(payload, []byte{0, 0, 1}) {
			w.pes[pid]++
			return false
		}
		pointer := 1 + int(payload[0])
		if pointer >= len(payload) || payload[pointer] != 2 {
			return false
		}
		payload = payload[pointer:]
	} else if w.sections[pid] == nil {
		return false
	}
	section := append(w.sections[pid], payload...)
	w.sections[pid] = section
	if len(section) < 3 {
		return false
	}
	if size := 3 + int(section[1]&0x0f)<<8 + int(section[2]); len(section) >= size {
		delete(w.sections, pid)
		w.programMap(section[:size])
	}
	return false
}

func (w *tsWatch) programMap(s []byte) {
	// A damaged map, or one marked "not yet valid", says nothing about the streams.
	if bytes.Equal(s, w.lastPMT) || len(s) < 16 || crc32MPEG(s) != 0 || s[5]&1 == 0 {
		return
	}
	w.lastPMT = append([]byte(nil), s...)
	body, skip := s[12:len(s)-4], int(s[10]&0x0f)<<8|int(s[11])
	if skip > len(body) {
		return
	}
	bluray := bytes.Contains(body[:skip], []byte("HDMV"))
	streams := map[uint16]tsStream{}
	for body = body[skip:]; len(body) >= 5; {
		size := 5 + int(body[3]&0x0f)<<8 + int(body[4])
		if size > len(body) {
			return
		}
		streams[uint16(body[1]&0x1f)<<8|uint16(body[2])] = tsStream{
			kind: body[0], descriptors: append([]byte(nil), body[5:size]...), bluray: bluray}
		body = body[size:]
	}
	if w.streams == nil {
		w.streams = streams
		return
	}
	for pid, s := range streams {
		first, known := w.streams[pid]
		if s.isData() && (!known || first.isData()) {
			w.streams[pid] = s
			continue
		}
		// Type 6 is "private data": only its descriptors say what it is.
		if !known || first.kind != s.kind || (s.kind == 0x06 && !bytes.Equal(first.descriptors, s.descriptors)) {
			w.err = errStreamsChange
		}
	}
}

// crc32MPEG is the checksum of PSI sections; it is 0 over a whole intact section.
func crc32MPEG(data []byte) uint32 {
	crc := uint32(0xffffffff)
	for _, b := range data {
		crc ^= uint32(b) << 24
		for range 8 {
			if crc&0x80000000 != 0 {
				crc = crc<<1 ^ 0x04c11db7
			} else {
				crc <<= 1
			}
		}
	}
	return crc
}
