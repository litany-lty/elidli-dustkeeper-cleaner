package forage

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"dustkeeper/internal/assess"
	"dustkeeper/internal/domain"
	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

var errCompilerChanged = errors.New("编译缓存或工作目录已变动，无法完整核对，请重新盘点")

// Only the test binary implements the private marker. An alternate HOME,
// data directory or System implementation must never redirect real cleanup.
func (e *Env) compilerBase() string {
	if _, fixture := e.Sys.(interface{ compilerFixture() }); fixture && !e.fromDisk {
		return e.rel("temp")
	}
	if _, real := e.Sys.(realSystem); !real || !e.nativeUser() || e.DataDir != e.rel(".dustkeeper-pet") {
		return ""
	}
	u, err := user.Current()
	if err != nil || u.HomeDir != e.Home || u.Uid != strconv.Itoa(os.Getuid()) || os.Geteuid() != os.Getuid() {
		return ""
	}
	return "/private/tmp"
}

func (e *Env) compilerIdle(root, path string, deadline time.Time) bool {
	if _, real := e.Sys.(realSystem); real {
		ctx, cancel := context.WithDeadline(context.Background(), deadline)
		defer cancel()
		obs := assess.ProbeOpenFiles(ctx, "/private/tmp", temporaryHandles)
		return obs.Coverage == "visible_processes_only" && !workspaceInUse(root, obs)
	}
	for _, p := range []string{root, path} {
		if busy, known := e.Sys.Open(p, true); busy || !known {
			return false
		}
	}
	return true
}

type compilerEntry struct {
	name  string
	id    domain.FileIdentity
	token domain.ChangeToken
	bytes int64
}

type compilerDirectory struct {
	compilerEntry
	files []compilerEntry
}

type compilerManifest struct {
	stable    string
	recentAt  time.Time
	guardFile func() error
	step      *careStep
	coupled   bool
	id        string
	base      string
	parents   []compilerEntry
	dirs      []compilerDirectory
}

func (f compilerEntry) matches(id domain.FileIdentity, token domain.ChangeToken) bool {
	return f.id.Device == id.Device && f.id.Equal(id) && f.token == token
}

