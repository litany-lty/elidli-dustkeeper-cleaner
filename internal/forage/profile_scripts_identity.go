package forage

import (
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
)

// No names from this in-memory proof are persisted. Only its digest becomes
// part of the per-file watch stamp. It is never used as a target list.
type scriptIdentity struct {
	split  bool
	loc    webLocation
	nodes  []compilerEntry // home-relative fixed ancestors and marker files
	digest string
}

func (w *scriptIdentity) addDir(root *fsops.Root, rel string) bool {
	dir, err := root.OpenDir([]byte(rel))
	if err != nil {
		return false
	}
	defer dir.Close()
	f, ok := webFolder(dir, rel, root.Dev())
	if !ok || f.token.Mode&0500 != 0500 {
		return false
	}
	w.nodes = append(w.nodes, f)
	return true
}

// Chromium net/disk_cache/blockfile/{disk_format.h,disk_format_base.h}.
// Support a clean, nonempty v3 index with its v2 rankings block file. Only
// header fields are read. No GPU data, block or index is a cleanup target.
func scriptBlockMarker(d *fsops.Dir, device uint64, at time.Time) (compilerEntry, compilerEntry, bool) {
	le := binary.LittleEndian
	index, ok := webFile(d, "index", 16<<20, device)
	if !ok || !webRead(d, &index, func(r io.ReaderAt) bool {
		var b [60]byte
		if _, err := r.ReadAt(b[:], 0); err != nil {
			return false
		}
		table := int64(le.Uint32(b[28:]))
		if table == 0 {
			table = 65536
		}
		_, created := webTime(le.Uint64(b[40:]), at)
		return le.Uint32(b[:]) == 0xc103cac3 && le.Uint32(b[4:]) == 0x30000 &&
			int32(le.Uint32(b[8:])) > 0 && le.Uint32(b[32:]) == 0 && created &&
			int64(le.Uint64(b[48:])) > 0 && le.Uint32(b[56:]) == 0 &&
			table >= 256 && table&(table-1) == 0 && index.token.Size == 368+4*table
	}) {
		return compilerEntry{}, compilerEntry{}, false
	}
	data, ok := webFile(d, "data_0", 4<<20, device)
	if !ok || !webRead(d, &data, func(r io.ReaderAt) bool {
		var b [60]byte
		if _, err := r.ReadAt(b[:], 0); err != nil {
			return false
		}
		used, capacity := le.Uint32(b[16:]), le.Uint32(b[20:])
		return le.Uint32(b[:]) == 0xc104cac3 && le.Uint32(b[4:]) == 0x20000 &&
			le.Uint16(b[8:]) == 0 && le.Uint32(b[12:]) == 36 &&
			used > 0 && used <= capacity && capacity <= (8192-80)*8 &&
			data.token.Size == 8192+36*int64(capacity) && le.Uint32(b[56:]) == 0
	}) {
		return compilerEntry{}, compilerEntry{}, false
	}
	return index, data, true
}

func (w *scriptIdentity) addGPU(root *fsops.Root, rel string, at time.Time) bool {
	d, err := root.OpenDir([]byte(rel))
	if err != nil {
		return false
	}
	defer d.Close()
	gpu, ok := webFolder(d, rel, root.Dev())
	if !ok || gpu.token.Mode&0500 != 0500 {
		return false
	}
	marker, ok := webFile(d, "index", 16<<20, root.Dev())
	if !ok {
		return false
	}
	var other compilerEntry
	if marker.token.Size == 24 {
		// A Simple marker on its own, even with valid magic, proves nothing.
		nested := filepath.Join(rel, "index-dir")
		sub, err := root.OpenDir([]byte(nested))
		if err != nil {
			return false
		}
		defer sub.Close()
		child, ok := webFolder(sub, nested, root.Dev())
		if !ok {
			return false
		}
		var records map[uint64]webIndexEntry
		marker, other, records, ok = webIndexFiles(d, sub, root.Dev(), at)
		if !ok {
			return false
		}
		for _, record := range records {
			if record.size == 0 || record.used.IsZero() {
				return false
			}
		}
		other.name = filepath.Join(nested, other.name)
		w.nodes = append(w.nodes, child)
	} else {
		marker, other, ok = scriptBlockMarker(d, root.Dev(), at)
		if !ok {
			return false
		}
		other.name = filepath.Join(rel, other.name)
	}
	marker.name = filepath.Join(rel, marker.name)
	w.nodes = append(w.nodes, gpu, marker, other)
	return true
}

