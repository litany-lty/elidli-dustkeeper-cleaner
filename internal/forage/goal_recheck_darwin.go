package forage

import (
	"context"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"dustkeeper/internal/assess"
	"golang.org/x/sys/unix"
)

const goalPolicyChanged = "保护、暂存或活动记录发生变化，已停止。请重新检查。"

func (g *goalScan) guardPolicy() func() error {
	e := g.e
	return e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.ledgerPath(), e.pausePath(), e.pairPath()}, g.deadline, func() bool { return true })
}

// A busy result need not identify which endpoint was open. Do not reuse a
// briefly active keeper for a different duplicate later in the same batch.
func (g *goalScan) holdPair(a, b *goalFile) {
	for _, f := range []*goalFile{a, b} {
		g.pauseCopy(f)
		g.rememberOpen(g.e.rel("Documents"), f.path)
	}
}

// A long-standing symbolic link beside a task output is neither an
// eligible file nor proof of activity by itself. Read the link text with
// the parent fd, never open the destination. A direct reference to a file
// or containing folder is a veto, even from a different scanned task.
func (g *goalScan) noteLink(fd int, parent, name string, initial unix.Stat_t) bool {
	var buf [4096]byte
	n, err := unix.Readlinkat(fd, name, buf[:])
	var after unix.Stat_t
	if err != nil || n <= 0 || n == len(buf) || !utf8.Valid(buf[:n]) ||
		unix.Fstatat(fd, name, &after, unix.AT_SYMLINK_NOFOLLOW) != nil || initial.Ino != after.Ino || initial.Dev != after.Dev || initial.Ctim != after.Ctim || after.Mode&unix.S_IFMT != unix.S_IFLNK {
		return false
	}
	target := string(buf[:n])
	if !filepath.IsAbs(target) {
		target = filepath.Join(parent, target)
	}
	target = pathKey(target)
	target = strings.TrimPrefix(target, "/system/volumes/data")
	docs := pathKey(g.e.rel("Documents"))
	if target == docs || strings.HasPrefix(target, docs+"/") {
		if g.references == nil {
			g.references = map[string]bool{}
		}
		g.references[target] = true
	}
	return min(after.Btim.Nano(), after.Mtim.Nano(), after.Ctim.Nano()) > 0 &&
		max(after.Btim.Nano(), after.Mtim.Nano(), after.Ctim.Nano()) <= g.cutoff
}

func (g *goalScan) referenced(f *goalFile) bool {
	if len(g.references) == 0 || f == nil {
		return false
	}
	for p := pathKey(f.path); p != "/" && p != "."; p = filepath.Dir(p) {
		if g.references[p] {
			return true
		}
	}
	return false
}

// A folder alias into outputs does not point at the work file. A
// delivered report is a read-only witness throughout, including its file
// identity. A direct file reference still vetoes either side.
func (g *goalScan) linkVeto(a, b *goalFile) bool {
	return g.referenced(a) || g.referenced(b) &&
		!(b.output && a.reportPage() && !g.references[pathKey(b.path)])
}

// Gather sibling-activity vetoes once per distinct task for presentation.
// Do this for all matches before issuing any tickets: a later task can
// reference an earlier one. Application repeats the task check per pair.
func (g *goalScan) preflightTasks(matches []goalMatch) {
	seen := make(map[string]bool)
	budget := goalMaxVisits
	for _, m := range matches {
		if g.stopped() {
			return
		}
		if !goalCompatible(m.f, m.keep) {
			continue
		}
		for _, f := range []*goalFile{m.f, m.keep} {
			area := goalWorkArea(f)
			if area == "" || seen[area] {
				continue
			}
			seen[area] = true
			if g.taskHold[pathKey(area)] != "" || !g.clear(f) {
				continue
			}
			n := min(30000, budget)
			left := n
			if n <= 0 || !g.quietTree(area, 0, &left) {
				g.noteTask(f.project, f.path, "task")
			}
			budget -= n - max(0, left)
		}
	}
}

// A source directory can coexist with a generated preview. These folders
// are never eligible for sharing. Inspect only stat information for task
// activity, using the same user protection fence as for other siblings.
func taskMetadataFolder(name string) bool {
	switch strings.ToLower(name) {
	case "__pycache__", "src", "source", "assets", "vendor", "original", "originals", "inputs", "raw":
		return true
	}
	return goalComponent(name)
}

