package forage

import (
	"bytes"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/binary"
	"hash/crc32"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"dustkeeper/internal/fsops"
)

var indexFixtureNow = time.Date(2026, 6, 12, 12, 0, 0, 123000, time.UTC)

func indexFixtureStamp(t time.Time) uint64 { return uint64(t.UnixMicro() + 11644473600000000) }

func indexFixtureSeal(b []byte) {
	binary.LittleEndian.PutUint32(b[4:], crc32.ChecksumIEEE(b[8:]))
}

// Construct the v9 Pickle independently of the production parser's constants.
func indexFixtureIndex(count int) []byte {
	le := binary.LittleEndian
	b := make([]byte, 48+24*count)
	le.PutUint32(b, uint32(len(b)-8))
	le.PutUint64(b[8:], 0x656e74657220796f)
	le.PutUint32(b[16:], 9)
	le.PutUint64(b[20:], uint64(count))
	le.PutUint64(b[28:], 4096*uint64(count))
	le.PutUint32(b[36:], 1)
	for i := 0; i < count; i++ {
		p := b[40+i*24:]
		le.PutUint64(p, uint64(10+i))
		le.PutUint64(p[8:], indexFixtureStamp(indexFixtureNow.Add(-60*24*time.Hour)))
		le.PutUint64(p[16:], 4096|0x22)
	}
	le.PutUint64(b[len(b)-8:], indexFixtureStamp(indexFixtureNow))
	indexFixtureSeal(b)
	return b
}

func TestWebIndexV9(t *testing.T) {
	b := indexFixtureIndex(2)
	m, ok := readWebIndex(b, indexFixtureNow)
	if !ok || len(m) != 2 || m[10].size != 4096 || !m[11].used.Equal(indexFixtureNow.Add(-60*24*time.Hour)) {
		t.Fatalf("wrong size, flags or access time: %v", m)
	}
	if _, exists := m[12]; exists {
		t.Fatal("unindexed key appeared in records")
	}
	reject := func(b []byte) {
		t.Helper()
		if entries, ok := readWebIndex(b, indexFixtureNow); ok || entries != nil {
			t.Fatalf("accepted invalid index of length %d", len(b))
		}
	}
	for n := 0; n < len(b); n++ {
		reject(b[:n])
	}
	reject(append(bytes.Clone(b), 0))
	reject(indexFixtureIndex(0))
	badCRC := bytes.Clone(b)
	badCRC[40] ^= 1
	reject(badCRC)
	le := binary.LittleEndian
	for name, change := range map[string]func([]byte){
		"length":        func(b []byte) { le.PutUint32(b, math.MaxUint32) },
		"magic":         func(b []byte) { b[8] ^= 1 },
		"oldFormat":     func(b []byte) { le.PutUint32(b[16:], 8) },
		"futureFormat":  func(b []byte) { le.PutUint32(b[16:], 10) },
		"count":         func(b []byte) { le.PutUint64(b[20:], 1) },
		"countOverflow": func(b []byte) { le.PutUint64(b[20:], math.MaxUint64) },
		"total":         func(b []byte) { le.PutUint64(b[28:], 8193) },
		"duplicate":     func(b []byte) { le.PutUint64(b[64:], 10) },
		"packedOverflow": func(b []byte) {
			le.PutUint64(b[56:], 1<<38)
			le.PutUint64(b[28:], 1<<38+4096)
		},
		"futureFooter":   func(b []byte) { le.PutUint64(b[88:], indexFixtureStamp(indexFixtureNow)+1) },
		"overflowFooter": func(b []byte) { le.PutUint64(b[88:], math.MaxUint64) },
		"oldFooter":      func(b []byte) { le.PutUint64(b[88:], indexFixtureStamp(indexFixtureNow.AddDate(-20, 0, 0))) },
	} {
		t.Run(name, func(t *testing.T) {
			v := bytes.Clone(b)
			change(v)
			indexFixtureSeal(v)
			if m, ok := readWebIndex(v, indexFixtureNow); ok || m != nil {
				t.Fatal("accepted malformed index with a valid CRC")
			}
		})
	}
	if m, ok := readWebIndex(indexFixtureIndex(100000), indexFixtureNow); !ok || len(m) != 100000 {
		t.Fatal("rejected index at record limit")
	}
	reject(indexFixtureIndex(100001))
}

