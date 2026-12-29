package forage

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// This walk only opens directories. Source rows do not enter the volume
// index, the work review, or any of the action / confirmation paths.
const (
	coachVisuals    = ".codex/visualizations"
	coachAppCache   = "Library/Caches/Codex/Default"
	coachIDEs       = "Library/Caches/JetBrains"
	coachGradle     = ".gradle/caches"
	coachBun        = ".bun/install/cache"
	coachAdobeAudio = "Library/Application Support/Adobe/Common/Media Cache Files"
	coachMaxSources = 32
)

type coachBucket struct {
	CoachSource
	ino      uint64
	family   string
	hasModel bool
	changing bool
	stamp    unix.Timespec
}
type coachDir struct {
	rel   string
	ino   uint64
	depth int
	row   *coachBucket
}
type coachQueue struct {
	base    string
	project bool
	extra   bool
	todo    []coachDir
	page    *coachPage
}

// One open cursor at most per root, even for a very large flat cache.
// Restarting getAttrListBulk from a new fd would revisit the same files.
type coachPage struct {
	dir  coachDir
	fd   int
	stat unix.Stat_t
}

func (q *coachQueue) close() {
	if q.page != nil {
		unix.Close(q.page.fd)
		q.page = nil
	}
}

type coachWalk struct {
	source         *volumeWalk
	review         *coachCollector
	ctx            context.Context
	env            *Env
	until          time.Time
	dev            int32
	uid            uint32
	now            int64
	pauses         goalPauses
	seen, reserved map[uint64]bool
	avoid, parents map[string]bool
	rows           []*coachBucket
	buf            []byte
	visited        int
	limited        bool
}

func (w *coachWalk) skip(row *coachBucket) {
	w.limited = true
	if row != nil {
		row.Limited = true
	}
}

// A running application may refresh its cache throughout this walk. Keep
// the observed allocation on an unchanged directory identity, without
// describing any of those bytes as idle. Other changed rows are withheld.
func (w *coachWalk) changed(row *coachBucket) {
	w.skip(row)
	if row != nil {
		if row.Kind == "cache" {
			row.changing = true
		} else {
			row.ino = 0
		}
	}
}

const coachVisitLimit = 1500000

func (w *coachWalk) stopped() bool {
	return w.ctx.Err() != nil || w.visited >= coachVisitLimit || !time.Now().Before(w.until)
}

func (w *coachWalk) bucket(q *coachQueue, d *coachDir, kind, label string) bool {
	if len(w.rows) >= 4096 || len(d.rel) > 768 {
		w.skip(d.row)
		return false
	}
	r := &coachBucket{CoachSource: CoachSource{Folder: d.rel, Kind: kind, Label: label}, ino: d.ino, family: q.base}
	if q.extra {
		r.family = "" // Only compete by size, never reserve a slot per optional root.
	}
	switch kind {
	case "workspace":
		r.Reason = "这里存放任务过程中的工作文件。"
		r.Cost = "续做、复盘或找回旧版本时可能还会用到。"
	case "frames":
		r.Reason = "渲染会留下逐帧画面或模拟数据。"
		r.Cost = "补帧、重新合成或重算模拟可能很耗时。"
	case "deps":
		r.Reason = "不同项目或工具会各自安装一份依赖。"
		r.Cost = "重新安装可能需要联网，也可能丢失本地改动。"
		if q.extra && !q.project {
			r.Reason = "包管理器会为多个项目保存共享依赖。"
			r.Cost = "其他项目或离线构建可能依赖这些版本，请先在包管理器中核对。"
		}
	case "build":
		r.Reason = "编译、调试和打包会生成中间文件。"
		r.Cost = "下次构建可能更慢，调试记录也可能无法重建。"
	case "cache":
		r.Reason = "应用会在这里留存下载或计算过的数据。"
		r.Cost = "再次使用时可能需要重新下载或计算。"
		if q.base == coachAdobeAudio {
			r.Reason = "这里只统计 Adobe 剪辑时生成的音频波形和适配音频。"
			r.Cost = "重新生成需要原始素材，剪辑期间请先保留。"
		}
	case "runtime":
		r.Reason = "本地运行环境可能包含离线资源或应用数据。"
		r.Cost = "应用运行或离线使用可能依赖这些文件。"
	}
	w.rows = append(w.rows, r)
	d.row = r
	return true
}