// Verify only the fixed anchors. A sibling partition cannot supply a
// missing GPU marker, nor can the default profile stand in for a partition.
func (e *Env) scriptIdentityFor(root *fsops.Root, loc webLocation, at time.Time) *scriptIdentity {
	name := filepath.Base(loc.app)
	if loc.http || !webAppName(name) || !profileAppName(name) {
		return nil
	}
	support := filepath.Join(webArea, name)
	app := support
	if e.profileScripts {
		app = filepath.Join("Library/Caches", name)
	}
	if loc.app != e.rel(app) || e.webProtected(loc.app) || e.webProtected(e.rel(support)) ||
		protectedBy(e.trackReserve, e.rel(support), true) {
		return nil
	}
	code := filepath.Dir(loc.path)
	base := filepath.Dir(code)
	if loc.path != filepath.Join(base, "Code Cache", "js") {
		return nil
	}
	w := &scriptIdentity{split: e.profileScripts, loc: loc}
	add := func(rel string) bool {
		path := e.rel(rel)
		return plainPath(path, false) && locallyAvailable(path) && !e.duplicateProject(path) && w.addDir(root, rel)
	}
	gpu := func(parent string) bool {
		for _, kind := range []string{"GPUCache", "DawnGraphiteCache", "DawnCache"} {
			p := filepath.Join(parent, kind)
			if plainPath(e.rel(p), false) && locallyAvailable(e.rel(p)) && !e.duplicateProject(e.rel(p)) && w.addGPU(root, p, at) {
				return true
			}
		}
		return false
	}
	if !add(support) {
		return nil
	}
	if e.profileScripts {
		if e.watchConsent() == "" || e.isProtected(loc.app) || !add(app) {
			return nil
		}
		app = filepath.Join(app, "Default")
		support = filepath.Join(support, "Default")
		if !add(app) || !add(support) || !gpu(support) {
			return nil
		}
		if base != e.rel(app) {
			part := filepath.Base(base)
			if !webAppName(part) || !profileAppName(part) || base != e.rel(filepath.Join(app, "Partitions", part)) {
				return nil
			}
			for _, child := range []string{"Partitions", part} {
				app = filepath.Join(app, child)
				support = filepath.Join(support, child)
				if !add(app) || !add(support) {
					return nil
				}
			}
			if !gpu(support) {
				return nil
			}
		}
	} else if base != e.rel(app) || !gpu(support) {
		return nil
	}
	if !add(filepath.Join(app, "Code Cache")) || e.duplicateProject(loc.path) || e.inCheckout(filepath.Join(loc.path, "index")) {
		return nil
	}
	return w
}

func (w *scriptIdentity) bind(s *webSet) {
	marker, child, index := s.marker, s.indexDir, s.index
	marker.name = filepath.Join(s.dir.name, marker.name)
	child.name = filepath.Join(s.dir.name, child.name)
	index.name = filepath.Join(child.name, index.name)
	w.nodes = append(w.nodes, marker, child, index)
	h := sha256.New()
	fmt.Fprintf(h, "js-v2/%t/%q/%q/%d/%d", w.split, w.loc.app, w.loc.path, s.dir.id.Device, s.dir.id.Inode)
	for _, f := range w.nodes {
		fmt.Fprintf(h, "/%q/%d/%d/%s/%v", f.name, f.id.Device, f.id.Inode, f.id.Kind, f.token)
	}
	w.digest = fmt.Sprintf("%x", h.Sum(nil))
}

// Reopen each name from home with no-follow traversal. This is also checked
// after the temporary rename, so the target directory's own timestamps can
// change, but its identity, the app, all paired roots and markers must hold.
func (e *Env) webIdentityCurrent(s *webSet) bool {
	if s == nil {
		return false
	}
	w := s.script
	if s.loc.http {
		return !e.profileScripts && w == nil
	}
	if w == nil || w.digest == "" || len(w.nodes) == 0 || w.loc != s.loc || w.split != e.profileScripts ||
		!strings.HasSuffix(s.loc.path, "/Code Cache/js") {
		return false
	}
	root, err := fsops.OpenRoot(e.Home)
	if err != nil {
		return false
	}
	defer root.Close()
	dir, err := root.OpenDir([]byte(s.dir.name))
	if err != nil {
		return false
	}
	// Our own rename changes the JS directory timestamp. Check explicitly
	// for a project created there during the final usage probe.
	for _, name := range duplicateProjectMarkers {
		if _, _, err := dir.StatEntry(name); !errors.Is(err, os.ErrNotExist) {
			dir.Close()
			return false
		}
	}
	id, tok, err := dir.Stat()
	dir.Close()
	if err != nil || id.Device != s.dir.id.Device || !s.dir.id.Equal(id) || tok.Mode != s.dir.token.Mode || tok.UID != s.dir.token.UID {
		return false
	}
	for _, f := range w.nodes {
		if f.id.Kind == "directory" {
			d, err := root.OpenDir([]byte(f.name))
			if err != nil {
				return false
			}
			id, tok, err := d.Stat()
			d.Close()
			if err != nil || !f.matches(id, tok) {
				return false
			}
		} else {
			d, err := root.OpenDir([]byte(filepath.Dir(f.name)))
			if err != nil {
				return false
			}
			f.name = filepath.Base(f.name)
			same := webSame(d, f)
			d.Close()
			if !same {
				return false
			}
		}
	}
	return true
}