// Build a bounded, deterministic list through no-follow descriptors. Parent
// directories are included in the ID but never enumerated as deletion targets.
func compilerSnapshot(base string, hint ReviewEvidence, at, deadline time.Time) (*compilerManifest, error) {
	r, err := fsops.OpenRoot(base)
	if err != nil {
		return nil, errCompilerChanged
	}
	defer r.Close()
	manifest := &compilerManifest{base: base, coupled: hint.Kind == "go_build"}
	m := Measure{Complete: true}
	h := sha256.New()
	fmt.Fprintf(h, "%q\n", hint.Kind)
	record := func(f compilerEntry) {
		fmt.Fprintf(h, "%q %d %d %s %v %d\n", f.name, f.id.Device, f.id.Inode, f.id.Kind, f.token, f.bytes)
	}
	rel, err := filepath.Rel(base, hint.Path)
	if err != nil || !filepath.IsLocal(rel) || strings.Count(rel, "/") > 6 {
		return nil, errCompilerChanged
	}
	uid := uint32(os.Getuid())
	var prefix string
	for _, component := range strings.Split(rel, "/") {
		prefix = filepath.Join(prefix, component)
		d, err := r.OpenDir([]byte(prefix))
		if err != nil {
			return nil, errCompilerChanged
		}
		id, tok, err := d.Stat()
		d.Close()
		if err != nil || tok.UID != uid || tok.Mode&0022 != 0 || strings.HasPrefix(component, ".") {
			return nil, errCompilerChanged
		}
		f := compilerEntry{name: prefix, id: id, token: tok}
		if prefix == rel {
			m.Print = Fingerprint{Path: hint.Path, IsDir: true, Device: id.Device, Inode: id.Inode, Size: tok.Size, ModTime: time.Unix(0, tok.MTimeNS), ChangeNS: tok.CTimeNS}
			manifest.dirs = append(manifest.dirs, compilerDirectory{compilerEntry: f})
		} else {
			record(f)
			manifest.parents = append(manifest.parents, f)
		}
	}
	left := 32768
	for i := 0; i < len(manifest.dirs); i++ {
		dir := manifest.dirs[i]
		if dir.token.Mode&0700 != 0700 || time.Now().After(deadline) {
			return nil, errCompilerChanged
		}
		d, err := r.OpenDir([]byte(dir.name))
		if err != nil {
			return nil, errCompilerChanged
		}
		entries, err := d.Readdir(left + 1)
		if err != nil && err != io.EOF || len(entries) > left {
			d.Close()
			return nil, errCompilerChanged
		}
		left -= len(entries)
		sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
		record(dir.compilerEntry)
		for _, ent := range entries {
			name := ent.Name()
			id, tok, blocked, err := d.StatEntryWithBlocked(name)
			if err != nil || blocked || tok.UID != uid || id.Device != r.Dev() || tok.Mode&0022 != 0 ||
				!utf8.ValidString(name) || time.Now().After(deadline) {
				d.Close()
				return nil, errCompilerChanged
			}
			f := compilerEntry{name: name, id: id, token: tok}
			switch {
			case id.Kind == "directory" && i == 0:
				f.name = filepath.Join(rel, name)
				manifest.dirs = append(manifest.dirs, compilerDirectory{compilerEntry: f})
			case id.Kind == "regular" && tok.NLink == 1 && tok.Mode&0400 != 0:
				var st unix.Stat_t
				if err := unix.Fstatat(d.DirFD(), name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil || uint64(st.Ino) != id.Inode {
					d.Close()
					return nil, errCompilerChanged
				}
				f.bytes = int64(st.Blocks) * 512
				dir.files = append(dir.files, f)
				record(f)
				m.Bytes += f.bytes
			default:
				d.Close()
				return nil, errCompilerChanged
			}
		}
		id, tok, err := d.Stat()
		d.Close()
		if err != nil || !dir.matches(id, tok) {
			return nil, errCompilerChanged
		}
		manifest.dirs[i] = dir
	}
	if m.Bytes != hint.Bytes || time.Now().After(deadline) {
		return nil, errCompilerChanged
	}
	m.Print.Tree = fmt.Sprintf("%x", h.Sum(nil))
	manifest.id = "c." + releaseID(at, m)
	manifest.stable = releaseID(time.Unix(1, 0), m)
	return manifest, nil
}

func (e *Env) reviewedCompiler(root string, hint ReviewEvidence, at, deadline time.Time) (*compilerManifest, error) {
	base := e.compilerBase()
	now := e.Now()
	if base == "" || filepath.Dir(root) != base || !strings.HasPrefix(hint.Path, root+"/") ||
		!plainPath(root, false) || !plainPath(hint.Path, false) || !utf8.ValidString(hint.Path) ||
		hint.Bytes < 32*mb || hint.Reference != "" || e.isProtected(root) || protectedBy(e.userAvoid, root, true) ||
		time.Now().After(deadline) || now.Before(at) || now.Sub(at) > releaseLifetime {
		return nil, errors.New("位置受保护、范围不符或盘点已过期")
	}
	switch hint.Kind {
	case "go_build", "clang_modules", "swift_modules":
	default:
		return nil, errCompilerChanged
	}
	for p := filepath.Dir(hint.Path); p != base; p = filepath.Dir(p) {
		if e.duplicateProject(p) {
			return nil, errors.New("编译缓存位于项目内，已保留")
		}
	}
	before, err := compilerSnapshot(base, hint, at, deadline)
	if err != nil {
		return nil, err
	}
	if hidden, restored := e.choices.decision(Fingerprint{Path: hint.Path}, TierSnack); hidden || restored {
		return nil, errCompilerChanged
	}
	ev, recent := inspectCompiler(e, root, hint.Path, deadline)
	if recent || ev.Kind != hint.Kind || ev.Path != hint.Path || ev.Bytes != hint.Bytes {
		return nil, errCompilerChanged
	}
	// Close all descriptors under root before looking for open handles.
	if !e.compilerIdle(root, hint.Path, deadline) {
		return nil, errors.New("工作目录正在使用或未能确认占用情况")
	}
	after, err := compilerSnapshot(base, hint, at, deadline)
	if err != nil || after.id != before.id || releaseExpired(strings.TrimPrefix(after.id, "c."), e.Now()) {
		return nil, errCompilerChanged
	}
	after.recentAt = ev.recentAt
	return after, nil
}

func (e *Env) compilerChoice(root string, hint ReviewEvidence, at, deadline time.Time) (string, bool) {
	m, err := e.reviewedCompiler(root, hint, at, deadline)
	if err != nil {
		return "", false
	}
	return m.id, true
}

func (f compilerEntry) pin(d *fsops.Dir, deadline time.Time) (int, error) {
	id, tok, blocked, err := d.StatEntryWithBlocked(f.name)
	if err != nil || blocked || !f.matches(id, tok) || time.Now().After(deadline) {
		return -1, errCompilerChanged
	}
	// Pin the inode across the rename and refuse a contended advisory lock.
	// O_NONBLOCK prevents a raced-in FIFO from hanging cleanup.
	fd, err := unix.Openat(d.DirFD(), f.name, unix.O_RDONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return -1, errCompilerChanged
	}

	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || uint64(st.Ino) != id.Inode || fileDevice(st.Dev) != id.Device ||
		st.Mode&unix.S_IFMT != unix.S_IFREG || st.Ctim.Nano() != tok.CTimeNS || st.Nlink != 1 || int64(st.Blocks)*512 != f.bytes {
		unix.Close(fd)
		return -1, errCompilerChanged
	}
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		unix.Close(fd)
		return -1, errors.New("文件被锁定或无法确认独占，已停止")
	}
	return fd, nil
}