// Only known, literal build and cache components can be hidden. Every
// dynamic part of a Finder path, including names above a project, goes
// through the same exclusions used by the read-only origin inventory.
func coachFolder(name string) bool {
	if coachHexName(name) {
		return true
	}
	n := strings.ToLower(name)
	switch n {
	case "node_modules", "__pycache__", ".gradle", ".build", ".next", ".cache", ".pnpm",
		"cache", "caches", "cache_data", "code cache", "jcef_cache", "go-cache", "swift-cache", "clang-cache":
		return true
	case "localhistory", "local history", "workspace storage", "workspacestorage", "globalstorage", "memory", "cachestorage", "service worker",
		"desktop", "venvs", "virtualenv", "virtualenvs", "envs", "miniconda3", "anaconda3", "python_embedded",
		"user data", "chatstorage", "outputs", "deliverables", "exports", "mobile-updates", "成品", "交付", "发布":
		return false
	}
	return !strings.HasPrefix(name, "~") && !strings.Contains(strings.TrimPrefix(name, "@"), "@") && originSafe(name) && (goalFolderComponent(name) || frameFolder.MatchString(name)) &&
		!strings.Contains(n, ".app.") && !strings.Contains(n, "antigravity") && !strings.Contains(n, "icloud") && !strings.Contains(n, "cloudkit")
}

// Hash-only shards and blobs (including Go's <digest>-a / -d files and
// Chromium's f_<hex>) cannot match any of the private-name patterns.
// Identity, owner, protection, link and allocation checks still apply.
func coachHexName(s string) bool {
	if len(s) == 66 && (strings.HasSuffix(s, "-a") || strings.HasSuffix(s, "-d")) {
		s = s[:64]
	}
	if len(s) == 8 && strings.HasPrefix(s, "f_") {
		s = s[2:]
	}
	return (len(s) == 2 || len(s) >= 6 && len(s) <= 128) && strings.Trim(s, "0123456789abcdefABCDEF") == ""
}

func coachCacheLabel(name string) string {
	switch strings.ToLower(name) {
	case "go-build":
		return "Go 编译缓存"
	case "cycles", "org.blenderfoundation.blender", "blender":
		return "Blender 渲染缓存"
	case "pip", "uv", "pypoetry":
		return name + " · Python 依赖缓存"
	case "pnpm", "yarn":
		return name + " · 前端依赖缓存"
	}
	return name + " 缓存"
}

// The containers also hold editor state and project metadata. Open only
// the named child, even if the container is inside a counted work folder.
var coachToolLeaves = map[string]map[string]string{
	".godot":     {"imported": "Godot 导入缓存", "shader_cache": "Godot 着色器缓存"},
	".turbo":     {"cache": "Turborepo 构建缓存"},
	".angular":   {"cache": "Angular 构建缓存"},
	".dart_tool": {"flutter_build": "Flutter 构建文件"},
}

// Only a package directory in the Bun store may use @version. Keep
// private-name checks on the package and scope, including @private.
var coachBunVersion = regexp.MustCompile(`^([a-z0-9][a-z0-9._-]*)@[0-9]+\.[0-9]+\.[0-9]+(@@@[0-9]+)?$`)

