package forage

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
)

func (f *finder) ruleDuplicates() {
	for _, root := range f.userDropDirs() {
		groups := map[string][]string{}
		for _, d := range f.readDir(root) {
			if strings.HasPrefix(d.Name(), ".") || d.Type()&fs.ModeSymlink != 0 {
				continue
			}
			if d.Type().IsRegular() {
				f.measure(filepath.Join(root, d.Name()), nil)
			}
			key, _ := dupKey(d.Name(), d.IsDir())
			groups[key] = append(groups[key], filepath.Join(root, d.Name()))
		}
		for _, members := range groups {
			if len(members) < 2 {
				continue
			}
			// Reject mismatched file counts and lengths before any data I/O.
			type shape struct {
				files int
				size  int64
			}
			shapes := map[shape][]string{}
			for _, p := range members {
				m := f.measure(p, nil)
				if !m.Complete || m.Links || m.Unsafe != "" || len(m.Repos) > 0 || m.Files == 0 {
					continue
				}
				key := shape{m.Files, m.Length}
				shapes[key] = append(shapes[key], p)
			}
			for _, matches := range shapes {
				if len(matches) < 2 {
					continue
				}
				groupsByHash := map[string][]string{}
				for _, p := range matches {
					if sig, ok := contentHash(p, time.Now().Add(f.budget)); ok {
						groupsByHash[sig] = append(groupsByHash[sig], p)
					}
				}
				for sig, same := range groupsByHash {
					if len(same) > 1 {
						f.duplicates(same, sig)
					}
				}
			}
		}
	}
}

func (f *finder) duplicates(same []string, sig string) {
	sort.Slice(same, func(i, j int) bool {
		a, b := filepath.Base(same[i]), filepath.Base(same[j])
		if len(a) != len(b) {
			return len(a) < len(b)
		}
		return a < b
	})
	keep, dups := same[0], same[1:]
	var total int64
	var newest time.Time
	for _, p := range dups {
		m := f.measure(p, nil)
		total += m.Bytes
		if m.Newest.After(newest) {
			newest = m.Newest
		}
	}
	if f.days(newest) < 1 {
		return
	}
	f.offer(Candidate{Tier: TierMeal, Kind: KindDuplicate, Paths: dups, KeepPath: keep, ContentHash: sig,
		Title:  fmt.Sprintf("「%s」的 %d 个重复副本", filepath.Base(keep), len(dups)),
		Reason: fmt.Sprintf("已逐个核对文件内容，将保留「%s」。", filepath.Base(keep)),
		Bytes:  total, Exact: true, Newest: newest})
}

// Hash all bytes, including large files inside directories. WalkDir's lexical
// order and the length-delimited relative names include empty directories.
// Any timeout, short read, link or mutation invalidates the comparison.
func contentHash(root string, deadline time.Time) (string, bool) {
	if !plainPath(root, false) {
		return "", false
	}
	h := sha256.New()
	buf := make([]byte, 128<<10)
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if time.Now().After(deadline) {
			return os.ErrDeadlineExceeded
		}
		fi, err := d.Info()
		if err != nil {
			return err
		}
		fmt.Fprintf(h, "%d:%s\x00", fi.Mode(), p[len(root):])
		if fi.IsDir() {
			return nil
		}
		if !fi.Mode().IsRegular() || fi.Sys().(*syscall.Stat_t).Nlink != 1 {
			return os.ErrInvalid
		}
		fmt.Fprintf(h, "%d:", fi.Size())
		f, err := os.OpenFile(p, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if err != nil {
			return err
		}
		defer f.Close()
		before, err := f.Stat()
		if err != nil || !os.SameFile(fi, before) || !before.Mode().IsRegular() {
			return os.ErrInvalid
		}
		var n int64
		for {
			if time.Now().After(deadline) {
				return os.ErrDeadlineExceeded
			}
			read, err := f.Read(buf)
			if read > 0 {
				h.Write(buf[:read])
				n += int64(read)
			}
			if err == io.EOF {
				break
			}
			if err != nil {
				return err
			}
		}
		after, err := f.Stat()
		if err != nil || n != fi.Size() || after.Size() != n || changeTime(fi.Sys().(*syscall.Stat_t)) != changeTime(after.Sys().(*syscall.Stat_t)) {
			return os.ErrInvalid
		}
		return nil
	})
	if err != nil {
		return "", false
	}
	return hex.EncodeToString(h.Sum(nil)), true
}

func (e *Env) duplicateRisk(c Candidate, p string) string {
	if !e.insideHome(c.KeepPath) || e.isProtected(c.KeepPath) || overlaps(p, c.KeepPath) || c.ContentHash == "" {
		return "找不到安全的保留件"
	}
	for _, q := range []string{p, c.KeepPath} {
		if sig, ok := contentHash(q, time.Now().Add(20*time.Second)); !ok || sig != c.ContentHash {
			return "保留件或副本已改变，无法确认内容相同"
		}
	}
	return ""
}