func TestWebIndexIsolatesUnusableRecords(t *testing.T) {
	b := indexFixtureIndex(6)
	le := binary.LittleEndian
	for i, stamp := range []uint64{0, indexFixtureStamp(indexFixtureNow) + 1, math.MaxUint64, indexFixtureStamp(indexFixtureNow.AddDate(-20, 0, 0))} {
		le.PutUint64(b[48+24*i:], stamp)
	}
	le.PutUint64(b[56+24*4:], 0xff) // flags only
	le.PutUint64(b[28:], 4096*5)
	indexFixtureSeal(b)
	m, ok := readWebIndex(b, indexFixtureNow)
	if !ok || len(m) != 6 || m[15].size != 4096 || m[15].used.IsZero() {
		t.Fatalf("valid neighbor lost: %v", m)
	}
	for key := uint64(10); key < 15; key++ {
		if v, present := m[key]; !present || v != (webIndexEntry{}) {
			t.Fatalf("unusable record %d not isolated: %v", key, v)
		}
	}
}

func indexFixturePayload(key string) ([]byte, uint64) {
	le := binary.LittleEndian
	id := sha1.Sum([]byte(key))
	digest := sha256.Sum256([]byte(key))
	header := make([]byte, 24)
	le.PutUint64(header, 0xfcfb6d1ba7725c30)
	le.PutUint32(header[8:], 5)
	le.PutUint32(header[12:], uint32(len(key)))
	footer := func(flags uint32, data string) []byte {
		b := make([]byte, 24)
		le.PutUint64(b, 0xf4fa6f45970d41d8)
		le.PutUint32(b[8:], flags)
		le.PutUint32(b[12:], crc32.ChecksumIEEE([]byte(data)))
		le.PutUint32(b[16:], uint32(len(data)))
		return b
	}
	const body, metadata = "body", "metadata"
	b := append(header, key...)
	b = append(b, body...)
	b = append(b, footer(1, body)...)
	b = append(b, metadata...)
	b = append(b, digest[:]...)
	b = append(b, footer(3, metadata)...)
	return b, le.Uint64(id[:8])
}

func TestWebIndexPayload(t *testing.T) {
	const key = "1/0/https://example.invalid/data"
	b, id := indexFixturePayload(key)
	length := int64(len(b))
	if !validWebPayload(bytes.NewReader(b), length, id, true) {
		t.Fatal("valid two-stream record rejected")
	}
	if validWebPayload(bytes.NewReader(b), length, id^1, true) {
		t.Fatal("accepted different filename hash")
	}
	for n := 0; n < len(b); n++ {
		for _, size := range []int64{int64(n), length} {
			if validWebPayload(bytes.NewReader(b[:n]), size, id, true) {
				t.Fatalf("accepted %d bytes of a %d-byte file (reported size %d)", n, length, size)
			}
		}
	}
	for _, size := range []int64{math.MinInt64, -1, 512<<20 + 1, math.MaxInt64} {
		if validWebPayload(bytes.NewReader(b), size, id, true) {
			t.Fatalf("accepted impossible size %d", size)
		}
	}
	le := binary.LittleEndian
	mid, end := 24+len(key)+len("body"), len(b)-24
	for name, change := range map[string]func([]byte){
		"headerMagic":    func(b []byte) { b[0] ^= 1 },
		"version":        func(b []byte) { le.PutUint32(b[8:], 6) },
		"noKey":          func(b []byte) { le.PutUint32(b[12:], 0) },
		"keyOverflow":    func(b []byte) { le.PutUint32(b[12:], math.MaxUint32) },
		"wrongKey":       func(b []byte) { b[24] ^= 1 },
		"midMagic":       func(b []byte) { b[mid] ^= 1 },
		"midFlags":       func(b []byte) { le.PutUint32(b[mid+8:], 2) },
		"keyDigest":      func(b []byte) { b[end-32] ^= 1 },
		"trailerMagic":   func(b []byte) { b[end] ^= 1 },
		"trailerFlags":   func(b []byte) { le.PutUint32(b[end+8:], 1) },
		"emptyStream":    func(b []byte) { le.PutUint32(b[end+16:], 0) },
		"overlap":        func(b []byte) { le.PutUint32(b[end+16:], 13) },
		"streamOverflow": func(b []byte) { le.PutUint32(b[end+16:], math.MaxUint32) },
	} {
		t.Run(name, func(t *testing.T) {
			v := bytes.Clone(b)
			change(v)
			if validWebPayload(bytes.NewReader(v), length, id, true) {
				t.Fatal("accepted corrupt record")
			}
		})
	}
}

