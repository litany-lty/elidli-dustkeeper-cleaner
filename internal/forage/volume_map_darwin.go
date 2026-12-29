package forage

import (
	"context"
	"errors"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/assess"
	"golang.org/x/sys/unix"
)

const volumeMaxRows = 512
const volumeMaxVisits = 12500000

type volumeBucket struct {
	VolumeRow
	path                       string
	separated, paired          bool
	latest                     int64
	parts, archives, installed int
	packages, staged           []volumeFile
	rollbackZIP, rollbackInfo  []volumeFile
	scratchGroups              map[string]*scratchSlice
	labNote                    string
}
type volumeWalk struct {
	e                           *Env
	ctx                         context.Context
	until                       time.Time
	dev                         int32
	now                         int64
	out                         *VolumeMap
	guard                       func() error
	err                         error
	buckets                     map[volumeKey]*volumeBucket
	paired                      map[string]bool
	avoid, avoidParent, open    map[string]bool
	seen, reserved              map[uint64]bool
	buffers                     [][]byte
	candidates                  []volumeFile
	verified                    [][]volumeFile
	modules                     []volumeModule
	labs                        []volumeLab
	watch                       []volumeSample
	read                        int64
	pauses                      goalPauses
	versionFiles                []volumeFile
	rollbackCount, scratchCount int
	rollbackChecks              []backupWitness
}

// Each tool uses a private snapshot. Its guard spans discovery, evidence
// reads and receipt construction. An index or selection can narrow the scope,
// but cannot supply identities, exclusions or permission to open a file.
type inventoryScope struct {
	watch      []string
	finalCheck time.Duration
	current    func() bool
	recovering bool
	totalsOnly bool
}

func (e Env) inventory(ctx context.Context, until time.Time, s inventoryScope) (*volumeWalk, error) {
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	paths := []string{e.configPath(), e.preferencesPath(), e.ledgerPath(), e.pausePath()}
	guard := e.changeGuard(append(paths, s.watch...), until.Add(s.finalCheck), func() bool {
		return ctx.Err() == nil && (s.current == nil || s.current())
	})
	if e.fromDisk && e.loadConfig() != nil || e.guardWithRecovery(s.recovering) != nil || guard() != nil {
		return nil, errWorkChanged
	}
	dev, err := goalVolume(&e)
	if err != nil || !plainPath(e.Home, false) || e.Home == "/" || protectedBy(e.userAvoid, e.Home, false) {
		return nil, errVolumeMap
	}
	g := goalScan{e: &e}
	if !s.totalsOnly {
		if err := g.readPauses(); err != nil {
			return nil, err
		}
	}
	w := &volumeWalk{ctx: ctx, e: &e, dev: dev, until: until, now: e.Now().Unix(), guard: guard, pauses: g.pauses,
		out: &VolumeMap{}, open: map[string]bool{}, seen: map[uint64]bool{}, reserved: e.reservedInodes(dev)}
	w.avoid, w.avoidParent = e.excludedFolders()
	return w, nil
}

func (w *volumeWalk) evidence() goalScan {
	return goalScan{e: w.e, dev: w.dev, plan: &GoalPlan{}, deadline: w.until, pauses: w.pauses,
		reviewCanceled: func() bool { return w.ctx.Err() != nil }}
}