func (w *coachWalk) route(q *coachQueue, parent coachDir, d *coachDir, name string) bool {
	n := strings.ToLower(name)
	if volumeSkipFolder(d.rel) {
		return false
	}
	add := func(kind, title string) bool { return w.bucket(q, d, kind, title) }
	if q.base == coachBun && (d.depth == 1 || d.depth == 2 && strings.HasPrefix(filepath.Base(parent.rel), "@")) {
		if d.depth == 1 && strings.HasPrefix(n, "@") {
			return coachFolder(strings.TrimPrefix(n, "@")) && coachFolder(name)
		}
		if pkg := coachBunVersion.FindStringSubmatch(n); pkg != nil {
			return coachFolder(pkg[1])
		}
	}
	if q.project && n == ".vite" && parent.row != nil && parent.row.Kind == "deps" && parent.row.Folder == parent.rel &&
		strings.EqualFold(filepath.Base(parent.rel), "node_modules") {
		return add("cache", filepath.Base(filepath.Dir(parent.rel))+" · Vite 依赖缓存")
	}
	if q.project && (parent.row == nil || parent.row.Kind == "workspace") {
		project := filepath.Base(parent.rel)
		if leaves := coachToolLeaves[strings.ToLower(project)]; leaves != nil {
			label, ok := leaves[n]
			kind := "cache"
			if n == "flutter_build" {
				kind = "build"
			}
			return ok && add(kind, filepath.Base(filepath.Dir(parent.rel))+" · "+label)
		}
		if coachToolLeaves[n] != nil {
			d.row = nil
			return true
		}
		switch n {
		case ".nuxt":
			return add("build", project+" · Nuxt 构建文件")
		case ".svelte-kit":
			return add("build", project+" · SvelteKit 构建文件")
		case ".docusaurus":
			return add("build", project+" · Docusaurus 构建文件")
		case ".vite":
			return add("cache", project+" · Vite 依赖缓存")
		case ".parcel-cache":
			return add("cache", project+" · Parcel 构建缓存")
		case ".mypy_cache":
			return add("cache", project+" · mypy 类型检查缓存")
		case ".ruff_cache":
			return add("cache", project+" · Ruff 检查缓存")
		case ".pytest_cache":
			return add("cache", project+" · pytest 测试缓存")
		}
	}
	// Rust's target/release contains compiler output; release folders
	// elsewhere may be the only copy of an actual delivery.
	cargoRelease := n == "release" && parent.row != nil && parent.row.Kind == "build" &&
		strings.EqualFold(filepath.Base(parent.row.Folder), "target")
	if !cargoRelease && !coachFolder(name) {
		return false
	}
	// Recognize the year/month/day/UUID tree only. A UUID is useful to
	// locate the folder locally but must not be used as a display label.
	if q.base == coachVisuals && d.depth <= 5 {
		switch d.depth {
		case 1:
			return len(name) == 4 && strings.Trim(name, "0123456789") == ""
		case 2:
			return len(name) == 2 && strings.Trim(name, "0123456789") == ""
		case 3:
			_, err := time.Parse("2006/01/02", strings.TrimPrefix(d.rel, coachVisuals+"/"))
			return err == nil
		case 4:
			return visualTaskName.MatchString(name) && add("workspace", "Codex · 任务根目录文件")
		case 5:
			return add("workspace", "Codex · "+name)
		}
	}
	// A child belongs to at most one row, even when a work folder contains
	// a large build. Show those builds separately in project workspaces.
	if w.review != nil && q.base == ".minimax" {
		if d.rel == ".minimax/bunny" || d.rel == ".minimax/bunny/spaces" {
			return true
		}
		if parent.rel == ".minimax/bunny/spaces" {
			return add("workspace", "MiniMax · "+name)
		}
	}
	if q.base == ".minimax" && d.depth == 2 && parent.row != nil && parent.row.Kind == "workspace" {
		return add("workspace", "MiniMax · "+name)
	}
	if parent.row != nil && !(q.project && parent.row.Kind == "workspace") {
		return true
	}
	switch q.base {
	case ".workbuddy/workspace":
		return add("workspace", "WorkBuddy · "+name)
	case ".minimax":
		switch n {
		case "cache", "caches":
			return add("cache", "MiniMax 缓存")
		case "bunny":
			return add("runtime", "MiniMax 本地运行数据")
		case "workspace", "workspaces", "work", "spaces", "scratch", "artifacts", "projects":
			return add("workspace", "MiniMax · "+name)
		}
		return false
	case coachGradle:
		ver, old := strings.CutPrefix(n, "transforms-")
		if n == "transforms" || old && ver != "" && strings.Trim(ver, "0123456789") == "" {
			return add("build", "Gradle 依赖转换")
		}
		if d.depth == 2 && (n == "generated-gradle-jars" || n == "kotlin-dsl" || n == "javacompile") {
			return add("build", "Gradle "+filepath.Base(parent.rel)+" · "+name)
		}
		return d.depth == 1 && strings.Trim(name, "0123456789.-") == ""
	case coachIDEs, "Library/Caches/Google":
		if d.depth == 1 {
			return q.base == coachIDEs || strings.HasPrefix(n, "androidstudio")
		}
		switch n {
		case "index", "caches", "jcef_cache", "semantic-search", "compile-server", "compiler":
			return add("cache", filepath.Base(parent.rel)+" · "+name)
		}
		return false
	case "Library/Caches", ".cache":
		if cacheDeny.MatchString(name) || n == "codex-runtimes" || q.base == "Library/Caches" && (n == "codex" || n == "google" || n == "jetbrains") {
			return false
		}
		switch n {
		case "huggingface", "torch", "whisper", "magpie", "glosstrace", "mlx", "ollama", "comfyui", "modelscope":
			return add("runtime", name+" · 本地运行数据")
		}
		return add("cache", coachCacheLabel(name))
	}
	if !q.project {
		return false
	}
	// For content review, support tool-neutral production layouts
	// without enrolling these folders in cache or maintenance policies.
	if w.review != nil && parent.row == nil && d.depth >= 2 {
		switch n {
		case "preview", "previews", "proxies", "playblasts", "drafts", "test-renders", "renders-test", "checkpoints-render", "试稿", "草稿", "试制", "试片", "预览", "渲染输出", "代理媒体":
			return add("workspace", filepath.Base(parent.rel)+" · "+name)
		}
	}
	projectName := filepath.Base(parent.rel)
	if strings.EqualFold(projectName, "app") {
		projectName = filepath.Base(filepath.Dir(parent.rel))
	}
	switch n {
	case "node_modules":
		return add("deps", projectName+" · Node 依赖")
	case "target":
		return add("build", projectName+" · 编译产物")
	case "build":
		if strings.EqualFold(filepath.Base(parent.rel), "app") {
			return add("build", projectName+" · 应用构建")
		}
		return add("build", projectName+" · 构建文件")
	case ".gradle", "intermediates":
		return add("build", projectName+" · Gradle 构建")
	case "builds", ".build", "deriveddata", ".next", "__pycache__":
		return add("build", projectName+" · 构建文件")
	case "frames", "render", "renders", "渲染", "帧序列", "试渲":
		return add("frames", projectName+" · 渲染画面")
	}
	if frameFolder.MatchString(name) || strings.HasPrefix(n, "blendcache_") {
		return add("frames", projectName+" · 渲染与模拟")
	}
	if parent.row != nil {
		return true
	}
	if strings.EqualFold(filepath.Base(parent.rel), "work") {
		return add("workspace", filepath.Base(filepath.Dir(parent.rel))+" · "+name)
	}
	if d.depth >= 7 {
		w.skip(nil)
		return false
	}
	return n == "work" || n == "app" || originChild(name)
}