// Re-check the task, not just the open descriptors. A project manifest
// created and closed after the initial walk must still veto the exchange.
// Inspect metadata only, never descend through a symlink or into a
// protected tree. A task too large to recheck is not a sharing candidate.
func (g *goalScan) quietTree(root string, depth int, left *int) bool {
	if depth > 12 || *left <= 0 || time.Now().After(g.deadline) || (g.reviewCanceled != nil && g.reviewCanceled()) || protectedBy(g.e.userAvoid, root, false) {
		return false
	}
	dir, err := (directoryScope{dev: g.dev}).read(root, nil, 0)
	if err != nil {
		return false
	}
	defer dir.Close()
	stopped := func() bool { return time.Now().After(g.deadline) || g.reviewCanceled != nil && g.reviewCanceled() }
	for name := range dir.entries(256, stopped) {
		*left--
		if *left < 0 || projectMarker(name) {
			return false
		}
		switch strings.ToLower(name) {
		case ".git", ".hg", ".svn":
			return false
		case ".ds_store":
			continue
		}
		s, err := dir.member(name)
		if err != nil {
			return false
		}
		switch s.Mode & unix.S_IFMT {
		case unix.S_IFDIR:
			// Model folders often sit beside rendered takes. Only the
			// track pass checks their *metadata* for edits and links.
			// No model contents or sharing/removal candidates are read.
			mediaSibling := g.streamOnly && strings.EqualFold(name, "models")
			if (!taskMetadataFolder(name) && !mediaSibling) || !g.quietTree(filepath.Join(root, name), depth+1, left) {
				return false
			}
		case unix.S_IFLNK:
			if !g.noteLink(dir.fd, root, name, s) {
				return false
			}
		case unix.S_IFREG:
			// Reading a sibling can revive a project without changing its
			// content. A missing timestamp cannot establish inactivity.
			recent := time.Unix(0, g.cutoff).Add(goalMinAge - 24*time.Hour).UnixNano()
			if min(s.Atim.Nano(), s.Btim.Nano(), s.Mtim.Nano()) <= 0 || s.Atim.Nano() > recent || max(s.Btim.Nano(), s.Mtim.Nano()) > g.cutoff {
				return false
			}
		default:
			return false
		}
	}
	return dir.err == nil
}

// All three descriptors are pinned by the sharing process. Exclude just
// this pid for the task-level probe. onlyUs separately verifies both
// inodes (including renamed files) with our own descriptors in the result.
const (
	busyOpen    = "文件或同任务目录有打开记录，已暂停 24 小时。"
	busyTree    = "复查时发现近期读写、工程标记或目录不完整，已暂停 24 小时。"
	busyLink    = "复查时发现链接指向文件或所在目录，已暂停 24 小时。"
	busyUnknown = "本次未能核实占用情况，已停止并暂停该组 24 小时。"
)

func (g *goalScan) taskQuiet(a, b *goalFile) (bool, bool) {
	why, known := g.taskHoldReason(a, b)
	return why == "", known
}
func (g *goalScan) taskHoldReason(a, b *goalFile) (string, bool) {
	if _, real := g.e.Sys.(realSystem); real {
		root := g.e.rel("Documents")
		run := visibleHandlesUnder(root)
		ctx, cancel := context.WithDeadline(context.Background(), g.deadline)
		defer cancel()
		observed := assess.ProbeOpenFiles(ctx, root, func(ctx context.Context, cmd string, args ...string) ([]byte, error) {
			return run(ctx, cmd, append(args, "-a", "-p", "^"+strconv.Itoa(os.Getpid()))...)
		})
		if observed.Coverage != "visible_processes_only" {
			return busyUnknown, false
		}
		for p := range observed.Paths {
			g.rememberOpen(root, p)
		}
	}
	if !g.clear(a) || !g.clear(b) {
		if g.e.Sys == nil {
			return busyUnknown, false
		}
		return busyOpen, true
	}
	left := 30000
	first := goalWorkArea(a)
	for i, p := range []string{first, goalWorkArea(b)} {
		if p != "" && (i == 0 || p != first) && !g.quietTree(p, 0, &left) {
			return busyTree, true
		}
	}
	if g.linkVeto(a, b) {
		return busyLink, true
	}
	return "", true
}
func goalReadUnchanged(f *goalFile) bool {
	var live unix.Stat_t
	return unix.Lstat(f.path, &live) == nil && live.Atim == f.stat.Atim && live.Ctim == f.stat.Ctim && goalSame(live, f.stat)
}
