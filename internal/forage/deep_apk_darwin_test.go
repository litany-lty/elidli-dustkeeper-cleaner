package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf16"

	"golang.org/x/sys/unix"
)

func apkFixtureXML(asUTF8 bool, version string) []byte {
	le := binary.LittleEndian
	u16 := func(b []byte, v int) []byte { return le.AppendUint16(b, uint16(v)) }
	u32 := func(b []byte, v int) []byte { return le.AppendUint32(b, uint32(v)) }
	chunk := func(kind, h int, b []byte) []byte {
		for len(b)%4 != 0 {
			b = append(b, 0)
		}
		head := u32(u16(u16(nil, kind), h), len(b)+8)
		return append(head, b...)
	}
	len8 := func(b []byte, v int) []byte {
		if v >= 128 {
			b = append(b, byte(v>>8)|128)
		}
		return append(b, byte(v))
	}
	pool := []string{"versionCode", "versionName", "manifest", "package", "org.example.reader", "android", "http://schemas.android.com/apk/res/android", version, "application", "73"}
	flags := 0
	if asUTF8 {
		flags = 0x100
	}
	head := u32(u32(u32(u32(u32(nil, len(pool)), 0), flags), 28+4*len(pool)), 0)
	var data []byte
	for _, s := range pool {
		head = u32(head, len(data))
		units := utf16.Encode([]rune(s))
		if asUTF8 {
			data = len8(len8(data, len(units)), len(s))
			data = append(append(data, s...), 0)
		} else {
			data = u16(data, len(units))
			for _, ch := range units {
				data = u16(data, int(ch))
			}
			data = u16(data, 0)
		}
	}
	body := chunk(1, 28, append(head, data...))
	body = append(body, chunk(0x180, 8, u32(u32(nil, 0x0101021b), 0x0101021c))...)
	node := func(kind, ns, name int, attributes ...[5]int) {
		b := u32(u32(u32(u32(nil, 1), apkNone), ns), name)
		if kind == 0x102 {
			b = u16(u16(u16(b, 20), 20), len(attributes))
			b = append(b, make([]byte, 6)...)
			for _, a := range attributes {
				b = u32(u32(u32(b, a[0]), a[1]), a[2])
				b = u32(u32(b, 8|a[3]<<24), a[4])
			}
		}
		body = append(body, chunk(kind, 16, b)...)
	}
	node(0x100, 5, 6)
	node(0x102, apkNone, 2, [5]int{6, 0, 9, 16, 73}, [5]int{6, 1, apkNone, 3, 7}, [5]int{apkNone, 3, 4, 3, 4})
	node(0x102, apkNone, 8)
	node(0x103, apkNone, 8)
	node(0x103, apkNone, 2)
	node(0x101, 5, 6)
	return chunk(3, 8, body)
}

func apkFixtureZip(t *testing.T, xml []byte, method uint16, duplicate bool, extra string) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	add := func(name string, raw []byte) {
		f, err := w.CreateHeader(&zip.FileHeader{Name: name, Method: method})
		if err != nil {
			t.Fatal("fixture header")
		}
		if _, err := f.Write(raw); err != nil {
			t.Fatal("fixture write")
		}
	}
	add(apkManifest, xml)
	if duplicate {
		add(apkManifest, xml)
	}
	add("classes.dex", []byte(extra))
	if err := w.Close(); err != nil {
		t.Fatal("fixture ZIP")
	}
	return buf.Bytes()
}

func apkSamplePath(t *testing.T, data []byte) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal("fixture path")
	}
	path := filepath.Join(dir, "unrelated-v999.APK")
	if os.WriteFile(path, data, 0600) != nil {
		t.Fatal("fixture write")
	}
	return path
}

func TestDeepAPKProof(t *testing.T) {
	version := "1.4.3 🐳" + strings.Repeat("试", 128)
	for _, asUTF8 := range []bool{true, false} {
		xml := apkFixtureXML(asUTF8, version)
		for _, method := range []uint16{zip.Deflate, zip.Store} {
			prev := ""
			for _, payload := range []string{"alpha", "bravo"} {
				raw := apkFixtureZip(t, xml, method, false, payload)
				got, err := deepAPKProof(t.Context(), apkSamplePath(t, raw))
				sum := sha256.Sum256(raw)
				if err != nil || got.Package != "org.example.reader" || got.Code != 73 || got.Version != version || got.Digest != hex.EncodeToString(sum[:]) || got.Digest == prev {
					t.Fatalf("identity or whole-file digest mismatch (UTF8=%v, method=%d)", asUTF8, method)
				}
				prev = got.Digest
			}
		}
	}
}

