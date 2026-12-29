package forage

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"testing"
)

// Synthetic, length-delimited NALs. Their payloads are deliberately opaque;
// the extractor must preserve these bytes rather than interpret or re-encode.
var (
	avcTestSPS = []byte{0x67, 0x64, 0, 31, 0xac}
	avcTestPPS = []byte{0x68, 0xce, 6, 0xe2}
	avcTestIDR = []byte{0x65, 0x88, 0x84}
	avcTestP   = []byte{0x41, 0x9a, 0x20}
	avcTestAUD = []byte{0x09, 0xf0}
	avcTestSEI = []byte{0x06, 0x05, 0, 0, 3, 1, 0x80}
	avcTestGap = []byte("ignored audio payload")
)

func avcTest32(v ...uint32) []byte {
	var out []byte
	for _, x := range v {
		out = binary.BigEndian.AppendUint32(out, x)
	}
	return out
}

func avcTestBox(name string, parts ...[]byte) []byte {
	p := bytes.Join(parts, nil)
	return bytes.Join([][]byte{avcTest32(uint32(len(p) + 8)), []byte(name), p}, nil)
}

func avcTestNALs(width int, units ...[]byte) []byte {
	var out []byte
	for _, n := range units {
		out = append(out, avcTest32(uint32(len(n)))[4-width:]...)
		out = append(out, n...)
	}
	return out
}

type avcTestMovie struct {
	width                               int
	wide, fixed, reverse, extended, eof bool
	chunks                              [][][]byte // chunks in decode order, each containing whole samples
}

func (f avcTestMovie) build() []byte {
	box, words := avcTestBox, avcTest32
	cfg := bytes.Join([][]byte{
		{1, 100, 0, 31, 0xfc | byte(f.width-1), 0xe1}, avcTestNALs(2, avcTestSPS), {1}, avcTestNALs(2, avcTestPPS), {0xfd, 0xf8, 0xf8, 0},
	}, nil)
	h := make([]byte, 78)
	h[7] = 1
	binary.BigEndian.PutUint16(h[24:], 1280)
	binary.BigEndian.PutUint16(h[26:], 720)
	stsd := box("stsd", words(0, 1), box("avc1", h, box("avcC", cfg), box("pasp", words(1, 1))))
	dinf := box("dinf", box("dref", words(0, 1), box("url ", words(1))))
	var sizes, mapping []uint32
	for i, chunk := range f.chunks {
		if i == 0 || len(f.chunks[i-1]) != len(chunk) {
			mapping = append(mapping, uint32(i+1), uint32(len(chunk)), 1)
		}
		for _, s := range chunk {
			sizes = append(sizes, uint32(len(s)))
		}
	}
	stsc := box("stsc", words(0, uint32(len(mapping)/3)), words(mapping...))
	stsz := box("stsz", words(0, 0, uint32(len(sizes))), words(sizes...))
	if f.fixed {
		stsz = box("stsz", words(0, sizes[0], uint32(len(sizes))))
	}
	name, step := "stco", 4
	if f.wide {
		name, step = "co64", 8
	}
	offsets := box(name, words(0, uint32(len(f.chunks))), make([]byte, len(f.chunks)*step))
	stbl := box("stbl", stsd, stsz, stsc, offsets, box("free"))
	handler := func(kind string) []byte { return box("hdlr", words(0, 0), []byte(kind), make([]byte, 13)) }
	video := box("trak", box("mdia", handler("vide"), box("minf", dinf, stbl)))
	audio := box("trak", box("mdia", handler("soun"), box("minf", box("stbl", box("stsz", words(0, 1, 23))))))
	data := append(box("ftyp", []byte("isom"), words(0), []byte("avc1")), box("moov", video, audio)...)
	base := bytes.Index(data, []byte(name)) + 12
	for i := range f.chunks {
		index := i
		if f.reverse {
			index = len(f.chunks) - 1 - i
		}
		content := bytes.Join(f.chunks[index], nil)
		body := bytes.Join([][]byte{avcTestGap, content, avcTestGap}, nil)
		payload := len(data) + 8 + len(avcTestGap)
		var mdat []byte
		switch {
		case f.extended:
			mdat = bytes.Join([][]byte{words(1), []byte("mdat"), binary.BigEndian.AppendUint64(nil, uint64(16+len(body))), body}, nil)
			payload += 8
		case f.eof && i == len(f.chunks)-1:
			mdat = bytes.Join([][]byte{words(0), []byte("mdat"), body}, nil)
		default:
			mdat = box("mdat", body)
		}
		row := data[base+step*index:]
		if f.wide {
			binary.BigEndian.PutUint64(row, uint64(payload))
		} else {
			binary.BigEndian.PutUint32(row, uint32(payload))
		}
		data = append(data, mdat...)
	}
	return data
}

