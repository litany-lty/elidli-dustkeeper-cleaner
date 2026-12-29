package forage

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"io"
	"strings"
	"testing"
	"unicode/utf8"
)

func goalArrayTestNPY(header int, dtype, order, shape string, payload int) []byte {
	dict := fmt.Sprintf("{'descr': '%s', 'fortran_order': %s, 'shape': (%s), }", dtype, order, shape)
	b := make([]byte, header+payload)
	copy(b, "\x93NUMPY\x01\x00")
	binary.LittleEndian.PutUint16(b[8:], uint16(header-10))
	copy(b[10:], dict+strings.Repeat(" ", header-11-len(dict))+"\n")
	return b
}

func goalArrayTestCheck(t *testing.T, data []byte, ext string, want bool) {
	t.Helper()
	if got := goalArrayFormat(bytes.NewReader(data), int64(len(data)), ext); got != want {
		t.Fatalf("format(%q, %d bytes) = %v, want %v", ext, len(data), got, want)
	}
}

func TestGoalArrayNPY(t *testing.T) {
	for _, tc := range []struct {
		dtype, order, shape string
		payload             int
	}{
		{"<f8", "False", "123, 45", 123 * 45 * 8},
		{"<f4", "True", "2, 3, 4", 96},
		{"<i8", "False", "8,", 64},
		{">u2", "True", "", 2},
		{"|i1", "False", "3,", 3},
		{"|u1", "False", "2, 3", 6},
		{"<f2", "False", "1,", 2},
		{"<c8", "False", "1,", 8},
		{">c16", "True", "1,", 16},
	} {
		goalArrayTestCheck(t, goalArrayTestNPY(128, tc.dtype, tc.order, tc.shape, tc.payload), ".npy", true)
	}
	for _, dtype := range []string{
		"|O", "|O8", "<O8", "|S8", "|V8", "<U2", "|b1", "<M8",
		"<f1", "<f16", "|f8", ">c4", "i8", "f8', 'descr': '<f8",
	} {
		goalArrayTestCheck(t, goalArrayTestNPY(128, dtype, "False", "1,", 8), ".npy", false)
	}
	for _, shape := range []string{
		"1", "0,", "-1,", "01,", "1,,", "1, ", "1.0,", "2, 2", "1, 1,",
		strings.Repeat("1, ", 32) + "1", strings.Repeat("9", 80) + ",", "65536, 65536, 65536, 65536",
		"foo(),", "1,), 'extra': (1,",
	} {
		goalArrayTestCheck(t, goalArrayTestNPY(256, "<i8", "True", shape, 8), ".npy", false)
	}
	goalArrayTestCheck(t, goalArrayTestNPY(128, "<f8", "1", "1,", 8), ".npy", false)
	goalArrayTestCheck(t, goalArrayTestNPY(128, "<f8", "False", "0,", 0), ".npy", false)
	goalArrayTestCheck(t, goalArrayTestNPY(127, "<f8", "True", "1,", 8), ".npy", false)
	goalArrayTestCheck(t, goalArrayTestNPY(528, "<f8", "True", "1,", 8), ".npy", false)

	valid := goalArrayTestNPY(128, "<i8", "False", "1,", 8)
	for _, at := range []int{0, 6, 7, 8, 9, 10, 126, 127} {
		b := bytes.Clone(valid)
		b[at] ^= 1
		goalArrayTestCheck(t, b, ".npy", false)
	}
	for i := range len(valid) {
		goalArrayTestCheck(t, valid[:i], ".npy", false)
	}
	goalArrayTestCheck(t, append(valid, 0), ".npy", false)
	goalArrayTestCheck(t, valid, ".npz", false)
	goalArrayTestCheck(t, valid, ".zip", false)
}

