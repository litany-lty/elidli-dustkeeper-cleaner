package forage

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"encoding/binary"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// Download clients may reserve the final filename before completing the file.
func sortComplete(path string) bool {
	for _, suffix := range []string{".aria2", ".part", ".partial", ".crdownload", ".download", ".td"} {
		if _, err := os.Lstat(path + suffix); !os.IsNotExist(err) {
			return false
		}
	}
	return true
}

var sortPrivateMember = regexp.MustCompile(`(?i)(?:^|/)(?:\.git|\.ssh|\.env|\.aws)(?:/|$)|\.(?:pem|p12|key|keystore|jks|sqlite3?|db|sql|docx?|xlsx?|pptx?|pages|numbers|pdf|psd|blend[0-9]*|aep|prproj|dng|heic|jpg|jpeg|mov|mp4)$`)

func sortMember(name string) bool {
	if looksLikePersonalPayload(name) {
		return false
	}
	return utf8.ValidString(name) && filepath.IsLocal(name) && !strings.ContainsAny(name, "\\\x00") &&
		!strings.Contains("/"+name+"/", "/../") && !personalName.MatchString(name) && !sortPrivateMember.MatchString(name)
}

// A generic archive name says nothing about a nested document. Inspect
// directory names locally without extracting content or retaining member names.
// These vetoes are independent of the display labels used by the UI.
func looksLikePersonalPayload(name string) bool {
	lower := strings.ToLower(name)
	switch filepath.Base(lower) {
	case "id_rsa", "id_ed25519", "id_ecdsa", "authorized_keys", "credentials", "credentials.json", "secrets.json", "cookies", "logins.json":
		return true
	}
	if modelShard.MatchString(filepath.Base(lower)) || blenderBackup.MatchString(lower) {
		return true
	}
	switch filepath.Ext(lower) {
	case ".odt", ".ods", ".odp", ".rtf", ".epub", ".xls", ".xlsb", ".xlsm", ".doc", ".docm", ".ppt", ".pptm", ".tsv", ".csv", ".vcf", ".ics", ".mbox", ".eml", ".pst", ".msg",
		".parquet", ".arrow", ".duckdb", ".jsonl", ".ndjson", ".hdf5", ".npz", ".npy", ".ipynb", ".gguf", ".safetensors", ".onnx", ".pt", ".pth", ".ckpt", ".mlmodel",
		".kdbx", ".asc", ".gpg", ".pfx", ".ovpn", ".wallet", ".mobileprovision", ".psb", ".ai", ".kra", ".sketch", ".fig", ".xcf", ".procreate", ".dng", ".nef", ".arw", ".cr3", ".raw", ".raf", ".heif",
		".usda", ".usdc", ".usdz", ".usd", ".fbx", ".glb", ".gltf", ".aep", ".prproj", ".c4d", ".exr", ".bgeo", ".vdb", ".dpx", ".rgba",
		".opus", ".wav", ".aif", ".aiff", ".flac", ".m4a", ".m4b", ".caf", ".aac", ".mp3", ".ogg", ".mkv", ".m4v", ".webm", ".avi", ".mxf", ".mts", ".hevc":
		return true
	}
	return false
}

// Inspect only bounded container metadata. This is a veto, never proof that
// a package is unneeded. Do not extract, mount or run a download.
func sortPackage(fp Fingerprint, deadline time.Time) bool {
	if time.Now().After(deadline) || !sortComplete(fp.Path) {
		return false
	}
	f, current, ok := localReviewFile(fp.Path, fp.Size)
	if !ok {
		return false
	}
	defer f.Close()
	fp.Tree = ""
	return current.matches(fp) && sortContainer(f, fp.Size, strings.ToLower(filepath.Ext(fp.Path)), deadline) &&
		unchangedLocal(fp) && sortComplete(fp.Path) && time.Now().Before(deadline)
}