func (w *volumeWalk) stop() bool {
	if w.err != nil {
		return true
	}
	if w.ctx.Err() != nil {
		w.err = w.ctx.Err()
		return true
	}
	if w.out.Visited >= volumeMaxVisits || time.Now().After(w.until) {
		w.out.Limited = true
		return true
	}
	return false
}
func (w *volumeWalk) handles() bool {
	if _, real := w.e.Sys.(realSystem); !real {
		return w.e.Sys != nil
	}
	if w.stop() {
		return false
	}
	ctx, cancel := context.WithDeadline(w.ctx, w.until)
	defer cancel()
	obs := assess.ProbeOpenFiles(ctx, w.e.Home, visibleHandlesUnder(w.e.Home))
	if obs.Coverage != "visible_processes_only" {
		return false
	}
	top := pathKey(w.e.Home)
	for p := range obs.Paths {
		for at := pathKey(p); at != top && at != "/" && at != "." && !w.open[at]; at = filepath.Dir(at) {
			w.open[at] = true
		}
	}
	return true
}
func (w *volumeWalk) bucket(k volumeKey) *volumeBucket {
	if a := w.buckets[k]; a != nil {
		return a
	}
	// Bound output as well as the in-progress index on very wide trees.
	if len(w.buckets) >= 32000 {
		w.out.Limited = true
		k = volumeKey{"home", "", "personal"}
		if fallback := w.buckets[k]; fallback != nil {
			return fallback
		}
	}
	path := w.e.rel(k.folder)
	if k.area == "shared" {
		path = "/" + k.folder
	}
	v := &volumeBucket{VolumeRow: VolumeRow{Area: k.area, Folder: k.folder, Kind: k.kind, Format: "other", Mix: map[string]int64{}}, path: path}
	if k.area == "home" && (k.kind == "work" || k.kind == "delivery") && len(w.paired) > 0 {
		if parts := strings.SplitN(k.folder, "/", 4); len(parts) >= 3 && parts[0] == "Documents" && (parts[2] == "work" || parts[2] == "outputs") {
			v.paired = w.paired[parts[1]]
		}
	}
	w.buckets[k] = v
	return v
}
func (w *volumeWalk) blocked(p string) bool { return w.avoid[pathKey(p)] }
func (w *volumeWalk) skip(key volumeKey) {
	w.out.Unreadable++
	w.bucket(key).Partial = true
}
func (w *volumeWalk) add(v volumeEntry, a *volumeBucket, base string) {
	out := w.out
	if v.alloc > out.Capacity || out.Allocated > math.MaxInt64-v.alloc || out.Private > out.Capacity-v.private {
		w.err = errVolumeMap
		return
	}
	a.latest = max(a.latest, v.mod, v.birth, v.access, v.change)
	if v.change <= 0 || v.uid != uint32(os.Getuid()) || v.flags != 0 {
		a.separated = true
	}
	if v.alloc >= 128<<10 {
		if w.seen[v.inode] {
			a.separated = true
			out.Excluded++
			return
		}
		w.seen[v.inode] = true
	}
	out.Files++
	out.Allocated += v.alloc
	a.Files++
	if !v.certain {
		out.Uncertain++
		a.Partial = true
		return
	}
	p := v.private
	a.Private += p
	out.Private += p
	a.LastWrite = max(a.LastWrite, v.mod, v.birth)
	// Count only currently exclusive blocks on files born before the start
	// of the walk. A rebuild or copy is not a measurement of net growth.
	if v.birth > 0 && v.birth <= w.now && w.now-v.birth < 86400 {
		a.NewDay += p
		out.NewDay += p
		if p > 0 {
			if a.DayMix == nil {
				a.DayMix = map[string]int64{}
			}
			a.DayMix[volumeFormat(v.name)] += p
		}
		if w.now-v.birth < 3600 {
			if p > 0 {
				if a.HourMix == nil {
					a.HourMix = map[string]int64{}
				}
				a.HourMix[volumeFormat(v.name)] += p
			}
			a.NewHour += p
			out.NewHour += p
		}
	}
	if days := v.idleDays(w.now); days < 0 {
		a.Partial = true
	} else {
		// An old modification date alone is not an idle signal. Attribute
		// this non-overlapping subset only to recent access, never new bytes.
		if v.change > 0 && w.now-max(v.mod, v.birth, v.change) >= 7*86400 && w.now-v.access < 7*86400 {
			a.RecentlyRead += p
		}
		if days >= 7 {
			a.Week += p
			a.noteIdle(v, base, days)
			out.Week += p
		}
		if days >= 30 {
			a.Month += p
			out.Month += p
		}
		if days >= 90 {
			a.Quarter += p
			out.Quarter += p
		}
	}
	if p > 0 {
		format := volumeFormat(v.name)
		a.Mix[format] += p
		if p > a.Largest {
			a.Largest = p
			a.Format = format
		}
	}
	if a.Kind == "parts" && volumeDataPart(v.name) {
		a.parts++
	}
	if a.Kind == "scratch" {
		w.noteScratch(a, base, v)
	}
	if a.Kind == "build" && out.Compared && a.Area == "home" && v.flags == 0 && v.uid == uint32(os.Getuid()) {
		w.noteRollback(a, base, v)
	}
	if a.Kind == "build" && strings.EqualFold(filepath.Ext(v.name), ".zip") {
		a.archives++
	}
	if a.Kind == "delivery" && strings.EqualFold(filepath.Ext(v.name), ".apk") {
		a.installed++
	}
	if a.Kind == "update" && v.logical > 0 && v.logical <= 1<<30 && v.flags == 0 && !strings.Contains(strings.ToLower(base), ".app/") && strings.EqualFold(filepath.Ext(v.name), ".zip") && len(a.packages) < 16 {
		a.packages = append(a.packages, volumeFile{v, a, base + "/" + v.name})
	}
	if a.Kind == "update" && strings.EqualFold(v.name, "Info.plist") && strings.HasSuffix(base, ".app/Contents") && strings.Count(strings.ToLower(base), ".app/") == 1 && len(a.staged) < 8 {
		a.staged = append(a.staged, volumeFile{v, a, base + "/" + v.name})
	}
	if out.Compared && a.Kind == "project" && (v.name == ".nvmrc" || v.name == ".node-version") && v.logical > 0 && v.logical <= 48 && v.flags == 0 && v.uid == uint32(os.Getuid()) && len(w.versionFiles) < 256 {
		rel := strings.TrimPrefix(base, w.e.Home+"/")
		if strings.Count(rel, "/") <= 4 && !strings.Contains("/"+rel, "/.") && !strings.Contains(strings.ToLower("/"+rel+"/"), "/vendor/") {
			w.versionFiles = append(w.versionFiles, volumeFile{v, a, base + "/" + v.name})
		}
	}
	if v.logical >= 1<<20 && len(w.open) != 0 && a.Area == "home" && v.flags == 0 && v.uid == uint32(os.Getuid()) {
		w.noteOpen(v, a, base)
	}
	if out.Compared && v.flags == 0 && volumeHasSize(a, v, w.now) && v.alloc > 0 && v.uid == uint32(os.Getuid()) && volumeMayCompare(a, strings.TrimPrefix(base, w.e.Home), v.name) {
		if len(w.candidates) >= 100000 {
			out.CompareLimited = true
			return
		}
		w.candidates = append(w.candidates, volumeFile{v, a, base + "/" + v.name})
	}
}
func (w *volumeWalk) visit(fd int, real, rel string, level int, key volumeKey, expected uint64) {
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Dev != w.dev || st.Ino != expected || st.Mode&unix.S_IFMT != unix.S_IFDIR || st.Flags&0x40000000 != 0 || w.reserved[st.Ino] || w.seen[st.Ino] {
		w.skip(key)
		return
	}
	w.seen[st.Ino] = true
	if level >= 64 || len(rel) > 2304 {
		w.skip(key)
		return
	}
	for len(w.buffers) <= level {
		w.buffers = append(w.buffers, make([]byte, 64<<10))
	}
	a := w.bucket(key)
	// A remainder in a split directory is not a whole-folder archive. Count
	// even zero-private files and directory changes for the stricter trial.
	a.latest = max(a.latest, st.Btim.Sec, st.Mtim.Sec, st.Ctim.Sec)
	if st.Uid != uint32(os.Getuid()) || st.Btim.Sec <= 0 || st.Mtim.Sec <= 0 || st.Ctim.Sec <= 0 {
		a.separated = true
	}
	check := w.avoidParent[pathKey(real)]
	dir := observedDirectory{fd: fd, st: st}
	for v, ok := range dir.records(w.buffers[level], w.stop) {
		w.out.Visited++
		if w.out.Visited%25000 == 0 {
			w.e.inspectionProgress("volumeWalk", w.out.Visited, 0)
			if w.guard() != nil {
				w.err = errVolumeMap
				return
			}
			if w.stop() {
				return
			}
		}
		if !ok {
			w.skip(key)
			continue
		}
		if v.dev != w.dev || v.flags&0x40000000 != 0 || w.reserved[v.inode] || v.kind != vmDirectory && v.kind != vmRegular || volumeIgnore(v.name) || check && w.blocked(real+"/"+v.name) {
			a.separated = true
			w.out.Excluded++
			continue
		}
		if v.kind == vmRegular {
			if v.links != 1 {
				a.separated = true
				w.out.Excluded++
				continue
			}
			w.add(v, a, real)
			if w.err != nil {
				return
			}
			continue
		}
		target := v.name
		if rel != "" {
			target = rel + "/" + v.name
		}
		if volumeSkipFolder(target) || v.uid != uint32(os.Getuid()) && key.area == "home" && level == 0 {
			a.separated = true
			w.out.Excluded++
			continue
		}
		if w.stop() {
			return
		}
		sub := volumeSub(key, target, v.name, level+1)
		w.noteModule(a, real+"/"+v.name, v.name)
		if sub == key && w.out.Compared {
			w.noteLab(a, real+"/"+v.name, v.name, v.inode)
		}
		if sub != key {
			a.separated = true
		}
		child, err := unix.Openat(fd, v.name, unix.O_DIRECTORY|unix.O_RDONLY|unix.O_NONBLOCK|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
		if err != nil {
			w.skip(sub)
			continue
		}
		w.visit(child, real+"/"+v.name, target, level+1, sub, v.inode)
		unix.Close(child)
		if w.stop() {
			return
		}
	}
	if dir.err != nil && dir.err != unix.ECANCELED {
		w.skip(key)
	} else if !dir.current() {
		a.Partial = true
	}
}
func (w *volumeWalk) root(path, rel, area string) {
	if w.stop() || protectedBy(w.e.userAvoid, path, false) || !plainPath(path, false) {
		w.out.Excluded++
		return
	}
	fd, err := unix.Open(path, goalDir, 0)
	if err != nil {
		w.out.Unreadable++
		return
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Dev != w.dev {
		w.out.Unreadable++
		return
	}
	key := volumeKey{"home", "", "personal"}
	level := 0
	if area == "shared" {
		key = volumeKey{"shared", rel, "system"}
		level = 1
	}
	w.visit(fd, path, rel, level, key, st.Ino)
}
func (w *volumeWalk) rows() {
	var rows []VolumeRow
	out := w.out
	for _, a := range w.buckets {
		if a.Private <= 0 {
			continue
		}
		a.Active = w.open[pathKey(a.path)]
		if _, real := w.e.Sys.(realSystem); !real && w.e.Sys != nil {
			busy, known := w.e.Sys.Open(a.path, true)
			a.Active = a.Active || busy
			out.ActivityKnown = out.ActivityKnown && known
		}
		if a.Area == "shared" || a.Folder == "" {
			a.Partial = true
		}
		if !a.separated && !a.Active && !a.Partial && a.latest > 0 && w.now >= a.latest {
			a.QuietDays = (w.now - a.latest) / 86400
		}
		rows = append(rows, a.VolumeRow)
	}
	sort.Slice(rows, func(i, j int) bool {
		a, b := rows[i], rows[j]
		if a.Private != b.Private {
			return a.Private > b.Private
		}
		if a.Area != b.Area {
			return a.Area < b.Area
		}
		if a.Folder != b.Folder {
			return a.Folder < b.Folder
		}
		return a.Kind < b.Kind
	})
	for _, v := range rows {
		if !out.ActivityKnown || out.Limited {
			v.Backups = nil
			if v.Evidence == "swiftModules" {
				v.Evidence = ""
				v.Detail = ""
				v.Idle["compiled"] = v.Idle["modules"]
				delete(v.Idle, "modules")
			}
			if v.Kind == "scratch" {
				v.Detail = ""
			}
			v.QuietDays = 0
			v.ChangedLarge, v.AllocatedGrowth, v.OpenImages = 0, 0, 0
		}
		if out.ActivityKnown && !out.Limited {
			if a := w.buckets[volumeKey{v.Area, v.Folder, v.Kind}]; a != nil && a.labNote != "" && len(v.Detail)+len(a.labNote) <= 1200 {
				v.Detail += a.labNote
			}
		}
		if len(out.Rows) >= volumeMaxRows {
			out.Omitted += v.Private
			continue
		}
		out.Rows = append(out.Rows, v)
	}
}
func inspectVolume(ctx context.Context, env *Env, budget time.Duration, compare bool) (*VolumeMap, error) {
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	w, err := env.inventory(ctx, time.Now().Add(budget), inventoryScope{
		watch: []string{env.pairPath()}, finalCheck: time.Minute, totalsOnly: !compare,
	})
	if err != nil {
		return nil, errVolumeMap
	}
	e := w.e
	var s unix.Statfs_t
	if unix.Statfs(e.Home, &s) != nil || s.Bsize == 0 || s.Bavail > s.Blocks || s.Blocks > math.MaxInt64/uint64(s.Bsize) {
		return nil, errVolumeMap
	}
	report := &VolumeMap{Started: e.Now(), ReadOnly: true, StartFree: int64(s.Bavail) * int64(s.Bsize), Capacity: int64(s.Blocks) * int64(s.Bsize), Rows: []VolumeRow{}, Matches: []VolumeMatch{}, Compared: compare}
	w.out = report
	w.now = report.Started.Unix()
	w.buckets = map[volumeKey]*volumeBucket{}
	if compare {
		g := w.evidence()
		docs := e.rel("Documents")
		if !protectedBy(e.userAvoid, docs, false) && plainPath(docs, false) && e.eligibleFolder(docs, w.dev) {
			w.paired = make(map[string]bool)
			g.visitLocalProjects(func(project string) { w.paired[filepath.Base(project)] = true })
			if g.plan.Limited || g.stopped() {
				report.CompareLimited = true
			}
		}
	}
	e.inspectionProgress("volumeWalk", 0, 0)
	known := w.handles()
	w.root(e.Home, "", "home")
	if e.nativeUser() && filepath.Dir(e.Home) == "/Users" {
		for _, d := range []string{"Applications", "Library", "opt"} {
			if !overlaps("/"+d, e.Home) {
				w.root("/"+d, d, "shared")
			}
		}
	}
	if w.err != nil {
		return nil, w.err
	}
	report.ActivityKnown = known && !w.stop() && w.handles()
	e.inspectionProgress("volumeCheck", 0, 0)
	w.details()
	if compare && report.ActivityKnown && !w.stop() && w.guard() == nil {
		w.checkRollbacks()
	}
	if compare {
		if !w.stop() && report.ActivityKnown && w.guard() == nil {
			w.inspectLabs()
			w.compareContent()
		} else {
			report.CompareLimited = true
		}
	}
	if compare && report.ActivityKnown {
		// Recheck open work after hashing, which can take several minutes.
		if !w.handles() {
			report.ActivityKnown = false
			report.CompareLimited = true
		}
	}
	if compare && !w.stop() && w.guard() == nil {
		w.finishMatches()
	}
	if report.ActivityKnown && !w.stop() && w.guard() == nil {
		w.finishModules()
		w.finishRollbacks()
		w.finishScratch()
		w.finishLabs()
		w.finishOpen()
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if w.err != nil || w.guard() != nil {
		return nil, errVolumeMap
	}
	e.inspectionProgress("volumeFinish", 0, 0)
	var end unix.Statfs_t
	if unix.Statfs(e.Home, &end) != nil || s.Fsid != end.Fsid || end.Bsize != s.Bsize || end.Blocks != s.Blocks || end.Bavail > end.Blocks {
		return nil, errVolumeMap
	}
	report.Free = int64(end.Bavail) * int64(end.Bsize)
	report.Finished = e.Now()
	w.rows()
	if report.Visited == 0 && !report.Limited {
		return nil, errors.New("没有能核实的位置，已保留所有文件。")
	}
	return report, nil
}