// Create seekable STORE records with or without NumPy's local ZIP64 extension.
func goalArrayTestNPZ(data []byte, zip64 bool, names ...string) []byte {
	le := binary.LittleEndian
	var files, dir []byte
	for _, name := range names {
		version, extra := byte(20), 0
		if zip64 {
			version, extra = 45, 20
		}
		h := make([]byte, 30+len(name)+extra)
		le.PutUint32(h, 0x04034b50)
		h[4] = version
		if utf8.RuneCountInString(name) != len(name) {
			le.PutUint16(h[6:], 0x800)
		}
		le.PutUint16(h[12:], 33)
		le.PutUint32(h[14:], crc32.ChecksumIEEE(data))
		le.PutUint32(h[18:], uint32(len(data)))
		le.PutUint32(h[22:], uint32(len(data)))
		le.PutUint16(h[26:], uint16(len(name)))
		copy(h[30:], name)
		c := make([]byte, 46+len(name))
		le.PutUint32(c, 0x02014b50)
		c[4], c[5] = version, 3
		copy(c[6:], h[4:28])
		le.PutUint32(c[38:], 0o600<<16)
		le.PutUint32(c[42:], uint32(len(files)))
		copy(c[46:], name)
		if zip64 {
			le.PutUint64(h[18:], ^uint64(0))
			le.PutUint16(h[28:], 20)
			x := h[30+len(name):]
			le.PutUint16(x, 1)
			le.PutUint16(x[2:], 16)
			le.PutUint64(x[4:], uint64(len(data)))
			le.PutUint64(x[12:], uint64(len(data)))
		}
		files = append(files, h...)
		files = append(files, data...)
		dir = append(dir, c...)
	}
	tail := make([]byte, 22)
	le.PutUint32(tail, 0x06054b50)
	le.PutUint16(tail[8:], uint16(len(names)))
	le.PutUint16(tail[10:], uint16(len(names)))
	le.PutUint32(tail[12:], uint32(len(dir)))
	le.PutUint32(tail[16:], uint32(len(files)))
	return append(append(files, dir...), tail...)
}

func TestGoalArrayNPZ(t *testing.T) {
	// Independent fixture from Python zipfile.open(..., "w", force_zip64=True)
	// with synthetic zero arrays, Unicode and ASCII member names, no user data.
	py, err := base64.StdEncoding.DecodeString(
		"UEsDBC0AAAgAAAAAIQCFsLas//////////8MABQA5qC35pysXzEubnB5AQAQAIgAAAAAAAAAiAAAAAAAAACT" +
			"TlVNUFkBAHYAeydkZXNjcic6ICc8ZjQnLCAnZm9ydHJhbl9vcmRlcic6IEZhbHNlLCAnc2hhcGUnOiAoMiwp" +
			"LCB9ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg" +
			"CgAAAAAAAAAAUEsDBC0AAAAAAAAAIQDgalEF//////////8JABQAYXJyXzAubnB5AQAQAJAAAAAAAAAAkAAA" +
			"AAAAAACTTlVNUFkBAHYAeydkZXNjcic6ICc8aTgnLCAnZm9ydHJhbl9vcmRlcic6IEZhbHNlLCAnc2hhcGUn" +
			"OiAoMiwpLCB9ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg" +
			"ICAgICAgCgAAAAAAAAAAAAAAAAAAAABQSwECLQMtAAAIAAAAACEAhbC2rIgAAACIAAAADAAAAAAAAAAAAAAA" +
			"gAEAAAAA5qC35pysXzEubnB5UEsBAi0DLQAAAAAAAAAhAOBqUQWQAAAAkAAAAAkAAAAAAAAAAAAAAIABxgAA" +
			"AGFycl8wLm5weVBLBQYAAAAAAgACAHEAAACRAQAAAAA=")
	if err != nil {
		t.Fatal(err)
	}
	goalArrayTestCheck(t, py, ".npz", true)
	data := goalArrayTestNPY(128, "<f4", "True", "4, 2", 32)
	for _, count := range []int{1, 7, 16, 32, 33} {
		names := make([]string, count)
		for i := range names {
			names[i] = fmt.Sprintf("样本_arr-%02d.npy", i)
		}
		for _, zip64 := range []bool{false, true} {
			goalArrayTestCheck(t, goalArrayTestNPZ(data, zip64, names...), ".npz", count <= 32)
		}
	}
	for _, name := range []string{
		"", ".npy", "file.json", "file.txt.npy", "../file.npy", "dir/file.npy", "a\\x.npy",
		"a:b.npy", "a\x00b.npy", "α.npy", "\xff.npy", "﨑.npy", "々.npy", strings.Repeat("a", 125) + ".npy",
	} {
		goalArrayTestCheck(t, goalArrayTestNPZ(data, true, name), ".npz", false)
	}
	for _, duplicate := range []string{"A.npy", "a.npy"} {
		goalArrayTestCheck(t, goalArrayTestNPZ(data, true, "A.npy", duplicate), ".npz", false)
	}
	goalArrayTestCheck(t, goalArrayTestNPZ(data, true), ".npz", false)
	goalArrayTestCheck(t, goalArrayTestNPZ(goalArrayTestNPY(128, "|O", "False", "1,", 8), true, "a.npy"), ".npz", false)
	goalArrayTestCheck(t, goalArrayTestNPZ(append(data, 0), true, "a.npy"), ".npz", false)
}

