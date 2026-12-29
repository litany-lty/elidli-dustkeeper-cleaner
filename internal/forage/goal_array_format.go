package forage

import (
	"bytes"
	"encoding/binary"
	"io"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const (
	goalArrayMaxSize    = 64 << 20
	goalArrayMaxHeader  = 512
	goalArrayMaxMembers = 32
	goalArrayMaxName    = 128
)

// goalArrayFormat is a structural veto only. No payload reads, CRC calculation,
// decompression or evaluation. The caller still verifies identity and contents.
// Maximum bytes requested: NPY 512, NPZ 22 + 32*(46+128+30+128+20+512) = 27670.
func goalArrayFormat(r io.ReaderAt, size int64, ext string) bool {
	if r == nil || size <= 0 || size > goalArrayMaxSize {
		return false
	}
	switch ext {
	case ".npy":
		return goalArrayNPY(r, 0, size)
	case ".npz":
		return goalArrayNPZ(r, size)
	}
	return false
}

func goalArrayRead(r io.ReaderAt, dst []byte, off int64) bool {
	n, err := r.ReadAt(dst, off)
	return n == len(dst) && err == nil
}

// Accept only the canonical v1 dictionary printed by NumPy for primitive
// numeric dtypes. Object, string, structured, boolean and empty arrays stay out.
var goalArrayHeader = regexp.MustCompile(`^\{'descr': '([<>][iuf][248]|[<>]c(?:8|16)|\|[iu]1)', 'fortran_order': (?:True|False), 'shape': \(([0-9, ]*)\), \} *\n$`)

func goalArrayNPY(r io.ReaderAt, off, size int64) bool {
	var pre [10]byte
	if size <= 10 || !goalArrayRead(r, pre[:], off) || string(pre[:8]) != "\x93NUMPY\x01\x00" {
		return false
	}
	header := 10 + int(binary.LittleEndian.Uint16(pre[8:]))
	payload := size - int64(header)
	if header > goalArrayMaxHeader || header%16 != 0 || payload <= 0 {
		return false
	}
	dict := make([]byte, header-10)
	if !goalArrayRead(r, dict, off+10) {
		return false
	}
	fields := goalArrayHeader.FindStringSubmatch(string(dict))
	if fields == nil {
		return false
	}
	width, err := strconv.ParseInt(fields[1][2:], 10, 8)
	if err != nil || width <= 0 {
		return false
	}
	shape := fields[2]
	if shape == "" {
		return payload == width // Scalar.
	}
	dims := strings.Split(shape, ", ")
	if len(dims) > 32 {
		return false
	}
	if len(dims) == 1 {
		var ok bool
		dims[0], ok = strings.CutSuffix(dims[0], ",")
		if !ok {
			return false
		}
	}
	expected := width
	for _, dim := range dims {
		n, err := strconv.ParseInt(dim, 10, 32)
		if err != nil || n <= 0 || dim[0] == '0' || n > payload/expected {
			return false
		}
		expected *= n
	}
	return expected == payload
}

// Require an exact, contiguous ZIP32 directory and STORE-only local records.
// Read the bounded index directly, so untrusted counts never size a ZIP reader.
func goalArrayNPZ(r io.ReaderAt, size int64) bool {
	le := binary.LittleEndian
	d, ok := zipIndex(r, size, goalArrayMaxMembers, (46+goalArrayMaxName)*goalArrayMaxMembers)
	if !ok || d.length > (46+goalArrayMaxName)*int64(d.count) {
		return false
	}
	start, count := d.start, d.count
	index := make([]byte, d.length)
	if !goalArrayRead(r, index, start) {
		return false
	}
	seen := make(map[string]bool)
	var pos int64
	for range count {
		if len(index) < 46 || le.Uint32(index) != 0x02014b50 {
			return false
		}
		c := index[:46]
		n := int(le.Uint16(c[28:]))
		flags := le.Uint16(c[8:])
		// Only DOS/Unix regular files, no descriptors, split volumes, extras,
		// comments, links, special permission bits or internal attributes.
		if n > goalArrayMaxName || 46+n > len(index) || (c[5] != 0 && c[5] != 3) ||
			c[4] != c[6] || flags&^0x800 != 0 || le.Uint16(c[10:]) != 0 ||
			!goalArrayStamp(le.Uint32(c[12:])) || le.Uint64(c[30:]) != 0 ||
			le.Uint32(c[38:])&^uint32(0o100777<<16|0x21) != 0 ||
			int64(le.Uint32(c[42:])) != pos {
			return false
		}
		name := index[46 : 46+n]
		key := strings.ToLower(string(name))
		if !goalArrayName(string(name), flags) || seen[key] {
			return false
		}
		seen[key] = true
		next, ok := goalArrayMember(r, pos, start, c, name)
		if !ok {
			return false
		}
		pos = next
		index = index[46+n:]
	}
	return pos == start && len(index) == 0
}

// DOS timestamps are either absent or valid local calendar fields.
func goalArrayStamp(stamp uint32) bool {
	if stamp == 0 {
		return true
	}
	if stamp&31 > 29 || stamp>>5&63 > 59 || stamp>>11&31 > 23 {
		return false
	}
	year, month, day := 1980+int(stamp>>25), time.Month(stamp>>21&15), int(stamp>>16&31)
	y, m, d := time.Date(year, month, day, 0, 0, 0, 0, time.UTC).Date()
	return y == year && m == month && d == day
}

func goalArrayName(name string, flags uint16) bool {
	stem, ok := strings.CutSuffix(name, ".npy")
	if !ok || stem == "" {
		return false
	}
	for _, c := range stem {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-' {
			continue
		}
		// Exclude compatibility ideographs that may alias another member.
		if flags&0x800 == 0 || !unicode.Is(unicode.Han, c) || !unicode.Is(unicode.Lo, c) ||
			c >= 0xf900 && c <= 0xfaff || c >= 0x2f800 && c <= 0x2fa1f {
			return false
		}
	}
	return true
}

func goalArrayMember(r io.ReaderAt, pos, end int64, c, name []byte) (int64, bool) {
	le := binary.LittleEndian
	size := int64(le.Uint32(c[24:]))
	if size == 0 || size != int64(le.Uint32(c[20:])) {
		return 0, false
	}
	extra := 0
	switch le.Uint16(c[6:]) {
	case 20:
	case 45:
		extra = 20 // numpy.savez uses force_zip64 even for small members.
	default:
		return 0, false
	}
	h := make([]byte, 30+len(name)+extra)
	data := pos + int64(len(h))
	if data+size > end || !goalArrayRead(r, h, pos) || le.Uint32(h) != 0x04034b50 ||
		!bytes.Equal(h[4:18], c[6:20]) || int(le.Uint16(h[26:])) != len(name) ||
		int(le.Uint16(h[28:])) != extra || !bytes.Equal(h[30:30+len(name)], name) {
		return 0, false
	}
	if extra == 0 {
		if !bytes.Equal(h[18:26], c[20:28]) {
			return 0, false
		}
	} else {
		x := h[30+len(name):]
		if le.Uint64(h[18:]) != ^uint64(0) || le.Uint16(x) != 1 || le.Uint16(x[2:]) != 16 ||
			le.Uint64(x[4:]) != uint64(size) || le.Uint64(x[12:]) != uint64(size) {
			return 0, false
		}
	}
	return data + size, goalArrayNPY(r, data, size)
}
