package forage

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"dustkeeper/internal/assess"
	"dustkeeper/internal/fsops"
)

// Largest gain first. A stable lexical tie-break keeps a preview and
// its independently reconstructed selection in the same order.
func largerFirst(a, b int64, left, right string) bool {
	return a > b || a == b && left < right
}

func sortedNames[V any](index map[string]V) []string {
	return slices.Sorted(maps.Keys(index))
}

// Samples may eliminate work, but cannot escape this pipeline as an
// equality claim. Group in input order so a map iteration cannot choose
// a different keeper, or consume the remaining read budget at random.
type contentGroup[T any, K comparable] struct {
	digest K
	files  []T
}

func contentGroups[T any, K comparable](items []T, full bool, probe func(T, bool) (K, bool)) []contentGroup[T, K] {
	index := make(map[K]int)
	var sets []contentGroup[T, K]
	for _, file := range items {
		key, ok := probe(file, full)
		if !ok {
			continue
		}
		i, found := index[key]
		if !found {
			i = len(sets)
			index[key] = i
			sets = append(sets, contentGroup[T, K]{digest: key})
		}
		sets[i].files = append(sets[i].files, file)
	}
	return sets
}

func equalContents[T any, K comparable](files []T, eligible func([]T) bool, probe func(T, bool) (K, bool)) []contentGroup[T, K] {
	var exact []contentGroup[T, K]
	for _, sample := range contentGroups(files, false, probe) {
		if len(sample.files) < 2 || eligible != nil && !eligible(sample.files) {
			continue
		}
		for _, set := range contentGroups(sample.files, true, probe) {
			if len(set.files) > 1 {
				exact = append(exact, set)
			}
		}
	}
	return exact
}

// Length is a prefilter only. Callers still verify the contents in their
// own budget. APFS comparisons also require at least one private extent.
func duplicateSizes[S ~[]T, T any](groups map[int64]S, include func(T) bool) []int64 {
	var sizes []int64
	for size, group := range groups {
		if len(group) > 1 && (include == nil || slices.ContainsFunc(group, include)) {
			sizes = append(sizes, size)
		}
	}
	slices.Sort(sizes)
	slices.Reverse(sizes)
	return sizes
}

const (
	renamedDuplicateMin = mb
	duplicateReadLimit  = 8 * gb
	duplicateTimeLimit  = 8 * time.Second
	duplicateDepth      = 2
	duplicateEntryLimit = 6000
)

// A blank name groups ordinary files across both drop folders. Small files
// and directories still need a matching copy name at the top level.
type duplicateShape struct {
	name   string
	files  int
	length int64
}

func (f *finder) duplicateGroups(budget *duplicateBudget) map[duplicateShape][]string {
	groups := map[duplicateShape][]string{}
	add := func(name, p string, m Measure) {
		if !m.Complete || m.Links || m.Unsafe != "" || m.HasUserState || len(m.Repos) > 0 || m.Files == 0 {
			return
		}
		if f.days(m.Newest) < 1 {
			budget.recent++
			return
		}
		key := duplicateShape{name, m.Files, m.Length}
		groups[key] = append(groups[key], p)
	}
	var folders []string
	for _, root := range f.userDropDirs() {
		if !f.env.canList(root) || !locallyAvailable(root) {
			continue
		}
		// Keep measuring top-level files for the existing space report.
		// Matching folder names are compared as whole trees, never mixed
		// with their individual children in the same scan.
		dirs := map[string][]string{}
		for _, d := range f.readDir(root) {
			if strings.HasPrefix(d.Name(), ".") || d.Type()&fs.ModeSymlink != 0 {
				continue
			}
			p := filepath.Join(root, d.Name())
			key, _ := dupKey(d.Name(), d.IsDir())
			key = filepath.Join(root, key)
			if d.IsDir() && duplicateNameOK(d.Name(), true) {
				dirs[key] = append(dirs[key], p)
			}
			if !d.Type().IsRegular() {
				continue
			}
			m := f.measure(p, nil)
			if m.Print.IsDir || !duplicateNameOK(d.Name(), false) {
				continue
			}
			if m.Length >= renamedDuplicateMin && m.Bytes > 0 {
				key = ""
			}
			add(key, p, m)
		}
		for key, paths := range dirs {
			if len(paths) < 2 {
				folders = append(folders, paths[0])
				continue
			}
			for _, p := range paths {
				if f.eligible(p) && locallyAvailable(p) && !f.env.duplicateProject(p) {
					add(key, p, f.measure(p, nil))
				}
			}
		}
	}
	sort.Strings(folders)
	budget.deadline = time.Now().Add(min(f.budget, duplicateTimeLimit))
	f.nestedDuplicates(folders, budget, add)
	return groups
}

