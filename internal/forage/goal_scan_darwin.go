package forage

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"iter"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/assess"
	"golang.org/x/sys/unix"
)

const goalHoldOnly = "仅核实副本"

type goalScan struct {
	photo *imageSlot // only set by the separately confirmed image route
	// Only for a read-only follow-up to a full-volume comparison.
	// The usual goal scan has no selector and always walks its full scope.
	streamOnly            bool // metadata pass for exact remux candidates; never a sharing scan
	reviewPaths           map[string]bool
	reviewCanceled        func() bool
	e                     *Env
	plan                  *GoalPlan
	dev                   int32
	deadline              time.Time
	cutoff                int64
	files                 []*goalFile
	blocked               map[string]bool
	workBusy              map[string]bool
	taskHold              map[string]string
	references            map[string]bool
	pauses                goalPauses
	pausesChanged         bool
	pairVeto, pairChanges goalPairVeto
	reportedBusy          map[string]bool
	buf                   []byte
}

func (g *goalScan) stopped() bool {
	switch {
	case g.reviewCanceled != nil && g.reviewCanceled():
		return true
	case g.plan.Visited >= goalMaxVisits:
		g.plan.limitOnce("visit_limit", "已查看 60 万个目录项，可选更小的文件夹继续查。")
	case time.Now().After(g.deadline):
		g.plan.limitOnce("time_limit", "本轮检查时间已到，可选更小的文件夹继续查。")
	case g.plan.Read >= goalMaxRead:
		g.plan.limitOnce("read_limit", "本轮已读取 192 GiB，剩余文件未比对。")
	case len(g.files) >= 90000:
		g.plan.limitOnce("file_limit", "待比对文件已达 9 万份，其余文件未检查。")
	default:
		return false
	}
	return true
}

// Keep the read-only map and foreground scan on exactly the same
// minimum. Lowering the floor never bypasses manualCopy or waitReason.
func goalFloor(ext string) int64 {
	if creativeExt(ext) || ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".wav" {
		return 512 << 10
	}
	return goalMinSize
}

// Workspace discovery and an explicitly picked folder share observations.
// The caller owns the result collection. A picked folder never appends to
// the project list from which sharing tickets are issued.
type workspacePass struct {
	want     *unix.Stat_t
	selected bool
	stopped  func() bool
	notice   func(string)
	discard  func()
}

type workspaceEntry struct {
	dir        *localDirectory
	name, path string
	stat       unix.Stat_t
}

func (g *goalScan) workspace(dir string, depth int, pass workspacePass) iter.Seq[workspaceEntry] {
	return func(yield func(workspaceEntry) bool) {
		p := g.plan
		if pass.stopped() {
			return
		}
		if protectedBy(g.e.userAvoid, dir, false) {
			p.noteScope("protected", "已跳过你保护或曾决定保留的项目。", 1)
			return
		}
		if depth > 11 {
			p.limit("depth_limit", "子目录超过 11 层，可从更深一层单独查。", 1)
			return
		}
		if !g.e.eligibleFolder(dir, g.dev) {
			if _, err := os.Lstat(dir); pass.selected || !os.IsNotExist(err) {
				p.noteScope("directory_guard", "已跳过版本库、受保护或无法确认在本机的目录。", 1)
			}
			return
		}
		changed := func() {
			pass.discard()
			p.limit("directory_changed", "检查时目录有变化，已略过其中的文件。", 1)
		}
		d, err := (directoryScope{dev: g.dev, forbidMode: 0022}).read(dir, pass.want, 0)
		if err == unix.ESTALE {
			changed()
			return
		}
		if err != nil {
			p.limit("directory_access", "部分目录无法打开或读取，已跳过。", 1)
			return
		}
		defer d.Close()
		batch := 512
		if pass.selected {
			batch = 256
		}
		for name := range d.entries(batch, pass.stopped) {
			if pass.stopped() {
				break
			}
			p.Visited++
			if p.Visited%10000 == 0 {
				g.e.inspectionProgress("goalWalk", p.Visited, 0)
			}
			if pass.notice != nil {
				pass.notice(name)
			}
			if !goalComponent(name) || pass.selected && !plainComponent(name) {
				if pass.selected {
					p.noteScope("excluded", "已略过隐藏项、素材原件或不适合比对的项目。", 1)
				}
				continue
			}
			path := filepath.Join(dir, name)
			if pass.selected && protectedBy(g.e.userAvoid, path, false) {
				p.noteScope("protected", "已跳过你保护或曾决定保留的项目。", 1)
				continue
			}
			st, err := d.member(name)
			if err != nil && err != errExcludedDirectory {
				p.limit("item_access", "读取时有项目已变化或无法取得文件信息。", 1)
				continue
			}
			if err != nil || pass.selected && (st.Mode&unix.S_IFMT == unix.S_IFLNK || g.e.goalReserved(st)) {
				if pass.selected {
					p.noteScope("not_local", "已略过链接、保留项、非本人文件或无法确认在本机的项目。", 1)
				}
				continue
			}
			if !yield(workspaceEntry{d, name, path, st}) {
				return
			}
		}
		if d.err == unix.ESTALE {
			changed()
		} else if d.err != nil && d.err != unix.ECANCELED {
			p.limit("directory_access", "部分目录无法打开或读取，已跳过。", 1)
		}
	}
}