// Finish the lock and read-access check for the entire set before the
// first mutation. Repeat it one descriptor at a time during execution.
func (m *compilerManifest) preflight(r *fsops.Root, deadline time.Time) error {
	for _, dir := range m.dirs {
		d, err := r.OpenDir([]byte(dir.name))
		if err != nil {
			return errCompilerChanged
		}
		id, tok, err := d.Stat()
		if err != nil || !dir.matches(id, tok) || time.Now().After(deadline) {
			d.Close()
			return errCompilerChanged
		}
		for _, f := range dir.files {
			fd, err := f.pin(d, deadline)
			if err != nil {
				d.Close()
				return err
			}
			unix.Close(fd)
		}
		d.Close()
	}
	return nil
}

// Keep every directory, even empty buckets. Work from the frozen list and
// never unlink a caller-supplied name. A replacement at the source between
// stat and rename must survive: check what actually moved before unlinking.
func (f compilerEntry) clear(d *fsops.Dir, deadline time.Time, guards ...func(string) bool) error {
	fd, err := f.pin(d, deadline)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	return f.clearPinnedChecked(d, fd, deadline, func(name string) bool {
		for _, guard := range guards {
			if guard == nil || !guard(name) {
				return false
			}
		}
		return true
	})
}

// Caller holds the exclusive lock from pin until after unlink or restore.
func (f compilerEntry) clearPinnedChecked(d *fsops.Dir, fd int, deadline time.Time, stillAllowed func(string) bool) error {
	tmp := ".dustkeeper-" + rand.Text()
	var pinned unix.Stat_t
	if unix.Fstat(fd, &pinned) != nil || uint64(pinned.Ino) != f.id.Inode || fileDevice(pinned.Dev) != f.id.Device || pinned.Ctim.Nano() != f.token.CTimeNS {
		return errCompilerChanged
	}
	id, tok, blocked, err := d.StatEntryWithBlocked(f.name)
	if err != nil || blocked || !f.matches(id, tok) || time.Now().After(deadline) {
		return errCompilerChanged
	}
	if err := fsops.RenameNoReplace(d, f.name, d, tmp); err != nil {
		return errors.New("无法单独隔离文件，已停止")
	}
	restore := func() error {
		if err := fsops.RenameNoReplace(d, tmp, d, f.name); err != nil {
			return fmt.Errorf("原位置有变化，已停止。请核对保留的文件 %s", filepath.Join(d.Rel(), tmp))
		}
		return errCompilerChanged
	}
	if _, _, err := d.StatEntry(f.name); !errors.Is(err, os.ErrNotExist) {
		return restore()
	}
	id, tok, blocked, err = d.StatEntryWithBlocked(tmp)
	// A rename updates ctime. All other identity and change fields must match.
	isolatedCTime := tok.CTimeNS
	tok.CTimeNS = f.token.CTimeNS
	if err != nil || blocked || !f.matches(id, tok) || time.Now().After(deadline) {
		return restore()
	}
	// A policy or live-usage callback can take time. Re-bind the random
	// name to our descriptor after the callback and before unlink/restore.
	decision := stillAllowed != nil && stillAllowed(tmp)
	var current unix.Stat_t
	finalID, finalToken, blocked, err := d.StatEntryWithBlocked(tmp)
	if err != nil || blocked || unix.Fstat(fd, &current) != nil || current.Nlink != 1 || current.Dev != pinned.Dev || current.Ino != pinned.Ino ||
		!finalID.Equal(f.id) || finalID.Device != f.id.Device || current.Ctim.Nano() != finalToken.CTimeNS {
		return fmt.Errorf("隔离位置已变，已停止，未删除替换文件。请核对 %s", filepath.Join(d.Rel(), tmp))
	}
	finalToken.CTimeNS = f.token.CTimeNS
	if !decision || current.Ctim.Nano() != isolatedCTime || !f.matches(finalID, finalToken) || time.Now().After(deadline) {
		return restore()
	}
	if _, _, err := d.StatEntry(f.name); !errors.Is(err, os.ErrNotExist) {
		return restore()
	}
	if err := fsops.UnlinkAt(d, tmp); err != nil {
		return restore()
	}
	return nil
}