func TestGoalArrayNPZCorruption(t *testing.T) {
	data := goalArrayTestNPY(128, "<f8", "False", "2,", 16)
	archive := goalArrayTestNPZ(data, true, "中文.npy", "b.npy")
	tail := len(archive) - 22
	le := binary.LittleEndian
	c := int(le.Uint32(archive[tail+16:]))
	x := 30 + len("中文.npy")
	for label, at := range map[string]int{
		"tail": tail, "disk": tail + 4, "directory disk": tail + 6, "disk count": tail + 8,
		"count": tail + 10, "length": tail + 12, "offset": tail + 16, "archive comment": tail + 20,
		"directory": c, "creator": c + 4, "version": c + 6, "flags": c + 8, "method": c + 10,
		"timestamp": c + 12, "CRC": c + 16, "compressed size": c + 20, "size": c + 24,
		"name length": c + 28, "central extra": c + 30, "member comment": c + 32, "split": c + 34,
		"internal attributes": c + 36, "local offset": c + 42, "central name": c + 46,
		"second member offset": c + 46 + len("中文.npy") + 42, "local signature": 0, "local version": 4,
		"local flags": 6, "local method": 8, "local CRC": 14, "local packed size": 18,
		"local raw size": 22, "local name length": 26, "local extra length": 28, "local name": 30,
		"zip64 id": x, "zip64 length": x + 2, "zip64 size": x + 4, "zip64 packed size": x + 12,
		"zip64 overflow": x + 19, "embedded array": x + 20,
	} {
		t.Run(label, func(t *testing.T) {
			b := bytes.Clone(archive)
			b[at] ^= 1
			goalArrayTestCheck(t, b, ".npz", false)
		})
	}
	for _, flags := range []uint16{0, 0x801, 0x808, 0x840, 0xffff} {
		b := bytes.Clone(archive)
		le.PutUint16(b[6:], flags)
		le.PutUint16(b[c+8:], flags)
		goalArrayTestCheck(t, b, ".npz", false)
	}
	for _, attr := range []uint32{0o120777 << 16, 0o040755 << 16, 0o106755 << 16, 0x10, 0x400} {
		b := bytes.Clone(archive)
		le.PutUint32(b[c+38:], attr)
		goalArrayTestCheck(t, b, ".npz", false)
	}
	for _, stamp := range []uint32{0x0021001f, 0x0021f800, 0x005f0000, 0x01a10000} {
		b := bytes.Clone(archive)
		le.PutUint32(b[10:], stamp)
		le.PutUint32(b[c+12:], stamp)
		goalArrayTestCheck(t, b, ".npz", false)
	}
	badVersion := bytes.Clone(archive)
	badVersion[4], badVersion[c+4], badVersion[c+6] = 63, 63, 63
	goalArrayTestCheck(t, badVersion, ".npz", false)
	deflated := bytes.Clone(archive)
	deflated[8], deflated[c+10] = 8, 8
	goalArrayTestCheck(t, deflated, ".npz", false)
	bomb := bytes.Clone(archive)
	le.PutUint64(bomb[c+20:], ^uint64(0))
	le.PutUint64(bomb[x+4:], 0xffffffff)
	le.PutUint64(bomb[x+12:], 0xffffffff)
	goalArrayTestCheck(t, bomb, ".npz", false)
	plain := goalArrayTestNPZ(data, false, "arr.npy")
	plain[18] ^= 1
	goalArrayTestCheck(t, plain, ".npz", false)
	for i := range len(archive) {
		goalArrayTestCheck(t, archive[:i], ".npz", false)
	}
	goalArrayTestCheck(t, append(archive, 0), ".npz", false)
}