func TestWebIndexPayloadKeys(t *testing.T) {
	for _, tc := range []struct {
		name, key      string
		httpOnly, want bool
	}{
		{"http", "http://example.invalid/", true, true},
		{"nonHTTP", "file:///synthetic", true, false},
		{"nonHTTPAllowed", "file:///synthetic", false, true},
		{"embeddedURL", "file:///synthetic?next=https://example.invalid/", true, false},
		{"missingHost", "https://", true, false},
		{"keyLimit", strings.Repeat("x", 65536), false, true},
		{"keyTooLong", strings.Repeat("x", 65537), false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, id := indexFixturePayload(tc.key)
			if got := validWebPayload(bytes.NewReader(b), int64(len(b)), id, tc.httpOnly); got != tc.want {
				t.Fatalf("accepted=%v, want %v", got, tc.want)
			}
		})
	}
}

func TestWebIndexFiles(t *testing.T) {
	for _, name := range []string{
		"valid", "markerOnly", "indexOnly", "wrongName", "wrongDevice",
		"shortMarker", "longMarker", "markerMagic", "markerVersion",
		"badCRC", "truncatedIndex", "oversizedIndex", "symlink", "hardlink", "writable",
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			const sub = "index-dir"
			if err := os.Mkdir(filepath.Join(dir, sub), 0700); err != nil {
				t.Fatal(err)
			}
			write := func(path string, b []byte) {
				t.Helper()
				if err := os.WriteFile(path, b, 0600); err != nil {
					t.Fatal(err)
				}
			}
			marker := make([]byte, 24)
			binary.LittleEndian.PutUint64(marker, 0xfcfb6d1ba7725c30)
			binary.LittleEndian.PutUint32(marker[8:], 9)
			index := indexFixtureIndex(1)
			path := filepath.Join(dir, sub, "the-real-index")
			switch name {
			case "shortMarker":
				marker = marker[:23]
			case "longMarker":
				marker = append(marker, 0)
			case "markerMagic":
				marker[0] ^= 1
			case "markerVersion":
				marker[8] = 10
			case "badCRC":
				index[4] ^= 1
			case "truncatedIndex":
				index = index[:len(index)-1]
			case "oversizedIndex":
				index = indexFixtureIndex(100001)
			case "wrongName":
				path += ".bak"
			}
			if name != "indexOnly" {
				write(filepath.Join(dir, "index"), marker)
			}
			switch name {
			case "markerOnly":
			case "symlink":
				write(path+".target", index)
				if err := os.Symlink(path+".target", path); err != nil {
					t.Fatal(err)
				}
			default:
				write(path, index)
			}
			if name == "hardlink" {
				if err := os.Link(path, path+".link"); err != nil {
					t.Fatal(err)
				}
			}
			if name == "writable" {
				if err := os.Chmod(path, 0620); err != nil {
					t.Fatal(err)
				}
			}
			root, err := fsops.OpenRoot(dir)
			if err != nil {
				t.Fatal(err)
			}
			defer root.Close()
			d, err := root.OpenDir(nil)
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			child, err := root.OpenDir([]byte(sub))
			if err != nil {
				t.Fatal(err)
			}
			defer child.Close()
			dev := root.Dev()
			if name == "wrongDevice" {
				dev ^= 1
			}
			a, b, m, ok := webIndexFiles(d, child, dev, indexFixtureNow)
			if name == "valid" {
				if !ok || a.name != "index" || b.name != "the-real-index" || a.bytes <= 0 || b.bytes <= 0 || len(m) != 1 || m[10].size != 4096 {
					t.Fatalf("incomplete valid pair: ok=%v, bytes=%d/%d, entries=%d", ok, a.bytes, b.bytes, len(m))
				}
			} else if ok || m != nil || a.name != "" || b.name != "" {
				t.Fatal("invalid pair yielded a usable index or partial result")
			}
		})
	}
}