// A release always belongs to a pinned directory and an exact manifest.
// All providers verify the original name, then the isolated name. A slow
// provider must not be able to approve a different directory generation.
// committed remains true if a later directory check or a sync fails.
type removalPass struct {
	d        *fsops.Dir
	folder   compilerEntry
	deadline time.Time
	changed  error
}

func (a *removalPass) observed() (compilerEntry, bool) {
	id, tok, err := a.d.Stat()
	prior := a.folder
	if err != nil || id.Device != prior.id.Device || !id.Equal(prior.id) || tok.UID != prior.token.UID || tok.GID != prior.token.GID || tok.Mode != prior.token.Mode {
		return compilerEntry{}, false
	}
	prior.token = tok
	return prior, true
}

func (a *removalPass) remove(f compilerEntry, fd int, check func(compilerEntry, string) error) (bool, error) {
	verify := func(want compilerEntry, name string) error {
		if err := check(want, name); err != nil {
			return err
		}
		id, tok, err := a.d.Stat()
		if err != nil || !want.matches(id, tok) {
			return a.changed
		}
		return nil
	}
	if err := verify(a.folder, ""); err != nil {
		return false, err
	}
	var veto error
	afterPin := func(tmp string) bool {
		pinned, ok := a.observed()
		if !ok {
			return false
		}
		veto = verify(pinned, tmp)
		return veto == nil
	}
	var err error
	if fd < 0 {
		err = f.clear(a.d, a.deadline, afterPin)
	} else {
		err = f.clearPinnedChecked(a.d, fd, a.deadline, afterPin)
	}
	if errors.Is(err, errCompilerChanged) {
		if veto != nil {
			return false, veto
		}
		return false, a.changed
	}
	if err != nil {
		return false, err
	}
	current, ok := a.observed()
	if !ok {
		return true, a.changed
	}
	a.folder = current
	return true, nil
}

type manifestPolicy struct {
	changed error
	guard   func() error
	step    *careStep
	finish  func(*fsops.Dir) error
}

// Each parent is named relative to the same trusted root. Keep the exact
// original chain pinned through preflight, isolation, unlink and final audit.
func (dir *compilerDirectory) releaseListed(r *fsops.Root, parents []compilerEntry, deadline time.Time, p manifestPolicy) (int64, error) {
	entries := append(parents[:len(parents):len(parents)], dir.compilerEntry)
	chain := make([]*fsops.Dir, len(entries))
	for i, v := range entries {
		name := filepath.Dir(v.name)
		if name == "." {
			name = ""
		}
		d, err := r.OpenDir([]byte(name))
		if err != nil {
			return 0, p.changed
		}
		chain[i] = d
		defer d.Close()
	}
	d, err := r.OpenDir([]byte(dir.name))
	if err != nil {
		return 0, p.changed
	}
	defer d.Close()
	a := removalPass{d, dir.compilerEntry, deadline, p.changed}
	verify := func(folder compilerEntry, _ string) error {
		if err := p.guard(); err != nil {
			return err
		}
		entries[len(entries)-1] = folder
		for i, v := range entries {
			id, tok, blocked, err := chain[i].StatEntryWithBlocked(filepath.Base(v.name))
			if err != nil || blocked || !v.matches(id, tok) {
				return p.changed
			}
		}
		return nil
	}
	var n int64
	for _, f := range dir.files {
		committed, err := a.remove(f, -1, verify)
		if committed {
			n += f.bytes
			p.step.counted()
		}
		if err != nil {
			return n, err
		}
	}
	dir.token = a.folder.token
	return n, p.finish(d)
}