func (g *goalScan) walk(dir, project string, levels, depth int, output, codex bool, want *unix.Stat_t) {
	start := len(g.files)
	pass := workspacePass{want: want, stopped: g.stopped, discard: func() { g.files = g.files[:start] }}
	if levels < 0 && !output {
		pass.notice = func(name string) {
			if projectMarker(name) {
				g.noteTask(project, filepath.Join(dir, name), "project")
			}
		}
	}
	for item := range g.workspace(dir, depth, pass) {
		name, path, s := item.name, item.path, item.stat
		if levels < 0 && s.Mode&unix.S_IFMT == unix.S_IFLNK {
			if !protectedBy(g.e.userAvoid, path, true) && !g.noteLink(item.dir.fd, dir, name, s) && !output {
				g.noteTask(project, path, "updated")
			}
			continue
		}
		if s.Mode&unix.S_IFMT == unix.S_IFDIR {
			switch {
			case levels > 0:
				if codex && levels == 2 && !visibleForReview(name, true, true) {
					continue
				}
				g.walk(path, path, levels-1, 0, false, codex, &s)
			case levels == 0:
				if name == "work" || name == "outputs" {
					g.walk(path, project, -1, 0, name == "outputs", codex, &s)
				}
			default:
				// A set may contain exact repeats. Frame number, path and
				// identity can be significant even when pixels repeat.
				if frameFolder.MatchString(name) || (!output && depth == 0 && strings.EqualFold(name, "outputs")) {
					continue
				}
				g.walk(path, project, -1, depth+1, output, codex, &s)
			}
			continue
		}
		if levels < 0 && !output && s.Mode&unix.S_IFMT == unix.S_IFREG && max(s.Mtim.Nano(), s.Btim.Nano()) > g.cutoff {
			g.noteTask(project, path, "updated")
		}
		if levels >= 0 || g.reviewPaths != nil && !g.reviewPaths[path] {
			continue
		}
		ext := strings.ToLower(filepath.Ext(name))
		if g.streamOnly && (output || (ext != ".h264" && ext != ".mp4")) {
			continue
		}
		floor := goalFloor(ext)
		if !goalRegularFloor(s, g.dev, g.cutoff, floor) || g.e.goalReserved(s) {
			continue
		}
		base := "work"
		if output {
			base = "outputs"
		}
		rel, err := filepath.Rel(filepath.Join(project, base), path)
		if err != nil || !filepath.IsLocal(rel) {
			continue
		}
		kind := goalKind(rel, output)
		if kind == "" || !output && strings.EqualFold(filepath.Ext(rel), ".html") && insideReportDirectory(rel) {
			kind = artifactKind(rel, s.Size, output)
		}
		// Unrecognised containers remain read-only. A recognised format
		// can only enter the stricter, manually selected foreground review.
		if kind == "" && creativeExt(ext) {
			kind = goalHoldOnly
		}
		if kind == "" && !output && ext == ".html" && !insideReportDirectory(rel) && filepath.Dir(rel) != "." && s.Size <= 512<<20 {
			kind = "内嵌网页副本"
		}
		if kind == "" && s.Size >= 64<<20 {
			switch strings.ToLower(filepath.Ext(name)) {
			case ".blend", ".blend1", ".glb", ".zip", ".html", ".npz", ".bin":
				kind = goalHoldOnly
			}
		}
		if kind == "" || protectedBy(g.e.userAvoid, path, true) {
			continue
		}
		file, err := unix.Open(path, goalRead, 0)
		if err != nil {
			g.plan.limit("file_access", "部分文件无法打开，未比对内容。", 1)
			continue
		}
		var check unix.Stat_t
		stable := unix.Fstat(file, &check) == nil && goalSame(s, check) && s.Ctim == check.Ctim
		a, ok := goalAttributes(file, s.Ino)
		x, good := goalProvenance(file)
		if ok && good && stable && kind == goalHoldOnly && creativeExt(ext) && (a.shared || a.private == s.Blocks*512) &&
			(g.blocked == nil || g.clear(&goalFile{path: path, project: project, output: output, stat: s})) && g.pauses[pauseKey(&goalFile{stat: s})] == 0 {
			if actual := g.creativeType(file, ext, s.Size); actual != "" {
				kind = actual
			}
		}
		unix.Close(file)
		if !ok || !good || !stable || !a.shared && a.private != s.Blocks*512 {
			continue
		}
		g.files = append(g.files, &goalFile{path, project, kind, strings.ToLower(filepath.Ext(path)), output, s, a, x})
	}
}

