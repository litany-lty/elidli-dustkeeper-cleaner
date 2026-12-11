package forage

import (
	"io/fs"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// Measure is what walking a path found.
type Measure struct {
	Bytes    int64
	Files    int
	Newest   time.Time // newest modification time seen (files and folders)
	Complete bool      // false: time ran out or something could not be read
}

// diskBytes is the space a file really takes (allocated blocks), falling back
// to its length.
func diskBytes(info fs.FileInfo) int64 {
	if st, ok := info.Sys().(*syscall.Stat_t); ok && st.Blocks > 0 {
		return int64(st.Blocks) * 512
	}
	if info.Mode().IsRegular() {
		return info.Size()
	}
	return 0
}

// measure walks root (not following symlinks) until done or until deadline.
// skip, when non-nil, can prune folders (they are still counted as entries).
func measure(root string, deadline time.Time, skip func(path string, d fs.DirEntry) bool) Measure {
	m := Measure{Complete: true}
	info, err := os.Lstat(root)
	if err != nil {
		m.Complete = false
		return m
	}
	if !info.IsDir() {
		m.Bytes = diskBytes(info)
		m.Files = 1
		m.Newest = info.ModTime()
		return m
	}
	n := 0
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			m.Complete = false
			if d != nil && d.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		n++
		if n%512 == 0 && !deadline.IsZero() && time.Now().After(deadline) {
			m.Complete = false
			return fs.SkipAll
		}
		fi, err := d.Info()
		if err != nil {
			m.Complete = false
			return nil
		}
		if fi.ModTime().After(m.Newest) {
			m.Newest = fi.ModTime()
		}
		if d.IsDir() {
			if p != root && skip != nil && skip(p, d) {
				return fs.SkipDir
			}
			return nil
		}
		m.Files++
		m.Bytes += diskBytes(fi)
		return nil
	})
	return m
}

func fingerprint(p string) (Fingerprint, error) {
	fi, err := os.Lstat(p)
	if err != nil {
		return Fingerprint{}, err
	}
	fp := Fingerprint{Path: p, ModTime: fi.ModTime(), IsDir: fi.IsDir()}
	if !fi.IsDir() {
		fp.Size = fi.Size()
	}
	return fp, nil
}
