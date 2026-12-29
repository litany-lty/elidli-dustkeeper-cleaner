package forage

import (
	"bytes"
	"compress/zlib"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"sort"
	"testing"
	"time"
	"unicode/utf16"
)

// Synthetic GPT/HFS+ structures. No mounting tools or machine-specific
// images are needed. Each mutation changes only its named condition.
func diskFixture(t *testing.T, mutation string) []byte {
	t.Helper()
	const sectors, first, block = 160, 40, 4096
	raw := make([]byte, sectors*512)
	le, b := binary.LittleEndian, binary.BigEndian
	gpt, entries := raw[512:1024], raw[1024:34*512]
	copy(entries, "\x00SFH\x00\x00\xaa\x11\xaa\x11\x00\x30\x65\x43\xec\xac")
	le.PutUint64(entries[32:], first)
	le.PutUint64(entries[40:], first+64-1)
	if mutation == "second partition" {
		entries[128] = 1
	}
	copy(gpt, "EFI PART")
	le.PutUint32(gpt[8:], 1<<16)
	le.PutUint32(gpt[12:], 92)
	le.PutUint64(gpt[24:], 1)
	le.PutUint64(gpt[32:], sectors-1)
	le.PutUint64(gpt[40:], 34)
	le.PutUint64(gpt[48:], sectors-34)
	le.PutUint64(gpt[72:], 2)
	le.PutUint32(gpt[80:], 128)
	le.PutUint32(gpt[84:], 128)
	le.PutUint32(gpt[88:], crc32.ChecksumIEEE(entries))
	le.PutUint32(gpt[16:], crc32.ChecksumIEEE(gpt[:92]))
	if mutation == "bad crc" {
		gpt[16]++
	}
	vol := raw[first*512:]
	vh := vol[1024:]
	copy(vh, "H+\x00\x04")
	b.PutUint32(vh[40:], block)
	b.PutUint32(vh[44:], 8)
	fork := func(f []byte, start uint32, n int) {
		count := uint32((n + block - 1) / block)
		b.PutUint64(f, uint64(n))
		b.PutUint32(f[12:], count)
		b.PutUint32(f[16:], start)
		b.PutUint32(f[20:], count)
	}
	fork(vh[272:], 1, 2*block)
	if mutation == "bad extent" {
		b.PutUint32(vh[288:], 0xffffffff)
	}
	head, leaf := vol[block:2*block], vol[2*block:3*block]
	head[8] = 1
	b.PutUint16(head[10:], 3)
	b.PutUint16(head[14:], 1)
	b.PutUint32(head[16:], 1)
	b.PutUint32(head[24:], 1)
	b.PutUint32(head[28:], 1)
	b.PutUint16(head[32:], block)
	b.PutUint32(head[36:], 2)
	b.PutUint16(head[block-2:], 14)
	leaf[8], leaf[9] = 255, 1
	if mutation == "cycle" {
		b.PutUint32(leaf, 1)
	}
	plist := bundleFixture("org.example.canvas", "2.1", "123")
	if mutation == "bad plist" {
		plist = []byte("<plist/>")
	}
	copy(vol[3*block:], plist)
	macho := vol[4*block:]
	le.PutUint32(macho, 0xfeedfacf)
	le.PutUint32(macho[4:], 0x100000c)
	le.PutUint32(macho[12:], 2)
	if mutation == "bad binary" {
		macho[0] = 0
	}
	cursor, n := 14, 0
	type record struct {
		parent uint32
		name   string
		body   []byte
	}
	var records []record
	add := func(parent uint32, name string, body []byte) { records = append(records, record{parent, name, body}) }
	write := func(parent uint32, name string, body []byte) {
		b.PutUint16(leaf[block-2*(n+1):], uint16(cursor))
		key := leaf[cursor:]
		chars := utf16.Encode([]rune(name))
		b.PutUint16(key, uint16(6+2*len(chars)))
		b.PutUint32(key[2:], parent)
		b.PutUint16(key[6:], uint16(len(chars)))
		for i, c := range chars {
			b.PutUint16(key[8+2*i:], c)
		}
		cursor += 8 + 2*len(chars)
		cursor += copy(leaf[cursor:], body)
		n++
	}
	type item struct {
		parent, id uint32
		name       string
		mode       uint16
	}
	items := []item{{1, 2, "Volume", 0040755}, {2, 16, "画板.app", 0040755}, {16, 17, "Contents", 0040755}, {17, 18, "Info.plist", 0100644}, {17, 19, "MacOS", 0040755}, {19, 20, "Canvas", 0100755}}
	if mutation == "non executable" {
		items[5].mode = 0100644
	}
	if mutation == "link" {
		items[3].mode = 0120777
	}
	if mutation == "wrong binary" {
		items[5].name = "Other"
	}
	for i, it := range items {
		kind := uint16(1)
		body := make([]byte, 88)
		if it.mode&0170000 != 0040000 {
			kind = 2
			body = make([]byte, 248)
			if it.id == 18 {
				fork(body[88:], 3, len(plist))
			} else {
				fork(body[88:], 4, 512)
			}
		}
		b.PutUint16(body, kind)
		b.PutUint32(body[8:], it.id)
		b.PutUint16(body[42:], it.mode)
		add(it.parent, it.name, body)
		if i == 1 && mutation == "ambiguous" {
			other := bytes.Clone(body)
			b.PutUint32(other[8:], 21)
			add(2, "More.app", other)
		}
		if i == 3 && mutation == "duplicate info" {
			other := bytes.Clone(body)
			b.PutUint32(other[8:], 22)
			add(it.parent, it.name, other)
		}
		chars := utf16.Encode([]rune(it.name))
		thread := make([]byte, 10+2*len(chars))
		b.PutUint16(thread, kind+2)
		b.PutUint32(thread[4:], it.parent)
		b.PutUint16(thread[8:], uint16(len(chars)))
		for j, c := range chars {
			b.PutUint16(thread[10+2*j:], c)
		}
		add(it.id, "", thread)
	}
	sort.SliceStable(records, func(i, j int) bool { return records[i].parent < records[j].parent })
	for _, rec := range records {
		write(rec.parent, rec.name, rec.body)
	}
	b.PutUint16(leaf[block-2*(n+1):], uint16(cursor))
	b.PutUint16(leaf[10:], uint16(n))
	b.PutUint32(head[20:], uint32(n))
	if mutation == "bad key" {
		b.PutUint16(leaf[14:], 65535)
	}
	var zip bytes.Buffer
	w := zlib.NewWriter(&zip)
	if _, err := w.Write(raw); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	table := make([]byte, 284)
	copy(table, "mish")
	b.PutUint32(table[4:], 1)
	b.PutUint64(table[16:], sectors)
	b.PutUint32(table[200:], 2)
	b.PutUint32(table[204:], 0x80000005)
	b.PutUint64(table[220:], sectors)
	b.PutUint64(table[236:], uint64(zip.Len()))
	b.PutUint32(table[244:], 0xffffffff)
	b.PutUint64(table[252:], sectors)
	b.PutUint64(table[268:], uint64(zip.Len()))
	if mutation == "unsupported" {
		table[207] = 7
	}
	if mutation == "overflow" {
		b.PutUint64(table[236:], ^uint64(0))
	}
	if mutation == "broken stream" {
		zip.Bytes()[zip.Len()-1]++
	}
	xml := fmt.Sprintf("<plist><dict><key>resource-fork</key><dict><key>blkx</key><array><dict><key>Attributes</key><string/><key>CFName</key><string/><key>Data</key><data>%s</data><key>ID</key><string/><key>Name</key><string/></dict></array></dict></dict></plist>", base64.StdEncoding.EncodeToString(table))
	trailer := make([]byte, 512)
	copy(trailer, "koly")
	b.PutUint32(trailer[4:], 4)
	b.PutUint32(trailer[8:], 512)
	b.PutUint64(trailer[32:], uint64(zip.Len()))
	b.PutUint64(trailer[56:], 1<<32|1)
	b.PutUint64(trailer[216:], uint64(zip.Len()))
	b.PutUint64(trailer[224:], uint64(len(xml)))
	b.PutUint64(trailer[492:], sectors)
	if mutation == "bad xml offset" {
		b.PutUint64(trailer[216:], ^uint64(0))
	}
	return append(append(zip.Bytes(), xml...), trailer...)
}

func TestDiskApp(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []string{"valid", "expired", "ambiguous", "duplicate info", "cycle", "bad key", "bad extent", "bad plist", "link", "non executable", "wrong binary", "bad binary", "bad crc", "second partition", "unsupported", "broken stream", "overflow", "bad xml offset"} {
		t.Run(tc, func(t *testing.T) {
			path := filepath.Join(dir, "test.dmg")
			before := diskFixture(t, tc)
			if err := os.WriteFile(path, before, 0600); err != nil {
				t.Fatal(err)
			}
			end := time.Now().Add(time.Second)
			if tc == "expired" {
				end = time.Now()
			}
			got, ok := readDiskApp(path, end)
			want := appRelease{}
			if tc == "valid" {
				want = appRelease{"画板.app", "org.example.canvas", "2.1", "123", "Canvas"}
			}
			if ok != (tc == "valid") || got != want {
				t.Fatalf("got %+v %t", got, ok)
			}
			if after, err := os.ReadFile(path); err != nil || !bytes.Equal(before, after) {
				t.Fatal("changed image")
			}
		})
	}
}