// Prevent a deep starting point from bypassing a protected, linked, cloud,
// or foreign ancestor. O_NOFOLLOW_ANY is applied again to each queued path.
func (w *coachWalk) open(rel string, ino uint64) (int, unix.Stat_t, error) {
	path := w.env.Home + "/" + rel
	d, err := (directoryScope{dev: w.dev, reserved: w.reserved, forbidMode: 0022}).open(path, ino)
	if err != nil {
		return -1, d.st, err
	}
	if d.st.Uid != w.uid || !goalLocalFolder(path, d.st.Ino) {
		unix.Close(d.fd)
		return -1, d.st, unix.EPERM
	}
	return d.fd, d.st, nil
}

func (w *coachWalk) verify(rel string, ino uint64) (unix.Stat_t, error) {
	if protectedBy(w.env.userAvoid, w.env.Home+"/"+rel, false) {
		return unix.Stat_t{}, unix.EPERM
	}
	var path string
	for _, name := range strings.Split(rel, "/") {
		if !volumeName(name) || strings.Contains(name, "\\") || volumeIgnore(name) {
			return unix.Stat_t{}, unix.EPERM
		}
		if path != "" {
			path += "/"
		}
		path += name
		// Skip a mounted or dataless starting component before opening it.
		var prior unix.Stat_t
		if err := unix.Lstat(w.env.Home+"/"+path, &prior); err != nil {
			return unix.Stat_t{}, err
		}
		if prior.Mode&unix.S_IFMT != unix.S_IFDIR || prior.Dev != w.dev || prior.Flags&0x40000000 != 0 || w.reserved[prior.Ino] {
			return unix.Stat_t{}, unix.EPERM
		}
		fd, st, err := w.open(path, prior.Ino)
		if err != nil {
			return unix.Stat_t{}, err
		}
		unix.Close(fd)
		if path == rel && (ino == 0 || ino == st.Ino) {
			return st, nil
		}
	}
	return unix.Stat_t{}, unix.EPERM
}

