package forage

import (
	"bytes"
	"compress/bzip2"
	"compress/zlib"
	"encoding/base64"
	"encoding/binary"
	"encoding/xml"
	"hash/crc32"
	"io"
	"sort"
	"strings"
	"time"
)

// Only single-segment UDIF with one HFS+ GPT partition. Treat metadata as
// version evidence, never as permission to mount, execute or delete a file.
func readDiskApp(path string, deadline time.Time) (appRelease, bool) {
	if !time.Now().Before(deadline) || !strings.HasSuffix(strings.ToLower(path), ".dmg") {
		return appRelease{}, false
	}
	f, fp, ok := localReviewFile(path, 2<<30)
	if !ok {
		return appRelease{}, false
	}
	defer f.Close()
	d := diskImage{f: f, end: deadline, remaining: 48 << 20}
	if !d.open(fp.Size) {
		return appRelease{}, false
	}
	r, ok := d.app()
	if !ok || !unchangedLocal(fp) || !time.Now().Before(deadline) {
		return appRelease{}, false
	}
	return r, true
}

type diskRun struct{ start, size, offset, length, kind uint64 }
type diskImage struct {
	f                                     io.ReaderAt
	end                                   time.Time
	runs                                  []diskRun
	cached                                []byte
	cacheAt, remaining, base, size, block uint64
}

var imageBE = binary.BigEndian

func (d *diskImage) open(size int64) bool {
	var h [512]byte
	b := imageBE
	if size < 512 || size > 2<<30 {
		return false
	}
	if _, err := d.f.ReadAt(h[:], size-512); err != nil || string(h[:4]) != "koly" || b.Uint32(h[4:]) != 4 || b.Uint32(h[8:]) != 512 ||
		b.Uint64(h[16:]) != 0 || b.Uint64(h[24:]) != 0 || b.Uint64(h[56:]) != 1<<32|1 {
		return false
	}
	dataSize, off, n, sectors := b.Uint64(h[32:]), b.Uint64(h[216:]), b.Uint64(h[224:]), b.Uint64(h[492:])
	if off < dataSize || off > uint64(size-512) || n == 0 || n > 1<<20 || n > uint64(size-512)-off || sectors < 68 || sectors > 16<<21 {
		return false
	}
	raw := make([]byte, n)
	if _, err := d.f.ReadAt(raw, int64(off)); err != nil {
		return false
	}
	var doc struct {
		XMLName xml.Name `xml:"plist"`
		Dicts   []struct {
			Keys []string `xml:"key"`
			Fork []struct {
				Keys   []string `xml:"key"`
				Arrays []struct {
					Blocks []struct {
						Keys []string `xml:"key"`
						Data []string `xml:"data"`
					} `xml:"dict"`
				} `xml:"array"`
			} `xml:"dict"`
		} `xml:"dict"`
	}
	if bytes.Count(raw, []byte("<")) > 4096 || xml.Unmarshal(raw, &doc) != nil || len(doc.Dicts) != 1 {
		return false
	}
	root := doc.Dicts[0]
	if len(root.Keys) != 1 || root.Keys[0] != "resource-fork" || len(root.Fork) != 1 {
		return false
	}
	fork := root.Fork[0]
	if len(fork.Keys) == 0 || len(fork.Keys) != len(fork.Arrays) || fork.Keys[0] != "blkx" || len(fork.Keys) > 2 || len(fork.Keys) == 2 && fork.Keys[1] != "plst" {
		return false
	}
	blocks := fork.Arrays[0].Blocks
	if len(blocks) == 0 || len(blocks) > 32 {
		return false
	}
	var sector, pos uint64
	for _, block := range blocks {
		if len(block.Data) != 1 || strings.Join(block.Keys, ",") != "Attributes,CFName,Data,ID,Name" {
			return false
		}
		table, err := base64.StdEncoding.DecodeString(strings.Join(strings.Fields(block.Data[0]), ""))
		if err != nil || len(table) < 284 || string(table[:4]) != "mish" || b.Uint32(table[4:]) != 1 || b.Uint64(table[8:]) != sector || b.Uint64(table[24:]) != 0 || uint64(len(table)) != 204+40*uint64(b.Uint32(table[200:])) {
			return false
		}
		count := b.Uint64(table[16:])
		if count == 0 || count > sectors-sector {
			return false
		}
		var used uint64
		for t := table[204:]; len(t) > 0; t = t[40:] {
			kind, c, p, l := uint64(b.Uint32(t)), b.Uint64(t[16:]), b.Uint64(t[24:]), b.Uint64(t[32:])
			if b.Uint64(t[8:]) != used || p != pos || l > dataSize-pos || c > count-used {
				return false
			}
			if len(t) == 40 {
				if kind != 0xffffffff || c != 0 || l != 0 || used != count {
					return false
				}
				break
			}
			if c == 0 || len(d.runs) >= 16384 {
				return false
			}
			switch kind {
			case 0, 2:
				if l != 0 {
					return false
				}
			case 1:
				if l != c*512 {
					return false
				}
			case 0x80000005, 0x80000006:
				if c > 4096 || l == 0 || l > 2<<20 {
					return false
				}
			default:
				return false
			}
			d.runs = append(d.runs, diskRun{(sector + used) * 512, c * 512, p, l, kind})
			pos += l
			used += c
		}
		sector += count
	}
	if sector != sectors || pos != dataSize {
		return false
	}
	// The primary GPT identifies the filesystem independently of any
	// localized partition label. Only one populated entry is supported.
	le := binary.LittleEndian
	gpt := d.read(512, 512)
	entries := d.read(1024, 16384)
	if gpt == nil || entries == nil || string(gpt[:8]) != "EFI PART" || le.Uint32(gpt[12:]) != 92 || le.Uint64(gpt[24:]) != 1 || le.Uint64(gpt[32:]) != sectors-1 || le.Uint64(gpt[72:]) != 2 || le.Uint32(gpt[80:]) != 128 || le.Uint32(gpt[84:]) != 128 || crc32.ChecksumIEEE(entries) != le.Uint32(gpt[88:]) {
		return false
	}
	sum := le.Uint32(gpt[16:])
	clear(gpt[16:20])
	if crc32.ChecksumIEEE(gpt[:92]) != sum || string(entries[:16]) != "\x00SFH\x00\x00\xaa\x11\xaa\x11\x00\x30\x65\x43\xec\xac" || !bytes.Equal(entries[128:], make([]byte, len(entries)-128)) {
		return false
	}
	first, last := le.Uint64(entries[32:]), le.Uint64(entries[40:])
	if first < 34 || last < first || last >= sectors-33 || first < le.Uint64(gpt[40:]) || last > le.Uint64(gpt[48:]) {
		return false
	}
	d.base, d.size = first*512, (last-first+1)*512
	return true
}