var duplicateProjectMarkers = []string{".git", ".hg", ".svn", ".idea", ".vscode", "go.mod", "package.json",
	"pyproject.toml", "requirements.txt", "Cargo.toml", "pom.xml", "build.gradle", "build.gradle.kts",
	"CMakeLists.txt", "Package.swift", "project.godot"}

// Review only ordinary folders. In addition to version control, exclude
// projects without checkouts and treat ambiguous marker lookups as unsafe.
func (env *Env) duplicateProject(dir string) bool {
	if len(env.Config.ProjectRoots) != 0 {
		for _, root := range env.projectRoots() {
			if overlaps(root, dir) {
				return true
			}
		}
	}
	for _, marker := range duplicateProjectMarkers {
		if _, err := os.Lstat(filepath.Join(dir, marker)); !os.IsNotExist(err) {
			return true
		}
	}
	return false
}

// Bound the extra breadth separately so an unusually large export cannot
// consume the whole scan. Read one level at a time and reserve time to hash.
func (f *finder) nestedDuplicates(folders []string, budget *duplicateBudget, add func(string, string, Measure)) {
	left := duplicateEntryLimit
	deadline := time.Now().Add(time.Until(budget.deadline) / 3)
	for range duplicateDepth {
		var next []string
		for _, dir := range folders {
			if left == 0 || time.Now().After(deadline) {
				budget.limited = true
				return
			}
			if !projectDirectory(filepath.Base(dir)) || !f.eligible(dir) || f.env.inCheckout(dir) {
				continue
			}
			parent, err := localParent(dir)
			if err != nil {
				continue
			}
			fd, err := unix.Openat(parent.DirFD(), filepath.Base(dir), unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
			parent.Close()
			if err != nil {
				continue
			}
			d := os.NewFile(uintptr(fd), dir)
			if f.env.duplicateProject(dir) {
				d.Close()
				continue
			}
			entries, err := d.ReadDir(left + 1)
			d.Close()
			if err != nil && err != io.EOF {
				continue
			}
			if len(entries) > left {
				budget.limited = true
				entries = entries[:left]
			}
			left -= len(entries)
			for _, entry := range entries {
				if time.Now().After(deadline) {
					budget.limited = true
					return
				}
				if !duplicateNameOK(entry.Name(), entry.IsDir()) || entry.Type()&fs.ModeSymlink != 0 {
					continue
				}
				p := filepath.Join(dir, entry.Name())
				if f.env.isProtected(p) {
					continue
				}
				if entry.IsDir() {
					next = append(next, p)
					continue
				}
				fi, err := entry.Info()
				if err != nil || !fi.Mode().IsRegular() || fi.Size() < renamedDuplicateMin || diskBytes(fi) == 0 {
					continue
				}
				add("", p, f.measure(p, nil))
			}
		}
		folders = next
	}
}

func (f *finder) ruleDuplicates() {
	budget := duplicateBudget{left: duplicateReadLimit}
	groups := f.duplicateGroups(&budget)
	// Check established copy-name groups first. A common size alone (e.g.
	// preallocated videos) must not cause unbounded disk reads on every scan.
	var keys []duplicateShape
	for key, paths := range groups {
		if len(paths) > 1 {
			keys = append(keys, key)
		}
	}
	sort.Slice(keys, func(i, j int) bool {
		a, b := keys[i], keys[j]
		if a.name != b.name {
			return a.name > b.name
		}
		return a.length > b.length
	})
	// Share the process listing across groups. Keep batches small so that a
	// later large comparison cannot exhaust the budget for earlier matches.
	type match struct {
		paths []string
		hash  string
	}
	var pending []match
	var files []string
	flush := func() {
		if len(files) == 0 {
			return
		}
		active := f.env.busyDuplicates(files, false, budget.deadline)
		for _, group := range pending {
			f.duplicates(group.paths, group.hash, active, &budget)
		}
		pending, files = nil, nil
	}
	for _, key := range keys {
		if key.length >= 64*mb || time.Until(budget.deadline) < time.Second {
			flush()
		}
		if time.Now().After(budget.deadline) {
			budget.limited = true
			break
		}
		if key.length > budget.left/2 {
			budget.limited = true
			continue
		}
		paths := slices.DeleteFunc(groups[key], f.env.inCheckout)
		if len(paths) < 2 {
			continue
		}
		sort.Strings(paths)
		if key.name == "" {
			paths = budget.matchingPrefixes(paths)
		}
		matches := map[string][]string{}
		for _, p := range paths {
			if key.length > budget.left || time.Now().After(budget.deadline) {
				budget.limited = true
				break
			}
			if sig, ok := budget.hash(p); ok {
				matches[sig] = append(matches[sig], p)
			}
		}
		for sig, same := range matches {
			if len(same) < 2 {
				continue
			}
			if f.measure(same[0], nil).Print.IsDir {
				flush()
				active := f.env.busyDuplicates(same, true, budget.deadline)
				f.duplicates(same, sig, active, &budget)
				continue
			}
			pending = append(pending, match{same, sig})
			files = append(files, same...)
			if len(files) >= 32 {
				flush()
			}
		}
	}
	flush()
	if budget.limited {
		f.note("本轮重复文件核对已达上限，仅列出已完整比对的副本。")
	}
	if budget.recent > 0 {
		f.note("查重已跳过 %d 项最近一天有修改的文件或文件夹。", budget.recent)
	}
	if budget.restored > 0 {
		f.note("查重已保留 %d 项曾经恢复的文件或文件夹。", budget.restored)
	}
	if budget.active > 0 {
		f.note("查重已跳过 %d 项正在使用、最近打开或无法确认占用的文件或文件夹。", budget.active)
	}
}

func duplicateNameOK(name string, dir bool) bool {
	if strings.HasPrefix(name, ".") || partialName(name) || dir && !visibleForReview(name, false, true) {
		return false
	}
	switch strings.ToLower(filepath.Ext(name)) {
	case ".tmp", ".temp", ".icloud", ".partial", ".aria2", ".td", ".!qb", ".!ut", ".key", ".pem":
		return false
	case ".pkg", ".mpkg", ".pages", ".numbers", ".rtfd", ".playground", ".xcodeproj", ".xcworkspace":
		return !dir
	}
	category := assess.ClassifyName(name).Category
	return category != assess.CatCredential && category != assess.CatTemporary
}

// macOS otherwise launches a separate process listing for each member.
// Restrict each invocation to the verified file paths and bound its time
// and output. A failed or partial listing never establishes idleness.
func (env *Env) busyDuplicates(paths []string, dir bool, deadline time.Time) map[string]bool {
	return env.busyPaths(paths, dir, deadline, activeWindow)
}

func (env *Env) busyPaths(paths []string, dir bool, deadline time.Time, idle time.Duration) map[string]bool {
	busy := make(map[string]bool)
	if _, native := env.Sys.(realSystem); !native || runtime.GOOS != "darwin" || dir {
		for _, p := range paths {
			if time.Now().After(deadline) {
				break
			}
			busy[p] = env.activityRisk(p, dir, idle) != ""
		}
		return busy
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	for chunk := range slices.Chunk(paths, 128) {
		list := assess.ProbeOpenFiles(ctx, env.Home, func(ctx context.Context, command string, args ...string) ([]byte, error) {
			args = append(args, "-w", "--")
			return assess.RunBoundedCommand(ctx, command, append(args, chunk...)...)
		})
		for _, p := range chunk {
			if ctx.Err() != nil {
				return busy
			}
			if list.Coverage != "visible_processes_only" || list.Paths[p] {
				busy[p] = true
				continue
			}
			last := assess.ProbeLastUsed(ctx, p, nil)
			busy[p] = last.Status == "observed" && env.Now().Sub(last.At) < idle
		}
	}
	return busy
}

func (f *finder) duplicates(same []string, sig string, busy map[string]bool, budget *duplicateBudget) {
	sort.Slice(same, func(i, j int) bool {
		// Prefer the copy on the desktop over a disposable download.
		desktop := f.env.rel("Desktop")
		if a, b := contains(desktop, same[i]), contains(desktop, same[j]); a != b {
			return a
		}
		if a, b := strings.Count(same[i], "/"), strings.Count(same[j], "/"); a != b {
			return a < b
		}
		a, b := filepath.Base(same[i]), filepath.Base(same[j])
		if len(a) != len(b) {
			return len(a) < len(b)
		}
		return same[i] < same[j]
	})
	// Filter each member before offering a group. A single restoration must
	// never veto a newly arrived duplicate or make the old keeper a target.
	var keeper, restored string
	var available []string
	for _, p := range same {
		active, checked := busy[p]
		if !checked || time.Now().After(budget.deadline) {
			budget.limited = true
			return
		}
		fp := f.measure(p, nil).Print
		if active {
			f.duplicateReserved = append(f.duplicateReserved, p)
			budget.active++
			continue
		}
		switch {
		case reservedMember(f.env.choices.keepers, fp):
			if keeper == "" {
				keeper = p
			}
		case reservedMember(f.env.choices.restored, fp):
			budget.restored++
			f.duplicateReserved = append(f.duplicateReserved, p)
			if restored == "" {
				restored = p
			}
		default:
			available = append(available, p)
		}
	}
	if keeper == "" {
		keeper = restored
	}
	locked := keeper != ""
	if locked {
		available = append([]string{keeper}, available...)
	}
	if len(available) < 2 {
		return
	}
	same = available
	keep, dups := same[0], same[1:]
	original := f.measure(keep, nil)
	keepKey, _ := dupKey(filepath.Base(keep), original.Print.IsDir)
	tier := TierMeal
	if locked || filepath.Dir(keep) != f.env.rel("Downloads") && filepath.Dir(keep) != f.env.rel("Desktop") {
		tier = TierMaybe
	}
	var newest time.Time
	items := make([]DiskItem, len(same))
	for i, p := range same {
		m := f.measure(p, nil)
		items[i] = DiskItem{Path: p, Bytes: m.Bytes}
		if i == 0 {
			continue
		}
		key, _ := dupKey(filepath.Base(p), m.Print.IsDir)
		if key != keepKey || filepath.Dir(p) != filepath.Dir(keep) {
			tier = TierMaybe
		}
		if m.Newest.After(newest) {
			newest = m.Newest
		}
	}
	if !original.Print.IsDir {
		annotateClones(items, budget.deadline)
	}
	files := make([]DuplicateFile, len(items))
	for i, item := range items {
		files[i] = DuplicateFile{Path: item.Path, Bytes: item.Bytes, CloneGroup: item.CloneGroup}
	}
	total, shared := duplicateBytes(items)
	if shared {
		tier = TierMaybe
	}
	c := Candidate{Tier: tier, Kind: KindDuplicate, Paths: dups, KeepPath: keep, ContentHash: sig,
		KeepPrint: &original.Print, KeepLocked: locked, DuplicateFiles: files, Bytes: total, Exact: true, Newest: newest}
	c.describeDuplicates(f.env.Home, shared)
	f.offer(c)
}

func (c *Candidate) describeDuplicates(home string, shared bool) {
	c.Title = fmt.Sprintf("「%s」的 %d 个重复副本", filepath.Base(c.KeepPath), len(c.Paths))
	c.Reason = fmt.Sprintf("内容已完整核对。保留「%s」，副本在「%s」", short(c.KeepPath, home), short(c.Paths[0], home))
	if len(c.Paths) > 1 {
		c.Reason += fmt.Sprintf("等 %d 处", len(c.Paths))
	}
	if shared {
		if c.Bytes == 0 {
			c.Reason += "。APFS 已共享全部数据块，预计释放 0 B"
		} else {
			c.Reason += "。APFS 存在共享数据块，实际释放空间可能更少"
		}
	}
	c.Reason += "。"
}

// Only the filesystem can establish sharing. Count a full clone group once,
// and zero times if it includes the retained file.
func duplicateBytes(items []DiskItem) (int64, bool) {
	var bytes int64
	var shared bool
	seen := map[string]bool{}
	for i, item := range items {
		if item.CloneGroup != "" {
			shared = true
			if seen[item.CloneGroup] {
				continue
			}
			seen[item.CloneGroup] = true
		}
		if i > 0 {
			bytes += item.Bytes
			shared = shared || item.Reason != ""
		}
	}
	return bytes, shared
}

func locallyAvailable(p string) bool {
	parent, err := localParent(p)
	if err != nil {
		return false
	}
	parent.Close()
	return true
}

// Use the native no-follow flag check before opening data or descending into
// a directory. On macOS this excludes dataless File Provider placeholders.
func localParent(p string) (*fsops.Dir, error) {
	root, err := fsops.OpenRoot(filepath.Dir(p))
	if err != nil {
		return nil, err
	}
	defer root.Close()
	parent, err := root.OpenDir(nil)
	if err != nil {
		return nil, err
	}
	id, _, blocked, err := parent.StatEntryWithBlocked(filepath.Base(p))
	if err != nil || blocked || id.Device != root.Dev() {
		parent.Close()
		return nil, os.ErrInvalid
	}
	return parent, nil
}

type duplicateBudget struct {
	// Read-only copy advice can compare regular files with differing permissions.
	compareFileBytes         bool
	deadline                 time.Time
	left                     int64
	limited                  bool
	recent, active, restored int
	buf                      [128 << 10]byte
}

// The format must remain compatible with signatures saved in the stomach.
func contentHash(root string, deadline time.Time) (string, bool) {
	budget := duplicateBudget{deadline: deadline, left: 1<<63 - 1}
	return budget.hash(root)
}

// A short read can reject a pair, never establish a match. Charge it
// against the same scan-wide budget as the subsequent full comparison.
func (budget *duplicateBudget) matchingPrefixes(paths []string) []string {
	var candidates []string
	groups := contentGroups(paths, false, func(p string, _ bool) (string, bool) {
		if time.Now().After(budget.deadline) || budget.left == 0 {
			budget.limited = true
			return "", false
		}
		return budget.readHash(p, true)
	})
	for _, set := range groups {
		if len(set.files) > 1 {
			candidates = append(candidates, set.files...)
		}
	}
	return candidates
}

func (budget *duplicateBudget) hash(root string) (string, bool) {
	return budget.readHash(root, false)
}

// Hash all bytes, including large files inside directories. WalkDir's lexical
// order and the length-delimited relative names include empty directories.
// Any timeout, short read, link or mutation invalidates the comparison.
func (budget *duplicateBudget) readHash(root string, prefixOnly bool) (string, bool) {
	if !plainPath(root, false) {
		return "", false
	}
	h := sha256.New()
	buf := budget.buf[:]
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if time.Now().After(budget.deadline) {
			return os.ErrDeadlineExceeded
		}
		fi, err := d.Info()
		if err != nil {
			return err
		}
		if !duplicateNameOK(d.Name(), fi.IsDir()) || slices.Contains(duplicateProjectMarkers, d.Name()) {
			return os.ErrInvalid
		}
		parent, err := localParent(p)
		if err != nil {
			return err
		}
		defer parent.Close()
		mode := fi.Mode()
		if budget.compareFileBytes && p == root && mode.IsRegular() {
			mode = 0
		}
		fmt.Fprintf(h, "%d:%s\x00", mode, p[len(root):])
		if fi.IsDir() {
			if prefixOnly {
				return os.ErrInvalid
			}
			return nil
		}
		if !fi.Mode().IsRegular() || fi.Sys().(*syscall.Stat_t).Nlink != 1 || fi.Size() > 0 && diskBytes(fi) == 0 {
			return os.ErrInvalid
		}
		// aria2 can preallocate the final file while tracking the active
		// transfer in a sidecar, even if the file has an old mtime.
		if _, err := os.Lstat(p + ".aria2"); !os.IsNotExist(err) {
			return os.ErrInvalid
		}
		length := fi.Size()
		if prefixOnly {
			length = min(length, 64<<10)
		}
		if length > budget.left {
			budget.limited = true
			return os.ErrInvalid
		}
		budget.left -= length
		fmt.Fprintf(h, "%d:", fi.Size())
		fd, err := unix.Openat(parent.DirFD(), d.Name(), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err != nil {
			return err
		}
		f := os.NewFile(uintptr(fd), p)
		defer f.Close()
		before, err := f.Stat()
		if err != nil || !os.SameFile(fi, before) || !before.Mode().IsRegular() || before.Size() != fi.Size() ||
			changeTime(fi.Sys().(*syscall.Stat_t)) != changeTime(before.Sys().(*syscall.Stat_t)) || before.Sys().(*syscall.Stat_t).Nlink != 1 {
			return os.ErrInvalid
		}
		for left := length; left > 0; {
			if time.Now().After(budget.deadline) {
				return os.ErrDeadlineExceeded
			}
			n, err := io.ReadFull(f, buf[:min(int64(len(buf)), left)])
			if err != nil {
				return err
			}
			h.Write(buf[:n])
			left -= int64(n)
		}
		after, err := f.Stat()
		if err != nil || after.Size() != fi.Size() || changeTime(fi.Sys().(*syscall.Stat_t)) != changeTime(after.Sys().(*syscall.Stat_t)) {
			return os.ErrInvalid
		}
		return nil
	})
	if err != nil {
		if err == os.ErrDeadlineExceeded {
			budget.limited = true
		}
		return "", false
	}
	return hex.EncodeToString(h.Sum(nil)), true
}

func (e *Env) duplicateRisk(c Candidate, p string) string {
	if !e.insideHome(c.KeepPath) || e.isProtected(c.KeepPath) || overlaps(p, c.KeepPath) || c.ContentHash == "" {
		return "找不到安全的保留件"
	}
	if c.KeepPrint != nil {
		if c.KeepPrint.Path != c.KeepPath || !e.duplicateLocation(*c.KeepPrint) {
			return "保留件的位置已变化或受保护"
		}
		if why := e.activityRisk(c.KeepPath, c.KeepPrint.IsDir, activeWindow); why != "" {
			return why
		}
	}
	for _, q := range []string{p, c.KeepPath} {
		if sig, ok := contentHash(q, time.Now().Add(20*time.Second)); !ok || sig != c.ContentHash {
			return "保留件或副本已改变，无法确认内容相同"
		}
	}
	if c.KeepPrint != nil {
		m := e.measurePath(c.KeepPath, time.Now().Add(15*time.Second), nil)
		if !m.Complete || !c.KeepPrint.matches(m.Print) {
			return "保留件的文件指纹已变化"
		}
	}
	return ""
}