// Report per-file allocation, including shared APFS extents. Neither the
// sum nor either age subset is a measurement of reclaimable space.
func (w *coachWalk) account(r *coachBucket, v volumeEntry, nanos int64) {
	if v.links != 1 || !v.certain || v.alloc < 0 || r.Bytes > math.MaxInt64-v.alloc ||
		!coachHexName(v.name) && (!backupName(v.name) || unsafeLibName.MatchString(v.name) || strings.EqualFold(v.name, "preferences")) {
		w.skip(r)
		return
	}
	if len(w.pauses) > 0 {
		f := goalFile{stat: unix.Stat_t{Dev: v.dev, Ino: v.inode, Btim: unix.Timespec{Sec: v.birth, Nsec: nanos}}}
		if nanos < 0 || nanos >= 1e9 || w.pauses[pauseKey(&f)] > 0 {
			w.skip(r)
			return
		}
	}
	w.seen[v.inode] = true
	r.Bytes += v.alloc
	r.Files++
	format := volumeFormat(v.name)
	if r.Formats == nil {
		r.Formats = make(map[string]int64)
	}
	r.Formats[format] += v.alloc
	if r.Kind == "cache" && !r.hasModel && format == "model" {
		r.hasModel = true
	}
	if v.mod > 0 && v.mod <= w.now && w.now-v.mod < 86400 {
		r.Recent += v.alloc
	}
	if idle := v.idleDays(w.now); idle < 0 {
		w.skip(r)
	} else if idle >= 14 {
		r.Cold += v.alloc
	}
}

// A new file in the same cache may be observed on a later page. A
// different directory at this path invalidates all of the row's pages.
func (w *coachWalk) validPage(p *coachPage) bool {
	d := p.dir
	path := w.env.Home + "/" + d.rel
	var st unix.Stat_t
	if !goalSameDir(p.fd, path) || unix.Fstat(p.fd, &st) != nil || st.Dev != w.dev || st.Uid != w.uid ||
		st.Ino != d.ino || st.Flags&0x40000000 != 0 || st.Mode&0022 != 0 || !goalLocalFolder(path, d.ino) {
		w.skip(d.row)
		if d.row != nil {
			d.row.ino = 0
		}
		return false
	}
	if st.Ctim != p.stat.Ctim {
		w.changed(d.row)
		if d.row == nil || d.row.ino == 0 {
			return false
		}
	}
	p.stat = st
	return true
}

