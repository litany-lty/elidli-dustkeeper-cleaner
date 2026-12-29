package forage

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

const goalNote = "核对说明.txt"
const goalBackup = "待核对的副本"

type goalOutcome struct {
	complete, pending, busy bool
	mismatch                bool
	skip, halt              string
}

// A second window can encounter the scratch file of a live foreground
// operation. Never suggest opening its recovery directory in that case.
func goalOtherBatch(e *Env) bool {
	fd, err := unix.Open(e.lockPath(), goalRead, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	return unix.Flock(fd, unix.LOCK_SH|unix.LOCK_NB) != nil
}
func goalInterrupted(e *Env) bool {
	path := filepath.Join(e.DataDir, "goal-pending")
	if !plainPath(path, true) {
		return true
	}
	d, err := os.ReadDir(path)
	if errors.Is(err, os.ErrNotExist) {
		return false
	}
	return err != nil || len(d) != 0
}

// The old inode only ever leaves the workspace in an atomic exchange.
// If the process stops here, the recovery file should be kept even when it
// looks identical. A later scan never finishes, replays or discards it.
func goalVault(e *Env, dev int32) (int, string) {
	path := filepath.Join(e.DataDir, "goal-pending")
	if goalInterrupted(e) || !plainPath(e.DataDir, false) {
		return -1, ""
	}
	var s unix.Stat_t
	if unix.Lstat(e.DataDir, &s) != nil || s.Uid != uint32(os.Getuid()) || s.Mode&0022 != 0 || s.Dev != dev {
		return -1, ""
	}
	if err := os.Mkdir(path, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return -1, ""
	}
	fd, err := unix.Open(path, goalDir, 0)
	if err != nil {
		return -1, ""
	}
	if unix.Fstat(fd, &s) != nil || s.Uid != uint32(os.Getuid()) || s.Mode&07777 != 0700 || s.Dev != dev || goalInterrupted(e) {
		unix.Close(fd)
		return -1, ""
	}
	return fd, path
}

func goalSameDir(fd int, path string) bool {
	var d, s unix.Stat_t
	return unix.Fstat(fd, &d) == nil && unix.Lstat(path, &s) == nil && d.Ino == s.Ino && d.Dev == s.Dev && s.Mode&unix.S_IFMT == unix.S_IFDIR && plainPath(path, false)
}
func goalAt(fd int, name string, s unix.Stat_t) bool {
	var now unix.Stat_t
	return unix.Fstatat(fd, name, &now, unix.AT_SYMLINK_NOFOLLOW) == nil && goalSame(now, s)
}
func goalSync(fd int) bool {
	return unix.Fsync(fd) == nil
}

func equalGoalBytes(a, b int, n int64, proof [32]byte, until time.Time) bool {
	x, y := make([]byte, 512<<10), make([]byte, 512<<10)
	digest := sha256.New()
	for at := int64(0); at < n; {
		if time.Now().After(until) {
			return false
		}
		want := int(min(int64(len(x)), n-at))
		if read, err := unix.Pread(a, x[:want], at); read != want || err != nil {
			return false
		}
		if read, err := unix.Pread(b, y[:want], at); read != want || err != nil || !bytes.Equal(x[:want], y[:want]) {
			return false
		}
		digest.Write(x[:want])
		at += int64(want)
	}
	return bytes.Equal(digest.Sum(nil), proof[:])
}

// Keep these reasons free of paths and attribute values. Do not copy
// provenance by hand: if macOS gave the new clone a different origin,
// the original must stay in place.
const (
	goalOriginMismatch    = "系统记录的文件来源不一致，已保留两份"
	goalTimesMismatch     = "创建或修改时间无法原样保留，已保留两份"
	goalStatMismatch      = "权限、文件标识或占用有变化，已保留两份"
	goalPairMismatch      = "未能确认两份已共享磁盘空间，已保留原文件"
	goalSyncIssue         = "磁盘未确认写入完成，已保留原文件"
	goalAttributesUnknown = "未能核实权限或来源，已保留两份"
)

func goalCloneStatIssue(staged, expected unix.Stat_t) string {
	if staged.Btim != expected.Btim || staged.Mtim != expected.Mtim {
		return goalTimesMismatch
	}
	if !goalSame(staged, expected) {
		return goalStatMismatch
	}
	return ""
}
func goalPairIssue(a, b int, sa, sb unix.Stat_t, prov string) string {
	x1, o1 := goalProvenance(a)
	x2, o2 := goalProvenance(b)
	if !o1 || !o2 {
		return goalAttributesUnknown
	}
	if x1 != prov || x2 != prov {
		return goalOriginMismatch
	}
	x, ok := goalAttributes(a, sa.Ino)
	y, ok2 := goalAttributes(b, sb.Ino)
	if !ok || !ok2 {
		return goalAttributesUnknown
	}
	if !x.shared || !y.shared || x.clone != y.clone || x.clone == 0 {
		return goalPairMismatch
	}
	return ""
}
func goalSharedPair(a, b int, sa, sb unix.Stat_t, prov string) bool {
	return goalPairIssue(a, b, sa, sb, prov) == ""
}

func goalNoteStart(fd int, m goalMatch) (unix.Stat_t, bool) {
	var s unix.Stat_t
	note, err := unix.Openat(fd, goalNote, unix.O_WRONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_CREAT|unix.O_EXCL, 0600)
	if err != nil {
		return s, false
	}
	defer unix.Close(note)
	data := []byte(fmt.Sprintf("鲸鱼娘在共享工作副本时中断。请先保留这个文件夹，核对两个路径与这里的副本。不要直接覆盖已有文件。\n工作副本　%s\n比对依据　%s\n原文件标识　%d\n大小　%d 字节\nSHA-256　%x\n", m.f.path, m.keep.path, m.f.stat.Ino, m.f.stat.Size, m.digest))
	n, err := unix.Write(note, data)
	return s, err == nil && n == len(data) && unix.Fstat(note, &s) == nil && goalSync(note) && goalSync(fd)
}

// The guarded source is opened read-only. In particular we never write
// attributes on the keeper or try a copy/delete or hard-link fallback.
// Both endpoints stay pinned through the complete post-exchange check.
func (g *goalScan) commit(m goalMatch, stop func() string) (out goalOutcome) {
	a, b := m.f, m.keep
	unchanged := g.guardPolicy()
	if unchanged() != nil {
		out.halt = goalPolicyChanged
		return
	}
	if !goalReadUnchanged(a) || !goalReadUnchanged(b) {
		out.skip = "读取时间或文件标识已变动，保留两份"
		return
	}
	// Reconstructed at approval from a fresh walk, even for tickets
	// previously issued by a less conservative build.
	if g.photo != nil {
		if !g.photo.authorized(m) {
			out.halt = "图片核对清单失效"
			return
		}
	} else if reason := g.waitReason(a, b); reason != "" {
		out.skip = watchReason[reason]
		return
	}
	out.skip = "文件已变化或无法独占读取"
	old := a.open(true)
	if old < 0 {
		return
	}
	defer unix.Close(old)
	out.skip = "保留件正在使用"
	keep := b.open(true)
	if keep < 0 {
		return
	}
	defer unix.Close(keep)
	out.skip = "目录无法打开"
	parent := filepath.Dir(a.path)
	name := filepath.Base(a.path)
	dir, err := unix.Open(parent, goalDir, 0)
	if err != nil {
		return
	}
	defer unix.Close(dir)
	if !equalGoalBytes(old, keep, a.stat.Size, m.digest, g.deadline) || !a.unchangedWork(old) || !b.check(keep, true) {
		out.skip = "全文或文件标识与清单不符"
		return
	}
	if out.halt = stop(); out.halt != "" {
		return
	}
	var vault int
	var vpath string
	if g.photo != nil {
		vault, vpath = g.photo.vault()
	} else {
		vault, vpath = goalVault(g.e, g.dev)
	}
	if vault < 0 {
		out.halt = "无法安全建立中断保护，已停止"
		return
	}
	defer unix.Close(vault)
	if g.photo != nil {
		defer g.photo.release(vault, &out)
	}
	note, ok := goalNoteStart(vault, m)
	if !ok {
		out.pending = goalInterrupted(g.e)
		out.halt = "中断保护写入失败，已停止"
		return
	}
	var staged unix.Stat_t
	created, swapped := false, false
	defer func() {
		// Only clean up our own freshly created files prior to the exchange.
		// After the exchange a mismatch must leave the old file and note intact.
		if swapped && !out.complete {
			out.pending = true
			return
		}
		if !goalSameDir(vault, vpath) {
			out.pending = true
			return
		}
		if created && !swapped {
			if !goalAt(vault, goalBackup, staged) || unix.Unlinkat(vault, goalBackup, 0) != nil {
				out.pending = true
				return
			}
		}
		// Each manual picture slot must prove its own directory is empty
		// on release. Check the shared parent once all workers have closed it.
		if !goalAt(vault, goalNote, note) || unix.Unlinkat(vault, goalNote, 0) != nil || !goalSync(vault) || (g.photo == nil && goalInterrupted(g.e)) {
			out.pending = true
		}
	}()
	out.skip = "系统没有建立共享副本，保留原文件"
	if unix.Fclonefileat(keep, vault, goalBackup, 0) != nil {
		return
	}
	created = true
	fresh, err := unix.Openat(vault, goalBackup, unix.O_RDONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_EXLOCK, 0)
	if err != nil {
		return
	}
	defer unix.Close(fresh)
	if unix.Fstat(fresh, &staged) != nil || staged.Ino == a.stat.Ino || staged.Ino == b.stat.Ino || staged.Nlink != 1 {
		return
	}
	// Only the new clone's attributes are adjusted. Preserve both dates to
	// nanoseconds. File identity and metadata-change time necessarily differ.
	out.skip = goalTimesMismatch
	if !goalTime(fresh, a.stat) {
		return
	}
	// Make the staged metadata durable before reading the allocation
	// flags. No operation on the original or the keeper is retried.
	out.skip = goalSyncIssue
	if !goalSync(fresh) || !goalSync(vault) {
		return
	}
	out.skip = goalStatMismatch
	if unix.Fstat(fresh, &staged) != nil {
		return
	}
	expected := a.stat
	expected.Ino = staged.Ino
	expected.Gen = staged.Gen
	if why := goalCloneStatIssue(staged, expected); why != "" {
		out.mismatch = why == goalTimesMismatch && a.unchangedWork(old) && b.check(keep, true)
		out.skip = why
		return
	}
	if why := goalPairIssue(fresh, keep, staged, b.stat, a.provenance); why != "" {
		out.mismatch = why == goalOriginMismatch && a.unchangedWork(old) && b.check(keep, true)
		out.skip = why
		return
	}
	if out.halt = stop(); out.halt != "" {
		return
	}
	if g.photo != nil {
		if !g.clear(a) || !g.clear(b) || !a.unchangedWork(old) || !b.check(keep, true) {
			out.skip = "图片使用状态有变化"
			return
		}
	} else if why, known := g.taskHoldReason(a, b); why != "" {
		out.busy = true
		out.skip = why
		if !known {
			out.halt = goalBlocked
		}
		return
	}
	if ok, known := g.onlyUs([]string{a.path, b.path}, []uint64{a.stat.Ino, b.stat.Ino}); !ok {
		out.busy = true
		out.skip = "文件正被其他进程使用，已暂停 24 小时。"
		if !known {
			out.skip = busyUnknown
			out.halt = goalBlocked
		}
		return
	}
	// Re-read policy while the normal app mutation lock is held. A freshly
	// protected path must be excluded even if an external editor wrote it.
	current := *g.e
	if current.fromDisk {
		if current.loadConfig() != nil {
			out.halt = "保护配置发生变化，请重新检查"
			return
		}
	}
	out.skip = "目录、保护设置或副本已变化"
	if current.goalGuard() != nil || !current.goalAncestors(a) || !current.goalAncestors(b) ||
		!goalSameDir(dir, parent) || !goalSameDir(vault, vpath) || !goalAt(vault, goalBackup, staged) || !goalAt(vault, goalNote, note) ||
		!a.unchangedWork(old) || !b.check(keep, true) || !goalAt(dir, name, a.stat) {
		return
	}
	if out.halt = stop(); out.halt != "" {
		return
	}
	if unchanged() != nil {
		out.halt = goalPolicyChanged
		return
	}
	if !a.unchangedWork(old) || !b.check(keep, true) || !goalAt(dir, name, a.stat) || !goalAt(vault, goalBackup, staged) {
		return
	}
	out.skip = "系统未支持原子交换，原文件保持不变"
	if unix.RenameatxNp(vault, goalBackup, dir, name, unix.RENAME_SWAP) != nil {
		return
	}
	swapped = true
	var oldAtSwap, newAtSwap unix.Stat_t
	if unix.Fstat(old, &oldAtSwap) != nil || unix.Fstat(fresh, &newAtSwap) != nil {
		return
	}
	// If another app raced the exchange, never discard anything. Keep the
	// evidence and the pinned original in the private recovery folder.
	check := func() bool {
		var st unix.Stat_t
		if !goalSameDir(dir, parent) || !goalSameDir(vault, vpath) || !goalAt(dir, name, staged) || !goalAt(vault, goalBackup, a.stat) ||
			!goalAt(vault, goalNote, note) || !goalLive(a.path, newAtSwap, true) || !goalLive(filepath.Join(vpath, goalBackup), oldAtSwap, true) || !b.check(keep, true) || !goalSharedPair(fresh, keep, staged, b.stat, a.provenance) {
			return false
		}
		if unix.Fstat(old, &st) != nil || !goalSame(st, a.stat) {
			return false
		}
		x, ok := goalProvenance(old)
		alloc, ok2 := goalAttributes(old, a.stat.Ino)
		return ok && ok2 && x == a.provenance && alloc.private == a.bytes()
	}
	if !check() || !equalGoalBytes(old, fresh, a.stat.Size, m.digest, time.Now().Add(2*time.Minute)) || !goalSync(fresh) || !goalSync(dir) || !goalSync(vault) || !check() {
		return
	}
	if ok, _ := g.onlyUs([]string{filepath.Join(vpath, goalBackup)}, []uint64{a.stat.Ino}); !ok || !check() {
		return
	}
	// Linked aliases, busy files or user data with no surviving identical
	// independent counterpart cannot reach this unlink.
	if unchanged() != nil || !current.goalAncestors(a) || !current.goalAncestors(b) || !check() {
		return
	}
	if unix.Unlinkat(vault, goalBackup, 0) != nil {
		return
	}
	out.complete = true
	out.skip = ""
	return
}
