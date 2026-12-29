package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf16"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// Metadata for comparison only. A digest identifies exact bytes, not a signer.
type deepAPKIdentity struct {
	Package, Version, Digest string
	Code                     int64
}

var errDeepAPK = errors.New("无法可靠核对安装包")

const (
	apkOpenFlags     = unix.O_NOFOLLOW_ANY | unix.O_CLOEXEC | unix.O_NONBLOCK
	apkManifest      = "AndroidManifest.xml"
	apkManifestLimit = 4 << 20
	apkNone          = 0xffffffff
)

// Avoid even a metadata lookup inside a known remote or automounted path.
// Use cached mount information, then verify the actual open descriptor too.
func apkLocalPath(p string) bool {
	n, err := unix.Getfsstat(nil, unix.MNT_NOWAIT)
	if err != nil || n < 1 || n > 4096 {
		return false
	}
	mounts := make([]unix.Statfs_t, n+1)
	n, err = unix.Getfsstat(mounts, unix.MNT_NOWAIT)
	if err != nil || n < 1 || n >= len(mounts) {
		return false
	}
	for i := range mounts[:n] {
		fs := &mounts[i]
		if fs.Flags&unix.MNT_LOCAL != 0 && unix.ByteSliceToString(fs.Fstypename[:]) != "autofs" {
			continue
		}
		m := unix.ByteSliceToString(fs.Mntonname[:])
		if m != "" && len(p) > len(m) && p[len(m)] == '/' && strings.EqualFold(p[:len(m)], m) {
			return false
		}
	}
	return true
}

// Check the file without opening its data fork first. In particular, opening a
// dataless file for reading can cause File Provider to fetch it.
func apkStat(fd int) (unix.Stat_t, bool) {
	var s unix.Stat_t
	var fs unix.Statfs_t
	ok := unix.Fstat(fd, &s) == nil && s.Mode&unix.S_IFMT == unix.S_IFREG &&
		s.Nlink == 1 && s.Ino != 0 && s.Flags&unix.SF_DATALESS == 0 && s.Blocks > 0 &&
		s.Size >= 22 && s.Size <= 4<<30 && unix.Fstatfs(fd, &fs) == nil && fs.Flags&unix.MNT_LOCAL != 0
	return s, ok
}

func apkPathStat(p string) (unix.Stat_t, bool) {
	fd, err := unix.Open(p, apkOpenFlags|unix.O_EVTONLY, 0)
	if err != nil {
		return unix.Stat_t{}, false
	}
	defer unix.Close(fd)
	return apkStat(fd)
}

func apkSame(a, b unix.Stat_t) bool {
	return a.Dev == b.Dev && a.Ino == b.Ino && a.Size == b.Size && a.Mtim == b.Mtim && a.Ctim == b.Ctim
}

type apkReader struct {
	ctx context.Context
	f   *os.File
}

func (r apkReader) ReadAt(p []byte, off int64) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.f.ReadAt(p, off)
}

func deepAPKProof(ctx context.Context, absolute string) (deepAPKIdentity, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	fail := func() (deepAPKIdentity, error) {
		if err := ctx.Err(); err != nil {
			return deepAPKIdentity{}, err
		}
		return deepAPKIdentity{}, errDeepAPK
	}
	if ctx.Err() != nil || !filepath.IsAbs(absolute) || filepath.Clean(absolute) != absolute ||
		!strings.EqualFold(filepath.Ext(absolute), ".apk") || !apkLocalPath(absolute) {
		return fail()
	}
	before, ok := apkPathStat(absolute)
	if !ok || ctx.Err() != nil {
		return fail()
	}
	fd, err := unix.Open(absolute, apkOpenFlags|unix.O_RDONLY, 0)
	if err != nil {
		return fail()
	}
	f := os.NewFile(uintptr(fd), "apk")
	defer f.Close()
	if st, ok := apkStat(fd); !ok || !apkSame(before, st) {
		return fail()
	}
	r := apkReader{ctx, f}
	raw := apkReadManifest(r, before.Size)
	id, ok := apkXML(ctx, raw)
	if !ok {
		return fail()
	}

	hash := sha256.New()
	n, err := io.CopyBuffer(hash, io.NewSectionReader(r, 0, before.Size), make([]byte, 256<<10))
	if err != nil || n != before.Size {
		return fail()
	}
	if st, ok := apkStat(fd); !ok || !apkSame(before, st) {
		return fail()
	}
	if st, ok := apkPathStat(absolute); !ok || !apkSame(before, st) || ctx.Err() != nil {
		return fail()
	}
	id.Digest = hex.EncodeToString(hash.Sum(nil))
	return id, nil
}