// Keep at most one expanded run. Charge the entire decoded block against
// the budget even when a caller needs just a few bytes of that block.
func (d *diskImage) read(at, n uint64) []byte {
	if n == 0 || n > 16<<20 || at > 16<<30 || !time.Now().Before(d.end) {
		return nil
	}
	out := make([]byte, n)
	for dst := out; len(dst) > 0; {
		if !time.Now().Before(d.end) {
			return nil
		}
		i := sort.Search(len(d.runs), func(i int) bool { return d.runs[i].start+d.runs[i].size > at })
		if i == len(d.runs) {
			return nil
		}
		r := d.runs[i]
		delta := at - r.start
		take := min(uint64(len(dst)), r.size-delta)
		if r.kind == 1 {
			if take > d.remaining {
				return nil
			}
			d.remaining -= take
			if _, err := d.f.ReadAt(dst[:take], int64(r.offset+delta)); err != nil {
				return nil
			}
		} else {
			if r.kind == 0 || r.kind == 2 {
				return nil
			}
			if d.cached == nil || d.cacheAt != r.start {
				if r.size > d.remaining {
					return nil
				}
				d.remaining -= r.size
				data := make([]byte, r.length)
				if _, err := d.f.ReadAt(data, int64(r.offset)); err != nil {
					return nil
				}
				src := bytes.NewReader(data)
				var stream io.Reader
				if r.kind == 0x80000005 {
					z, err := zlib.NewReader(src)
					if err != nil {
						return nil
					}
					stream = z
				} else {
					stream = bzip2.NewReader(src)
				}
				expanded, err := io.ReadAll(io.LimitReader(stream, int64(r.size)+1))
				if z, ok := stream.(io.Closer); ok {
					z.Close()
				}
				if err != nil || uint64(len(expanded)) != r.size || src.Len() != 0 {
					return nil
				}
				d.cached, d.cacheAt = expanded, r.start
			}
			copy(dst[:take], d.cached[delta:delta+take])
		}
		at += take
		dst = dst[take:]
	}
	return out
}