func sortContainer(f *os.File, size int64, ext string, deadline time.Time) bool {
	var h [512]byte
	if size < 1024 {
		return false
	}
	off := int64(0)
	if ext == ".dmg" {
		off = size - 512
	}
	if _, err := f.ReadAt(h[:], off); err != nil {
		return false
	}
	be, le := binary.BigEndian, binary.LittleEndian
	switch ext {
	case ".zip", ".apk":
		if string(h[:4]) != "PK\x03\x04" {
			return false
		}
		z, end, ok := boundedZIP(f, size, 4096, 4<<20)
		if !ok {
			return false
		}
		payload, manifest, software := false, false, false
		for _, member := range z.File {
			// Resource tables are normal APK metadata, not source archives.
			name := strings.TrimPrefix(member.Name, "./")
			resource := ext == ".apk" && name == "resources.arsc"
			if ext == ".zip" && !member.FileInfo().IsDir() {
				switch strings.ToLower(filepath.Ext(name)) {
				case ".zip", ".rar", ".7z", ".tar", ".tgz", ".gz", ".png", ".webp", ".bmp", ".tif", ".tiff", ".gif", ".ps", ".eps", ".dxf", ".dwg", ".wav", ".mp3", ".m4a", ".webm", ".pptm", ".numbers", ".env", ".csv":
					return false
				}
			}
			if time.Now().After(deadline) || member.Flags&1 != 0 || !resource && !sortMember(name) {
				return false
			}
			if member.FileInfo().IsDir() {
				continue
			}
			at, err := member.DataOffset()
			if err != nil || !member.Mode().IsRegular() || at < 30 || at > end || member.CompressedSize64 > uint64(end-at) {
				return false
			}
			if member.UncompressedSize64 > 0 && member.CompressedSize64 > 0 {
				payload = true
				if ext == ".zip" {
					key := "/" + strings.ToLower(name)
					switch filepath.Ext(key) {
					case ".dmg", ".pkg", ".xip", ".apk", ".exe", ".msi", ".deb", ".dylib", ".bin":
						software = true
					}
					software = software || strings.Contains(key, ".app/contents/macos/")
				}
				if member.Name == "AndroidManifest.xml" {
					if manifest {
						return false
					}
					manifest = true
				}
			}
		}
		// Neutral names and valid ZIP structure alone cannot distinguish a
		// downloaded software archive from a personal backup.
		return payload && (ext == ".apk" && manifest || ext == ".zip" && software)
	case ".dmg":
		// Single-segment UDIF. Both forks must fit before the trailer.
		data, start, length := be.Uint64(h[32:]), be.Uint64(h[216:]), be.Uint64(h[224:])
		return string(h[:4]) == "koly" && be.Uint32(h[4:]) == 4 && be.Uint32(h[8:]) == 512 &&
			be.Uint64(h[16:]) == 0 && be.Uint64(h[24:]) == 0 && be.Uint64(h[56:]) == 1<<32|1 &&
			data > 0 && start >= data && start < uint64(size-512) && length > 0 && length <= uint64(size-512)-start && be.Uint64(h[492:]) > 0
	case ".pkg", ".xip":
		return xarInstaller(f, size, ext)
	case ".gz":
		// Only the first 512-byte tar header, never an archive member body.
		var trailer [4]byte
		if _, err := f.ReadAt(trailer[:], size-4); err != nil || le.Uint32(trailer[:])%512 != 0 || le.Uint32(trailer[:]) < 1024 {
			return false
		}
		r, err := gzip.NewReader(io.LimitReader(f, 64<<10))
		if err != nil {
			return false
		}
		defer r.Close()
		if _, err = io.ReadFull(r, h[:]); err != nil {
			return false
		}
		first, err := tar.NewReader(bytes.NewReader(h[:])).Next()
		return err == nil && sortMember(first.Name) && (first.Typeflag == tar.TypeReg || first.Typeflag == tar.TypeDir)
	case ".7z":
		start, length := le.Uint64(h[12:]), le.Uint64(h[20:])
		if string(h[:6]) != "7z\xbc\xaf'\x1c" || h[6] != 0 || le.Uint32(h[8:]) != crc32.ChecksumIEEE(h[12:32]) ||
			length < 2 || length > 1<<20 || length >= uint64(size-32) || start != uint64(size-32)-length {
			return false
		}
		next := make([]byte, length)
		_, err := f.ReadAt(next, int64(start)+32)
		return err == nil && (next[0] == 1 || next[0] == 0x17) && le.Uint32(h[28:]) == crc32.ChecksumIEEE(next)
	case ".rar":
		// Accept ordinary single-volume archives with a valid main-header CRC.
		if string(h[:7]) == "Rar!\x1a\x07\x00" {
			return h[9] == 0x73 && h[22] == 0x74 && le.Uint16(h[10:])&0x81 == 0 && le.Uint16(h[12:]) == 13 &&
				le.Uint16(h[7:]) == uint16(crc32.ChecksumIEEE(h[9:20]))
		}
		if string(h[:8]) != "Rar!\x1a\x07\x01\x00" || h[12] < 3 || h[12] >= 128 || h[13] != 1 || h[14] > 1 {
			return false
		}
		at := 15 + int(h[14])
		end := 13 + int(h[12])
		// The short, single-byte fields are the only supported layout.
		return at < end && h[15] < 128 && h[at]&0x81 == 0 && h[end+4] < 128 && h[end+5] == 2 &&
			le.Uint32(h[8:]) == crc32.ChecksumIEEE(h[12:end])
	}
	return false
}