func apk16(b []byte) int { return int(binary.LittleEndian.Uint16(b)) }
func apk32(b []byte) int { return int(binary.LittleEndian.Uint32(b)) }

// Bound ZIP32 metadata before archive/zip allocates its index. Do not extract
// anything to disk or trust a member name as a filesystem path.
func apkReadManifest(r apkReader, size int64) []byte {
	tail := make([]byte, min(size, 65535+22))
	if _, err := r.ReadAt(tail, size-int64(len(tail))); err != nil {
		return nil
	}
	idx := bytes.LastIndex(tail, []byte("PK\x05\x06"))
	if idx < 0 || len(tail)-idx < 22 {
		return nil
	}
	end := tail[idx:]
	dir, ok := zipBounds(end, size, 65534, 12<<20)
	if !ok {
		return nil
	}
	count, length, start := dir.count, int(dir.length), int(dir.start)
	// A ZIP64 locator could override the values checked above.
	if length == 65535 && (idx < 20 || apk32(tail[idx-20:]) == 0x07064b50) {
		return nil
	}
	d := make([]byte, length)
	if _, err := r.ReadAt(d, int64(start)); err != nil {
		return nil
	}
	seen := make(map[string]bool, count)
	header := -1
	for range count {
		if len(d) < 46 || apk32(d) != 0x02014b50 || apk16(d[34:]) != 0 || r.ctx.Err() != nil {
			return nil
		}
		n := apk16(d[28:])
		step := 46 + n + apk16(d[30:]) + apk16(d[32:])
		offset := apk32(d[42:])
		if n == 0 || step > len(d) || offset+30+n+apk32(d[20:]) > start {
			return nil
		}
		name := string(d[46 : 46+n])
		if seen[name] || !filepath.IsLocal(name) || strings.IndexByte(name, 0) >= 0 || strings.ContainsRune(name, '\\') || filepath.Clean(name) != strings.TrimSuffix(name, "/") {
			return nil
		}
		seen[name] = true
		if name == apkManifest {
			header = offset
		}
		d = d[step:]
	}
	if len(d) != 0 || header < 0 {
		return nil
	}
	z, err := zip.NewReader(r, size)
	if err != nil || len(z.File) != count {
		return nil
	}
	for _, m := range z.File {
		if m.Name != apkManifest {
			continue
		}
		if m.Flags & ^uint16(0x80e) != 0 || !m.Mode().IsRegular() ||
			(m.Method != zip.Store && m.Method != zip.Deflate) ||
			m.UncompressedSize64 < 8 || m.UncompressedSize64 > apkManifestLimit ||
			m.CompressedSize64 == 0 || m.CompressedSize64 > apkManifestLimit+65536 {
			return nil
		}
		var h [30 + len(apkManifest)]byte
		if _, err := r.ReadAt(h[:], int64(header)); err != nil || apk32(h[:]) != 0x04034b50 ||
			apk16(h[6:]) != int(m.Flags) || apk16(h[8:]) != int(m.Method) ||
			apk16(h[26:]) != len(apkManifest) || string(h[30:]) != apkManifest {
			return nil
		}
		if m.Flags&8 == 0 && (apk32(h[14:]) != int(m.CRC32) || apk32(h[18:]) != int(m.CompressedSize64) || apk32(h[22:]) != int(m.UncompressedSize64)) {
			return nil
		}
		data, err := m.DataOffset()
		if err != nil || data != int64(header+len(h)+apk16(h[28:])) || data+int64(m.CompressedSize64) > int64(start) {
			return nil
		}
		in, err := m.Open()
		if err != nil {
			return nil
		}
		defer in.Close()
		out, err := io.ReadAll(io.LimitReader(in, int64(m.UncompressedSize64)+1))
		if err != nil || uint64(len(out)) != m.UncompressedSize64 || crc32.ChecksumIEEE(out) != m.CRC32 {
			return nil
		}
		return out
	}
	return nil
}

// Android resource chunks are little-endian and 4-byte aligned. Validate all
// boundaries before advancing, including chunks following the manifest tag.
func apkChunk(b []byte) []byte {
	if len(b) < 8 {
		return nil
	}
	h, n := apk16(b[2:]), apk32(b[4:])
	if h < 8 || h > n || h%4 != 0 || n > len(b) || n%4 != 0 {
		return nil
	}
	return b[:n]
}