func (g *goalScan) gather() {
	g.references = nil
	g.taskHold = nil // Rebuild time-based evidence for this inventory only.
	if !g.e.eligibleFolder(g.e.rel("Documents"), g.dev) || !plainPath(g.e.rel("Documents"), false) {
		g.plan.Blocked = "文稿目录可能正在同步、受保护或无法核实。为保护原件，已跳过工作区。"
		g.plan.limitOnce("documents_guard", g.plan.Blocked)
		return
	}
	g.e.inspectionProgress("goalWalk", 0, 0)
	g.walk(g.e.rel(chatWork), "", 1, 0, false, false, nil)
	g.walk(g.e.rel(codexWork), "", 2, 0, false, true, nil)
	// A volume follow-up must see the same project markers and links.
	// In this mode walk still opens data only for entries in reviewPaths.
	g.localProjects()
}

func (g *goalScan) handles() bool {
	if g.stopped() {
		return false
	}
	// Activity during this pass is sticky. An editor may briefly close
	// all its files between writes; a later quiet snapshot cannot clear it.
	if g.blocked == nil {
		g.blocked = map[string]bool{}
	}
	return g.trackOpened(g.e.rel("Documents"))
}
func (g *goalScan) trackOpened(dir string) bool {
	if _, real := g.e.Sys.(realSystem); !real {
		return g.e.Sys != nil
	}
	ctx, cancel := context.WithDeadline(context.Background(), g.deadline)
	defer cancel()
	obs := assess.ProbeOpenFiles(ctx, dir, visibleHandlesUnder(dir))
	if obs.Coverage != "visible_processes_only" {
		return false
	}
	for p := range obs.Paths {
		g.rememberOpen(dir, p)
	}
	return true
}

// Include activity on siblings of a work file: an active render or
// rebuild often has only a manifest or its working directory open. Index
// ancestors once per snapshot; match whole components, never path prefixes.
func (g *goalScan) rememberOpen(dir, p string) {
	top, key := pathKey(dir), pathKey(p)
	if !contains(top, key) {
		return
	}
	if g.blocked == nil {
		g.blocked = map[string]bool{}
	}
	g.blocked[key] = true
	if g.workBusy == nil {
		g.workBusy = map[string]bool{}
	}
	for at := key; at != top; at = filepath.Dir(at) {
		if g.workBusy[at] || filepath.Dir(at) == at {
			break
		}
		g.workBusy[at] = true
	}
}