func TestDeepAPKRejectsAmbiguousXML(t *testing.T) {
	good := apkFixtureXML(true, "1.2")
	root := 8 + apk32(good[12:]) + 16 + 24
	attr := root + 36
	u32 := func(b []byte, n int) { binary.LittleEndian.PutUint32(b, uint32(n)) }
	for _, tc := range []struct {
		name   string
		off, v int
	}{
		{"file size", 4, 0xffffffff},
		{"pool count", 16, 0x7fffffff},
		{"string offset", 36, 0xfffffffc},
		{"resource map", root - 32, 0x0101021c},
		{"root name", root + 20, 8},
		{"attribute stride", root + 24, 20},
		{"attribute count", root + 28, 0xffff},
		{"wrong namespace", attr, apkNone},
		{"duplicate version", attr + 24, 0},
		{"raw disagrees", attr + 8, 4},
		{"zero code", attr + 16, 0},
		{"signed code", attr + 16, 0x80000000},
		{"reference", attr + 32, 0x01000008},
		{"string index", attr + 36, 0xfffffffe},
		{"package type", attr + 52, 0x10000008},
		{"unbalanced ending", len(good) - 4, 5},
	} {
		t.Run(tc.name, func(t *testing.T) {
			raw := bytes.Clone(good)
			u32(raw[tc.off:], tc.v)
			if got, ok := apkXML(t.Context(), raw); ok || got != (deepAPKIdentity{}) {
				t.Fatal("malformed XML accepted")
			}
		})
	}
	for i := 8; i < len(good); i += 4 {
		raw := bytes.Clone(good[:i])
		u32(raw[4:], i)
		if _, ok := apkXML(t.Context(), raw); ok {
			t.Fatal("truncated XML accepted")
		}
	}
	for _, bad := range []string{"", " bad", "a\u202Eb", "a\nb", strings.Repeat("s", 513)} {
		if _, ok := apkXML(t.Context(), apkFixtureXML(false, bad)); ok {
			t.Fatal("unsafe display value")
		}
	}
	for _, tc := range []struct {
		data []byte
		utf8 bool
	}{
		{[]byte{1, 1, 0xff, 0}, true}, {[]byte{2, 1, 'a', 0}, true}, {[]byte{128}, true}, {[]byte{1, 0, 0, 0xd8, 0, 0}, false}, {[]byte{0xff, 0xff, 0xff, 0xff}, false},
	} {
		if _, used := apkText(tc.data, tc.utf8); used != 0 {
			t.Fatal("malformed string accepted")
		}
	}
}

func TestDeepAPKRejectsInvalidZIP(t *testing.T) {
	xml := apkFixtureXML(true, "1.2")
	good := apkFixtureZip(t, xml, zip.Store, false, "x")
	brokenCRC := bytes.Clone(good)
	brokenCRC[30+len(apkManifest)+16] ^= 1
	alias := bytes.Clone(good)
	alias[30] = 'X'
	oversized := bytes.Clone(good)
	directory := apk32(good[len(good)-6:])
	binary.LittleEndian.PutUint32(oversized[directory+24:], apkManifestLimit+1)
	for _, bad := range [][]byte{
		apkFixtureZip(t, xml, zip.Deflate, true, "x"),
		apkFixtureZip(t, []byte("<manifest/>"), zip.Store, false, "x"),
		good[:len(good)-1], alias, brokenCRC, oversized,
	} {
		if got, err := deepAPKProof(t.Context(), apkSamplePath(t, bad)); err == nil || got != (deepAPKIdentity{}) {
			t.Fatal("invalid archive accepted")
		}
	}
}

func TestDeepAPKReadGuards(t *testing.T) {
	p := apkSamplePath(t, apkFixtureZip(t, apkFixtureXML(true, "1.2"), zip.Store, false, "x"))
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := deepAPKProof(ctx, p); !errors.Is(err, context.Canceled) {
		t.Fatal("cancel ignored")
	}
	ctx, done := context.WithDeadline(t.Context(), time.Now().Add(-time.Second))
	defer done()
	if _, err := deepAPKProof(ctx, p); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("deadline ignored")
	}
	reject := func(path string) {
		t.Helper()
		if got, err := deepAPKProof(t.Context(), path); err == nil || got != (deepAPKIdentity{}) || strings.Contains(err.Error(), path) {
			t.Fatal("unsafe or identifying result")
		}
	}
	reject(filepath.Base(p))
	dir := filepath.Dir(p)
	link := filepath.Join(dir, "link.apk")
	if os.Symlink(p, link) != nil {
		t.Fatal("link fixture")
	}
	reject(link)
	parent := filepath.Join(dir, "parent")
	if os.Symlink(dir, parent) != nil {
		t.Fatal("parent fixture")
	}
	reject(filepath.Join(parent, filepath.Base(p)))
	fifo := filepath.Join(dir, "pipe.apk")
	if unix.Mkfifo(fifo, 0600) != nil {
		t.Fatal("fifo fixture")
	}
	reject(fifo)
	before, ok := apkPathStat(p)
	if !ok {
		t.Fatal("fixture stat")
	}
	for i := range 5 {
		after := before
		switch i {
		case 0:
			after.Ino++
		case 1:
			after.Dev++
		case 2:
			after.Size++
		case 3:
			after.Ctim.Nsec++
		case 4:
			after.Mtim.Nsec++
		}
		if apkSame(before, after) {
			t.Fatal("identity change missed")
		}
	}
	if os.Link(p, filepath.Join(dir, "hard.apk")) != nil {
		t.Fatal("hard link fixture")
	}
	reject(p)
}

func TestDeepAPKReadStopsAfterCancellation(t *testing.T) {
	raw := apkFixtureZip(t, apkFixtureXML(false, "2.0"), zip.Store, false, "payload")
	path := apkSamplePath(t, raw)
	fd, err := unix.Open(path, apkOpenFlags|unix.O_RDONLY, 0)
	if err != nil {
		t.Fatal("fixture open")
	}
	file := os.NewFile(uintptr(fd), "fixture")
	defer file.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	r := apkReader{ctx, file}
	var block [16]byte
	if n, err := r.ReadAt(block[:], 0); n != len(block) || err != nil {
		t.Fatal("first block")
	}
	cancel()
	if n, err := r.ReadAt(block[:], 16); n != 0 || !errors.Is(err, context.Canceled) {
		t.Fatal("second block read after cancellation")
	}
	original, ok := apkStat(fd)
	if !ok {
		t.Fatal("original stat")
	}
	if os.Rename(path, path+".old") != nil || os.WriteFile(path, raw, 0600) != nil {
		t.Fatal("fixture replacement")
	}
	now, ok := apkPathStat(path)
	if !ok || apkSame(original, now) {
		t.Fatal("same-sized substitution not detected")
	}
}
