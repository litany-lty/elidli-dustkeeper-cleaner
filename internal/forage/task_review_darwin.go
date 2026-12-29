package forage

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

type taskWalk struct {
	past           map[string]*Entry
	mediaRead      int64
	packageRead    int64
	focus          string
	g              goalScan
	ctx            context.Context
	out            *TaskReview
	idx            *taskIndex
	guard          func() error
	err            error
	reserved, seen map[uint64]bool
	scratch        bool
	buffers        [][]byte
	areas          []*taskDir
	byBase         map[string][]*taskThread
	wanted         map[string]bool
	found          map[string]taskProof
}
type taskDir struct {
	study workSketch
	TaskArea
	bucket    volumeBucket
	base, key string
	born      int64
	stamp     string
	master    *goalFile
	outputKey string
}
type taskProof struct {
	base, rel string
	created   int64
}

func inspectTasks(ctx context.Context, env *Env, budget time.Duration, video, packages, tracks bool) (*TaskReview, error) {
	return scanWithStudy(ctx, env, budget, video, packages, tracks, "", nil)
}
func scanWithStudy(ctx context.Context, env *Env, budget time.Duration, video, packages, tracks bool, focus string, use func(*taskWalk, *taskDir) error) (*TaskReview, error) {
	path := filepath.Join(env.DataDir, taskIndexName)
	source, err := env.inventory(ctx, time.Now().Add(budget), inventoryScope{watch: []string{path}, finalCheck: 5 * time.Second})
	if err != nil {
		return nil, err
	}
	e, now, guard := source.e, source.now, source.guard
	idx, err := readTaskIndex(path, now)
	if err != nil {
		return nil, err
	}
	out := &TaskReview{TracksChecked: tracks, Packages: packages, VideoMetadata: video, ReadOnly: true, ScannedAt: now, IndexAt: idx.At, Threads: len(idx.Threads), Stale: idx.At > 0 && now-idx.At > 7*86400, Rows: []TaskArea{}}
	w := taskWalk{focus: focus, ctx: ctx, idx: idx, out: out, guard: guard, seen: source.seen, reserved: source.reserved, g: source.evidence(), byBase: map[string][]*taskThread{}, wanted: map[string]bool{}, found: map[string]taskProof{}}
	if records, err := loadLedger(e); err == nil {
		w.past = map[string]*Entry{}
		for i := range records.Entries {
			x := &records.Entries[i]
			if x.Kind == kindWorkDish && x.Dish != nil && x.Dish.Scope != "" {
				w.past[x.Dish.Scope] = x
			}
		}
	}
	batch := 0
	for j := range idx.Threads {
		t := &idx.Threads[j]
		w.byBase[t.Base] = append(w.byBase[t.Base], t)
		for n := range t.Events {
			r := &t.Events[n]
			batch++
			r.batch = batch
			if r.State == "delivery" && len(r.Work) > 0 {
				for _, k := range r.Outputs {
					w.wanted[k] = true
				}
			}
		}
	}
	docs := e.rel("Documents")
	if !w.folder(docs) {
		return nil, errors.New("文稿目录受保护、正在同步或不可读，未核对任务")
	}
	e.inspectionProgress("taskWalk", 0, 0)
	before := w.marks()
	first := w.g.trackOpened(e.Home)
	w.projects(e.rel(chatWork), 1)
	w.projects(e.rel(codexWork), 2)
	if !w.stop() {
		w.g.visitLocalProjects(func(project string) {
			if originSafe(filepath.Base(project)) && originChild(filepath.Base(project)) {
				w.project(project)
			}
		})
	}
	var labs map[string]*taskDir
	if focus == "" {
		w.discoverWorkOrigins()
		labs = w.labs()
	}
	out.ActivityKnown = first && !w.stop() && w.g.trackOpened(e.Home)
	after := w.marks()
	if focus == "" {
		w.finishLabs(labs, before, after)
	}
	if w.g.plan.Limited || w.stop() {
		out.Limited = true
	}
	if w.err != nil {
		return nil, w.err
	}
	if err = ctx.Err(); err != nil {
		return nil, err
	}
	for k, p := range w.found {
		if w.stop() || !w.checkProof(k, p) {
			delete(w.found, k)
		}
	}
	mixed := map[int]bool{}
	for _, a := range w.areas {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		full := a.bucket.path
		var s unix.Stat_t
		if !plainPath(full, false) || unix.Lstat(full, &s) != nil || taskStamp(&s) != a.stamp {
			a.Partial = true
			a.Updated = true
		}
		a.Open = w.g.workBusy[pathKey(full)]
		if _, real := e.Sys.(realSystem); !real && out.ActivityKnown {
			busy, known := e.Sys.Open(full, true)
			a.Open = a.Open || busy
			a.Partial = a.Partial || !known
			a.Updated = a.Updated || !known
		}
		w.associate(a, before, after)
		if a.Batch > 0 && (a.Open || a.Paused || a.Stopped || a.Continued || a.Updated) {
			mixed[a.Batch] = true
		}
		out.Rows = append(out.Rows, a.TaskArea)
	}
	// Do not split a turn into "done" and "still in use" by accident.
	w.checkSharedOutputs()
	for j := range out.Rows {
		a := &out.Rows[j]
		if mixed[a.Batch] && a.ReviewFirst {
			a.SiblingActive = true
			a.ReviewFirst = false
			a.State = "verify"
		}
	}
	for j, a := range w.areas {
		a.TaskArea = out.Rows[j]
		w.assessArea(a)
		out.Rows[j] = a.TaskArea
	}
	if use != nil {
		if focus == "" || len(w.areas) != 1 || w.stop() || guard() != nil {
			return nil, errDish
		}
		if err := use(&w, w.areas[0]); err != nil {
			return nil, err
		}
	}
	if video && !w.stop() && out.ActivityKnown {
		if err = w.videoExamples(); err != nil {
			return nil, err
		}
	}
	if err = guard(); err != nil {
		return nil, err
	}
	if out.Limited || !out.ActivityKnown || out.Stale {
		for _, row := range out.Rows {
			if row.Study != nil && row.Study.Ref != "" {
				row.Study.Ref = ""
				row.Study.Modes = nil
				row.Study.Guard = "扫描未完整结束，保留原位"
			}
		}
		for i := range out.Rows {
			if out.Rows[i].ReviewFirst {
				out.Rows[i].ReviewFirst = false
				out.Rows[i].State = "verify"
				out.Rows[i].Comparison = nil
			}
		}
	}
	sort.Slice(out.Rows, func(i, j int) bool {
		a, b := out.Rows[i], out.Rows[j]
		return largerFirst(a.Exclusive, b.Exclusive, a.Folder, b.Folder)
	})
	if focus == "" && use == nil {
		out.PossibleTrials = coachTrials(out)
		out.Focuses = workFocuses(out)
	}
	return out, nil
}

