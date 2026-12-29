package forage

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"unicode/utf8"

	"golang.org/x/sys/unix"
	"golang.org/x/text/unicode/norm"
)

// A ZIP next to an export isn't evidence that it contains the editable
// sources. Compare uncompressed bytes at the same relative path. Never write
// an archive entry, follow an alias, run project code, or disclose filenames.
type workMember struct {
	size int64
	sha  [32]byte
}

var verificationArea = regexp.MustCompile(`(?i)^(?:verify|verification|unpack[-_]?test|restore[-_]?test|extract[-_]?test|验包|解包验证|验证副本)(?:[-_.][^/]{1,48})?$`)

func workMemberName(path string) bool {
	if len(path) > 1024 || !utf8.ValidString(path) || !fs.ValidPath(path) || strings.ContainsAny(path, ":\\") {
		return false
	}
	parts := strings.Split(path, "/")
	if len(parts) > 18 {
		return false
	}
	for _, s := range parts {
		if !taskName(s) || refPrivate.MatchString(s) || originPrivate.MatchString(s) {
			return false
		}
	}
	switch strings.ToLower(filepath.Ext(path)) {
	case ".db", ".sqlite", ".sqlite3", ".pem", ".key", ".env", ".kdbx", ".mobileprovision", ".p12", ".cer", ".pfx", ".keystore", ".jks", ".entitlements", ".dylib", ".app", ".pkg", ".dmg", ".ipa", ".apk":
		return false
	}
	return true
}
func (z *studyFence) allowance(n int64) bool {
	if n <= 0 || n > 128<<20 || z.walk.packageRead+n > 4<<30 || !z.check() {
		return false
	}
	z.walk.packageRead += n
	return true
}
func (z *studyFence) packageBytes(p string) ([]byte, int64, bool) {
	st, ok := z.walk.standalone(p)
	if !ok || !z.allowance(st.Size) {
		return nil, 0, false
	}
	return z.readFile(p, 128<<20)
}
func (z *studyFence) zipContents(path string) (map[string]workMember, bool) {
	b, _, ok := z.packageBytes(path)
	if !ok || len(b) < 22 || !bytes.HasPrefix(b, []byte("PK\x03\x04")) {
		return nil, false
	}
	r, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil || len(r.File) == 0 || len(r.File) > 4096 {
		return nil, false
	}
	out := map[string]workMember{}
	seen := map[string]bool{}
	var sum uint64
	for _, f := range r.File {
		name := strings.TrimSuffix(f.Name, "/")
		id := strings.ToLower(norm.NFC.String(name))
		if f.NonUTF8 || !workMemberName(name) || seen[id] || f.Flags&1 != 0 || f.Method != zip.Store && f.Method != zip.Deflate {
			return nil, false
		}
		seen[id] = true
		if f.FileInfo().IsDir() && f.UncompressedSize64 == 0 {
			continue
		}
		if !f.Mode().IsRegular() || f.UncompressedSize64 > 128<<20 || f.UncompressedSize64 > 250*f.CompressedSize64+(1<<20) {
			return nil, false
		}
		sum += f.UncompressedSize64
		if sum > 512<<20 {
			return nil, false
		}
		if f.UncompressedSize64 == 0 {
			continue
		}
		size := int64(f.UncompressedSize64)
		if !z.allowance(size) {
			return nil, false
		}
		item, err := f.Open()
		if err != nil {
			return nil, false
		}
		h := sha256.New()
		n, err := io.Copy(h, io.LimitReader(item, size+1))
		if closer := item.Close(); err != nil || closer != nil || n != size {
			return nil, false
		}
		out[norm.NFC.String(name)] = workMember{n, [32]byte(h.Sum(nil))}
	}
	return out, len(out) > 0
}