// Only the automatic work/<task>/ layout has this relationship. A delivery
// and a file directly in work/ retain the per-file check. Explicit folder
// inquiries are read-only and have no project inferred from user input.
func goalWorkArea(f *goalFile) string {
	if f.output || f.project == "" {
		return ""
	}
	base := filepath.Join(f.project, "work")
	rel, err := filepath.Rel(base, f.path)
	if err != nil || !filepath.IsLocal(rel) {
		return ""
	}
	name, _, nested := strings.Cut(rel, string(filepath.Separator))
	if !nested || name == "." {
		return ""
	}
	return filepath.Join(base, name)
}

func (g *goalScan) clear(f *goalFile) bool {
	if f == nil || g.e == nil || g.e.Sys == nil {
		return false
	}
	key := pathKey(f.path)
	area := goalWorkArea(f)
	busy := g.blocked[key] || area != "" && g.workBusy[pathKey(area)]
	if _, real := g.e.Sys.(realSystem); real {
		if g.blocked == nil {
			return false
		}
	} else if !busy {
		opened, known := g.e.Sys.Open(f.path, false)
		busy = opened || !known
		if !busy && area != "" {
			opened, known = g.e.Sys.Open(area, true)
			busy = opened || !known
		}
		if busy && f.project != "" {
			g.rememberOpen(f.project, f.path)
		}
	}
	if !busy {
		return true
	}
	if g.plan != nil && area != "" && !g.reportedBusy[key] {
		if g.reportedBusy == nil {
			g.reportedBusy = map[string]bool{}
		}
		g.reportedBusy[key] = true
		g.plan.noteScope("active_work", "工作文件或同任务目录仍有活动，或无法确认空闲。本轮已跳过，收工后可以重查。", 1)
	}
	return false
}

func goalPreferred(a, b *goalFile) bool {
	if a.output != b.output {
		return a.output
	}
	if a.allocation.shared != b.allocation.shared {
		return a.allocation.shared
	}
	if a.taken() != b.taken() {
		return a.taken() < b.taken()
	}
	return a.path < b.path
}

func goalPossible(files []*goalFile) bool {
	if len(files) < 2 {
		return false
	}
	for _, f := range files {
		if f.ownWork() {
			return true
		}
	}
	return false
}

// Cheap, disjoint samples only discard mismatches. The full digest is
// mandatory even for a perfect sample. There is no cached positive verdict.
func (g *goalScan) digest(f *goalFile, full bool) ([32]byte, bool) {
	var result [32]byte
	if g.stopped() || !g.clear(f) {
		return result, false
	}
	fd := f.open(false)
	if fd < 0 {
		return result, false
	}
	defer unix.Close(fd)
	if g.buf == nil {
		g.buf = make([]byte, 512<<10)
	}
	sample := 16384
	if full {
		sample = 0
	}
	r := contentRead{fd, f.stat.Size, g.buf, &g.plan.Read, g.stopped, nil}
	digest, ok := r.digest(sample, false)
	if !ok || !f.check(fd, true) {
		return result, false
	}
	if full {
		g.plan.Compared++
	}
	return digest, true
}

type goalMatch struct {
	f, keep *goalFile
	digest  [32]byte
}

