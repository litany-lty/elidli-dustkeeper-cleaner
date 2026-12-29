package forage

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strings"
	"syscall"
	"time"
)

// A manual inquiry may read local, size-matched video exports. No user
// documents are crawled, no index result by itself establishes a copy,
// and no discovered reference is written back to a stored entry.
func videoExport(path string) bool {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".mp4", ".mov", ".m4v", ".mkv":
		return true
	}
	return false
}

func mediaBite(v Entry) (Bite, bool) {
	if v.Kind != "fed" && v.Kind != KindOldMedia && v.Kind != KindDuplicate {
		return Bite{}, false
	}
	var b Bite
	for _, item := range v.Bites {
		if item.Gone {
			continue
		}
		if !videoExport(item.Orig) || item.Print.IsDir {
			return Bite{}, false
		}
		if b.Stored != "" && (v.Kind != KindDuplicate || !strings.EqualFold(filepath.Ext(b.Orig), filepath.Ext(item.Orig))) {
			return Bite{}, false
		}
		b = item
	}
	return b, b.Stored != ""
}

func (e *Env) nativeUser() bool {
	home, err := os.UserHomeDir()
	return runtime.GOOS == "darwin" && err == nil && e.fromDisk && home == e.Home
}

// Only sizes are passed to Spotlight. Enforce both time and result limits.
// Never run host-wide discovery for an alternate home or a test fixture.
func (e *Env) indexedExports(sizes []int64, deadline time.Time) ([]string, bool) {
	if len(sizes) == 0 || !e.nativeUser() {
		return nil, false
	}
	if len(sizes) > 128 {
		sizes = sizes[:128]
	}
	var query []string
	for _, n := range sizes {
		query = append(query, fmt.Sprintf("kMDItemFSSize == %d", n))
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/mdfind", "-0", "-onlyin", e.Home, "("+strings.Join(query, " || ")+")")
	pipe, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return nil, false
	}
	const capBytes = 2 << 20
	raw, err := io.ReadAll(io.LimitReader(pipe, capBytes+1))
	if len(raw) > capBytes || err != nil {
		cancel()
		_ = cmd.Wait()
		return nil, false
	}
	if cmd.Wait() != nil {
		return nil, false
	}
	var paths []string
	for _, s := range bytes.Split(raw, []byte{0}) {
		if len(s) > 0 && videoExport(string(s)) {
			paths = append(paths, string(s))
		}
	}
	return paths, true
}

func minDeadline(limit time.Time, max time.Duration) time.Time {
	end := time.Now().Add(max)
	if end.Before(limit) {
		return end
	}
	return limit
}

func (e *Env) exportPath(p string, dir bool) bool {
	if !e.insideHome(p) || protectedBy(e.userAvoid, p, false) {
		return false
	}
	if e.protected(p, false) && (dir || !videoExport(p) || !contains(e.rel("Documents"), p)) {
		return false
	}
	rel := strings.TrimPrefix(p, e.Home+"/")
	parts := strings.Split(rel, "/")
	if len(parts) > 16 {
		return false
	}
	for i, part := range parts {
		if strings.HasPrefix(part, ".") || part == "" {
			return false
		}
		if i == 0 && strings.EqualFold(part, "Library") {
			return false
		}
		switch strings.ToLower(part) {
		case "node_modules", "vendor", "backups", "__pycache__", "trash", "cache", "caches", "temporaryitems", "lost+found":
			return false
		}
		switch strings.ToLower(filepath.Ext(part)) {
		case ".app", ".bundle", ".photoslibrary", ".fcpbundle", ".sparsebundle", ".framework", ".vmwarevm", ".download", ".partial", ".icloud":
			return false
		}
	}
	return true
}

// Spotlight may miss the first deadline while the system is paging.
// Discard partial output and retry once within the caller's budget.
// Leave time for the bounded local search even if both probes fail.
func queryExportIndex(sizes []int64, deadline time.Time, query func([]int64, time.Time) ([]string, bool)) ([]string, bool) {
	first := minDeadline(deadline, 5*time.Second)
	if !first.After(time.Now()) {
		return nil, false
	}
	paths, ok := query(sizes, first)
	if ok {
		return paths, true
	}
	stop := minDeadline(deadline.Add(-2*time.Second), 9*time.Second)
	if time.Until(stop) < time.Second {
		return nil, false
	}
	paths, ok = query(sizes, stop)
	if !ok {
		return nil, false
	}
	return paths, true
}

type exportIndex struct {
	expected    bool
	unavailable bool
	bySize      map[int64][]string
	limited     bool
	indexed     bool
}

