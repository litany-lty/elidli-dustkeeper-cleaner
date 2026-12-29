package forage

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

type workPiece struct {
	compilerEntry
	stat   unix.Stat_t
	folder compilerEntry
	path   string
}
type verifiedWork struct {
	WorkChoice
	scope   string
	app     string
	anchors map[string]unix.Stat_t
	locks   []string
	pieces  []workPiece
	track   *trackRecipe
	objects map[string]objectRecipe
	shot    *renderShot
}
type workRun struct {
	*volumeWalk
	report *WorkAudit
	root   *fsops.Root
	groups []*verifiedWork
	stamp  int64
	only   string
	nonce  string
}

func newWorkRun(ctx context.Context, env *Env, budget time.Duration, stamp int64, only string) (*workRun, error) {
	w, err := env.inventory(ctx, time.Now().Add(budget), inventoryScope{recovering: only == "restore" || only == "list"})
	if err != nil {
		return nil, err
	}
	if goalInterrupted(w.e) {
		return nil, errWorkChanged
	}
	root, err := fsops.OpenRoot(w.e.Home)
	if err != nil {
		return nil, errWorkChanged
	}
	if stamp == 0 {
		stamp = w.now
	}
	report := &WorkAudit{Started: time.Unix(stamp, 0), Expires: time.Unix(stamp, 0).Add(workLifetime), Choices: []WorkChoice{}, Holds: []WorkHold{}}
	var seed [12]byte
	rand.Read(seed[:])
	return &workRun{w, report, root, nil, stamp, only, base64.RawURLEncoding.EncodeToString(seed[:])}, nil
}
func (r *workRun) hold(kind, why string) {
	for i, a := range r.report.Holds {
		if a.Kind == kind && a.Reason == why {
			r.report.Holds[i].Count++
			return
		}
	}
	r.report.Holds = append(r.report.Holds, WorkHold{kind, why, 1})
}
func (r *workRun) idle(path string) bool {
	if r.open[pathKey(path)] || r.stop() {
		return false
	}
	if _, real := r.e.Sys.(realSystem); !real {
		busy, ok := r.e.Sys.Open(path, true)
		return ok && !busy
	}
	return true
}
func (r *workRun) allowed(p string, s unix.Stat_t) bool {
	return s.Dev == r.dev && s.Uid == uint32(os.Getuid()) && s.Mode&0022 == 0 && s.Flags == 0 && !r.reserved[s.Ino] && !protectedBy(r.e.userAvoid, p, false) && r.pauses[pauseKey(&goalFile{stat: s})] == 0
}