func apkLength8(b []byte) (int, []byte) {
	if len(b) == 0 {
		return -1, nil
	}
	if b[0] < 128 {
		return int(b[0]), b[1:]
	}
	if len(b) < 2 {
		return -1, nil
	}
	return int(b[0]&127)<<8 | int(b[1]), b[2:]
}

func apkText(b []byte, isUTF8 bool) (string, int) {
	start := len(b)
	if isUTF8 {
		units, b := apkLength8(b)
		n, b := apkLength8(b)
		if units < 0 || n < 0 || n >= len(b) || b[n] != 0 || !utf8.Valid(b[:n]) {
			return "", 0
		}
		s := string(b[:n])
		for _, r := range s {
			units -= utf16.RuneLen(r)
		}
		if units != 0 {
			return "", 0
		}
		return s, start - len(b) + n + 1
	}
	if len(b) < 2 {
		return "", 0
	}
	n := apk16(b)
	b = b[2:]
	if n >= 0x8000 {
		if len(b) < 2 {
			return "", 0
		}
		n = (n&0x7fff)<<16 | apk16(b)
		b = b[2:]
	}
	if 2*n+2 > len(b) || apk16(b[2*n:]) != 0 {
		return "", 0
	}
	var out strings.Builder
	out.Grow(n)
	for i := 0; i < n; i++ {
		ch := rune(apk16(b[i*2:]))
		if utf16.IsSurrogate(ch) {
			i++
			if i == n {
				return "", 0
			}
			ch = utf16.DecodeRune(ch, rune(apk16(b[2*i:])))
			if ch == utf8.RuneError {
				return "", 0
			}
		}
		out.WriteRune(ch)
	}
	return out.String(), start - len(b) + 2*n + 2
}

func apkPool(ctx context.Context, b []byte) []string {
	if len(b) < 28 || apk16(b) != 1 || apk16(b[2:]) != 28 || apk32(b[12:]) != 0 || apk32(b[24:]) != 0 {
		return nil
	}
	n, flags, start := apk32(b[8:]), apk32(b[16:]), apk32(b[20:])
	if n < 1 || n > 65536 || flags & ^0x101 != 0 || 28+4*n != start || start >= len(b) {
		return nil
	}
	ss := make([]string, n)
	// Repeated or overlapping offsets must not amplify the decode budget.
	budget := 2 * apkManifestLimit
	for i := range ss {
		pos := start + apk32(b[28+4*i:])
		if pos >= len(b) || flags&0x100 == 0 && pos%2 != 0 || ctx.Err() != nil {
			return nil
		}
		text, used := apkText(b[pos:], flags&0x100 != 0)
		if used == 0 || used > budget || strings.IndexByte(text, 0) >= 0 {
			return nil
		}
		budget -= used
		ss[i] = text
	}
	return ss
}

func apkPackage(name string) bool {
	if len(name) > 255 || !strings.Contains(name, ".") {
		return false
	}
	for part := range strings.SplitSeq(name, ".") {
		if part == "" {
			return false
		}
		for i, c := range part {
			if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (i == 0 || c != '_' && (c < '0' || c > '9')) {
				return false
			}
		}
	}
	return true
}

func apkVersion(name string) bool {
	return len(name) > 0 && len(name) <= 512 && strings.TrimSpace(name) == name &&
		strings.IndexFunc(name, func(r rune) bool {
			return unicode.IsControl(r) || unicode.Is(unicode.Cf, r) || unicode.Is(unicode.Zl, r) || unicode.Is(unicode.Zp, r)
		}) < 0
}

type apkXMLDoc struct {
	pool      []string
	resources []byte
	id        deepAPKIdentity
}

func (x *apkXMLDoc) valid(i int) bool { return i < len(x.pool) || i == apkNone }

