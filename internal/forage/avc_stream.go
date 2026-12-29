package forage

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"math/bits"
	"sort"
)

// This reader deliberately accepts a narrow subset of ISO BMFF. Sizes and
// offsets are untrusted. Never allocate a buffer the size of the movie/mdat.
const (
	avcMaxBoxes   = 65536
	avcMaxTracks  = 128
	avcMaxConfig  = 2 << 20
	avcMaxIndex   = 32 << 20 // packed stsz + stsc + stco/co64
	avcMaxSamples = 4 << 20
	avcMaxChunks  = 2 << 20
	avcMaxSample  = 32 << 20
	avcMaxUnits   = 65536 // per sample
)

var errAVCFormat = errors.New("unsupported or malformed AVC movie")

// avcCount is only a candidate filter. It reads the video sample count, not
// the number of VCL NALs. A match still requires streamAVC and byte comparison.
func avcCount(ctx context.Context, src io.ReaderAt, size int64) (int, error) {
	r := avcSource{ctx: ctx, src: src}
	idx, err := r.index(size)
	if err != nil {
		return 0, err
	}
	return idx.samples, ctx.Err()
}

// streamAVC emits raw NALs in decode order, without start codes. Buffers are
// borrowed, read-only and valid only for the duration of the callback. On any
// error discard the entire comparison, including any already emitted prefix.
// This is a structural parser, not a decoder or a proof of file equivalence.
func streamAVC(ctx context.Context, src io.ReaderAt, size int64, emit func(unit []byte) error) (int, error) {
	if emit == nil {
		return 0, errAVCFormat
	}
	r := avcSource{ctx: ctx, src: src}
	idx, err := r.index(size)
	if err != nil {
		return 0, err
	}
	if err := idx.load(&r); err != nil {
		return 0, err
	}
	if err := idx.validate(&r); err != nil {
		return 0, err
	}
	var scratch []byte
	count := 0
	err = idx.walk(ctx, func(off int64, n int) error {
		if cap(scratch) < n {
			scratch = make([]byte, 1<<bits.Len(uint(n-1)))
		}
		data := scratch[:n:n]
		if err := r.read(off, data); err != nil {
			return err
		}
		vcl, err := idx.config.emitSample(ctx, data, emit)
		if err != nil {
			return err
		}
		if vcl > math.MaxInt-count {
			return errAVCFormat
		}
		count += vcl
		return nil
	}, nil)
	if err != nil {
		return 0, err
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	if count == 0 {
		return 0, errAVCFormat
	}
	return count, nil
}

type avcSpan struct{ start, end int64 }

func (s avcSpan) size() int64 { return s.end - s.start }

type avcSource struct {
	ctx   context.Context
	src   io.ReaderAt
	boxes int
	media []avcSpan
	visualWidth, visualHeight int // sample description metadata, never a match criterion
}

func (r *avcSource) read(off int64, dst []byte) error {
	// Bounded reads also give cancellation points for large I-frames.
	for len(dst) > 0 {
		if err := r.ctx.Err(); err != nil {
			return err
		}
		n := min(len(dst), 256<<10)
		got, err := r.src.ReadAt(dst[:n:n], off)
		if err != nil && (err != io.EOF || got != n) {
			return err
		}
		if got != n {
			return io.ErrUnexpectedEOF
		}
		off += int64(n)
		dst = dst[n:]
	}
	return r.ctx.Err()
}

func (r *avcSource) prefix(s avcSpan, n int) ([]byte, error) {
	if s.size() < int64(n) {
		return nil, errAVCFormat
	}
	buf := make([]byte, n)
	return buf, r.read(s.start, buf)
}

// scan only descends into explicitly selected boxes, to a fixed depth.
func (r *avcSource) scan(s avcSpan, top bool, visit func(string, avcSpan) error) error {
	var head [8]byte
	for s.start < s.end {
		r.boxes++
		if r.boxes > avcMaxBoxes || s.size() < 8 {
			return errAVCFormat
		}
		if err := r.read(s.start, head[:]); err != nil {
			return err
		}
		name := string(head[4:])
		n := int64(binary.BigEndian.Uint32(head[:]))
		header := int64(8)
		switch n {
		case 0:
			if !top || name != "mdat" {
				return errAVCFormat
			}
			n = s.size()
		case 1:
			if s.size() < 16 {
				return errAVCFormat
			}
			if err := r.read(s.start+8, head[:]); err != nil {
				return err
			}
			n = int64(binary.BigEndian.Uint64(head[:]))
			header = 16
		}
		if n < header || n > s.size() {
			return errAVCFormat
		}
		switch name {
		case "moof", "mvex", "mfra", "cmov", "sinf", "senc", "saiz", "saio", "stz2":
			return errAVCFormat
		}
		if err := visit(name, avcSpan{s.start + header, s.start + n}); err != nil {
			return err
		}
		s.start += n
	}
	return nil
}

// pick requires uniqueness of each requested child; unrequested boxes are
// opaque. Callers check required children by size before reading their fields.
func (r *avcSource) pick(s avcSpan, names ...string) (map[string]avcSpan, error) {
	result := make(map[string]avcSpan, len(names))
	err := r.scan(s, false, func(name string, body avcSpan) error {
		for _, want := range names {
			if name == want {
				if _, seen := result[name]; seen {
					return errAVCFormat
				}
				result[name] = body
				break
			}
		}
		return nil
	})
	return result, err
}

func (r *avcSource) index(size int64) (*avcIndex, error) {
	if r.ctx == nil || r.src == nil || size < 8 {
		return nil, errAVCFormat
	}
	var moov avcSpan
	err := r.scan(avcSpan{0, size}, true, func(name string, body avcSpan) error {
		switch name {
		case "moov":
			if moov.start != 0 || body.size() == 0 {
				return errAVCFormat
			}
			moov = body
		case "mdat":
			if body.size() > 0 {
				r.media = append(r.media, body)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if moov.start == 0 || len(r.media) == 0 {
		return nil, errAVCFormat
	}
	var video avcSpan
	tracks := 0
	err = r.scan(moov, false, func(name string, body avcSpan) error {
		if name != "trak" {
			return nil
		}
		tracks++
		if tracks > avcMaxTracks {
			return errAVCFormat
		}
		trak, err := r.pick(body, "mdia")
		if err != nil {
			return err
		}
		mdia, err := r.pick(trak["mdia"], "hdlr", "minf")
		if err != nil {
			return err
		}
		h, err := r.prefix(mdia["hdlr"], 12)
		if err != nil {
			return err
		}
		if binary.BigEndian.Uint32(h) != 0 {
			return errAVCFormat
		}
		if string(h[8:12]) == "vide" {
			if video.start != 0 || mdia["minf"].size() == 0 {
				return errAVCFormat
			}
			video = mdia["minf"]
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if video.start == 0 {
		return nil, errAVCFormat
	}
	minf, err := r.pick(video, "dinf", "stbl")
	if err != nil {
		return nil, err
	}
	if err := r.localReference(minf["dinf"]); err != nil {
		return nil, err
	}
	stbl, err := r.pick(minf["stbl"], "stsd", "stsz", "stsc", "stco", "co64")
	if err != nil {
		return nil, err
	}
	cfg, err := r.description(stbl["stsd"])
	if err != nil {
		return nil, err
	}
	idx := &avcIndex{config: cfg}
	if err := idx.headers(r, stbl); err != nil {
		return nil, err
	}
	return idx, nil
}

// dref and stsd are full boxes with exactly one entry. Never follow a URL,
// path, alias or another data reference, even if its offset happens to fit.
func (r *avcSource) single(s avcSpan, want string) (avcSpan, error) {
	h, err := r.prefix(s, 8)
	if err != nil {
		return avcSpan{}, err
	}
	if binary.BigEndian.Uint64(h) != 1 {
		return avcSpan{}, errAVCFormat
	}
	var found avcSpan
	err = r.scan(avcSpan{s.start + 8, s.end}, false, func(name string, body avcSpan) error {
		if found.start != 0 || name != want {
			return errAVCFormat
		}
		found = body
		return nil
	})
	if err != nil {
		return avcSpan{}, err
	}
	if found.start == 0 {
		return avcSpan{}, errAVCFormat
	}
	return found, nil
}

func (r *avcSource) localReference(dinf avcSpan) error {
	children, err := r.pick(dinf, "dref")
	if err != nil {
		return err
	}
	url, err := r.single(children["dref"], "url ")
	if err != nil {
		return err
	}
	if url.size() != 4 {
		return errAVCFormat
	}
	flags, err := r.prefix(url, 4)
	if err != nil {
		return err
	}
	if binary.BigEndian.Uint32(flags) != 1 {
		return errAVCFormat
	}
	return nil
}

func (r *avcSource) description(stsd avcSpan) (avcConfig, error) {
	entry, err := r.single(stsd, "avc1")
	if err != nil {
		return avcConfig{}, err
	}
	const visualHeader = 78
	h, err := r.prefix(entry, visualHeader)
	if err != nil {
		return avcConfig{}, err
	}
	if binary.BigEndian.Uint16(h[6:]) != 1 {
		return avcConfig{}, errAVCFormat
	}
	boxes, err := r.pick(avcSpan{entry.start + visualHeader, entry.end}, "avcC")
	if err != nil {
		return avcConfig{}, err
	}
	codec := boxes["avcC"]
	if codec.size() < 7 || codec.size() > avcMaxConfig {
		return avcConfig{}, errAVCFormat
	}
	data, err := r.prefix(codec, int(codec.size()))
	if err != nil {
		return avcConfig{}, err
	}
	r.visualWidth = int(binary.BigEndian.Uint16(h[24:26]))
    r.visualHeight = int(binary.BigEndian.Uint16(h[26:28]))
	return parseAVCConfig(data)
}

type avcIndex struct {
	config                  avcConfig
	samples, chunks, width  int
	fixed                   uint32
	sizes, offsets, mapping avcSpan
	sz, co, sc              []byte
}

func (idx *avcIndex) headers(r *avcSource, boxes map[string]avcSpan) error {
	s := boxes["stsz"]
	h, err := r.prefix(s, 12)
	if err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(h[8:])
	idx.fixed = binary.BigEndian.Uint32(h[4:])
	if binary.BigEndian.Uint32(h) != 0 || n == 0 || n > avcMaxSamples || idx.fixed > avcMaxSample {
		return errAVCFormat
	}
	idx.samples = int(n)
	idx.sizes = avcSpan{s.start + 12, s.end}
	if idx.fixed == 0 {
		if idx.sizes.size() != int64(n)*4 {
			return errAVCFormat
		}
	} else if idx.sizes.size() != 0 {
		return errAVCFormat
	}

	off, has32 := boxes["stco"]
	wide, has64 := boxes["co64"]
	if has32 == has64 {
		return errAVCFormat
	}
	idx.width = 4
	if has64 {
		off = wide
		idx.width = 8
	}
	idx.offsets, idx.chunks, err = r.table(off, idx.width, min(idx.samples, avcMaxChunks))
	if err != nil {
		return err
	}
	idx.mapping, _, err = r.table(boxes["stsc"], 12, idx.chunks)
	if err != nil {
		return err
	}
	if idx.sizes.size()+idx.offsets.size()+idx.mapping.size() > avcMaxIndex {
		return errAVCFormat
	}
	return nil
}

func (r *avcSource) table(s avcSpan, width, limit int) (avcSpan, int, error) {
	h, err := r.prefix(s, 8)
	if err != nil {
		return avcSpan{}, 0, err
	}
	n := binary.BigEndian.Uint32(h[4:])
	if binary.BigEndian.Uint32(h) != 0 || n == 0 || n > uint32(limit) || s.size()-8 != int64(width)*int64(n) {
		return avcSpan{}, 0, errAVCFormat
	}
	return avcSpan{s.start + 8, s.end}, int(n), nil
}

func (idx *avcIndex) load(r *avcSource) error {
	var err error
	idx.sz, err = r.prefix(idx.sizes, int(idx.sizes.size()))
	if err != nil {
		return err
	}
	idx.co, err = r.prefix(idx.offsets, int(idx.offsets.size()))
	if err != nil {
		return err
	}
	idx.sc, err = r.prefix(idx.mapping, int(idx.mapping.size()))
	return err
}

// Check every sample size, chunk span and table transition before reading
// any media. Sort only the spans used to detect overlap. Decode order is
// always provided by stsc and the chunk-offset table, never by disk order.
func (idx *avcIndex) validate(r *avcSource) error {
	spans := make([]avcSpan, 0, idx.chunks)
	ordered := true
	err := idx.walk(r.ctx, nil, func(s avcSpan) error {
		if len(spans) != 0 && spans[len(spans)-1].start > s.start {
			ordered = false
		}
		spans = append(spans, s)
		return nil
	})
	if err != nil {
		return err
	}
	if !ordered {
		sort.Slice(spans, func(i, j int) bool { return spans[i].start < spans[j].start })
	}
	media := r.media
	var prev int64
	for _, s := range spans {
		if err := r.ctx.Err(); err != nil {
			return err
		}
		for len(media) > 0 && media[0].end <= s.start {
			media = media[1:]
		}
		if len(media) == 0 || s.start < prev || s.start < media[0].start || s.end > media[0].end {
			return errAVCFormat
		}
		prev = s.end
	}
	return nil
}

func (idx *avcIndex) walk(ctx context.Context, sample func(int64, int) error, chunk func(avcSpan) error) error {
	sc := idx.sc
	be := binary.BigEndian
	if be.Uint32(sc) != 1 {
		return errAVCFormat
	}
	next := uint32(1)
	var per uint32
	seen := 0
	for i := 1; i <= idx.chunks; i++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		if uint32(i) == next {
			per = be.Uint32(sc[4:])
			if per == 0 || be.Uint32(sc[8:]) != 1 {
				return errAVCFormat
			}
			sc = sc[12:]
			next = 0
			if len(sc) > 0 {
				next = be.Uint32(sc)
				if next <= uint32(i) || next > uint32(idx.chunks) {
					return errAVCFormat
				}
			}
		}
		if per > uint32(idx.samples-seen) {
			return errAVCFormat
		}
		row := idx.co[(i-1)*idx.width:]
		start := int64(be.Uint32(row))
		if idx.width == 8 {
			start = int64(be.Uint64(row))
		}
		if start < 0 {
			return errAVCFormat
		}
		off := start
		for j := uint32(0); j < per; j++ {
			if err := ctx.Err(); err != nil {
				return err
			}
			n := idx.fixed
			if n == 0 {
				n = be.Uint32(idx.sz[4*seen:])
			}
			if n == 0 || n > avcMaxSample || off > math.MaxInt64-int64(n) {
				return errAVCFormat
			}
			if sample != nil {
				if err := sample(off, int(n)); err != nil {
					return err
				}
			}
			off += int64(n)
			seen++
		}
		if chunk != nil {
			if err := chunk(avcSpan{start, off}); err != nil {
				return err
			}
		}
	}
	if seen != idx.samples || len(sc) != 0 {
		return errAVCFormat
	}
	return nil
}

type avcConfig struct {
	width    int
	sps, pps [][]byte
}

func parseAVCConfig(data []byte) (avcConfig, error) {
	var c avcConfig
	if len(data) < 7 || data[0] != 1 || data[4]&0xfc != 0xfc || data[5]&0xe0 != 0xe0 || data[4]&3 == 2 {
		return c, errAVCFormat
	}
	c.width = 1 + int(data[4]&3)
	p := data[6:]
	sets := func(count int, kind byte) ([][]byte, error) {
		if count == 0 {
			return nil, errAVCFormat
		}
		out := make([][]byte, 0, count)
		for i := 0; i < count; i++ {
			if len(p) < 2 {
				return nil, errAVCFormat
			}
			n := int(binary.BigEndian.Uint16(p))
			p = p[2:]
			if n == 0 || n > len(p) || avcNALType(p[:n]) != kind {
				return nil, errAVCFormat
			}
			out = append(out, p[:n:n])
			p = p[n:]
		}
		return out, nil
	}
	var err error
	c.sps, err = sets(int(data[5]&31), 7)
	if err != nil || len(p) == 0 {
		return avcConfig{}, errAVCFormat
	}
	count := int(p[0])
	p = p[1:]
	c.pps, err = sets(count, 8)
	if err != nil {
		return avcConfig{}, err
	}
	if len(p) != 0 {
		// Accept high-profile chroma and bit-depth fields with no extra
		// SPS extension NALs. Do not silently drop an unknown extension.
		switch data[1] {
		case 100, 110, 122, 144, 44, 83, 86, 118, 128, 138, 139, 134, 135, 244:
		default:
			return avcConfig{}, errAVCFormat
		}
		if len(p) != 4 || p[0]&0xfc != 0xfc || p[1]&0xf8 != 0xf8 || p[2]&0xf8 != 0xf8 || p[3] != 0 {
			return avcConfig{}, errAVCFormat
		}
	}
	return c, nil
}

func avcNALType(nal []byte) byte {
	if len(nal) < 2 || nal[0]&0x80 != 0 || bytes.Contains(nal, []byte{0, 0, 1}) {
		return 0
	}
	kind := nal[0] & 31
	ref := nal[0]&0x60 != 0
	switch kind {
	case 1, 2, 3, 4, 13:
	case 5, 7, 8:
		if !ref {
			return 0
		}
	case 6, 9, 10, 11, 12:
		if ref {
			return 0
		}
	default:
		return 0
	}
	return kind
}

func (c avcConfig) next(p []byte) ([]byte, []byte, error) {
	if len(p) < c.width {
		return nil, nil, errAVCFormat
	}
	var n uint32
	for _, b := range p[:c.width] {
		n = n<<8 | uint32(b)
	}
	p = p[c.width:]
	if n == 0 || n > uint32(len(p)) {
		return nil, nil, errAVCFormat
	}
	return p[:n:n], p[n:], nil
}

// Access units can contain multiple IDR slices. Parameter sets are inserted
// at most once per access unit. Keep AUD, SEI and every in-band NAL in order;
// if just PPS is present place the missing SPS immediately before that PPS.
func (c avcConfig) emitSample(ctx context.Context, data []byte, emit func([]byte) error) (int, error) {
	vcl, units := 0, 0
	sps, pps, idr := false, false, false
	firstPPS, firstIDR := -1, -1
	for p := data; len(p) > 0; {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		nal, rest, err := c.next(p)
		if err != nil {
			return 0, err
		}
		kind := avcNALType(nal)
		switch kind {
		case 0:
			return 0, errAVCFormat
		case 7:
			if vcl == 0 {
				sps = true
			}
		case 8:
			if vcl == 0 && !pps {
				pps = true
				firstPPS = units
			}
		case 1, 2, 3, 4, 5:
			if vcl == 0 {
				idr = kind == 5
				if idr {
					firstIDR = units
				}
			} else if idr != (kind == 5) {
				return 0, errAVCFormat
			}
			vcl++
		}
		units++
		if units > avcMaxUnits {
			return 0, errAVCFormat
		}
		p = rest
	}
	if vcl == 0 {
		return 0, errAVCFormat
	}
	insertSPS := firstIDR
	if idr && pps {
		insertSPS = firstPPS
	}
	send := func(nal []byte) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		return emit(nal)
	}
	p := data
	for i := 0; i < units; i++ {
		if !sps && i == insertSPS {
			for _, n := range c.sps {
				if err := send(n); err != nil {
					return 0, err
				}
			}
		}
		if !pps && i == firstIDR {
			for _, n := range c.pps {
				if err := send(n); err != nil {
					return 0, err
				}
			}
		}
		nal, rest, err := c.next(p)
		if err != nil {
			return 0, err
		}
		if err := send(nal); err != nil {
			return 0, err
		}
		p = rest
	}
	return vcl, ctx.Err()
}