type avcTestReadAt func([]byte, int64) (int, error)

func (f avcTestReadAt) ReadAt(p []byte, off int64) (int, error) { return f(p, off) }

func avcTestProtect(t *testing.T, data []byte, blocked ...avcSpan) io.ReaderAt {
	t.Helper()
	src := bytes.NewReader(data)
	return avcTestReadAt(func(p []byte, off int64) (int, error) {
		end := off + int64(len(p))
		if off < 0 || end > int64(len(data)) {
			t.Fatalf("read outside declared file: %d..%d", off, end)
		}
		for _, s := range blocked {
			if s.start < end && off < s.end {
				t.Fatalf("read %d..%d touches blocked span %+v", off, end, s)
			}
		}
		return src.ReadAt(p, off)
	})
}

func TestAVCStreamDecodeOrderAndSets(t *testing.T) {
	ctx := context.Background()
	sps, pps, idr, p, aud, sei := avcTestSPS, avcTestPPS, avcTestIDR, avcTestP, avcTestAUD, avcTestSEI
	other := []byte{0x65, 0x40, 0x01}
	customSPS := []byte{0x67, 0x42, 0x10, 0x1e, 0xee}
	customPPS := []byte{0x68, 0x53, 0x50}
	for _, width := range []int{1, 2, 4} {
		for _, wide := range []bool{false, true} {
			t.Run(fmt.Sprintf("len%d/wide%t", width, wide), func(t *testing.T) {
				sample := func(units ...[]byte) []byte { return avcTestNALs(width, units...) }
				f := avcTestMovie{width: width, wide: wide, reverse: wide, extended: width == 2, eof: width == 4, chunks: [][][]byte{
					{sample(aud, sei, idr, other), sample(p)},
					{sample(aud, customSPS, customPPS, sei, idr)},
					{sample(sei, idr), sample(customSPS, idr)},
					{sample(customPPS, idr), sample(p)},
				}}
				data := f.build()
				var gaps []avcSpan
				for i := 0; i < len(data); {
					j := bytes.Index(data[i:], avcTestGap)
					if j < 0 {
						break
					}
					i += j
					gaps = append(gaps, avcSpan{int64(i), int64(i + len(avcTestGap))})
					i += len(avcTestGap)
				}
				size := int64(len(data))
				var got [][]byte
				n, err := streamAVC(ctx, avcTestProtect(t, data, gaps...), size, func(n []byte) error {
					if cap(n) != len(n) {
						t.Fatal("borrowed slice exposes adjacent bytes")
					}
					got = append(got, bytes.Clone(n))
					return nil
				})
				want := [][]byte{
					aud, sei, sps, pps, idr, other, p,
					aud, customSPS, customPPS, sei, idr,
					sei, sps, pps, idr, customSPS, pps, idr,
					sps, customPPS, idr, p,
				}
				if err != nil || n != 8 || len(got) != len(want) {
					t.Fatalf("vcl=%d err=%v got=%x", n, err, got)
				}
				for i, w := range want {
					if !bytes.Equal(w, got[i]) {
						t.Fatalf("NAL %d: got %x want %x", i, got[i], w)
					}
				}
				// Count must not read any table rows or media payload.
				var blocked []avcSpan
				for i := 0; i < len(gaps); i += 2 {
					blocked = append(blocked, avcSpan{gaps[i].start, gaps[i+1].end})
				}
				for _, name := range []string{"stsz", "stco", "co64", "stsc"} {
					i := bytes.Index(data, []byte(name))
					if i < 0 {
						continue
					}
					start := i + 12
					if name == "stsz" {
						start += 4
					}
					blocked = append(blocked, avcSpan{int64(start), int64(i-4) + int64(binary.BigEndian.Uint32(data[i-4:]))})
				}
				samples, err := avcCount(ctx, avcTestProtect(t, data, blocked...), size)
				if err != nil || samples != 7 {
					t.Fatalf("count=%d err=%v", samples, err)
				}
			})
		}
	}
}

