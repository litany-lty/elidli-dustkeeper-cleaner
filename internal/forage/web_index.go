package forage

import (
	"bytes"
	"crypto/sha1" // Chromium's on-disk filename convention only.
	"crypto/sha256"
	"encoding/binary"
	"hash/crc32"
	"io"
	"math"
	"net/url"
	"os"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

// Recognize one documented layout, never infer a cache from a filename.
// References: chromium/src/net/disk_cache/simple/{simple_index_file.cc,
// simple_index.cc,simple_entry_format.h}. Future formats stay untouched.
const (
	webInitial    uint64 = 0xfcfb6d1ba7725c30
	webFinal      uint64 = 0xf4fa6f45970d41d8
	webMagic      uint64 = 0x656e74657220796f
	webMaxRecords        = 100000
	webIndexLimit        = 48 + 24*webMaxRecords
	webEpoch      int64  = 11644473600000000
	webIdle              = 14 * 24 * time.Hour
	webAutoIdle          = 30 * 24 * time.Hour
)

type webIndexEntry struct {
	used time.Time
	size int64
}

func webTime(v uint64, now time.Time) (time.Time, bool) {
	if v <= uint64(webEpoch) || v > math.MaxInt64 {
		return time.Time{}, false
	}
	t := time.UnixMicro(int64(v) - webEpoch)
	return t, t.Year() >= 2008 && !t.After(now)
}

func readWebIndex(b []byte, now time.Time) (map[uint64]webIndexEntry, bool) {
	le := binary.LittleEndian
	if len(b) < 48 || len(b) > webIndexLimit || (len(b)-48)%24 != 0 || int(le.Uint32(b)) != len(b)-8 || le.Uint32(b[4:]) != crc32.ChecksumIEEE(b[8:]) || le.Uint64(b[8:]) != webMagic || le.Uint32(b[16:]) != 9 {
		return nil, false
	}
	n := le.Uint64(b[20:])
	if n == 0 || n != uint64((len(b)-48)/24) {
		return nil, false
	}
	if _, ok := webTime(le.Uint64(b[len(b)-8:]), now); !ok {
		return nil, false
	}
	entries := make(map[uint64]webIndexEntry, n)
	var total uint64
	for off := 40; off < len(b)-8; off += 24 {
		key := le.Uint64(b[off:])
		packed := le.Uint64(b[off+16:])
		if _, seen := entries[key]; seen || packed>>38 != 0 {
			return nil, false
		}
		size := packed &^ 255
		total += size
		used, ok := webTime(le.Uint64(b[off+8:]), now)
		if !ok || size == 0 {
			entries[key] = webIndexEntry{}
			continue
		}
		entries[key] = webIndexEntry{used: used, size: int64(size)}
	}
	if total != le.Uint64(b[28:]) {
		return nil, false
	}
	return entries, true
}

// Accept only a complete web request key or Chromium's credential and
// upload-id prefix followed by a web URL. URLs embedded in local paths
// and unknown partition-key encodings are not evidence of a web request.
func webRequestKey(key []byte) bool {
	if bytes.IndexAny(key, " \t\r\n") >= 0 {
		return false
	}
	raw := string(key)
	if strings.HasPrefix(raw, "0/") || strings.HasPrefix(raw, "1/") {
		var upload string
		var ok bool
		upload, raw, ok = strings.Cut(raw[2:], "/")
		if !ok || upload != "0" {
			return false
		}
	}
	if !strings.HasPrefix(raw, "https://") && !strings.HasPrefix(raw, "http://") {
		return false
	}
	u, err := url.ParseRequestURI(raw)
	return err == nil && u.Hostname() != "" && u.User == nil && u.Opaque == ""
}

// No request key ever reaches a log or result. Check the two independent
// bindings to its name and trailer in memory. Do not read response bodies.
func validWebPayload(r io.ReaderAt, length int64, keyID uint64, httpOnly bool) bool {
	return readWebEnvelope(r, length, keyID, func(v webEnvelope) bool {
		return !httpOnly || webRequestKey(v.key)
	})
}

// The outer Simple Cache envelope is shared by many unrelated caches.
// Callers must separately prove the kind of the record before admitting it.
type webEnvelope struct {
	key         []byte
	header, mid [24]byte
	tail        [56]byte
}

func readWebEnvelope(r io.ReaderAt, length int64, keyID uint64, accept func(webEnvelope) bool) bool {
	le := binary.LittleEndian
	var header [24]byte
	var tail [56]byte
	if length <= 104 || length > 512<<20 {
		return false
	}
	if _, err := r.ReadAt(header[:], 0); err != nil || le.Uint64(header[:]) != webInitial || le.Uint32(header[8:]) != 5 {
		return false
	}
	n := int64(le.Uint32(header[12:]))
	if n == 0 || n > 65536 || length < 104+n {
		return false
	}
	if _, err := r.ReadAt(tail[:], length-56); err != nil || le.Uint64(tail[32:]) != webFinal || le.Uint32(tail[40:]) != 3 {
		return false
	}
	stream0 := int64(le.Uint32(tail[48:]))
	if stream0 == 0 || length < 104+n+stream0 {
		return false
	}
	var mid [24]byte
	if _, err := r.ReadAt(mid[:], length-80-stream0); err != nil || le.Uint64(mid[:]) != webFinal || le.Uint32(mid[8:]) > 1 {
		return false
	}
	key := make([]byte, n)
	if _, err := r.ReadAt(key, 24); err != nil {
		return false
	}
	fileID := sha1.Sum(key)
	return le.Uint64(fileID[:8]) == keyID && sha256.Sum256(key) == [32]byte(tail[:32]) &&
		accept(webEnvelope{key, header, mid, tail})
}

// Pin only regular files on the same volume and verify again after reading.
// Read-only plans never take an exclusive file lock or touch the index.
func webFile(d *fsops.Dir, name string, limit int64, dev uint64) (compilerEntry, bool) {
	id, tok, blocked, err := d.StatEntryWithBlocked(name)
	if err != nil || blocked || id.Device != dev || id.Kind != "regular" || tok.Size <= 0 || tok.Size > limit || tok.NLink != 1 || tok.UID != uint32(os.Getuid()) || tok.Mode&0022 != 0 || tok.Mode&0400 == 0 {
		return compilerEntry{}, false
	}
	return compilerEntry{name: name, id: id, token: tok}, true
}
func webRead(d *fsops.Dir, f *compilerEntry, read func(io.ReaderAt) bool) bool {
	fd, err := unix.Openat(d.DirFD(), f.name, unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK|unix.O_RDONLY, 0)
	if err != nil {
		return false
	}
	handle := os.NewFile(uintptr(fd), "cache record")
	defer handle.Close()
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Blocks <= 0 || st.Blocks > math.MaxInt64/512 || st.Size != f.token.Size || uint64(st.Ino) != f.id.Inode || fileDevice(st.Dev) != f.id.Device || st.Ctim.Nano() != f.token.CTimeNS || !read(handle) {
		return false
	}
	id, tok, blocked, err := d.StatEntryWithBlocked(f.name)
	if err != nil || blocked || !f.matches(id, tok) {
		return false
	}
	f.bytes = int64(st.Blocks) * 512
	return true
}
func webIndexFiles(d, sub *fsops.Dir, device uint64, now time.Time) (compilerEntry, compilerEntry, map[uint64]webIndexEntry, bool) {
	bad := compilerEntry{}
	marker, ok := webFile(d, "index", 24, device)
	if !ok || marker.token.Size != 24 || !webRead(d, &marker, func(r io.ReaderAt) bool {
		var v [24]byte
		_, err := r.ReadAt(v[:], 0)
		return err == nil && binary.LittleEndian.Uint64(v[:]) == webInitial && binary.LittleEndian.Uint32(v[8:]) == 9
	}) {
		return bad, bad, nil, false
	}
	index, ok := webFile(sub, "the-real-index", webIndexLimit, device)
	var records map[uint64]webIndexEntry
	if !ok || !webRead(sub, &index, func(r io.ReaderAt) bool {
		b := make([]byte, index.token.Size)
		if _, err := r.ReadAt(b, 0); err != nil {
			return false
		}
		var valid bool
		records, valid = readWebIndex(b, now)
		return valid
	}) {
		return bad, bad, nil, false
	}
	return marker, index, records, true
}