// All discovery is from fixed local roots. Recheck the entire directory
// chain, including renamed keepers. No recursion through links or packages.
func (r *workRun) directory(path string) bool {
	if !r.e.insideHome(path) || path == r.e.Home || !plainPath(path, false) || r.stop() {
		return false
	}
	for p := path; p != r.e.Home; p = filepath.Dir(p) {
		var st unix.Stat_t
		if p == "/" || unix.Lstat(p, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFDIR || !r.allowed(p, st) || !goalLocalFolder(p, st.Ino) {
			return false
		}
	}
	return true
}
func (r *workRun) names(p string, limit int) ([]string, bool) {
	if limit <= 0 || !r.directory(p) {
		return nil, false
	}
	d, err := (directoryScope{dev: r.dev, reserved: r.reserved, forbidMode: 0022, forbidFlags: ^uint32(0)}).read(p, nil, limit)
	if err != nil {
		r.report.Limited = true
		return nil, false
	}
	d.Close()
	sort.Strings(d.names)
	return d.names, true
}
func (r *workRun) newGroup(kind, folder, scope string) *verifiedWork {
	rel, _ := filepath.Rel(r.e.Home, folder)
	return &verifiedWork{WorkChoice: WorkChoice{Kind: kind, Folder: rel}, scope: scope, anchors: map[string]unix.Stat_t{}}
}
func stableEvidence(p string, s unix.Stat_t) bool {
	var now unix.Stat_t
	if unix.Lstat(p, &now) != nil {
		return false
	}
	now.Atim = s.Atim // inspection reads are not user writes
	return now == s
}
func (v *verifiedWork) stable() bool {
	if v.shot != nil {
		return v.shot.live()
	}
	for p, s := range v.anchors {
		if !stableEvidence(p, s) {
			return false
		}
	}
	return true
}
func (r *workRun) anchorDirs(v *verifiedWork, paths ...string) bool {
	for _, p := range paths {
		var s unix.Stat_t
		if !r.directory(p) || !r.idle(p) || unix.Lstat(p, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFDIR || !r.allowed(p, s) {
			return false
		}
		if old, ok := v.anchors[p]; ok && !stableEvidence(p, old) {
			return false
		}
		v.anchors[p] = s
	}
	return true
}
func (r *workRun) anchor(v *verifiedWork, path string, zero bool) bool {
	var st unix.Stat_t
	if !r.idle(path) || !plainPath(path, false) || unix.Lstat(path, &st) != nil || !r.allowed(path, st) || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Mode&07000 != 0 || zero != (st.Size == 0) {
		return false
	}
	if a, found := v.anchors[path]; found && !stableEvidence(path, a) {
		return false
	}
	v.anchors[path] = st
	if zero {
		v.locks = append(v.locks, path)
	}
	return true
}

// Only complete, private allocations count. The descriptor is also used to
// check a format signature when one is required, without reading neighbors.
func (r *workRun) piece(path string, days int64, limit int64, check func(int, int64) bool) (workPiece, bool) {
	var out workPiece
	parent := filepath.Dir(path)
	if !r.directory(parent) || !r.idle(path) || protectedBy(r.e.userAvoid, path, true) || !plainPath(path, false) {
		return out, false
	}
	rel, _ := filepath.Rel(r.e.Home, parent)
	d, err := r.root.OpenDir([]byte(rel))
	if err != nil {
		return out, false
	}
	defer d.Close()
	folder, ok := webFolder(d, rel, r.root.Dev())
	if !ok {
		return out, false
	}
	entry, ok := webFile(d, filepath.Base(path), limit, r.root.Dev())
	if !ok {
		return out, false
	}
	fd, err := unix.Open(path, goalRead, 0)
	if err != nil {
		return out, false
	}
	defer unix.Close(fd)
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || !r.allowed(path, s) || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Mode&07111 != 0 || s.Ino != entry.id.Inode || s.Size != entry.token.Size || s.Ctim.Nano() != entry.token.CTimeNS || s.Nlink != 1 || s.Blocks <= 0 || s.Blocks*512 < s.Size || s.Blocks*512-s.Size >= 65536 {
		return out, false
	}
	if min(s.Btim.Sec, s.Mtim.Sec, s.Ctim.Sec, s.Atim.Sec) <= 0 || max(s.Btim.Sec, s.Mtim.Sec, s.Ctim.Sec) > r.stamp-days*86400 || s.Atim.Sec > r.stamp+60 {
		return out, false
	}
	attr, ok := goalAttributes(fd, s.Ino)
	_, plain := goalProvenance(fd)
	if !ok || !plain || attr.shared || attr.private != s.Blocks*512 || check != nil && !check(fd, s.Size) || !goalLive(path, s, true) || !webSame(d, entry) {
		return out, false
	}
	entry.bytes = attr.private
	return workPiece{entry, s, folder, path}, true
}
func (r *workRun) add(v *verifiedWork) {
	if len(v.pieces) == 0 || len(v.pieces) > 2048 || len(r.groups) >= 1024 {
		r.report.Limited = true
		return
	}
	sort.Slice(v.pieces, func(i, j int) bool { return v.pieces[i].path < v.pieces[j].path })
	h := sha256.New()
	fmt.Fprintf(h, "work-proof:v1:%d:%s:%q:%q:%q\n", r.stamp, r.nonce, v.Kind, v.Folder, v.Retain)
	if v.track != nil {
		if json.NewEncoder(h).Encode(v.track) != nil {
			return
		}
	}
	manifest := sha256.New()
	latest := int64(0)
	for _, p := range v.pieces {
		if !goalLive(p.path, p.stat, true) {
			r.hold(v.Kind, "核对期间文件有变化。")
			return
		}
		if v.Kind == "packed" {
			rec, ok := v.objects[filepath.Base(p.path)]
			fmt.Fprintf(manifest, "%s/%s\x00%d:%d:%d:%d:%d:%s\n", v.Folder, rec.Name, rec.Device, rec.File, rec.Modified, rec.Size, p.bytes, rec.Hash)
			if !ok || !rec.valid() || json.NewEncoder(h).Encode(rec) != nil {
				return
			}
		}
		if v.Kind == "packed" || v.Kind == "rust" || v.Kind == "rustobj" || v.Kind == "clang" {
			rel, err := filepath.Rel(r.e.rel(v.Folder), p.path)
			if err != nil || !filepath.IsLocal(rel) || len(rel) > 384 || p.bytes <= 0 {
				return
			}
			v.Members = append(v.Members, WorkMember{Name: rel, Bytes: p.bytes})
		}
		v.Files++
		v.Bytes += p.bytes
		if v.Kind == "packed" {
			latest = max(latest, p.stat.Mtim.Sec, p.stat.Btim.Sec)
		} else {
			latest = max(latest, p.stat.Mtim.Sec, p.stat.Btim.Sec, p.stat.Ctim.Sec)
		}
		if json.NewEncoder(h).Encode([]any{p.path, p.id, p.token, p.bytes, p.folder.id, p.folder.token}) != nil {
			return
		}
	}
	names := sortedNames(v.anchors)
	for _, p := range names {
		a := v.anchors[p]
		a.Atim = unix.Timespec{}
		fmt.Fprintf(h, "%q:%d:%d:%d:%d:%d:%d:%d:%d:%d:%d:%d\n", p, a.Dev, a.Ino, a.Mode, a.Gen, a.Size, a.Nlink, a.Btim.Nano(), a.Mtim.Nano(), a.Ctim.Nano(), a.Flags, a.Blocks)
	}
	if v.Kind == "packed" {
		v.Manifest = fmt.Sprintf("%x", manifest.Sum(nil))
	}
	v.ID = fmt.Sprintf("W1.%d.%s.%s.%s", r.stamp, v.Kind, r.nonce, base64.RawURLEncoding.EncodeToString(h.Sum(nil)))
	v.Days = int((r.stamp - latest) / 86400)
	r.groups = append(r.groups, v)
}
func (r *workRun) include(kind string) bool { return r.only == "" || r.only == kind }
func (r *workRun) inspect() error {
	r.e.inspectionProgress("workProof", 0, 0)
	if !r.handles() {
		return errWorkChanged
	}
	if r.only == "" {
		r.inspectIDEs()
	}
	if r.include("rust") || r.include("rustobj") || r.include("rollback") || r.include("clang") {
		r.walkProjects()
	}
	if r.only == "" {
		r.browserClones()
		r.inspectRunners()
	}
	if r.include("packed") {
		r.packedProjects()
	}
	if r.include("updater") {
		r.updaters()
	}
	if r.include("offline") {
		r.parts()
	}
	if r.only == "" && len(r.e.trackReserve) > 0 {
		if a, err := listRecovery(r.ctx, r.e, min(time.Until(r.until), 5*time.Second)); err == nil {
			r.report.Tracks = a.Tracks
			r.report.Limited = r.report.Limited || a.Limited
		}
	}
	if r.include("stream") {
		r.streams()
	}
	if r.stop() || r.guard() != nil || !r.handles() || r.stop() || goalInterrupted(r.e) {
		return errWorkChanged
	}
	r.report.Visited = r.out.Visited
	r.report.Limited = r.report.Limited || r.out.Limited
	sort.Slice(r.groups, func(i, j int) bool {
		a, b := r.groups[i], r.groups[j]
		if a.Kind != b.Kind {
			return a.Kind < b.Kind
		}
		return largerFirst(a.Bytes, b.Bytes, a.Folder, b.Folder)
	})
	ready := r.groups[:0]
	memberCount := 0
	for _, v := range r.groups {
		if !r.idle(v.scope) || !v.stable() || !r.passive(v) {
			r.hold(v.Kind, "核对过程中发现活动，保留整组。")
			continue
		}
		good := true
		for _, p := range v.pieces {
			if !goalLive(p.path, p.stat, true) {
				good = false
				break
			}
		}
		if !good {
			r.hold(v.Kind, "核对过程中发现变化，保留整组。")
			continue
		}
		if memberCount+len(v.Members) > 12288 {
			r.report.Limited = true
			continue
		}
		memberCount += len(v.Members)
		ready = append(ready, v)
		r.report.Choices = append(r.report.Choices, v.WorkChoice)
	}
	r.groups = ready
	if r.stop() || r.guard() != nil {
		return errWorkChanged
	}
	return nil
}
func auditWork(ctx context.Context, e *Env, budget time.Duration) (*WorkAudit, error) {
	r, err := newWorkRun(ctx, e, budget, 0, "")
	if err != nil {
		return nil, err
	}
	defer r.root.Close()
	if r.inspect() != nil {
		r.report.Choices = []WorkChoice{}
		r.report.Observations = nil
		r.report.Blocked = "未能完整核实使用状态、保护设置或文件变化，没有提供清理选项。"
		r.report.Limited = true
	}
	r.report.Free, err = freeSpace(r.e.Home)
	return r.report, err
}

func (r *workRun) walkProjects() {
	// No root passed by the caller. Only inspect manifest names and backup
	// pairs here. Never open a project script, repository index or build it.
	type node struct {
		path  string
		depth int
	}
	var queue []node
	for _, d := range []string{"Documents", "Developer", "Projects", "IdeaProjects", "WorkBuddy", "workspace", "code", "src", "repos"} {
		p := r.e.rel(d)
		var s unix.Stat_t
		if unix.Lstat(p, &s) == nil && s.Mode&unix.S_IFMT == unix.S_IFDIR && r.directory(p) {
			queue = append(queue, node{p, 0})
		}
	}
	for len(queue) > 0 {
		if r.stop() {
			return
		}
		if r.out.Visited >= 600000 {
			r.report.Limited = true
			return
		}
		n := queue[0]
		queue = queue[1:]
		names, ok := r.names(n.path, 8192)
		if !ok {
			continue
		}
		previous := r.out.Visited
		r.out.Visited += len(names)
		if r.out.Visited/10000 > previous/10000 {
			r.e.inspectionProgress("workProof", r.out.Visited, 0)
		}
		var cargo, target, backup, archive, compDB, clangCache bool
		for _, name := range names {
			switch name {
			case "compile_commands.json":
				compDB = true
			case ".cache":
				clangCache = true
			case "Cargo.toml":
				cargo = true
			case "target":
				target = true
			}
			backup = backup || backupBundle(name)
			archive = archive || backupLabel(name)
		}
		if compDB && clangCache && r.include("clang") {
			r.clangIndex(n.path)
		}
		if cargo && target && r.include("rustobj") {
			r.cargoObjects(n.path)
		}
		if cargo && target && r.include("rust") {
			r.cargo(n.path)
		}
		if backup && archive && r.include("rollback") {
			r.rollbacks(n.path, names)
		}
		if n.depth >= 6 {
			continue
		}
		for _, name := range names {
			if !goalComponent(name) || !backupName(name) {
				continue
			}
			switch strings.ToLower(name) {
			case "chatgpt", "codex", "work", "outputs", "renders", "render", "frames", "logs", "testdata", "dist", "vendor", "target", "deriveddata", "site-packages", "node_modules", "packages", "public", "media", "generated", "android", "venv", "temp", "cache", "files", "data", "downloads", "resources", "debug", "release", "third_party", "antigravity", "mobile-updates":
				continue
			}
			if len(queue) > 24000 {
				r.report.Limited = true
				break
			}
			p := filepath.Join(n.path, name)
			var s unix.Stat_t
			if unix.Lstat(p, &s) == nil && s.Mode&unix.S_IFMT == unix.S_IFDIR && s.Flags == 0 && s.Uid == uint32(os.Getuid()) {
				queue = append(queue, node{p, n.depth + 1})
			}
		}
	}
}