func TestAVCStreamLargeOffsetsAndFixedStsz(t *testing.T) {
	sample := avcTestNALs(4, avcTestP)
	data := avcTestMovie{width: 4, wide: true, fixed: true, chunks: [][][]byte{{sample, sample}}}.build()
	// A synthetic extended-size free atom displaces all offsets by 8 GiB.
	const gap = int64(8 << 30)
	row := data[bytes.Index(data, []byte("co64"))+12:]
	binary.BigEndian.PutUint64(row, binary.BigEndian.Uint64(row)+uint64(gap))
	header := bytes.Join([][]byte{avcTest32(1), []byte("free"), binary.BigEndian.AppendUint64(nil, uint64(gap))}, nil)
	src := avcTestReadAt(func(p []byte, off int64) (int, error) {
		if off < 16 {
			return bytes.NewReader(header).ReadAt(p, off)
		}
		if off < gap {
			t.Fatal("read into sparse gap")
		}
		return bytes.NewReader(data).ReadAt(p, off-gap)
	})
	n, err := streamAVC(context.Background(), src, gap+int64(len(data)), func(b []byte) error {
		if !bytes.Equal(b, avcTestP) {
			t.Fatalf("unexpected NAL %x", b)
		}
		return nil
	})
	if err != nil || n != 2 {
		t.Fatalf("got n=%d err=%v", n, err)
	}
}

func avcTestShort(wide bool) []byte {
	idr, p := avcTestNALs(4, avcTestIDR), avcTestNALs(4, avcTestP)
	return avcTestMovie{width: 4, wide: wide, chunks: [][][]byte{{idr, p}, {p}}}.build()
}

func TestAVCRejectInvalidIndexBeforeMedia(t *testing.T) {
	for _, wide := range []bool{false, true} {
		good := avcTestShort(wide)
		at := func(name string) int {
			i := bytes.Index(good, []byte(name))
			if name == "avc1" {
				i = bytes.LastIndex(good, []byte(name))
			}
			if i < 0 {
				t.Fatalf("test fixture missing %s", name)
			}
			return i
		}
		name, step := "stco", 4
		put := func(n uint64) []byte {
			if wide {
				return binary.BigEndian.AppendUint64(nil, n)
			}
			return avcTest32(uint32(n))
		}
		if wide {
			name, step = "co64", 8
		}
		o := at(name) + 12
		first := uint64(at("mdat") + 4 + len(avcTestGap))
		end := uint64(at("mdat")-4) + uint64(binary.BigEndian.Uint32(good[at("mdat")-4:]))
		config := at("avcC") + 4
		cases := []struct {
			name  string
			pos   int
			value []byte
		}{
			{"hugeBox", at("moov") - 4, avcTest32(math.MaxUint32)},
			{"truncatedChild", at("trak") - 4, avcTest32(7)},
			{"zeroSizeChild", at("trak") - 4, avcTest32(0)},
			{"missingMoov", at("moov"), []byte("free")},
			{"duplicateMoov", at("ftyp"), []byte("moov")},
			{"missingMedia", at("mdat"), []byte("free")},
			{"movieFragment", at("ftyp"), []byte("moof")},
			{"fragmentDefaults", at("free"), []byte("mvex")},
			{"videoMissing", at("vide"), []byte("soun")},
			{"secondVideo", at("soun"), []byte("vide")},
			{"missingHandler", at("hdlr"), []byte("free")},
			{"badHandlerVersion", at("hdlr") + 4, []byte{1}},
			{"noDref", at("dref"), []byte("free")},
			{"externalURL", at("url ") + 4, avcTest32(0)},
			{"externalURN", at("url "), []byte("urn ")},
			{"manyRefs", at("dref") + 8, avcTest32(2)},
			{"wrongRef", at("avc1") + 10, []byte{0, 2}},
			{"manyDescriptions", at("stsd") + 8, avcTest32(2)},
			{"unsupportedCodec", at("avc1"), []byte("avc3")},
			{"encrypted", at("pasp"), []byte("sinf")},
			{"missingConfig", at("avcC"), []byte("free")},
			{"duplicateConfig", at("pasp"), []byte("avcC")},
			{"badVersion", config, []byte{2}},
			{"reservedNALWidth", config + 4, []byte{0xfe}},
			{"noSPS", config + 5, []byte{0xe0}},
			{"tooLargeSPS", config + 6, []byte{0xff, 0xff}},
			{"wrongSPS", config + 8, []byte{0x68}},
			{"missingPPS", config + 8 + len(avcTestSPS), []byte{0}},
			{"badExtension", at("pasp") - 5, []byte{1}},
			{"sampleCountOverflow", at("stsz") + 12, avcTest32(math.MaxUint32)},
			{"unsupportedSizeBox", at("stsz"), []byte("stz2")},
			{"extraFixedTable", at("stsz") + 8, avcTest32(7)},
			{"missingSampleSize", at("stsz") + 16, avcTest32(0)},
			{"oversizedSample", at("stsz") + 16, avcTest32(avcMaxSample + 1)},
			{"corruptLastSample", at("stsz") + 24, avcTest32(0)},
			{"badStscCount", at("stsc") + 8, avcTest32(1)},
			{"missingChunk1", at("stsc") + 12, avcTest32(2)},
			{"noSamplesInChunk", at("stsc") + 16, avcTest32(0)},
			{"tooManySamples", at("stsc") + 16, avcTest32(math.MaxUint32)},
			{"invalidDescription", at("stsc") + 20, avcTest32(2)},
			{"repeatedStscRow", at("stsc") + 24, avcTest32(1)},
			{"outOfRangeRow", at("stsc") + 24, avcTest32(3)},
			{"overrunSamples", at("stsc") + 28, avcTest32(2)},
			{"underrunSamples", at("stsc") + 16, avcTest32(1)},
			{"wrongOffsetCount", at(name) + 8, avcTest32(3)},
			{"duplicateOffsets", at("free"), []byte(name)},
			{"bothOffsets", at("free"), []byte(map[bool]string{false: "co64", true: "stco"}[wide])},
			{"intoMetadata", o, put(8)},
			{"intoHeader", o, put(uint64(at("mdat")))},
			{"acrossMedia", o, put(end - 1)},
			{"outsideFile", o, put(uint64(len(good)) + 1)},
			{"overlappingChunks", o + step, put(first + 1)},
			{"unsignedOverflow", o, put(math.MaxUint64)},
			{"signedOverflow", o, put(math.MaxInt64 - 1)},
		}
		for _, tc := range cases {
			t.Run(fmt.Sprintf("%s/%s", name, tc.name), func(t *testing.T) {
				data := bytes.Clone(good)
				copy(data[tc.pos:], tc.value)
				// No partial comparison, even with a corrupt final row.
				s := avcTestProtect(t, data, avcSpan{int64(first), int64(end)})
				n, err := streamAVC(context.Background(), s, int64(len(data)), func([]byte) error {
					t.Fatal("emitted a NAL for a malformed index")
					return nil
				})
				if err == nil || n != 0 {
					t.Fatalf("got n=%d err=%v", n, err)
				}
			})
		}
	}
}