func (w *taskWalk) stop() bool {
	if w.err != nil || w.ctx.Err() != nil || w.out.Visited >= 2000000 || time.Now().After(w.g.deadline) {
		w.out.Limited = true
		return true
	}
	return false
}
func (w *taskWalk) folder(p string) bool {
	return !protectedBy(w.g.e.userAvoid, p, false) && plainPath(p, false) && w.g.e.eligibleFolder(p, w.g.dev)
}
func taskName(name string) bool {
	low := strings.ToLower(name)
	return volumeName(name) && !strings.HasPrefix(name, ".") && !strings.Contains(name, "\\") && !volumeIgnore(name) && low != "antigravity" && low != "private" && low != "sessions" && !strings.HasPrefix(low, "application-local.") && !strings.HasSuffix(low, ".icloud")
}
func (w *taskWalk) projects(root string, depth int) {
	if w.stop() {
		return
	}
	if _, e := os.Lstat(root); os.IsNotExist(e) {
		return
	}
	if !w.folder(root) {
		w.skip(nil)
		return
	}
	dir, err := (directoryScope{dev: w.g.dev, forbidMode: 0022}).read(root, nil, 0)
	if err != nil {
		w.skip(nil)
		return
	}
	defer dir.Close()
	for n := range dir.entries(256, w.stop) {
		w.out.Visited++
		if w.stop() {
			return
		}
		if !taskName(n) || !goalComponent(n) || depth == 2 && !visibleForReview(n, true, true) {
			continue
		}
		p := filepath.Join(root, n)
		if depth == 2 {
			w.projects(p, 1)
		} else {
			w.project(p)
		}
	}
	if dir.err != nil {
		w.skip(nil)
	}
}
func (w *taskWalk) project(project string) {
	if w.stop() || !w.folder(project) {
		return
	}
	work := filepath.Join(project, "work")
	if !w.folder(work) {
		return
	}
	rel := strings.TrimPrefix(project, w.g.e.Home+"/")
	base := w.idx.token("base", rel)
	nBefore := len(w.areas)
	w.walk(work, base, nil, false, 0, 0)
	if w.focus != "" && nBefore == len(w.areas) {
		return
	}
	if len(w.byBase[base]) == 0 || w.stop() {
		return
	}
	outputs := filepath.Join(project, "outputs")
	if w.folder(outputs) {
		w.walk(outputs, base, nil, true, 0, 0)
	}
}
func (w *taskWalk) skip(a *taskDir) {
	w.out.Skipped++
	if a != nil {
		a.Partial = true
	}
}

