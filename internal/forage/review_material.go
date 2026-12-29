package forage

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

var (
	pythonLibDir  = regexp.MustCompile(`^python3[.][0-9]{1,2}$`)
	pythonLibName = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.+-]*$`)
	unsafeLibName = regexp.MustCompile(`(?i)setting|secret|credential|password|token|private|backup|keychain|apikey|keystore|(^|[._-])(ssh|config|key|pem|p12|pfx|env|wallet|id_rsa|id_ed25519|application-local|session|cookie|history|cert)([._-]|$)`)
)

type materialMatch struct {
	files [2]Fingerprint
	bytes int64
	other int64
}

type materialScan struct {
	roots                [2]*fsops.Root
	bases                [2]string
	deadline             time.Time
	entries, dirs, pairs int
	remaining            int64
	buf                  [2][128 << 10]byte
	found                []materialMatch
	python               pythonDetail
}

// Evidence about an in-place rebuild is never a release decision. Count
// allocated bytes on the stored side only, even if APFS shares the blocks.
func (e *Env) materialEvidence(b Bite, deadline time.Time) (int64, string) {
	base := filepath.Base(b.Orig)
	if base != "venv" && base != ".venv" || b.Gone || b.PendingTo != "" || b.RestoredTo != "" ||
		b.Bytes <= 0 || !time.Now().Before(deadline) || !e.insideHome(b.Orig) || e.isProtected(b.Orig) ||
		e.excludedStored(b.Stored) || !e.validBite(filepath.Base(filepath.Dir(b.Stored)), b) {
		return 0, ""
	}
	deadline = minDeadline(deadline, 4*time.Second)
	scan := materialScan{
		entries: 48000, dirs: 1536, pairs: 768,
		remaining: 512 << 20, // both streams together, including rejected pairs
		deadline:  deadline.Add(-min(time.Until(deadline)/5, 150*time.Millisecond)),
	}
	var dirs [2]*fsops.Dir
	var before [2]Fingerprint
	scopes := [2]string{e.stomachDir(), e.Home}
	for i, path := range [2]string{b.Stored, b.Orig} {
		if !plainPath(path, false) || !locallyAvailable(scopes[i]) {
			return 0, ""
		}
		fp, err := fingerprint(path)
		if err != nil || !fp.IsDir {
			return 0, ""
		}
		before[i] = fp
		root, err := fsops.OpenRoot(scopes[i])
		if err != nil {
			return 0, ""
		}
		defer root.Close()
		rel, err := filepath.Rel(scopes[i], path)
		if err != nil || !filepath.IsLocal(rel) {
			return 0, ""
		}
		scan.roots[i], scan.bases[i] = root, rel
		d := materialParent(root, rel)
		if d == nil {
			return 0, ""
		}
		defer d.Close()
		if checkMoveSource(d, path, fp) != nil {
			return 0, ""
		}
		dirs[i] = d
	}
	if before[0].sameObject(before[1]) {
		return 0, ""
	}
	if want := b.Print; want.Inode != 0 {
		if want.Path != b.Orig && !(want.Tree == "" && want.Path == b.Stored) {
			return 0, ""
		}
		// A current observation of individual files cannot certify the tree.
		want.Tree = ""
		want.Device = before[0].Device
		if !want.matches(before[0]) {
			return 0, ""
		}
	}
	scan.visit(dirs, "", 0, nil, "")
	var n int64
	count := 0
	for _, m := range scan.found {
		if !time.Now().Before(deadline) {
			break
		}
		if unchangedLocal(m.files[0]) && unchangedLocal(m.files[1]) {
			if m.bytes > b.Bytes-n {
				return 0, ""
			}
			n += m.bytes
			count++
		}
	}
	if n <= 0 || !unchangedLocal(before[0]) || !unchangedLocal(before[1]) {
		return 0, ""
	}
	note := fmt.Sprintf("原位 Python 环境中有 %d 个同路径动态库与暂存逐字节一致，暂存占用 %s。", count, displaySize(n))
	if n < b.Bytes {
		note += "另有 " + displaySize(b.Bytes-n) + " 未核实。" + scan.python.note(b.Bytes-n)
	}
	return n, note + "未验证脚本、配置和环境完整性，保留整组。"
}

// Check native flags before opening each ancestor. Keep all later opens
// relative to the home or stomach descriptor, including deep package paths.
func materialParent(root *fsops.Root, rel string) *fsops.Dir {
	parts := strings.Split(rel, "/")
	if len(parts) > 32 {
		return nil
	}
	d, err := root.OpenDir(nil)
	if err != nil {
		return nil
	}
	for _, part := range parts[:len(parts)-1] {
		id, _, blocked, err := d.StatEntryWithBlocked(part)
		sub := filepath.Join(d.Rel(), part)
		d.Close()
		if err != nil || blocked || id.Kind != "directory" || id.Device != root.Dev() {
			return nil
		}
		d, err = root.OpenDir([]byte(sub))
		if err != nil {
			return nil
		}
	}
	return d
}

// Only go through lib/python3.X/site-packages, then package directories.
// Hidden wheel library folders are exceptions, never hidden configuration.
func materialComponent(name string, depth int, dir bool) bool {
	switch depth {
	case 0:
		return dir && name == "lib"
	case 1:
		return dir && pythonLibDir.MatchString(name)
	case 2:
		return dir && name == "site-packages"
	}
	if !dir && !strings.HasSuffix(name, ".so") && !strings.HasSuffix(name, ".dylib") {
		return false
	}
	if dir && depth > 3 && (name == ".dylibs" || name == ".libs") {
		return true
	}
	// Component boundaries distinguish names such as libssh and
	// libfontconfig from credential or configuration locations.
	lower := strings.ToLower(name)
	if (strings.Contains(lower, "ssh") || strings.Contains(lower, "config")) &&
		(dir || !strings.HasPrefix(lower, "lib") || !strings.HasSuffix(lower, ".dylib")) {
		return false
	}
	return pythonLibName.MatchString(name) && !unsafeLibName.MatchString(name) && duplicateNameOK(name, dir)
}

// Inspect both roots through their parent descriptors. Python compares
// native libraries and rolls back a changed subtree. A package proof
// retains each directory identity for a second, cohort-wide check.
func (s *materialScan) visit(parents [2]*fsops.Dir, rel string, depth int, nodes *nodeScan, pkg string) bool {
	limit := 4096
	if nodes != nil {
		limit = 2048
	} else if depth > 10 || s.dirs <= 0 || s.entries <= 0 || !time.Now().Before(s.deadline) {
		return false
	}
	s.dirs--
	var dirs [2]*fsops.Dir
	var entries []os.DirEntry
	var records [2]nodeDirectory
	other := map[string]bool{}
	for i, root := range s.roots {
		sub := filepath.Join(s.bases[i], rel)
		r := &records[i]
		r.rel = sub
		if nodes != nil {
			r.copy = nodes.pair[i]
		}
		if parents[i] != nil {
			id, tok, blocked, err := parents[i].StatEntryWithBlocked(filepath.Base(sub))
			if err != nil || blocked || id.Kind != "directory" || id.Device != root.Dev() ||
				tok.UID != uint32(os.Getuid()) || tok.Mode&0500 != 0500 || tok.Mode&0002 != 0 {
				return false
			}
			r.id, r.token = id, tok
		} else if r.copy == nil || sub != "" {
			return false
		}
		d, err := root.OpenDir([]byte(sub))
		if err != nil {
			return false
		}
		defer d.Close()
		dirs[i] = d
		id, tok, err := d.Stat()
		if err != nil {
			return false
		}
		if r.copy != nil && sub == "" {
			fp := r.copy.before
			if id.Device != fp.Device || id.Inode != fp.Inode || tok.CTimeNS != fp.ChangeNS ||
				tok.UID != uint32(os.Getuid()) || tok.Mode&0500 != 0500 || tok.Mode&0002 != 0 {
				return false
			}
			r.id, r.token = id, tok
		} else if !r.id.Equal(id) || tok != r.token {
			return false
		}
		if nodes == nil && depth == 0 {
			// The virtual environment marker is metadata only.
			cfg, data, blocked, err := d.StatEntryWithBlocked("pyvenv.cfg")
			if err != nil || blocked || cfg.Kind != "regular" || cfg.Device != id.Device ||
				data.UID != tok.UID || data.Mode&0400 == 0 || data.NLink != 1 || data.Size <= 0 || data.Size > 4<<20 {
				return false
			}
		}
		bound := min(s.entries, limit)
		list, err := d.Readdir(bound + 1)
		s.entries -= len(list)
		if err != nil && err != io.EOF || len(list) > bound {
			return false
		}
		for _, child := range list {
			if nodes == nil {
				if slices.ContainsFunc(duplicateProjectMarkers, func(marker string) bool { return strings.EqualFold(marker, child.Name()) }) {
					return false
				}
			} else {
				switch strings.ToLower(child.Name()) {
				case ".git", ".hg", ".svn", ".idea", ".vscode":
					return false
				}
			}
			if i == 1 {
				other[child.Name()] = child.IsDir()
			}
		}
		if i == 0 {
			entries = list
		}
		if nodes == nil {
			start, detail := len(s.found), s.python
			defer func() {
				after, end, err := d.Stat()
				if err != nil || !id.Equal(after) || end != tok {
					s.found = s.found[:start]
					s.python = detail
				}
			}()
		}
	}
	slices.SortFunc(entries, func(a, b os.DirEntry) int { return strings.Compare(a.Name(), b.Name()) })
	if nodes != nil {
		return nodes.comparePackage(dirs, rel, pkg, depth, entries, other, records)
	}
	for _, item := range entries {
		if s.pairs <= 0 || s.remaining <= 0 || !time.Now().Before(s.deadline) {
			return false
		}
		name := item.Name()
		if _, present := other[name]; !present {
			continue
		}
		if depth >= 3 {
			s.python.observe(dirs, item, depth)
			if filepath.Base(rel) == "__pycache__" {
				continue // Bytecode directory metadata only.
			}
		}
		if !(depth >= 3 && item.IsDir() && name == "__pycache__") && !materialComponent(name, depth, item.IsDir()) {
			continue
		}
		if item.IsDir() {
			s.visit(dirs, filepath.Join(rel, name), depth+1, nil, "")
		} else if item.Type().IsRegular() {
			s.pairs--
			s.compare(dirs, name, 16<<10, 256<<20)
		}
	}
	return true
}

func (s *materialScan) compare(dirs [2]*fsops.Dir, name string, minSize, maxSize int64) {
	var match materialMatch
	var files [2]*os.File
	for i, d := range dirs {
		id, tok, blocked, err := d.StatEntryWithBlocked(name)
		if err != nil || blocked || id.Kind != "regular" || id.Device != s.roots[i].Dev() ||
			tok.UID != uint32(os.Getuid()) || tok.Mode&0400 == 0 || tok.Mode&06002 != 0 || tok.NLink != 1 || tok.Size < minSize || tok.Size > maxSize ||
			tok.Size > s.remaining/2 || i == 1 && tok.Size != match.files[0].Size {
			return
		}
		if _, _, err := d.StatEntry(name + ".aria2"); !os.IsNotExist(err) {
			return
		}
		fd, err := unix.Openat(d.DirFD(), name, unix.O_RDONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		if err != nil {
			return
		}
		path := filepath.Join(s.roots[i].Path(), d.Rel(), name)
		f := os.NewFile(uintptr(fd), path)
		defer f.Close()
		info, err := f.Stat()
		if err != nil || !info.Mode().IsRegular() || diskBytes(info) <= 0 {
			return
		}
		fp := filePrint(path, info)
		if fp.Device != id.Device || fp.Inode != id.Inode || fp.ChangeNS != tok.CTimeNS || fp.Size != tok.Size {
			return
		}
		if i == 0 {
			match.bytes = diskBytes(info)
		} else {
			match.other = diskBytes(info)
		}
		files[i], match.files[i] = f, fp
	}
	if match.files[0].sameObject(match.files[1]) {
		return
	}
	s.remaining -= 2 * match.files[0].Size
	for left := match.files[0].Size; left > 0; {
		if !time.Now().Before(s.deadline) {
			return
		}
		n := min(left, int64(len(s.buf[0])))
		for i, f := range files {
			if _, err := io.ReadFull(f, s.buf[i][:n]); err != nil {
				return
			}
		}
		if !bytes.Equal(s.buf[0][:n], s.buf[1][:n]) {
			return
		}
		left -= n
	}
	for i, f := range files {
		info, err := f.Stat()
		if err != nil || !match.files[i].matches(filePrint(f.Name(), info)) {
			return
		}
	}
	s.found = append(s.found, match)
}