func TestAVCStreamRejectMalformedNALs(t *testing.T) {
	encode := func(units ...[]byte) []byte { return avcTestNALs(4, units...) }
	for name, data := range map[string][]byte{
		"empty": avcTest32(0), "overflow": avcTest32(math.MaxUint32), "truncated": {0, 0, 1},
		"startCode": encode([]byte{0x65, 0, 0, 1, 0x66}), "badHeader": encode([]byte{0xe5, 0x88}),
		"headerOnly": encode([]byte{0x65}), "zeroRefIDR": encode([]byte{0x05, 0x11}),
		"unsupported": encode([]byte{0x74, 0x11}), "noVCL": encode(avcTestAUD, avcTestSEI),
		"mixed": encode(avcTestIDR, avcTestP), "tail": append(encode(avcTestIDR), 0),
	} {
		t.Run(name, func(t *testing.T) {
			d := avcTestMovie{width: 4, chunks: [][][]byte{{data}}}.build()
			n, err := streamAVC(context.Background(), bytes.NewReader(d), int64(len(d)), func([]byte) error {
				t.Fatal("callback invoked for a corrupt sample")
				return nil
			})
			if n != 0 || err == nil {
				t.Fatalf("n=%d err=%v", n, err)
			}
		})
	}
}

func TestAVCStreamErrorsAndContext(t *testing.T) {
	data := avcTestShort(false)
	size := int64(len(data))
	src := bytes.NewReader(data)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	never := avcTestReadAt(func([]byte, int64) (int, error) { t.Fatal("read after cancellation"); return 0, io.EOF })
	ignore := func([]byte) error { return nil }
	if _, err := avcCount(ctx, never, size); !errors.Is(err, context.Canceled) {
		t.Fatalf("count: %v", err)
	}
	if _, err := streamAVC(ctx, never, size, ignore); !errors.Is(err, context.Canceled) {
		t.Fatalf("stream: %v", err)
	}
	ctx, cancel = context.WithCancel(context.Background())
	defer cancel()
	calls := 0
	if _, err := streamAVC(ctx, src, size, func([]byte) error { calls++; cancel(); return nil }); !errors.Is(err, context.Canceled) || calls != 1 {
		t.Fatalf("cancel err=%v calls=%d", err, calls)
	}
	sentinel := errors.New("comparison stopped")
	calls = 0
	if _, err := streamAVC(context.Background(), src, size, func([]byte) error { calls++; return sentinel }); !errors.Is(err, sentinel) || calls != 1 {
		t.Fatalf("emit err=%v calls=%d", err, calls)
	}
	bad := avcTestReadAt(func([]byte, int64) (int, error) { return 0, sentinel })
	if _, err := avcCount(context.Background(), bad, size); !errors.Is(err, sentinel) {
		t.Fatalf("reader err=%v", err)
	}
	if _, err := streamAVC(context.Background(), src, size, nil); err == nil {
		t.Fatal("accepted nil callback")
	}
	if _, err := avcCount(context.Background(), nil, size); err == nil {
		t.Fatal("accepted nil ReaderAt")
	}
	for cut := int64(0); cut < size; cut++ {
		if _, err := streamAVC(context.Background(), avcTestProtect(t, data[:cut]), cut, ignore); err == nil {
			t.Fatalf("accepted prefix length %d", cut)
		}
	}
}