// Require literal typed values. Resources, split APKs and contradictory raw
// strings cannot establish a standalone package/version comparison.
func (x *apkXMLDoc) attributes(b []byte, root bool) bool {
	const android = "http://schemas.android.com/apk/res/android"
	const codeID = 0x0101021b
	const nameID = 0x0101021c
	if len(b) < 36 || apk16(b[24:]) != 20 || apk16(b[26:]) != 20 {
		return false
	}
	n := apk16(b[28:])
	if n > 1024 || len(b) != 36+n*20 || apk16(b[30:]) > n || apk16(b[32:]) > n || apk16(b[34:]) > n {
		return false
	}
	seen := map[[2]string]bool{}
	for a := b[36:]; len(a) > 0; a = a[20:] {
		ns, key, raw := apk32(a), apk32(a[4:]), apk32(a[8:])
		typ, val := a[15], apk32(a[16:])
		if !x.valid(ns) || key >= len(x.pool) || !x.valid(raw) || apk16(a[12:]) != 8 || a[14] != 0 || typ == 3 && val >= len(x.pool) {
			return false
		}
		if !root {
			continue
		}
		name, uri := x.pool[key], ""
		if ns != apkNone {
			uri = x.pool[ns]
		}
		k := [2]string{uri, name}
		if len(name) > 255 || len(uri) > 512 || seen[k] {
			return false
		}
		seen[k] = true
		res := 0
		if key*4 < len(x.resources) {
			res = apk32(x.resources[key*4:])
		}
		if res == codeID && (name != "versionCode" || uri != android) || res == nameID && (name != "versionName" || uri != android) {
			return false
		}
		switch name {
		case "package", "versionName":
			if typ != 3 || raw != apkNone && x.pool[raw] != x.pool[val] {
				return false
			}
			if name == "package" {
				if ns != apkNone || res != 0 || !apkPackage(x.pool[val]) {
					return false
				}
				x.id.Package = x.pool[val]
			} else {
				if uri != android || x.resources != nil && res != nameID || !apkVersion(x.pool[val]) {
					return false
				}
				x.id.Version = x.pool[val]
			}
		case "versionCode":
			if uri != android || x.resources != nil && res != codeID || typ != 16 && typ != 17 || val == 0 || val > 0x7fffffff {
				return false
			}
			if raw != apkNone {
				num, base := x.pool[raw], 10
				if strings.HasPrefix(num, "0x") || strings.HasPrefix(num, "0X") {
					num, base = num[2:], 16
				}
				v, err := strconv.ParseUint(num, base, 31)
				if err != nil || int(v) != val {
					return false
				}
			}
			x.id.Code = int64(val)
		case "versionCodeMajor":
			if uri != android || typ != 16 && typ != 17 || val != 0 {
				return false
			}
		case "split", "configForSplit":
			return false
		}
	}
	return !root || x.id.Package != "" && x.id.Version != "" && x.id.Code != 0
}

func apkXML(ctx context.Context, b []byte) (deepAPKIdentity, bool) {
	var zero deepAPKIdentity
	if len(b) < 8 || len(b) > apkManifestLimit || len(apkChunk(b)) != len(b) || apk16(b) != 3 || apk16(b[2:]) != 8 {
		return zero, false
	}
	b = b[8:]
	pool := apkChunk(b)
	x := apkXMLDoc{pool: apkPool(ctx, pool)}
	if x.pool == nil {
		return zero, false
	}
	b = b[len(pool):]
	if m := apkChunk(b); m != nil && apk16(m) == 0x0180 {
		if apk16(m[2:]) != 8 || len(m) > 8+4*len(x.pool) {
			return zero, false
		}
		x.resources = m[8:]
		b = b[len(m):]
	}
	var stack [][3]int
	rootDepth, closed := 0, false
	for len(b) > 0 {
		c := apkChunk(b)
		if len(c) < 24 || apk16(c[2:]) != 16 || !x.valid(apk32(c[12:])) || ctx.Err() != nil {
			return zero, false
		}
		b = b[len(c):]
		kind, ns, key := apk16(c), apk32(c[16:]), apk32(c[20:])
		if !x.valid(ns) || key >= len(x.pool) {
			return zero, false
		}
		switch kind {
		case 0x100, 0x102: // START_NAMESPACE or START_ELEMENT
			if closed || len(stack) >= 256 {
				return zero, false
			}
			if kind == 0x100 {
				if len(c) != 24 {
					return zero, false
				}
			} else {
				isRoot := rootDepth == 0
				if isRoot != (x.pool[key] == "manifest") || isRoot && ns != apkNone || !x.attributes(c, isRoot) {
					return zero, false
				}
				if isRoot {
					rootDepth = len(stack) + 1
				}
			}
			stack = append(stack, [3]int{kind, ns, key})
		case 0x101, 0x103: // END_NAMESPACE or END_ELEMENT
			if len(c) != 24 || len(stack) == 0 || stack[len(stack)-1] != [3]int{kind - 1, ns, key} {
				return zero, false
			}
			if kind == 0x103 && len(stack) == rootDepth {
				closed = true
			}
			stack = stack[:len(stack)-1]
		default:
			return zero, false
		}
	}
	if len(stack) != 0 || !closed {
		return zero, false
	}
	return x.id, true
}