func (g *goalScan) match() []goalMatch {
	type bucket struct {
		project, ext, prov, base string
		bytes                    int64
		gid                      uint32
		mode                     uint16
	}
	sets := make(map[bucket][]*goalFile)
	for _, f := range g.files {
		base := ""
		if f.kind == goalArray {
			base = filepath.Base(f.path)
			// Do not select a recent or protected keeper ahead of two
			// independent cold working copies. Re-evaluate both at commit.
			if !artifactPath(f) {
				continue
			}
			if !arrayCold(f.stat, time.Unix(0, g.cutoff).Add(goalMinAge-7*24*time.Hour).UnixNano()) {
				base += "\x00recent"
			}
		}
		k := bucket{f.project, f.ext, f.provenance, base, f.stat.Size, f.stat.Gid, f.stat.Mode}
		sets[k] = append(sets[k], f)
	}
	groups := [][]*goalFile{}
	for _, group := range sets {
		if !goalPossible(group) {
			continue
		}
		sort.Slice(group, func(i, j int) bool { return goalPreferred(group[i], group[j]) })
		groups = append(groups, group)
	}
	sort.Slice(groups, func(i, j int) bool {
		a, b := groups[i][0], groups[j][0]
		return largerFirst(a.bytes(), b.bytes(), a.path, b.path)
	})
	var matches []goalMatch
	for index, group := range groups {
		if g.stopped() {
			break
		}
		if index%10 == 0 {
			g.e.inspectionProgress("goalCompare", index, len(groups))
		}
		for _, set := range equalContents(group, goalPossible, g.digest) {
			var keeper *goalFile
			deliveries := map[string]*goalFile{}
			for _, f := range set.files {
				keep := keeper
				if f.ext == ".html" {
					name := filepath.Base(f.path)
					if f.output && deliveries[name] == nil && arrayCold(f.stat, time.Unix(0, g.cutoff).Add(goalMinAge-7*24*time.Hour).UnixNano()) {
						deliveries[name] = f
					}
					if f.reportPage() {
						if out := deliveries[name]; out != nil {
							keep = out
						}
						if keep == nil {
							continue
						}
					}
				}
				if keep == nil {
					keeper = f
				} else if goalCompatible(f, keep) || f.ownWork() && f.kind == goalHoldOnly {
					matches = append(matches, goalMatch{f, keep, set.digest})
				}
			}
		}
	}
	g.e.inspectionProgress("goalCompare", len(groups), len(groups))
	return matches
}

func (s goalMatch) ticket(at int64) string {
	return fmt.Sprintf("G1.%d.%s.%s.%s", at, s.f.key(at), s.keep.key(at), base64.RawURLEncoding.EncodeToString(s.digest[:]))
}

func (g *goalScan) choices(matches []goalMatch, now time.Time) {
	records, err := g.e.readPairs()
	if err != nil {
		g.plan.Blocked = err.Error()
		return
	}
	g.pairVeto = records
	g.preflightTasks(matches)
	g.plan.Matched = len(matches)
	g.plan.retained = map[string]string{}
	for _, pair := range matches {
		a, b := pair.f, pair.keep
		if !g.clear(a) || !g.clear(b) || !goalLive(a.path, a.stat, true) || !goalLive(b.path, b.stat, true) {
			continue
		}
		if !goalCompatible(a, b) {
			g.plan.retained[a.path] = b.path
			// Do not call an archive with its own confirmed twin a unique file.
			if !b.output && b.kind == goalHoldOnly && b.ownWork() && !b.allocation.shared && g.plan.retained[b.path] == "" {
				g.plan.retained[b.path] = a.path
			}
			continue
		}
		if code := g.waitReason(a, b); code != "" {
			g.plan.watch(a, b, code)
			continue
		}
		relative, _ := filepath.Rel(filepath.Join(a.project, "work"), a.path)
		label := filepath.Base(a.project)
		if sub, _, ok := strings.Cut(relative, "/"); ok {
			label = sub
		}
		g.plan.Choices = append(g.plan.Choices, ShareChoice{ID: pair.ticket(now.Unix()), Revision: a.key(0) + "-" + b.key(0), Path: a.path, Keep: b.path, Project: label,
			ManualOnly: a.manualCopy(b) || filepath.Dir(a.project) == g.e.rel("Documents"), Kind: a.kind, Bytes: a.bytes(), Days: int(now.Sub(time.Unix(0, a.taken())).Hours() / 24), Delivered: b.output})
	}
	g.plan.orderObservations()
	sort.Slice(g.plan.Choices, func(i, j int) bool {
		a, b := g.plan.Choices[i], g.plan.Choices[j]
		// Largest individual gains first, then evidence of a delivered peer.
		if a.Bytes != b.Bytes {
			return a.Bytes > b.Bytes
		}
		if a.Delivered != b.Delivered {
			return a.Delivered
		}
		return a.Path < b.Path
	})
	if len(g.plan.Choices) > 4096 {
		g.plan.limit("result_limit", "本轮只列出占用最大的 4096 份工作副本。", len(g.plan.Choices)-4096)
		g.plan.Choices = g.plan.Choices[:4096]
	}
}