func FuzzAVCStreamBounds(f *testing.F) {
	f.Add(avcTestShort(false))
	f.Add(avcTestShort(true))
	f.Add([]byte{})
	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) > 128<<10 {
			return
		}
		src := avcTestProtect(t, data)
		size := int64(len(data))
		samples, countErr := avcCount(context.Background(), src, size)
		seen := 0
		n, err := streamAVC(context.Background(), src, size, func(unit []byte) error {
			if len(unit) == 0 || len(unit) > len(data) {
				t.Fatal("invalid NAL size")
			}
			kind := unit[0] & 31
			if kind >= 1 && kind <= 5 {
				seen++
			}
			return nil
		})
		if err == nil && (countErr != nil || samples < 1 || n < samples || n != seen) {
			t.Fatalf("samples=%d err=%v VCL=%d seen=%d", samples, countErr, n, seen)
		}
	})
}

func TestAVCStreamEveryReadCanFail(t *testing.T) {
	data := avcTestShort(false)
	sentinel := errors.New("read interrupted")
	ignore := func([]byte) error { return nil }
	for fail := 1; fail < 500; fail++ {
		calls := 0
		src := avcTestReadAt(func(p []byte, off int64) (int, error) {
			calls++
			if calls == fail {
				return 0, sentinel
			}
			return bytes.NewReader(data).ReadAt(p, off)
		})
		n, err := streamAVC(context.Background(), src, int64(len(data)), ignore)
		if calls < fail {
			if err != nil || n != 3 {
				t.Fatalf("unexpected final stream result n=%d err=%v", n, err)
			}
			return
		}
		if n != 0 || !errors.Is(err, sentinel) {
			t.Fatalf("read %d: n=%d err=%v", fail, n, err)
		}
	}
	t.Fatal("read loop did not terminate")
}

func TestAVCReadBoundsAndMidSampleCancellation(t *testing.T) {
	large := append([]byte{0x65}, bytes.Repeat([]byte{0x83}, 1<<20)...)
	data := avcTestMovie{width: 4, chunks: [][][]byte{{avcTestNALs(4, large)}}}.build()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	reads := 0
	src := avcTestReadAt(func(p []byte, off int64) (int, error) {
		if len(p) > 256<<10 {
			t.Fatal("unbounded read")
		}
		if len(p) == 256<<10 {
			reads++
			cancel()
		}
		return bytes.NewReader(data).ReadAt(p, off)
	})
	if _, err := streamAVC(ctx, src, int64(len(data)), func([]byte) error { t.Fatal("emitted after cancellation"); return nil }); !errors.Is(err, context.Canceled) || reads != 1 {
		t.Fatalf("cancel during sample: %v, large reads %d", err, reads)
	}
}

func TestAVCStreamMultipleParameterSets(t *testing.T) {
	sps2, pps2 := []byte{0x67, 0x42, 0x20, 0x1e}, []byte{0x68, 0x35, 0x84}
	data := bytes.Join([][]byte{
		{1, 66, 0, 31, 0xff, 0xe2}, avcTestNALs(2, avcTestSPS, sps2), {2}, avcTestNALs(2, avcTestPPS, pps2),
	}, nil)
	cfg, err := parseAVCConfig(data)
	if err != nil {
		t.Fatal(err)
	}
	want := [][]byte{avcTestSPS, sps2, avcTestPPS, pps2, avcTestIDR}
	at := 0
	count, err := cfg.emitSample(context.Background(), avcTestNALs(4, avcTestIDR), func(p []byte) error {
		if at >= len(want) || !bytes.Equal(p, want[at]) {
			t.Fatalf("unit %d = %x", at, p)
		}
		at++
		return nil
	})
	if err != nil || count != 1 || at != len(want) {
		t.Fatalf("err=%v count=%d units=%d", err, count, at)
	}
}
