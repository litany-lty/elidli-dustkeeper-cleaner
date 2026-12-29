package forage

import (
	"context"
	"dustkeeper/internal/assess"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

func workStamp(ids []string, kind string, now time.Time) (int64, bool) {
	stamp, batch := (selectionFormat{"W1", workMaxSelections, 99, 5, workLifetime}).parse(ids, now)
	for _, p := range batch {
		if p[2] != kind || !selectionBytes(p[3], 12) || p[3] != batch[0][3] {
			return 0, false
		}
	}
	return stamp, batch != nil
}

func clearWork(ctx context.Context, env *Env, kind string, ids []string, target int64, budget time.Duration, readFree func(string) (int64, error)) (*WorkReceipt, error) {
	stamp, ok := workStamp(ids, kind, env.Now())
	if !ok || target <= 0 || budget <= 0 {
		return nil, errWorkInput
	}

	plan := manualSelection{kind, stamp, workLifetime, 64 << 20, errWorkChanged, (*workRun).workSelection}
	return plan.execute(ctx, env, ids, target, budget, readFree)
}

func (r *workRun) workSelection(ids []string) ([]*verifiedWork, error) {
	r.nonce = strings.Split(ids[0], ".")[3]
	if r.inspect() != nil {
		return nil, errWorkChanged
	}
	byID := map[string]*verifiedWork{}
	for _, v := range r.groups {
		if byID[v.ID] != nil {
			return nil, errWorkChanged
		}
		byID[v.ID] = v
	}
	var selected []*verifiedWork
	for _, id := range ids {
		v := byID[id]
		if v == nil || v.Kind != r.only {
			return nil, errors.New("选中内容已变化或有任务恢复，整批未动。请重新核实。")
		}
		selected = append(selected, v)
	}
	return selected, nil
}

// A manual operation is bound to a local proof provider, never to paths.
// Rebuild the frozen selection under lock, prove the complete manifest,
// then recheck before every irreversible step, including after isolation.
type manualSelection struct {
	kind     string
	stamp    int64
	lifetime time.Duration
	reserve  int64
	changed  error
	resolve  func(*workRun, []string) ([]*verifiedWork, error)
}

func (a manualSelection) execute(ctx context.Context, env *Env, ids []string, target int64, budget time.Duration, readFree func(string) (int64, error)) (*WorkReceipt, error) {
	e := *env
	before, err := readFree(e.Home)
	if err != nil {
		if a.kind == "render" {
			return nil, err
		}
		return nil, a.changed
	}
	out := &WorkReceipt{Kind: a.kind, Before: before, Target: target, Completed: []string{}}
	finish := func(reason string) (*WorkReceipt, error) {
		out.Remaining = len(ids) - len(out.Completed)
		out.Reason = reason
		if n, err := readFree(e.Home); err == nil {
			out.After = &n
		} else {
			out.Reason += " 未能复测可用空间。"
		}
		if out.Files > 0 && e.operationID != "" {
			fields := map[string]any{"files": out.Files, "exclusive_bytes": out.Deleted, "remaining": out.Remaining}
			if a.kind == "render" {
				fields["completed"] = len(out.Completed)
				appendLog(&e, "manual_render_trim", fields)
			} else {
				fields["category"], fields["groups"] = a.kind, len(out.Completed)
				appendLog(&e, "goal_work", fields)
			}
		}
		return out, nil
	}
	if before >= target {
		return finish("开始时已达标，没有处理文件。")
	}
	if before < a.reserve {
		return finish("可用空间不足 64 MiB，先保留系统写入空间。")
	}
	if ctx.Err() != nil {
		return finish("已停止。")
	}
	unlock, err := e.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if goalInterrupted(&e) {
		return finish(goalPending)
	}
	r, err := newWorkRun(ctx, &e, budget, a.stamp, a.kind)
	if err != nil {
		return finish(a.changed.Error())
	}
	defer r.root.Close()
	groups, err := a.resolve(r, ids)
	if err != nil {
		if a.kind == "render" && !errors.Is(err, errRenderChanged) {
			return nil, err
		}
		return finish(err.Error())
	}
	if len(groups) != len(ids) {
		return finish(a.changed.Error())
	}
	var pre compilerManifest
	total := 0
	for i, group := range groups {
		if group.ID != ids[i] || group.Kind != a.kind || len(group.pieces) == 0 || !group.stable() {
			return finish(a.changed.Error())
		}
		for _, p := range group.pieces {
			if len(pre.dirs) == 0 || pre.dirs[len(pre.dirs)-1].compilerEntry != p.folder {
				pre.dirs = append(pre.dirs, compilerDirectory{compilerEntry: p.folder})
			}
			d := &pre.dirs[len(pre.dirs)-1]
			d.files = append(d.files, p.compilerEntry)
			total++
		}
	}
	if pre.preflight(r.root, r.until) != nil || r.guard() != nil {
		return finish("有文件已变动或被锁定，已取消整批。")
	}
	check := e.capacity(ctx, target, a.reserve, readFree, func() error {
		t := e.Now().Unix()
		if t < a.stamp || t-a.stamp >= int64(a.lifetime/time.Second) || r.stop() || r.guard() != nil || goalInterrupted(&e) {
			return a.changed
		}
		return nil
	})
	// Independently selected siblings share one directory token. Only
	// our own confirmed unlinks may advance it within this operation.
	dirs := map[string]compilerEntry{}
	for _, v := range groups {
		if err := check(); err != nil {
			return finish(err.Error())
		}
		if !r.handles() || !r.idle(v.scope) || !v.stable() || !r.passive(v) {
			return finish(a.changed.Error())
		}
		if err := r.releaseWork(v, dirs, check, out, total); err != nil {
			return finish(err.Error())
		}
		out.Completed = append(out.Completed, v.ID)
	}
	if a.kind == "render" {
		e.inspectionProgress("renderTrim", out.Files, total)
		return finish("")
	}
	return finish("已处理所选内容，未追加其他项目。")
}

// The normal snapshot includes our own descriptors. Ignore only this
// PID during an irreversible operation, keeping all other visible holders.
func (r *workRun) freshlyIdle(v *verifiedWork) bool {
	if !r.idle(v.scope) || !r.passive(v) {
		return false
	}
	if _, real := r.e.Sys.(realSystem); !real {
		return true
	}
	ctx, cancel := context.WithDeadline(r.ctx, r.until)
	defer cancel()
	run := visibleHandlesUnder(r.e.Home)
	obs := assess.ProbeOpenFiles(ctx, r.e.Home, func(c context.Context, name string, args ...string) ([]byte, error) {
		return run(c, name, append(args, "-a", "-p", "^"+strconv.Itoa(os.Getpid()))...)
	})
	if obs.Coverage != "visible_processes_only" || r.stop() {
		return false
	}
	for p := range obs.Paths {
		if contains(pathKey(v.scope), pathKey(p)) {
			r.open[pathKey(v.scope)] = true
			return false
		}
	}
	return true
}

func closeWorkPins(fds []int) {
	for _, fd := range fds {
		if fd >= 0 {
			unix.Close(fd)
		}
	}
}

// Keep both the crate session lock and Cargo's build lock held, including
// through the final rename. No locks are created and no process is stopped.
func (r *workRun) releaseWork(v *verifiedWork, dirs map[string]compilerEntry, check func() error, out *WorkReceipt, total int) error {
	g := r.evidence()
	var locks []int
	var inos []uint64
	defer func() { closeWorkPins(locks) }()
	for _, path := range v.locks {
		s := v.anchors[path]
		fd, err := unix.Open(path, goalRead, 0)
		if err != nil {
			return errWorkChanged
		}
		locks = append(locks, fd)
		inos = append(inos, s.Ino)
		var st unix.Stat_t
		// Darwin uses a shared lock space. F_GETLK must precede the
		// exclusive flock, otherwise we detect our own lock as a conflict.
		lk := unix.Flock_t{Type: unix.F_WRLCK, Whence: 0}
		if unix.Fstat(fd, &st) != nil || !goalSame(s, st) || s.Ctim != st.Ctim || unix.FcntlFlock(uintptr(fd), unix.F_GETLK, &lk) != nil || lk.Type != unix.F_UNLCK || unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB) != nil {
			return errWorkChanged
		}
	}
	if len(locks) > 0 {
		if ok, known := g.onlyUs(v.locks, inos); !ok || !known {
			return errWorkChanged
		}
	}
	for start := 0; start < len(v.pieces); {
		end := start + 1
		for end < len(v.pieces) && end-start < 32 && v.pieces[end].folder.name == v.pieces[start].folder.name {
			end++
		}
		if err := check(); err != nil {
			return err
		}
		if s := v.shot; s != nil {
			i := s.index
			w := s.evidence[0]
			if !i.g.handles() || !i.idle(s.area) || !i.g.e.goalAncestors(&goalFile{path: w.path, stat: w.stat}) {
				return errRenderChanged
			}
		}
		if !v.stable() || !r.passive(v) {
			return errWorkChanged
		}
		if err := r.releasePieces(&g, v, v.pieces[start:end], dirs, check, out, total, locks...); err != nil {
			return err
		}
		start = end
	}
	return nil
}

