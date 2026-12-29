package forage

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/assess"
	"golang.org/x/sys/unix"
)

// Inspect a bounded number of entries without following links or hydrating
// File Provider placeholders. Never use a truncated listing as a complete set.
func apkEntries(dir string, limit int) ([]os.DirEntry, bool) {
	if !plainPath(dir, false) {
		return nil, false
	}
	parent, err := localParent(dir)
	if err != nil {
		return nil, false
	}
	defer parent.Close()
	fd, err := unix.Openat(parent.DirFD(), filepath.Base(dir), unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, false
	}
	f := os.NewFile(uintptr(fd), dir)
	defer f.Close()
	entries, err := f.ReadDir(limit + 1)
	if (err != nil && err != io.EOF) || len(entries) > limit {
		return nil, false
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	return entries, true
}

type apkFile struct {
	Fingerprint
	bytes int64
}

func (e *Env) apkFile(dir string, d os.DirEntry) (apkFile, bool) {
	if !d.Type().IsRegular() || !strings.EqualFold(filepath.Ext(d.Name()), ".apk") {
		return apkFile{}, false
	}
	p := filepath.Join(dir, d.Name())
	if !duplicateNameOK(d.Name(), false) || e.isProtected(p) {
		return apkFile{}, false
	}
	fi, err := d.Info()
	if err != nil || !fi.Mode().IsRegular() || fi.Size() <= 0 || diskBytes(fi) == 0 {
		return apkFile{}, false
	}
	st := fi.Sys().(*syscall.Stat_t)
	if st.Uid != uint32(os.Getuid()) || st.Nlink != 1 || e.Now().Sub(fi.ModTime()) < 24*time.Hour ||
		e.Now().Sub(time.Unix(0, changeTime(st))) < 24*time.Hour || !locallyAvailable(p) {
		return apkFile{}, false
	}
	return apkFile{filePrint(p, fi), diskBytes(fi)}, true
}

// Only consider complete flat sets. A download may have a different name,
// but every member needs its own byte-for-byte match in the same folder.
func matchingAPKSet(e *Env, root string, deadline time.Time) []ReviewEvidence {
	if time.Now().After(deadline) || e.isProtected(root) {
		return nil
	}
	before, err := fingerprint(root)
	if err != nil || !before.IsDir || e.Now().Sub(before.ModTime) < 24*time.Hour ||
		e.Now().Sub(time.Unix(0, before.ChangeNS)) < 24*time.Hour {
		return nil
	}
	entries, ok := apkEntries(root, 32)
	if !ok || len(entries) < 2 {
		return nil
	}
	var sources []apkFile
	var total int64
	need := map[int64]int{}
	for _, d := range entries {
		item, ok := e.apkFile(root, d)
		if !ok || item.Size > gb-total {
			return nil
		}
		total += item.Size
		sources = append(sources, item)
		need[item.Size]++
	}
	downloads := e.rel("Downloads")
	if overlaps(downloads, root) || e.protected(downloads, false) || e.inCheckout(downloads) {
		return nil
	}
	// Search breadth first so direct downloads and shallow sets come first.
	pending := []string{downloads}
	left, dirs := duplicateEntryLimit, 128
	budget := duplicateBudget{deadline: deadline, left: 2 * gb, compareFileBytes: true}
	hashes := map[string]string{}
	for depth := 0; depth <= 3 && len(pending) > 0; depth++ {
		var next []string
		for _, dir := range pending {
			if dirs == 0 || left == 0 || budget.limited || time.Now().After(deadline) {
				return nil
			}
			dirs--
			files, ok := apkEntries(dir, left)
			if !ok || e.duplicateProject(dir) {
				continue
			}
			left -= len(files)
			refs := map[int64][]apkFile{}
			for _, d := range files {
				if time.Now().After(deadline) {
					return nil
				}
				if d.IsDir() {
					p := filepath.Join(dir, d.Name())
					if depth < 3 && duplicateNameOK(d.Name(), true) && !e.protected(p, false) {
						next = append(next, p)
					}
					continue
				}
				if ref, ok := e.apkFile(dir, d); ok && need[ref.Size] > 0 {
					refs[ref.Size] = append(refs[ref.Size], ref)
				}
			}
			complete := true
			for size, n := range need {
				if len(refs[size]) < n {
					complete = false
					break
				}
			}
			if !complete {
				continue
			}
			if items := e.matchAPKCopies(sources, refs, hashes, &budget); len(items) > 0 {
				after, err := fingerprint(root)
				if err == nil && before.matches(after) && time.Now().Before(deadline) {
					return items
				}
				return nil
			}
		}
		pending = next
	}
	return nil
}

func (e *Env) matchAPKCopies(sources []apkFile, refs map[int64][]apkFile, hashes map[string]string, budget *duplicateBudget) []ReviewEvidence {
	var keep []string
	var checked []Fingerprint
	var items []ReviewEvidence
	for _, src := range sources {
		candidates := refs[src.Size]
		for i, f := range candidates {
			if strings.EqualFold(filepath.Base(src.Path), filepath.Base(f.Path)) {
				candidates[0], candidates[i] = candidates[i], candidates[0]
				break
			}
		}
		h, ok := hashes[src.Path]
		if !ok {
			h, ok = budget.hash(src.Path)
			if !ok {
				return nil
			}
			hashes[src.Path] = h
		}
		matched := false
		for i, ref := range candidates {
			if src.sameObject(ref.Fingerprint) {
				continue
			}
			k, ok := budget.hash(ref.Path)
			if !ok || h != k {
				continue
			}
			refs[src.Size] = append(candidates[:i], candidates[i+1:]...)
			keep = append(keep, ref.Path)
			checked = append(checked, src.Fingerprint, ref.Fingerprint)
			items = append(items, ReviewEvidence{
				Kind: "apk_copy", Path: src.Path, Reference: ref.Path, Bytes: src.bytes,
				Reason: "已逐个核对整套 APK，下载目录中有内容相同的独立文件。",
			})
			matched = true
			break
		}
		if !matched {
			return nil
		}
	}
	if !e.apkReferencesIdle(keep, budget.deadline) {
		return nil
	}
	for _, fp := range checked {
		after, err := fingerprint(fp.Path)
		if err != nil || !fp.matches(after) || !plainPath(fp.Path, false) {
			return nil
		}
	}
	return items
}

// These are retained references, never cleanup candidates. Check the whole
// set in one lsof call instead of starting Spotlight for every split.
func (e *Env) apkReferencesIdle(paths []string, deadline time.Time) bool {
	if e.Sys == nil || time.Now().After(deadline) {
		return false
	}
	if _, native := e.Sys.(realSystem); !native {
		for _, path := range paths {
			if busy, known := e.Sys.Open(path, false); busy || !known {
				return false
			}
		}
		return true
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	obs := assess.ProbeOpenFiles(ctx, e.Home, func(ctx context.Context, cmd string, args ...string) ([]byte, error) {
		args = append(args, "-w", "--")
		return assess.RunBoundedCommand(ctx, cmd, append(args, paths...)...)
	})
	return obs.Coverage == "visible_processes_only" && len(obs.Paths) == 0
}