// Query metadata, including APFS private allocation, without opening any
// work file or reading the contents of a deliverable. A partial count never
// gets the quiet rank. Directory reads themselves must not count as reuse.
func (w *taskWalk) walk(path, base string, a *taskDir, output bool, level int, ino uint64) {
	if w.stop() || level > 22 || len(path) > 2600 || level > 0 && !w.folder(path) {
		w.skip(a)
		return
	}
	dir, err := (directoryScope{dev: w.g.dev, reserved: w.reserved, seen: w.seen, forbidMode: 0022}).open(path, ino)
	if err != nil {
		w.skip(a)
		return
	}
	defer unix.Close(dir.fd)
	st := dir.st
	if a != nil {
		if level == 1 {
			a.born = st.Btim.Sec
			a.stamp = taskStamp(&st)
		}
		if min(st.Btim.Sec, st.Mtim.Sec, st.Ctim.Sec) <= 0 {
			a.Partial = true
		}
		a.Changed = max(a.Changed, st.Btim.Sec, st.Mtim.Sec, st.Ctim.Sec)
	}
	for len(w.buffers) <= level {
		w.buffers = append(w.buffers, make([]byte, 64<<10))
	}
	check := protectedBy(w.g.e.userAvoid, path, true)
	for v, ok := range dir.records(w.buffers[level], w.stop) {
		w.out.Visited++
		if w.out.Visited%10000 == 0 {
			stage := "taskWalk"
			if w.scratch {
				stage = "taskLab"
			}
			w.g.e.inspectionProgress(stage, w.out.Visited, 0)
			w.err = w.guard()
		}
		if w.stop() {
			return
		}
		if !ok || v.dev != w.g.dev || v.flags&0x40000000 != 0 || v.uid != uint32(os.Getuid()) || w.reserved[v.inode] || !taskName(v.name) || check && protectedBy(w.g.e.userAvoid, path+"/"+v.name, false) {
			if ok && !w.scratch && a != nil && !output && v.dev == w.g.dev && v.uid == uint32(os.Getuid()) && !w.reserved[v.inode] && taskName(v.name) && v.kind == vmRegular && v.flags == 0 && v.links == 1 && v.certain && v.private > 0 && strings.EqualFold(filepath.Ext(v.name), ".mp4") && !w.excludeArea(a.bucket.path) && slices.Contains(w.g.e.trackReserve, pathKey(path+"/"+v.name)) {
				// Count pinned MP4 allocation, never read its content, offer it
				// or confuse an earlier exclusion with newly recovered space.
				a.study.Anchors += v.private
				a.study.notTrial = true
				a.study.watch = true
				a.Files++
				a.Exclusive += v.private
				a.Media += v.private
				a.Written = max(a.Written, v.mod)
				a.Changed = max(a.Changed, v.birth, v.change, v.mod)
				continue
			}
			if !ok || v.name != ".DS_Store" || v.kind != vmRegular {
				w.skip(a)
			}
			continue
		}
		switch v.kind {
		case vmDirectory:
			full := path + "/" + v.name
			if !visibleForReview(v.name, false, true) {
				w.skip(a)
				continue
			}
			if a == nil && !output {
				if len(w.areas) >= 2048 {
					w.out.Limited = true
					w.skip(nil)
					continue
				}
				if !goalComponent(v.name) || !w.folder(full) || w.excludeArea(full) {
					w.skip(nil)
					continue
				}
				sub := &taskDir{base: base, key: w.idx.token("area", strings.TrimPrefix(full, w.g.e.Home+"/"))}
				sub.Folder = strings.TrimPrefix(full, w.g.e.rel("Documents")+"/")
				if w.focus != "" {
					if regionKey(sub.Folder) != w.focus {
						continue
					}
					sub.study.parts = make([]dishPart, 0, 4)
				}
				sub.bucket.path = full
				sub.bucket.Kind = "work"
				w.walk(full, base, sub, false, level+1, v.inode)
				if sub.Files > 0 {
					w.areas = append(w.areas, sub)
				}
			} else {
				w.walk(full, base, a, output, level+1, v.inode)
			}
		case vmRegular:
			if v.links != 1 {
				w.skip(a)
				continue
			}
			if output {
				w.noteProof(dir.fd, path, base, v)
				continue
			}
			if a == nil {
				w.out.Loose += v.private
				continue
			}
			// The validated common attributes include the birth timespec.
			// Reuse it for the pause identity without a syscall per file.
			w.account(a, path, v)
		default:
			w.skip(a)
		}
	}
	if !dir.current() {
		if a != nil {
			a.Updated = true
		}
		w.skip(a)
	}
}
func (w *taskWalk) account(a *taskDir, path string, v volumeEntry) {
	a.Files++
	a.Changed = max(a.Changed, v.change, v.mod, v.birth)
	a.Access = max(a.Access, v.access)
	a.Written = max(a.Written, v.mod)
	if min(v.change, v.mod, v.birth, v.access) <= 0 || !v.certain && v.alloc > 0 {
		a.Partial = true
	}
	if !a.Paused && len(w.g.pauses) > 0 {
		var f goalFile
		f.stat.Dev = v.dev
		f.stat.Ino = v.inode
		f.stat.Btim = unix.Timespec{Sec: v.birth, Nsec: v.generation.birth}
		if !v.generation.valid() {
			a.Partial = true
		} else if w.g.pauses[pauseKey(&f)] > 0 {
			a.Paused = true
		}
	}
	a.Exclusive += v.private
	role := volumeRole(&a.bucket, path, v.name)
	if !w.scratch {
		a.study.note(a, path, role, v)
	}
	if v.private == 0 {
		return
	}
	switch role {
	case "frames":
		a.Frames += v.private
	case "media", "raw":
		// These are descriptive subgroups of Media, not disposable bytes.
		a.Media += v.private
		switch taskMediaRole(strings.TrimPrefix(path, a.bucket.path) + "/" + v.name) {
		case "master":
			a.Masters += v.private
			if !w.scratch && w.out.VideoMetadata && strings.EqualFold(filepath.Ext(v.name), ".mp4") && (a.master == nil || v.logical > a.master.stat.Size) {
				p := filepath.Join(path, v.name)
				var s unix.Stat_t
				if unix.Lstat(p, &s) == nil && s.Ino == v.inode && s.Size == v.logical && goalRegularFloor(s, w.g.dev, w.out.ScannedAt*1e9, 1) {
					a.master = &goalFile{path: p, stat: s}
				}
			}
		case "trial":
			a.Trials += v.private
		}
	case "compiled", "log":
		a.Derived += v.private
	case "source", "original", "scene", "geometry", "array", "code", "document", "web", "database", "model":
		a.Sources += v.private
	}
}