func (r *workRun) releasePieces(g *goalScan, v *verifiedWork, parts []workPiece, dirs map[string]compilerEntry, check func() error, out *WorkReceipt, total int, locks ...int) error {
	folder := parts[0].folder
	if prev, ok := dirs[folder.name]; ok {
		if !prev.id.Equal(folder.id) {
			return errWorkChanged
		}
		folder = prev
	}
	d, err := r.root.OpenDir([]byte(folder.name))
	if err != nil {
		return errWorkChanged
	}
	defer d.Close()
	pass := removalPass{d, folder, r.until, errWorkChanged}
	parent := filepath.Dir(parts[0].path)
	live := func() bool {
		id, t, err := d.Stat()
		return err == nil && pass.folder.matches(id, t) && goalSameDir(d.DirFD(), parent) && r.directory(parent)
	}
	if !live() {
		return errWorkChanged
	}
	var paths []string
	var inos []uint64
	var pins []int
	defer func() { closeWorkPins(pins) }()
	for _, p := range parts {
		fd, err := p.pin(d, r.until)
		if err != nil {
			return errWorkChanged
		}
		pins = append(pins, fd)
		paths = append(paths, p.path)
		inos = append(inos, p.stat.Ino)
	}
	if ok, known := g.onlyUs(paths, inos); !ok || !known {
		return errWorkChanged
	}
	if v.Kind == "stream" && (len(locks) != 1 || len(pins) != 1 || !r.pinTrack(v, pins[0], locks[0])) {
		return errWorkChanged
	}
	for n, p := range parts {
		if err := check(); err != nil {
			return err
		}
		fd := pins[n]
		if v.Kind == "packed" && !r.saveObject(v, p, fd, locks) {
			return errWorkChanged
		}
		valid := func() bool {
			var s unix.Stat_t
			attr, ok := goalAttributes(fd, p.stat.Ino)
			_, plain := goalProvenance(fd)
			return ok && plain && attr.private == p.bytes && !attr.shared && unix.Fstat(fd, &s) == nil && goalSame(p.stat, s) && (v.shot != nil || s.Atim == p.stat.Atim)
		}
		if !live() || !valid() || !goalLive(p.path, p.stat, true) || !webSame(d, p.compilerEntry) || !v.stable() || !r.idle(v.scope) {
			return errWorkChanged
		}
		committed, err := pass.remove(p.compilerEntry, fd, func(_ compilerEntry, tmp string) error {
			if tmp == "" {
				return nil
			}
			if v.shot == nil {
				if !r.freshlyIdle(v) || !r.quietTrack(v) {
					return errWorkChanged
				}
				if ok, known := g.onlyUs([]string{filepath.Join(parent, tmp)}, []uint64{p.stat.Ino}); !ok || !known || !r.pinnedObject(v, p, fd) {
					return errWorkChanged
				}
			}
			if err := check(); err != nil {
				return err
			}
			if !valid() || !v.stable() || !goalSameDir(d.DirFD(), parent) {
				return errWorkChanged
			}
			if s := v.shot; s != nil {
				if !s.index.idle(s.area) {
					return errRenderChanged
				}
			} else if !r.directory(parent) || v.Kind == "stream" && (!r.saved(v.track, false) || !v.stable()) {
				return errWorkChanged
			}
			return nil
		})
		if committed {
			out.Files++
			out.Deleted += p.bytes
			// Close promptly so the next free-space probe sees reclaimed blocks.
			unix.Close(fd)
			pins[n] = -1
		}
		if err != nil {
			return err
		}
		dirs[folder.name] = pass.folder
		if v.shot == nil {
			r.e.inspectionProgress("workClear", out.Files, total)
		} else if out.Files%16 == 0 {
			r.e.inspectionProgress("renderTrim", out.Files, total)
		}
	}
	if fsops.DurableDir(d) != nil {
		return errors.New("目录同步未能确认，已停止。")
	}
	return nil
}