func (e *Env) discoverExports(entries []Entry, deadline time.Time) exportIndex {
	var sizes []int64
	wanted := map[int64]bool{}
	index := exportIndex{bySize: map[int64][]string{}}
	for _, v := range entries {
		b, ok := mediaBite(v)
		if !ok || v.KeepPath != "" {
			continue
		}
		index.expected = true
		if v.Pending != "" || e.isProtected(b.Orig) || !e.validBite(v.ID, b) {
			continue
		}
		fi, err := os.Lstat(b.Stored)
		if err != nil || !fi.Mode().IsRegular() || fi.Size() <= 0 || wanted[fi.Size()] {
			continue
		}
		wanted[fi.Size()] = true
		sizes = append(sizes, fi.Size())
	}
	if len(sizes) == 0 {
		return index
	}
	sort.Slice(sizes, func(i, j int) bool { return sizes[i] > sizes[j] })
	index.limited = len(sizes) > 128
	var indexed []string
	if e.nativeUser() {
		indexed, index.indexed = queryExportIndex(sizes, deadline, e.indexedExports)
		index.unavailable = !index.indexed
	}
	seen := map[string]bool{}
	add := func(p string) {
		if seen[p] || !videoExport(p) || !e.exportPath(p, false) || !duplicateNameOK(filepath.Base(p), false) || !plainPath(p, false) {
			return
		}
		seen[p] = true
		f, err := os.Lstat(p)
		if err != nil || !f.Mode().IsRegular() || !wanted[f.Size()] || f.Sys().(*syscall.Stat_t).Nlink != 1 || f.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || !locallyAvailable(p) {
			return
		}
		if len(index.bySize[f.Size()]) >= 16 {
			index.limited = true
			return
		}
		index.bySize[f.Size()] = append(index.bySize[f.Size()], p)
	}
	for _, p := range indexed {
		if time.Now().After(deadline) {
			index.limited = true
			return index
		}
		add(p)
	}
	// Bounded, breadth-first fallback for missing or stale indexes. Use
	// regular personal media locations, never recurse through Documents.
	type folder struct {
		path  string
		depth int
	}
	var queue []folder
	for _, name := range []string{"Downloads", "Movies", "Desktop", "Projects", "Developer"} {
		queue = append(queue, folder{e.rel(name), 0})
	}
	for _, root := range e.Config.ProjectRoots {
		if !filepath.IsAbs(root) {
			root = e.rel(strings.TrimPrefix(root, "~/"))
		}
		if e.exportPath(root, true) {
			queue = append(queue, folder{root, 0})
		}
	}
	scanned := 0
	for len(queue) > 0 {
		d := queue[0]
		queue = queue[1:]
		if time.Now().After(deadline) || scanned > 40000 {
			index.limited = true
			break
		}
		if !e.exportPath(d.path, true) || !plainPath(d.path, false) || !locallyAvailable(d.path) {
			continue
		}
		f, err := os.Open(d.path)
		if err != nil {
			continue
		}
		for {
			list, err := f.ReadDir(256)
			scanned += len(list)
			for _, item := range list {
				if time.Now().After(deadline) {
					index.limited = true
					break
				}
				if item.Type()&os.ModeSymlink != 0 || strings.HasPrefix(item.Name(), ".") {
					continue
				}
				p := filepath.Join(d.path, item.Name())
				if item.IsDir() {
					if d.depth < 4 && len(queue) < 1500 && e.exportPath(p, true) {
						queue = append(queue, folder{p, d.depth + 1})
					}
				} else if videoExport(p) {
					add(p)
				}
			}
			if err != nil || scanned > 40000 || time.Now().After(deadline) {
				break
			}
		}
		_ = f.Close()
	}
	return index
}

func (e *Env) copiesFor(v Entry, index exportIndex) []string {
	if v.Kind == KindDuplicate && v.KeepPath != "" {
		return []string{v.KeepPath}
	}
	b, ok := mediaBite(v)
	if !ok {
		return nil
	}
	f, err := os.Lstat(b.Stored)
	if err != nil {
		return nil
	}
	matches := slices.Clone(index.bySize[f.Size()])
	matches = slices.DeleteFunc(matches, func(p string) bool {
		return !strings.EqualFold(filepath.Ext(p), filepath.Ext(b.Orig))
	})
	sort.SliceStable(matches, func(i, j int) bool {
		return filepath.Base(matches[i]) == filepath.Base(b.Orig) && filepath.Base(matches[j]) != filepath.Base(b.Orig)
	})
	return matches
}