func (w *coachWalk) read(q *coachQueue, d coachDir, end time.Time) {
	path := w.env.Home + "/" + d.rel
	var fd int
	var st unix.Stat_t
	if p := q.page; p != nil {
		if !w.validPage(p) {
			q.close()
			return
		}
		st = p.stat
		fd, q.page = p.fd, nil
	} else {
		var err error
		fd, st, err = w.open(d.rel, d.ino)
		if err != nil || w.seen[d.ino] {
			if fd >= 0 {
				unix.Close(fd)
			}
			w.skip(d.row)
			return
		}
		w.seen[d.ino] = true
		if d.row != nil && d.row.ino == d.ino {
			d.row.stamp = st.Ctim
		}
	}
	defer func() {
		if q.page == nil {
			unix.Close(fd)
		}
	}()
	check := w.parents[pathKey(path)]
	dir := observedDirectory{fd: fd, st: st}
	start := w.visited
	stop := func() bool {
		if w.stopped() {
			return true
		}
		if !time.Now().Before(end) && w.visited > start {
			q.page = &coachPage{dir: d, fd: fd, stat: st}
			return true
		}
		return false
	}
	for v, ok := range dir.records(w.buf, stop) {
		// A last bulk response can contain thousands of entries.
		// Stop inside that page so partial results remain valid.
		if w.visited >= coachVisitLimit {
			w.skip(d.row)
			return
		}
		w.visited++
		if !ok || v.uid != w.uid || v.dev != w.dev || v.flags != 0 || w.reserved[v.inode] || w.seen[v.inode] ||
			volumeIgnore(v.name) || check && w.avoid[pathKey(path+"/"+v.name)] {
			if d.row != nil || !ok {
				w.skip(d.row)
			}
			continue
		}
		if q.base == coachAdobeAudio {
			ext := strings.ToLower(filepath.Ext(v.name))
			if v.kind != vmRegular || ext != ".pek" && ext != ".cfa" {
				w.skip(d.row)
				continue
			}
		}
		if v.kind == vmRegular {
			if d.row != nil {
				w.account(d.row, v, v.generation.birth)
				if w.review != nil && w.seen[v.inode] {
					w.review.accept(d, v)
				}
			}
			continue
		}
		if v.kind != vmDirectory || d.depth >= 30 || len(d.rel)+len(v.name) > 1600 || len(q.todo) >= 8192 {
			w.skip(d.row)
			continue
		}
		child := coachDir{rel: d.rel + "/" + v.name, ino: v.inode, depth: d.depth + 1, row: d.row}
		if w.review != nil && !reviewChild(q, d, &child, v.name) {
			continue
		}
		if w.route(q, d, &child, v.name) {
			q.todo = append(q.todo, child)
		} else if d.row != nil {
			w.skip(d.row)
		}
	}
	if q.page == nil {
		if dir.err != nil {
			w.skip(d.row)
		} else if !dir.current() {
			w.validPage(&coachPage{dir: d, fd: fd, stat: st})
		}
	}
}