type goalArrayTestReader struct {
	t                        *testing.T
	r                        *bytes.Reader
	requested, calls, failAt int
}

func (r *goalArrayTestReader) ReadAt(p []byte, off int64) (int, error) {
	r.calls++
	r.requested += len(p)
	if off < 0 || off+int64(len(p)) > r.r.Size() || r.requested > 27670 {
		r.t.Fatalf("out of bounds read: %d bytes at %d, cumulative %d", len(p), off, r.requested)
	}
	if r.calls == r.failAt {
		return len(p) - 1, io.ErrUnexpectedEOF
	}
	return r.r.ReadAt(p, off)
}

func TestGoalArrayReadBudget(t *testing.T) {
	data := goalArrayTestNPY(512, "<f8", "False", "100,", 800)
	names := make([]string, 32)
	for i := range names {
		names[i] = fmt.Sprintf("%0124d.npy", i)
	}
	archive := goalArrayTestNPZ(data, true, names...)
	for _, tc := range []struct {
		ext  string
		data []byte
		want int
	}{
		{".npy", data, 512}, {".npz", archive, 27670},
	} {
		r := &goalArrayTestReader{t: t, r: bytes.NewReader(tc.data)}
		if !goalArrayFormat(r, int64(len(tc.data)), tc.ext) || r.requested != tc.want {
			t.Fatalf("%s requested %d bytes, want %d", tc.ext, r.requested, tc.want)
		}
		for fail := 1; fail <= r.calls; fail++ {
			broken := &goalArrayTestReader{t: t, r: r.r, failAt: fail}
			if goalArrayFormat(broken, int64(len(tc.data)), tc.ext) {
				t.Fatalf("accepted short read at call %d", fail)
			}
		}
		for _, size := range []int64{-1, 0, 64<<20 + 1, 1 << 62} {
			before := r.calls
			if goalArrayFormat(r, size, tc.ext) || r.calls != before {
				t.Fatal("read outside allowed size range")
			}
		}
	}
	// The advertised file size is authoritative. Only the NPY header is read.
	header := goalArrayTestNPY(128, "|u1", "False", fmt.Sprintf("%d,", (64<<20)-128), 0)
	if !goalArrayFormat(bytes.NewReader(header), 64<<20, ".npy") {
		t.Fatal("rejected an exactly 64 MiB array")
	}
	for _, addr := range []int{8, 10, 12, 16} {
		b := bytes.Clone(archive)
		binary.LittleEndian.PutUint32(b[len(b)-22+addr:], ^uint32(0))
		r := &goalArrayTestReader{t: t, r: bytes.NewReader(b)}
		if goalArrayFormat(r, int64(len(b)), ".npz") || r.requested != 22 {
			t.Fatal("read past malformed EOCD")
		}
	}
}
