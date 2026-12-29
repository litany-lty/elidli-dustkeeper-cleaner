package forage

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"encoding/binary"
	"hash/crc32"
	"os"
	"testing"
	"time"
)

// Synthetic bounded headers, not executables. Mutate the metadata used
// for recognition while keeping the extension and physical size fixed.
func TestSortDownloadHeaders(t *testing.T) {
	var tarData bytes.Buffer
	gz, err := gzip.NewWriterLevel(&tarData, gzip.NoCompression)
	if err != nil {
		t.Fatal(err)
	}
	tw := tar.NewWriter(gz)
	if err := tw.WriteHeader(&tar.Header{Name: "tool.bin", Mode: 0644, Size: 2048}); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write(make([]byte, 2048)); err != nil {
		t.Fatal(err)
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}

	toc := []byte("<xar><toc><file><name>Distribution</name></file></toc></xar>")
	var compressed bytes.Buffer
	zw := zlib.NewWriter(&compressed)
	if _, err := zw.Write(toc); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	pkg := make([]byte, 2048)
	copy(pkg, "xar!\x00\x1c\x00\x01")
	binary.BigEndian.PutUint64(pkg[8:], uint64(compressed.Len()))
	binary.BigEndian.PutUint64(pkg[16:], uint64(len(toc)))
	copy(pkg[28:], compressed.Bytes())

	le := binary.LittleEndian
	seven := make([]byte, 2048)
	copy(seven, "7z\xbc\xaf'\x1c")
	copy(seven[2046:], "\x01\x00")
	le.PutUint64(seven[12:], 2014)
	le.PutUint64(seven[20:], 2)
	le.PutUint32(seven[28:], crc32.ChecksumIEEE(seven[2046:]))
	le.PutUint32(seven[8:], crc32.ChecksumIEEE(seven[12:32]))
	rar4 := make([]byte, 2048)
	copy(rar4, "Rar!\x1a\x07\x00")
	rar4[9], rar4[12], rar4[22] = 0x73, 13, 0x74
	le.PutUint16(rar4[7:], uint16(crc32.ChecksumIEEE(rar4[9:20])))
	rar5 := make([]byte, 2048)
	copy(rar5, "Rar!\x1a\x07\x01\x00")
	rar5[12], rar5[13], rar5[20], rar5[21] = 3, 1, 12, 2
	le.PutUint32(rar5[8:], crc32.ChecksumIEEE(rar5[12:16]))

	for _, tc := range []struct {
		file    string
		data    []byte
		corrupt int
	}{
		{"app.tar.gz", tarData.Bytes(), 0},
		{"app.7z", seven, 28},
		{"v4.rar", rar4, 7},
		{"v5.rar", rar5, 8},
		{"app.pkg", pkg, 8},
		{"app.xip", syntheticArchive(t), 16},
		{"app.apk", sortZip(t, "AndroidManifest.xml", 'a'), 0},
		{"app.zip", sortZip(t, "app.bin", 'a'), 0},
		{"app.dmg", diskFixture(t, "valid"), -512},
	} {
		t.Run(tc.file, func(t *testing.T) {
			f := sortFixture(t)
			p := f.file("Downloads/"+tc.file, 1)
			check := func(want bool) {
				if err := os.WriteFile(p, tc.data, 0644); err != nil {
					t.Fatal(err)
				}
				fp, err := fingerprint(p)
				if err != nil {
					t.Fatal(err)
				}
				if sortPackage(fp, time.Now().Add(2*time.Second)) != want {
					t.Fatalf("header accepted = %t, wanted %t", !want, want)
				}
			}
			check(true)
			idx := tc.corrupt
			if idx < 0 {
				idx += len(tc.data)
			}
			tc.data[idx] ^= 1
			check(false)
		})
	}
}
