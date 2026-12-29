package forage

import (
	"strings"
	"time"
	"unicode/utf16"
)

// HFS+ inline extent descriptors only. Reject fragmented files that
// would require following a second, overflow-extents B-tree.
func (d *diskImage) fork(f []byte, limit uint64, prefix bool) []byte {
	if len(f) < 80 || d.block == 0 {
		return nil
	}
	b := imageBE
	n, blocks := b.Uint64(f), uint64(b.Uint32(f[12:]))
	if n == 0 || n > limit || n > blocks*d.block || blocks > d.size/d.block {
		return nil
	}
	if prefix {
		n = min(n, 4)
	}
	out := make([]byte, 0, n)
	var end uint64
	for i := 16; i < 80; i += 8 {
		start, count := uint64(b.Uint32(f[i:])), uint64(b.Uint32(f[i+4:]))
		if count == 0 {
			if start != 0 || blocks != 0 {
				return nil
			}
			continue
		}
		if start == 0 || start < end || count > blocks || start+count > d.size/d.block {
			return nil
		}
		end = start + count
		blocks -= count
		if n > 0 {
			take := min(n, count*d.block)
			data := d.read(d.base+start*d.block, take)
			if data == nil {
				return nil
			}
			out = append(out, data...)
			n -= take
		}
	}
	if n != 0 || blocks != 0 {
		return nil
	}
	return out
}

type imageEntry struct {
	name string
	body []byte
}

func imageChild(children []imageEntry, name string, dir bool) []byte {
	var found []byte
	for _, e := range children {
		if !strings.EqualFold(e.name, name) {
			continue
		}
		if found != nil || e.name != name || dir != (imageBE.Uint16(e.body) == 1) {
			return nil
		}
		mode := imageBE.Uint16(e.body[42:])
		if dir && mode&0170000 != 0040000 || !dir && mode&0170000 != 0100000 {
			return nil
		}
		found = e.body
	}
	return found
}

func (d *diskImage) app() (appRelease, bool) {
	var none appRelease
	b := imageBE
	if d.size < 4096 {
		return none, false
	}
	vh := d.read(d.base+1024, 512)
	if vh == nil || string(vh[:4]) != "H+\x00\x04" {
		return none, false
	}
	d.block = uint64(b.Uint32(vh[40:]))
	if d.block < 512 || d.block > 65536 || d.block&(d.block-1) != 0 || d.block*uint64(b.Uint32(vh[44:])) != d.size {
		return none, false
	}
	catalog := d.fork(vh[272:], 16<<20, false)
	children := d.catalog(catalog)
	var app string
	for _, e := range children[2] {
		if strings.HasSuffix(strings.ToLower(e.name), ".app") {
			if app != "" || !plainComponent(e.name) || !strings.HasSuffix(e.name, ".app") {
				return none, false
			}
			app = e.name
		}
	}
	if app == "" {
		return none, false
	}
	parent := uint32(2)
	for _, part := range []string{app, "Contents"} {
		folder := imageChild(children[parent], part, true)
		if folder == nil {
			return none, false
		}
		parent = b.Uint32(folder[8:])
	}
	plist, mac := imageChild(children[parent], "Info.plist", false), imageChild(children[parent], "MacOS", true)
	if plist == nil || mac == nil {
		return none, false
	}
	data := d.fork(plist[88:], 512<<10, false)
	// Do not invoke the binary plist converter on image contents.
	if data == nil || len(data) >= 8 && string(data[:8]) == "bplist00" {
		return none, false
	}
	r, ok := imageReleaseFromPlist(data, app, d.end)
	if !ok {
		return none, false
	}
	exe := imageChild(children[b.Uint32(mac[8:])], r.exe, false)
	if exe == nil || b.Uint16(exe[42:])&0111 == 0 || b.Uint64(exe[88:]) < 32 {
		return none, false
	}
	// A nonempty file alone could be a placeholder. Check a Mach-O or
	// universal binary signature without extracting or running the binary.
	magic := d.fork(exe[88:], d.size, true)
	if len(magic) != 4 {
		return none, false
	}
	switch b.Uint32(magic) {
	case 0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xcafebabf:
		return r, true
	}
	return none, false
}

// Scan the complete leaf chain, not just the first matching record. The
// header's counts and both link directions must agree. Folder IDs and
// file IDs share a single namespace.
func (d *diskImage) catalog(data []byte) map[uint32][]imageEntry {
	b := imageBE
	if len(data) < 4096 || data[8] != 1 || data[9] != 0 || b.Uint16(data[10:]) != 3 {
		return nil
	}
	size := uint32(b.Uint16(data[32:]))
	nodes := b.Uint32(data[36:])
	if size < 4096 || size > 32768 || size&(size-1) != 0 || uint64(nodes)*uint64(size) != uint64(len(data)) || b.Uint16(data[size-2:]) != 14 {
		return nil
	}
	total, leaf, last := b.Uint32(data[20:]), b.Uint32(data[24:]), b.Uint32(data[28:])
	if total == 0 || total > 65536 || leaf == 0 {
		return nil
	}
	children := map[uint32][]imageEntry{}
	ids := map[uint32]bool{}
	var prev, previousParent uint32
	for leaf != 0 {
		if leaf >= nodes || !time.Now().Before(d.end) {
			return nil
		}
		node := data[leaf*size : (leaf+1)*size]
		count := uint32(b.Uint16(node[10:]))
		if node[8] != 255 || node[9] != 1 || b.Uint32(node[4:]) != prev || count == 0 || count > total || 2*(count+1)+14 > size {
			return nil
		}
		total -= count
		offset := func(i uint32) uint32 { return uint32(b.Uint16(node[size-2*(i+1):])) }
		if offset(0) != 14 {
			return nil
		}
		for i := uint32(0); i < count; i++ {
			start, end := offset(i), offset(i+1)
			if start+10 > end || end > size-2*(count+1) {
				return nil
			}
			rec := node[start:end]
			keyLen := int(b.Uint16(rec)) + 2
			parent := b.Uint32(rec[2:])
			units := int(b.Uint16(rec[6:]))
			if units > 255 || keyLen != 8+units*2 || keyLen+2 > len(rec) || parent < previousParent {
				return nil
			}
			previousParent = parent
			body := rec[keyLen:]
			kind := b.Uint16(body)
			if kind == 3 || kind == 4 {
				if units != 0 || len(body) < 10 || len(body) != 10+int(b.Uint16(body[8:]))*2 {
					return nil
				}
				continue
			}
			if kind != 1 && kind != 2 || kind == 1 && len(body) != 88 || kind == 2 && len(body) != 248 || units == 0 {
				return nil
			}
			id := b.Uint32(body[8:])
			if id < 2 || ids[id] || parent == id || parent == 0 || (id == 2) != (parent == 1) || id == 2 && kind != 1 {
				return nil
			}
			ids[id] = true
			var buf [255]uint16
			for j := 0; j < units; j++ {
				buf[j] = b.Uint16(rec[8+2*j:])
			}
			name := string(utf16.Decode(buf[:units]))
			if strings.ContainsRune(name, '\uFFFD') {
				return nil
			}
			children[parent] = append(children[parent], imageEntry{name, body})
		}
		prev, leaf = leaf, b.Uint32(node)
	}
	if prev != last || total != 0 || !ids[2] {
		return nil
	}
	return children
}
