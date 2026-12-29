package forage

import (
	"crypto/sha512"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"time"

	"dustkeeper/internal/domain"
	"dustkeeper/internal/fsops"
)

type nodeScan struct {
	materialScan
	pair    [2]*nodeCopy
	checked []nodeDirectory
}

// Retain directory identity as well as file identity. Revalidate by parent
// descriptor, so thousands of small files do not require thousands of full
// path resolutions. A rename during a scan invalidates the comparison.
type nodeDirectory struct {
	copy  *nodeCopy
	rel   string
	id    domain.FileIdentity
	token domain.ChangeToken
	files []Fingerprint
}

func (s *nodeScan) available() bool {
	return s.entries > 0 && s.dirs > 0 && s.pairs > 0 && s.remaining > 0 && time.Now().Before(s.deadline)
}

func (s *nodeScan) valid(end time.Time) bool {
	copies := map[*nodeCopy]bool{}
	for _, v := range s.checked {
		if !time.Now().Before(end) || !v.valid(end) {
			return false
		}
		copies[v.copy] = true
	}
	for c := range copies {
		if !time.Now().Before(end) || !unchangedLocal(c.before) || !unchangedLocal(c.manifest) {
			return false
		}
	}
	return time.Now().Before(end)
}

func (v *nodeDirectory) valid(end time.Time) bool {
	d, err := v.copy.root.OpenDir([]byte(v.rel))
	if err != nil {
		return false
	}
	defer d.Close()
	id, tok, err := d.Stat()
	if err != nil || !v.id.Equal(id) || tok != v.token {
		return false
	}
	for _, fp := range v.files {
		if !time.Now().Before(end) {
			return false
		}
		fid, t, blocked, err := d.StatEntryWithBlocked(filepath.Base(fp.Path))
		if err != nil || blocked || fid.Kind != "regular" || fid.Inode != fp.Inode || fid.Device != fp.Device ||
			t.Size != fp.Size || t.MTimeNS != fp.ModTime.UnixNano() || t.CTimeNS != fp.ChangeNS || t.NLink != 1 {
			return false
		}
	}
	return true
}

func (s *nodeScan) samePackage(rel string) bool {
	key := "node_modules/" + rel
	x, ok := s.pair[0].lock.Packages[key]
	y, other := s.pair[1].lock.Packages[key]
	if !ok || !other || x.Link || y.Link || x.Version == "" || x.Version != y.Version || x.Integrity != y.Integrity ||
		!strings.HasPrefix(x.Integrity, "sha512-") || len(x.Integrity) != len("sha512-")+base64.StdEncoding.EncodedLen(sha512.Size) {
		return false
	}
	sum, err := base64.StdEncoding.Strict().DecodeString(strings.TrimPrefix(x.Integrity, "sha512-"))
	return err == nil && len(sum) == sha512.Size
}

// Only conventional distribution assets. Do not generalize the JSON or
// extensionless exceptions to arbitrary configuration or user files.
func nodeAsset(rel, name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".js", ".mjs", ".cjs", ".map", ".ts", ".mts", ".cts", ".node", ".wasm", ".css", ".scss", ".dylib", ".md", ".flow":
		return true
	}
	switch name {
	case "package.json", "LICENSE", "LICENSE.txt", "LICENSE.md", "NOTICE", "README":
		return true
	case "esbuild":
		if _, inner, ok := strings.Cut(rel, "/node_modules/"); ok {
			rel = inner
		}
		return rel == "esbuild/bin/esbuild" || strings.HasPrefix(rel, "@esbuild/") && strings.HasSuffix(rel, "/bin/esbuild")
	}
	return false
}

func (s *nodeScan) walk(parents [2]*fsops.Dir, rel, pkg string, depth int) bool {
	return depth <= 8 && s.available() && s.visit(parents, rel, depth, s, pkg)
}

func (s *nodeScan) comparePackage(dirs [2]*fsops.Dir, rel, pkg string, depth int, entries []os.DirEntry, other map[string]bool, records [2]nodeDirectory) bool {
	complete := len(entries) == len(other)
	manifest := false
	start := len(s.found)
	for _, item := range entries {
		if !s.available() {
			complete = false
			break
		}
		n := item.Name()
		dir, exists := other[n]
		if !exists || dir != item.IsDir() || !plainComponent(n) || !duplicateNameOK(n, dir) || unsafeLibName.MatchString(n) {
			complete = false
			continue
		}
		sub := filepath.Join(rel, n)
		if dir {
			next := pkg
			if pkg == "" {
				if strings.HasPrefix(n, "@") && (rel == "" || filepath.Base(rel) == "node_modules") {
					next = ""
				} else if s.samePackage(sub) {
					next = sub
				} else {
					complete = false
					continue
				}
			} else if n == "node_modules" {
				next = ""
			}
			if !s.walk(dirs, sub, next, depth+1) {
				complete = false
			}
			continue
		}
		if pkg == "" || !item.Type().IsRegular() || !nodeAsset(sub, n) {
			complete = false
			continue
		}
		if s.pair[0].seen[filepath.Join(s.roots[0].Path(), sub)] && s.pair[1].seen[filepath.Join(s.roots[1].Path(), sub)] {
			complete = false
			continue
		}
		before := len(s.found)
		s.pairs--
		s.compare(dirs, n, 1, 64<<20)
		if len(s.found) == before {
			complete = false
			continue
		}
		if n == "package.json" {
			manifest = true
		}
		for i, fp := range s.found[before].files {
			records[i].files = append(records[i].files, fp)
		}
	}
	// Include empty directories in a whole-package proof as well.
	s.checked = append(s.checked, records[:]...)
	if pkg != "" && pkg == rel && complete && manifest && len(s.found) > start {
		for _, c := range s.pair {
			if !c.live && !c.hasOriginal {
				c.exact[pkg] = true
			}
		}
	}
	return complete
}