// Findings with gaps remain advisory. Only a verification scratch directory
// with an exact, independent match for EVERY regular file can be offered.
// Directory skeletons, a dependency symlink and zero-private or recently
// changed files always stay in place.
func (w *taskWalk) comparePackage(a *taskDir) {
	s := &a.study
	if !w.out.Packages || w.stop() || !w.out.ActivityKnown || a.Open || a.Paused || a.Continued || a.Cited || a.Updated || a.SiblingActive || a.Stopped || a.Files > 4096 || a.Files < 1 || a.Exclusive > 1024<<20 {
		return
	}
	var archive string
	var siblings []string
	local := a.Delivery == 0
	if local {
		if filepath.Ext(s.evidence) != ".zip" {
			return
		}
		archive = s.evidence
	} else {
		if !a.ReviewFirst || !s.ProjectOutput || s.watch || s.LinkedOutput {
			return
		}
		for _, k := range s.outputKeys {
			p, ok := w.found[k]
			if !ok || p.base != a.base || !w.checkProof(k, p) {
				continue
			}
			full := w.g.e.rel(p.rel)
			if strings.ToLower(filepath.Ext(p.rel)) == ".zip" {
				if archive != "" {
					return
				}
				archive = full
			} else {
				siblings = append(siblings, full)
			}
		}
	}
	if archive == "" || !workMemberName(filepath.Base(archive)) || w.g.e.inCheckout(a.bucket.path) || protectedBy(w.g.e.userAvoid, a.bucket.path, true) {
		return
	}
	info := &WorkCoverage{Skipped: true}
	s.Package = info
	z := studyFence{walk: w, stamps: map[string]string{}}
	items, ok := z.zipContents(archive)
	if !ok {
		return
	}
	// A ZIP often adds a single wrapper directory. Count those matches
	// for explanation only. A relocated member cannot authorise staging.
	common := ""
	for key := range items {
		first, _, ok := strings.Cut(key, "/")
		if !ok || common != "" && first != common {
			common = ""
			break
		}
		common = first
	}
	relocated := false
	root := a.bucket.path
	skipped := false
	var list []dishPart
	err := filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil || !z.check() {
			return errDish
		}
		if p == root {
			return nil
		}
		rel := strings.TrimPrefix(p, root+"/")
		if d.Type()&os.ModeSymlink != 0 {
			// This directory is never selected as a unit.
			if d.Name() != "node_modules" {
				skipped = true
			}
			return nil
		}
		if !workMemberName(rel) || protectedBy(w.g.e.userAvoid, p, false) {
			skipped = true
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			if !w.folder(p) {
				return errDish
			}
			return nil
		}
		if !d.Type().IsRegular() || info.Compared >= 4096 {
			return errDish
		}
		info.Compared++
		var st unix.Stat_t
		if unix.Lstat(p, &st) != nil || st.Mode&0111 != 0 || st.Size <= 0 {
			skipped = true
			return nil
		}
		member, inside := items[norm.NFC.String(rel)]
		if !inside && common != "" {
			if wrapped, ok := items[common+"/"+norm.NFC.String(rel)]; ok {
				member = wrapped
				inside = true
				relocated = true
			}
		}
		var standalone string
		if !inside {
			// A standalone export may sit one directory above the source package.
			// Accept only a handoff of the same name, size AND content.
			if strings.Count(rel, "/") > 1 {
				return nil
			}
			for _, other := range siblings {
				if norm.NFC.String(filepath.Base(other)) == norm.NFC.String(d.Name()) {
					if standalone != "" {
						return nil
					}
					standalone = other
				}
			}
			if standalone == "" {
				return nil
			}
			raw, _, ok := z.packageBytes(standalone)
			if !ok {
				skipped = true
				return nil
			}
			member = workMember{int64(len(raw)), sha256.Sum256(raw)}
		}
		if st.Size != member.size {
			return nil
		}
		raw, n, ok := z.packageBytes(p)
		if !ok {
			skipped = true
			return nil
		}
		if sha256.Sum256(raw) != member.sha {
			return nil
		}
		info.Matched++
		info.Bytes += n
		if n > 0 && max(st.Btim.Sec, st.Ctim.Sec, st.Mtim.Sec) <= w.out.ScannedAt-3*86400 {
			list = append(list, dishPart{p, n})
		}
		return nil
	})
	if err != nil || !z.stable() || info.Compared != a.Files || info.Bytes > a.Exclusive {
		s.Package = &WorkCoverage{Skipped: true}
		return
	}
	info.Skipped = skipped
	info.Complete = !skipped && info.Matched == a.Files && info.Bytes == a.Exclusive
	if relocated || !info.Complete || a.Written > w.out.ScannedAt-7*86400 || !verificationArea.MatchString(filepath.Base(root)) || len(list) == 0 || len(list) > 512 {
		return
	}
	s.verifiedCopy = true
	sort.Slice(list, func(i, j int) bool { return list[i].path < list[j].path })
	s.verifiedFiles = list
	s.evidence = archive
	s.witnesses = z.stamps
}