func (w *coachWalk) scan(guard func() error) bool {
	var queues []*coachQueue
	type rootSpec struct{ base, kind, label string }
	roots := []rootSpec{
		{coachVisuals, "", ""}, {".workbuddy/workspace", "", ""}, {".minimax", "", ""},
		{"Documents", "", ""}, {"IdeaProjects", "", ""}, {"WorkBuddy", "", ""},
		{coachGradle, "", ""}, {npxFolder, "deps", "npx 工具与依赖"},
		{coachAppCache, "cache", "Codex 应用缓存"}, {coachIDEs, "", ""}, {"Library/Caches/Google", "", ""},
		{"Library/Caches", "", ""}, {".cache", "", ""},
		{".npm/_cacache", "cache", "npm 下载缓存"}, {".cargo/registry/cache", "cache", "Cargo 下载缓存"},
		{"Library/Developer/Xcode/DerivedData", "build", "Xcode 构建与索引"},
	}
	// Fixed local roots only. Do not enumerate home, IDE settings or the
	// enclosing Application Support folder to look for more candidates.
	primary := len(roots)
	roots = append(roots,
		rootSpec{"go/pkg/mod/cache/download", "cache", "Go 模块下载缓存"},
		rootSpec{"Library/pnpm/store", "deps", "pnpm 共享依赖"},
		rootSpec{coachBun, "deps", "Bun 共享依赖"},
		rootSpec{coachAdobeAudio, "cache", "Adobe 音频缓存"},
	)
	projects := len(roots)
	for _, base := range []string{"Developer", "Development", "Projects", "Code", "Repos", "workspace", "dev",
		"AndroidStudioProjects", "PyCharmProjects", "WebStormProjects", "GoLandProjects"} {
		roots = append(roots, rootSpec{base: base})
	}
	if w.review != nil && w.review.folder == "" {
		// These are already configured project roots. Never use a configured
		// parent to bypass the safeguards on a more specific first-party root.
		for _, root := range w.env.projectRoots() {
			if w.stopped() || len(roots) >= 72 {
				w.skip(nil)
				break
			}
			rel, err := filepath.Rel(w.env.Home, root)
			if err != nil || !reviewLocalPath(rel) {
				continue
			}
			duplicate := false
			for _, known := range roots {
				if overlaps(w.env.rel(known.base), root) {
					duplicate = true
					break
				}
			}
			if duplicate {
				continue
			}
			check := goalFolderScan{reader: &goalScan{e: w.env, dev: w.dev}, folder: root}
			if check.allowed(true) {
				roots = append(roots, rootSpec{base: rel})
			}
		}
	}
	if w.review != nil && w.review.folder != "" {
		folder := w.review.folder
		roots = []rootSpec{{folder, "workspace", filepath.Base(folder)}}
		primary, projects = 1, 0
	}
	for i, spec := range roots {
		if w.review != nil && i < projects && !reviewRoot(spec.base) {
			continue
		}
		if w.stopped() {
			w.skip(nil)
			break
		}
		root, err := w.verify(spec.base, 0)
		if err != nil {
			if err != unix.ENOENT {
				w.skip(nil)
			}
			continue
		}
		q := &coachQueue{base: spec.base, extra: i >= primary,
			project: i >= projects || spec.base == "Documents" || spec.base == "IdeaProjects" || spec.base == "WorkBuddy"}
		defer q.close()
		d := coachDir{rel: spec.base, ino: root.Ino}
		if spec.kind != "" && !w.bucket(q, &d, spec.kind, spec.label) {
			continue
		}
		q.todo = []coachDir{d}
		queues = append(queues, q)
	}
	// Rotate across independent roots; breadth-first traversal gives each
	// task a first reading before we descend into a large dependency tree.
	var nextProgress time.Time
	for len(queues) > 0 && !w.stopped() {
		if guard() != nil {
			return false
		}
		next := queues[:0]
		// While primary roots are still active all additional roots share
		// one slice. Once only these roots remain they get full slices.
		extras := 0
		for _, q := range queues {
			if q.extra {
				extras++
			}
		}
		for _, q := range queues {
			// Transforms and npm installations can have thousands of
			// shallow folders with no data until several levels down.
			deep := q.base == coachGradle || q.base == npxFolder
			slice := 12 * time.Millisecond
			if q.extra && extras < len(queues) {
				slice /= time.Duration(extras)
			}
			if w.review != nil && q.base == coachVisuals {
				slice *= 3
			}
			if deep {
				slice *= 2
			}
			end := minDeadline(w.until, slice)
			for (q.page != nil || len(q.todo) > 0) && !w.stopped() && time.Now().Before(end) {
				var d coachDir
				if q.page != nil {
					d = q.page.dir
				} else if deep && q.todo[0].row != nil {
					i := len(q.todo) - 1
					d, q.todo[i] = q.todo[i], coachDir{}
					q.todo = q.todo[:i]
				} else {
					d, q.todo[0] = q.todo[0], coachDir{}
					q.todo = q.todo[1:]
				}
				w.read(q, d, end)
			}
			if q.page != nil || len(q.todo) > 0 {
				next = append(next, q)
			}
		}
		queues = next
		// The CLI's silence timer is shorter than a requested deep look.
		// A real traversal milestone carries counts only, never a path.
		if now := time.Now(); w.visited > 0 && !now.Before(nextProgress) {
			w.env.inspectionProgress("volumeWalk", w.visited, 0)
			nextProgress = now.Add(time.Second)
		}
	}
	for _, q := range queues {
		if q.page != nil {
			w.validPage(q.page)
			w.skip(q.page.dir.row)
		}
		for _, d := range q.todo {
			w.skip(d.row)
		}
	}
	return guard() == nil
}

