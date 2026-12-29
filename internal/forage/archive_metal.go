package forage

import (
	"bytes"
	"encoding/binary"
	"maps"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// Local recognition only. The Metal cache is not a published storage API.
// Keep unknown layouts. The two sets need not be identical: prove that
// Blender has generated overlapping, byte-identical compiled records in
// BOTH families in a different cache, never just a matching directory.
type archiveBlock struct {
	path   string
	offset int64
	size   int64
}
type metalFamily struct {
	marker [32]byte
	active map[[32]byte]archiveBlock
	slots  int
}

func metalRecords(root string, nodes map[string]metalNode, deadline time.Time) (map[string]*metalFamily, bool) {
	families := map[string]*metalFamily{}
	for _, rel := range slices.Sorted(maps.Keys(nodes)) {
		node := nodes[rel]
		if node.bytes == 0 || filepath.Ext(rel) != ".list" {
			continue
		}
		name := metalFile.FindStringSubmatch(filepath.Base(rel))
		if name == nil || time.Now().After(deadline) {
			return nil, false
		}
		data := strings.TrimSuffix(rel, ".list") + ".data"
		size := nodes[data].token.Size
		if size <= 0 || size%4096 != 0 {
			return nil, false
		}
		buf, fp, ok := reviewBytes(filepath.Join(root, rel), 8<<20, nil)
		if !ok || fp.Inode != node.inode || fp.ChangeNS != node.token.CTimeNS || !unchangedLocal(fp) || len(buf) < 44 || (len(buf)-44)%56 != 0 || binary.LittleEndian.Uint32(buf) != 0x18273645 {
			return nil, false
		}
		header := [32]byte(buf[4:36])
		count := binary.LittleEndian.Uint64(buf[36:44])
		if header == [32]byte{} || count == 0 || count > uint64((len(buf)-44)/56) || count > 65536 {
			return nil, false
		}
		family := families[name[1]]
		if family == nil {
			family = &metalFamily{marker: header, active: map[[32]byte]archiveBlock{}}
			families[name[1]] = family
		}
		if family.marker != header || family.slots+int(count) > 131072 {
			return nil, false
		}
		family.slots += int(count)
		list := make([]archiveBlock, 0, count)
		// Trailing unused slots in a rotating index must never be interpreted
		// as live extents. Reject out-of-bounds or overlapping active records.
		for i := 0; i < int(count); i++ {
			row := buf[44+i*56 : 44+(i+1)*56]
			n, off := binary.LittleEndian.Uint64(row), binary.LittleEndian.Uint64(row[8:])
			key := [32]byte(row[16:48])
			if n == 0 || n > uint64(size) || off > uint64(size)-n || key == [32]byte{} || binary.LittleEndian.Uint64(row[48:]) != 0 {
				return nil, false
			}
			block := archiveBlock{filepath.Join(root, data), int64(off), int64(n)}
			list = append(list, block)
			if _, seen := family.active[key]; !seen {
				family.active[key] = block
			}
		}
		slices.SortFunc(list, func(a, b archiveBlock) int {
			if a.offset < b.offset {
				return -1
			}
			if a.offset > b.offset {
				return 1
			}
			return 0
		})
		for i := 1; i < len(list); i++ {
			if list[i-1].offset+list[i-1].size > list[i].offset {
				return nil, false
			}
		}
	}
	return families, len(families) == 2 && families["functions"].marker != families["libraries"].marker
}

func archiveSample(b archiveBlock) []byte {
	if b.size <= 0 || b.size > 2<<20 {
		return nil
	}
	f, fp, ok := localReviewFile(b.path, 16<<30)
	if !ok {
		return nil
	}
	defer f.Close()
	out := make([]byte, b.size)
	if _, err := f.ReadAt(out, b.offset); err != nil || !unchangedLocal(fp) {
		return nil
	}
	return out
}

// A single family may contain several archives. A match is evidence only
// for the specific pair containing that keyed record. Skipped or unmatched
// pairs stay intact, even when their siblings have clear evidence.
func regeneratedPairs(a, b *metalFamily, deadline time.Time) map[string]bool {
	if a == nil || b == nil || a.marker != b.marker {
		return nil
	}
	type pair struct{ a, b archiveBlock }
	pairs := []pair{}
	for k, f := range b.active {
		old, ok := a.active[k]
		if ok && f.size == old.size && f.size >= 64 && f.size <= 2<<20 {
			pairs = append(pairs, pair{old, f})
		}
	}
	slices.SortFunc(pairs, func(x, y pair) int {
		if x.a.size != y.a.size {
			return int(x.a.size - y.a.size)
		}
		if c := strings.Compare(x.a.path, y.a.path); c != 0 {
			return c
		}
		return int(x.a.offset - y.a.offset)
	})
	found := map[string]bool{}
	var budget int64 = 16 << 20
	for _, p := range pairs {
		if found[p.a.path] {
			continue
		}
		budget -= p.a.size * 2
		if budget < 0 || time.Now().After(deadline) {
			return nil
		}
		x, y := archiveSample(p.a), archiveSample(p.b)
		if len(x) > 0 && bytes.Equal(x, y) && !bytes.Equal(x, make([]byte, len(x))) {
			found[p.a.path] = true
		}
	}
	return found
}

// The usage database is not a compilation output. Leave that database,
// the directories, and all files at the live location untouched.
func (e *Env) archiveMetal(b Bite, at, deadline time.Time, witnesses ...*[]Fingerprint) ([]string, int, bool) {
	if !e.blenderCachePath(b.Orig) || filepath.Base(b.Orig) != "com.apple.metal" || !plainPath(b.Orig, false) {
		return nil, 0, false
	}
	old := metalInventory(b.Stored, b.Print.Device, deadline)
	live := metalInventory(b.Orig, b.Print.Device, deadline)
	if old == nil || live == nil || old[""].inode != b.Print.Inode || live[""].inode == old[""].inode || old[metalIndex+"/data.mdb"].bytes == 0 {
		return nil, 0, false
	}
	var paths []string
	for _, n := range old {
		if n.bytes <= 0 {
			continue
		}
		// In-place data changes or substitutions after the move block the
		// entire group. Only an old mtime with a later status time can qualify.
		if time.Unix(0, n.token.MTimeNS).After(at) {
			return nil, 0, false
		}
	}
	// Require both compiled families to have genuinely appeared since the
	// move. An unrelated new segment cannot vouch for an old matching block.
	var refs []Fingerprint
	for _, rel := range slices.Sorted(maps.Keys(live)) {
		n := live[rel]
		if filepath.Dir(rel) == metalIndex || n.bytes <= 0 {
			continue
		}
		if filepath.Ext(rel) == ".data" {
			created := time.Unix(0, n.token.MTimeNS)
			if !created.After(at) || created.After(e.Now()) {
				return nil, 0, false
			}
		}
		if len(refs) >= 96 {
			return nil, 0, false
		}
		fp, err := fingerprint(filepath.Join(b.Orig, rel))
		if err != nil || fp.Inode != n.inode || fp.ChangeNS != n.token.CTimeNS {
			return nil, 0, false
		}
		refs = append(refs, fp)
	}
	a, ok := metalRecords(b.Stored, old, deadline)
	if !ok {
		return nil, 0, false
	}
	fresh, ok := metalRecords(b.Orig, live, deadline)
	if !ok {
		return nil, 0, false
	}
	for _, kind := range []string{"functions", "libraries"} {
		verified := regeneratedPairs(a[kind], fresh[kind], deadline)
		if len(verified) == 0 {
			return nil, 0, false
		}
		for name := range verified {
			rel, err := filepath.Rel(b.Stored, name)
			if err != nil || !filepath.IsLocal(rel) || filepath.Ext(rel) != ".data" {
				return nil, 0, false
			}
			paths = append(paths, rel, strings.TrimSuffix(rel, ".data")+".list")
		}
	}
	if !maps.Equal(old, metalInventory(b.Stored, b.Print.Device, deadline)) || !maps.Equal(live, metalInventory(b.Orig, b.Print.Device, deadline)) {
		return nil, 0, false
	}
	if len(witnesses) == 1 {
		*witnesses[0] = refs
	}
	return paths, a["functions"].slots + a["libraries"].slots, true
}