func (m *compilerManifest) clearDirectory(r *fsops.Root, dir compilerDirectory, deadline time.Time) (int64, error) {
	return m.clearSlice(r, dir, deadline, nil)
}
func (m *compilerManifest) clearSlice(r *fsops.Root, dir compilerDirectory, deadline time.Time, continuation *compilerDirectory) (int64, error) {
	if len(dir.files) == 0 {
		return 0, nil
	}
	// Hold the parent chain open and check every link back to the fixed
	// temporary base before each file. Only this directory's times may
	// advance as a consequence of our own renames and unlinks.
	parents := m.parents[:len(m.parents):len(m.parents)]
	if dir.name != m.dirs[0].name {
		parents = append(parents, m.dirs[0].compilerEntry)
	}
	guard := func() error {
		if !m.coupled {
			if err := m.step.before(); err != nil {
				return err
			}
		}
		if m.guardFile != nil {
			return m.guardFile()
		}
		return nil
	}
	finish := func(d *fsops.Dir) error {
		if continuation != nil {
			continuation.token = dir.token
			return nil
		}
		// Buckets must now be empty. Only the original bucket directories
		// may remain in the cache root, including buckets that began empty.
		var keep map[string]domain.FileIdentity
		if dir.name == m.dirs[0].name {
			keep = make(map[string]domain.FileIdentity, len(m.dirs)-1)
			for _, bucket := range m.dirs[1:] {
				keep[filepath.Base(bucket.name)] = bucket.id
			}
		}
		remaining, err := d.Readdir(len(keep) + 1)
		if err != nil && err != io.EOF || len(remaining) != len(keep) {
			return errCompilerChanged
		}
		for _, item := range remaining {
			id, _, blocked, err := d.StatEntryWithBlocked(item.Name())
			if err != nil || blocked || !keep[item.Name()].Equal(id) {
				return errCompilerChanged
			}
		}
		return nil
	}

	return dir.releaseListed(r, parents, deadline, manifestPolicy{errCompilerChanged, guard, m.step, finish})
}

// The caller holds the mutation lock, reloads protection and obtains the
// evidence from a fresh inventory. Count only successful individual unlinks.
func (e *Env) clearCompilerChoice(root string, hint ReviewEvidence, at, deadline time.Time, expected string) (int64, error) {
	return e.clearCompilerVerified(root, hint, at, deadline, expected, nil)
}

func (e *Env) clearCompilerVerified(root string, hint ReviewEvidence, at, deadline time.Time, expected string, check func() error) (int64, error) {
	m, err := e.reviewedCompiler(root, hint, at, deadline)
	if err != nil {
		return 0, err
	}
	if m.id != expected {
		return 0, errCompilerChanged
	}
	return e.finishCompiler(m, at, deadline, check)
}

func (e *Env) finishCompiler(m *compilerManifest, at, deadline time.Time, check func() error) (int64, error) {
	r, err := fsops.OpenRoot(m.base)
	if err != nil {
		return 0, errCompilerChanged
	}
	defer r.Close()
	deadline = minDeadline(deadline, releaseLifetime-e.Now().Sub(at))
	var cleared int64
	if err := m.preflight(r, deadline); err != nil {
		return 0, err
	}
	// The volume may have recovered during the open-file and lock probes.
	if check != nil {
		if err := check(); err != nil {
			return 0, err
		}
	}
	if e.step != nil {
		m.step = e.step
		for i := range m.dirs {
			dir := &m.dirs[i]
			m.step.total += len(dir.files)
			// Discard the regenerable lookup index before any module it
			// points to. An interrupted pass cannot leave stale index hits.
			for j, f := range dir.files {
				if f.name == "modules.idx" {
					dir.files[0], dir.files[j] = dir.files[j], dir.files[0]
					break
				}
			}
		}
		if m.coupled {
			m.guardFile = e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.ledgerPath()}, deadline, func() bool { return true })
		}
	}
	if m.coupled {
		return m.clearGo(r, deadline)
	}
	// Process the cache root last so its token stays valid for all buckets.
	for i := len(m.dirs) - 1; i >= 0; i-- {
		n, err := m.clearDirectory(r, m.dirs[i], deadline)
		cleared += n
		if err != nil {
			return cleared, err
		}
	}
	return cleared, nil
}