func (w *coachWalk) result() []CoachSource {
	sort.Slice(w.rows, func(i, j int) bool {
		a, b := w.rows[i], w.rows[j]
		if a.Bytes != b.Bytes {
			return a.Bytes > b.Bytes
		}
		if (a.family == "") != (b.family == "") {
			return a.family != ""
		}
		return a.Folder < b.Folder
	})
	// Preserve the largest representative of each tool when one family
	// dominates the list. Paths are rechecked just before being surfaced.
	var result []CoachSource
	shown, required := map[string]bool{"": true}, make(map[string]bool)
	for _, r := range w.rows {
		if r.Bytes <= 0 {
			break
		}
		if shown[r.family] && len(result) >= coachMaxSources {
			w.skip(nil)
			continue
		}
		if r.ino == 0 {
			w.skip(nil)
			continue
		}
		after, err := w.verify(r.Folder, r.ino)
		if err != nil {
			w.skip(nil)
			continue
		}
		if after.Ctim != r.stamp {
			w.changed(r)
			if r.ino == 0 {
				continue
			}
		}
		if len(result) >= coachMaxSources {
			w.skip(nil)
			for i := len(result) - 1; i >= 0; i-- {
				if !required[result[i].Folder] {
					result = append(result[:i], result[i+1:]...)
					break
				}
			}
		}
		if !shown[r.family] {
			required[r.Folder] = true
		}
		shown[r.family] = true
		if r.Kind == "cache" && r.hasModel {
			r.Kind = "runtime"
			r.Label = filepath.Base(r.Folder) + " · 本地运行数据"
			r.Reason = "这里还发现了模型或计算数据文件。"
			r.Cost = "离线运行可能需要这些资源，本地训练结果也可能只有一份。"
		}
		if r.changing {
			r.Cold = 0
			r.Reason = "查看期间这里仍在变化，只统计了已观察到的文件。"
		}
		var key [28]byte
		binary.BigEndian.PutUint32(key[:4], uint32(after.Dev))
		binary.BigEndian.PutUint64(key[4:12], after.Ino)
		binary.BigEndian.PutUint64(key[12:20], uint64(after.Btim.Sec))
		binary.BigEndian.PutUint64(key[20:], uint64(after.Btim.Nsec))
		hash := sha256.Sum256(key[:])
		r.Identity = hex.EncodeToString(hash[:16])
		r.Changing = r.changing
		result = append(result, r.CoachSource)
	}
	return result
}

func newCoachWalk(ctx context.Context, env *Env, deadline time.Time) (*coachWalk, func() error) {
	if env == nil || env.Now == nil || ctx.Err() != nil || !time.Now().Before(deadline) || env.Home == "/" || !plainPath(env.Home, false) {
		return nil, nil
	}
	// Recovery recipes have their own directory separate from the ledger.
	track := filepath.Join(env.DataDir, trackDir)
	prior, priorErr := fingerprint(track)
	source, err := env.inventory(ctx, deadline, inventoryScope{finalCheck: time.Second, current: func() bool {
		current, err := fingerprint(track)
		return os.IsNotExist(priorErr) && os.IsNotExist(err) || priorErr == nil && err == nil && prior.matches(current)
	}})
	if err != nil {
		return nil, nil
	}
	w := coachWalk{source: source, ctx: ctx, env: source.e, dev: source.dev, uid: uint32(os.Getuid()), now: source.now,
		pauses: source.pauses, reserved: source.reserved, avoid: source.avoid, parents: source.avoidParent,
		until: deadline.Add(-min(50*time.Millisecond, time.Until(deadline)/8)), buf: make([]byte, 64<<10), seen: source.seen}
	return &w, source.guard
}

func coachSources(ctx context.Context, env *Env, deadline time.Time) ([]CoachSource, bool) {
	w, guard := newCoachWalk(ctx, env, minDeadline(deadline, 30*time.Second))
	if w == nil {
		return nil, true
	}
	if !w.scan(guard) {
		return nil, true
	}
	rows := w.result()
	if guard() != nil {
		return nil, true
	}
	return rows, w.limited
}
