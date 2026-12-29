package forage

import (
	"encoding/binary"
	"hash/crc32"
	"io"
	"net/url"
	"strings"
	"time"
)

// Chromium content/browser/code_cache/generated_code_cache.cc (GetCacheKey,
// GetContextKey, IsValidHeader), blink/common/loader/code_cache_util.cc.
// Only URL-keyed HTTP(S) entries with a nonempty origin lock are recognized.
// Reject local resources, NIK variants we cannot parse and shared SHA keys.
func scriptKey(key []byte) bool {
	raw, ok := strings.CutPrefix(string(key), "_key")
	if !ok {
		return false
	}
	resource, context, ok := strings.Cut(raw, " \n")
	if !ok {
		return false
	}
	origin, isolation, split := strings.Cut(context, " \n")
	valid := func(s, kind string) bool {
		if !strings.HasPrefix(s, "https://") && !strings.HasPrefix(s, "http://") {
			return false
		}
		for i := 0; i < len(s); i++ {
			if s[i] <= 0x20 || s[i] >= 0x7f || s[i] == '#' || s[i] == '\\' {
				return false
			}
		}
		u, err := url.ParseRequestURI(s)
		if err != nil || u.Hostname() == "" || u.Opaque != "" || u.User != nil {
			return false
		}
		switch kind {
		case "resource":
			return strings.HasPrefix(u.Path, "/") && (strings.HasSuffix(u.Path, ".js") || strings.HasSuffix(u.Path, ".mjs"))
		case "origin":
			return u.EscapedPath() == "/" && !u.ForceQuery && u.RawQuery == ""
		case "site":
			return u.Path == "" && !u.ForceQuery && u.RawQuery == ""
		}
		return false
	}
	if !valid(resource, "resource") || !valid(origin, "origin") {
		return false
	}
	if !split {
		return true
	}
	first, second, ok := strings.Cut(isolation, " ")
	return ok && valid(first, "site") && valid(second, "site")
}

// The 32-bit PersistentHash in SimpleFileHeader uses SuperFastHash. The
// accepted keys above are ASCII only. This is an on-disk consistency check.
func scriptKeyHash(key []byte) uint32 {
	h := uint32(len(key))
	le := binary.LittleEndian
	for len(key) >= 4 {
		h += uint32(le.Uint16(key))
		h ^= (h << 16) ^ (uint32(le.Uint16(key[2:])) << 11)
		h += h >> 11
		key = key[4:]
	}
	switch len(key) {
	case 3:
		h += uint32(le.Uint16(key))
		h ^= h<<16 ^ uint32(key[2])<<18
		h += h >> 11
	case 2:
		h += uint32(le.Uint16(key))
		h ^= h << 11
		h += h >> 17
	case 1:
		h += uint32(key[0])
		h ^= h << 10
		h += h >> 1
	}
	h ^= h << 3
	h += h >> 5
	h ^= h << 4
	h += h >> 17
	h ^= h << 25
	return h + (h >> 6)
}

// blink/renderer/platform/loader/fetch/{cached_metadata.h,
// url_loader/cached_metadata_handler.h}, V8 13.6 src/snapshot/
// {snapshot-data.h,code-serializer.h}. Recognize only the 16-byte tagged
// Blink header followed by the 64-bit V8 SerializedCodeData layout.
// No timestamp-only, compilation hints, WASM or unknown header layouts.
func taggedJavaScript(data []byte) bool {
	le := binary.LittleEndian
	// Blink V8CodeCache::DetailFlags currently defines only kNone and kFull.
	if len(data) <= 48 || len(data)%8 != 0 || le.Uint32(data) != 3 || le.Uint32(data[4:]) == 0 || le.Uint64(data[8:]) > 1 {
		return false
	}
	v := data[16:]
	magic := le.Uint32(v)
	return magic>>16 == 0xc0de && uint16(magic) != 0 &&
		le.Uint32(v[4:]) != 0 && le.Uint32(v[8:])&0x7fffffff != 0 &&
		le.Uint32(v[12:]) != 0 && le.Uint32(v[16:]) != 0 &&
		le.Uint32(v[20:]) == uint32(len(v)-32) && le.Uint32(v[28:]) == 0
}

// Validate both closed Simple streams, the generated-code header and the
// nested V8 header. Inspect up to 16 KiB of code only after proving the key.
// Never deserialize, execute, return or log script data or resource names.
func validJavaScriptPayload(r io.ReaderAt, length int64, keyID uint64, record webIndexEntry) bool {
	const inline, dedicated, headerSize = 4096, 16384, 12
	if length > 104+65536+headerSize+dedicated || (length+255)&^255 != record.size {
		return false
	}
	return readWebEnvelope(r, length, keyID, func(v webEnvelope) bool {
		le := binary.LittleEndian
		if !scriptKey(v.key) || le.Uint32(v.header[16:]) != scriptKeyHash(v.key) || le.Uint32(v.header[20:]) != 0 ||
			le.Uint64(v.mid[16:]) != 0 || le.Uint32(v.tail[52:]) != 0 {
			return false
		}
		n0 := int64(le.Uint32(v.tail[48:]))
		n1 := length - 104 - int64(len(v.key)) - n0
		if n0 < headerSize || n0 > headerSize+inline || n1 > dedicated {
			return false
		}
		meta := make([]byte, n0)
		if _, err := r.ReadAt(meta, length-56-n0); err != nil || crc32.ChecksumIEEE(meta) != le.Uint32(v.tail[44:]) {
			return false
		}
		// Simple index last-use time has second precision.
		if _, ok := webTime(le.Uint64(meta), record.used.Add(time.Second)); !ok {
			return false
		}
		size := int64(le.Uint32(meta[8:]))
		if size <= inline {
			return n1 == 0 && n0 == headerSize+size && le.Uint32(v.mid[12:]) == 0 && taggedJavaScript(meta[headerSize:])
		}
		if size > dedicated || n1 != size || n0 != headerSize || le.Uint32(v.mid[8:]) != 1 {
			return false
		}
		data := make([]byte, n1)
		_, err := r.ReadAt(data, 24+int64(len(v.key)))
		return err == nil && crc32.ChecksumIEEE(data) == le.Uint32(v.mid[12:]) && taggedJavaScript(data)
	})
}