// Origin and quality indicators override preview words in a mixed name.
func taskMediaRole(path string) string {
	text := strings.ToLower(path)
	if containsAny(text, "master", "unwatermark", "no-watermark", "no_watermark", "nowatermark", "clean", "original", "lossless", "delivery", "final", "approved", "uncompressed", "prores", "picturelock", "highres", "4k", "8k", "uhd", "母版", "母带", "原版", "无字", "无水印", "净版", "无损", "原片", "干净版", "交付", "终版", "定稿", "成片", "正片", "保留", "存档") {
		return "master"
	}
	if containsAny(text, "preview", "draft", "proxy", "playblast", "animatic", "roughcut", "lowres", "test_render", "testrender", "previewrender", "预览", "试渲", "试录", "预演", "草稿", "粗剪", "小样", "试片", "低清", "低分辨率", "样片", "试拍") {
		return "trial"
	}
	return ""
}

func (w *taskWalk) noteProof(fd int, path, base string, v volumeEntry) {
	if v.logical == 0 || v.birth <= 0 || v.mod <= 0 || len(w.wanted) == 0 {
		return
	}
	var s unix.Stat_t
	if unix.Fstatat(fd, v.name, &s, unix.AT_SYMLINK_NOFOLLOW) != nil || s.Ino != v.inode || s.Dev != v.dev || s.Nlink != 1 || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Size != v.logical {
		return
	}
	rel := strings.TrimPrefix(path+"/"+v.name, w.g.e.Home+"/")
	k := w.idx.fileToken(rel, &s)
	if w.wanted[k] {
		w.found[k] = taskProof{base, rel, max(s.Btim.Sec, s.Mtim.Sec)}
	}
}
func (w *taskWalk) checkProof(k string, p taskProof) bool {
	path := w.g.e.rel(p.rel)
	var s unix.Stat_t
	return plainPath(path, false) && unix.Lstat(path, &s) == nil && s.Dev == w.g.dev && s.Mode&unix.S_IFMT == unix.S_IFREG && s.Uid == uint32(os.Getuid()) && s.Nlink == 1 && s.Flags&0x40000000 == 0 && w.idx.fileToken(p.rel, &s) == k
}

// After a successful stream recovery proof, both movie and missing raw
// path are protected. Do not let their exclusion hide other project files.
func (w *taskWalk) excludeArea(full string) bool {
	e := w.g.e
	if !protectedBy(e.userAvoid, full, true) {
		return false
	}
	tracks := map[string]int{}
	for _, q := range e.trackReserve {
		tracks[q]++
	}
	for _, q := range e.userAvoid {
		if overlaps(q, full) {
			if tracks[q] == 0 || contains(q, full) {
				return true
			}
			tracks[q]--
		}
	}
	return false
}