func goalPrivate(item DiskItem) int64 {
	var s unix.Stat_t
	if unix.Lstat(item.Path, &s) != nil || s.Flags&0x40000000 != 0 || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Blocks*512 != item.Bytes {
		return -1
	}
	fd, err := unix.Open(item.Path, goalRead, 0)
	if err != nil {
		return -1
	}
	defer unix.Close(fd)
	if a, ok := goalAttributes(fd, s.Ino); ok {
		if a.private > 0 || a.shared {
			return a.private
		}
	}
	return -1
}

const goalBlocked = "不能完整检查文件是否正在使用，已停止共享建议。请稍后重查。"
const goalPending = "恢复目录需要核对。请检查 ~/.dustkeeper-pet/goal-pending 中的说明和现存文件，不要直接覆盖。"

// An exhausted budget can also prevent an open-file recheck. Distinguish
// that case from a process visibility problem while still issuing no IDs.
func (g *goalScan) blockedReason() string {
	if g.stopped() {
		g.plan.orderScope()
		return g.plan.Scope[0].Reason + "本轮没有生成可执行方案。"
	}
	return goalBlocked
}

func inspectGoal(env *Env, budget time.Duration) (*GoalPlan, error) {
	e := *env
	if err := e.goalGuard(); err != nil {
		return nil, err
	}
	dev, err := goalVolume(&e)
	if err != nil {
		return nil, err
	}
	p := &GoalPlan{Choices: []ShareChoice{}}
	start := time.Now()
	g := goalScan{e: &e, dev: dev, plan: p, deadline: start.Add(budget), cutoff: e.Now().Add(-goalMinAge).UnixNano()}
	unchanged := g.guardPolicy()
	e.inspectionProgress("goalOverview", 0, 0)
	inventory := e
	inventory.InspectionProgress = nil
	report, err := CreatorOverview(&inventory, min(budget/3, 80*time.Second), "", false)
	if err != nil {
		return nil, err
	}
	// Keep activity seen before walking a large workspace too.
	initialHandles := g.handles()
	g.gather()
	switch {
	case goalInterrupted(&e) && goalOtherBatch(&e):
		p.Blocked = "另一轮操作还在进行，结束后再查。"
	case goalInterrupted(&e):
		p.Pending = true
		p.Blocked = goalPending
	case p.Blocked != "":
	case g.stopped():
		p.Blocked = g.blockedReason()
	case p.Visited == 0 && p.Limited:
		p.Blocked = "无法读取工作目录，请检查本机文件访问权限后重试。"

	case !initialHandles || !g.handles():
		p.Blocked = g.blockedReason()
	case unchanged() != nil:
		return nil, errors.New(goalPolicyChanged)
	default:
		matches := g.match()
		if !g.stopped() {
			e.inspectionProgress("goalEvidence", 0, 0)
			p.frames = g.frameEvidence(report)
			if !g.stopped() {
				p.zipMatches = g.zipEvidence(report)
			}
		}
		if len(matches) > 0 {
			if g.handles() {
				issued := time.Unix(e.Now().Unix(), 0)
				p.Expires = issued.Add(goalLifetime)
				if err := g.readPauses(); err != nil {
					p.Blocked = err.Error()
				} else {
					g.choices(matches, issued)
				}
			} else {
				p.Blocked = g.blockedReason()
			}
		}
	}
	if !g.stopped() && unchanged() != nil {
		return nil, errors.New(goalPolicyChanged)
	}
	e.inspectionProgress("goalFinish", 0, 0)
	p.explain(report, goalPrivate)
	if p.OverviewLimited {
		p.explainScope(report)
	}
	p.orderScope()
	if p.Expires.IsZero() {
		p.Expires = time.Unix(e.Now().Unix(), 0).Add(goalLifetime)
	}
	p.Free, err = freeSpace(e.Home)
	if err != nil {
		return nil, errors.New("读不到当前可用空间，请稍后重新检查")
	}
	return p, nil
}
