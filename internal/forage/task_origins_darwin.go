package forage

import (
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A label describes the containing folder, never the author of its files.
// Keep this a fixed vocabulary even when a custom folder has the same layout.
func taskOriginLabel(folder string) string {
	root, _, _ := strings.Cut(strings.TrimPrefix(folder, "~/"), "/")
	if label := taskOriginLabels[strings.ToLower(root)]; label != "" {
		return label
	}
	return "本机项目"
}

var taskOriginLabels = map[string]string{
	"codex": "Codex", "chatgpt": "ChatGPT", "workbuddy": "WorkBuddy", "ideaprojects": "IdeaProjects",
	"claude": "Claude", "claude code": "Claude Code", "claudecode": "Claude Code", "gemini": "Gemini",
	"cursor": "Cursor", "windsurf": "Windsurf", "qoder": "Qoder", "trae": "Trae", "opencode": "OpenCode",
	"minimax": "MiniMax", "deepseek": "DeepSeek", "copilot": "Copilot", "kimi": "Kimi", "豆包": "豆包",
	"vscode": "VS Code", "vs code": "VS Code", "visual studio code": "VS Code", "jetbrains": "JetBrains",
	"blender": "Blender", "blender projects": "Blender", "godot": "Godot", "comfyui": "ComfyUI",
	"dongmanmake": "动漫制作", "openmontage": "OpenMontage", "剪映": "剪映", "capcut": "CapCut",
	"adobe": "Adobe", "davinci resolve": "DaVinci Resolve", "remotion": "Remotion",
}

var originPrivate = regexp.MustCompile(`(?i)(?:^|[ ._-])(?:` +
	`auth|oauth|apikey|accounts?|chats?|conversations?|transcripts?|sessions?|messages?|profiles?|preferences|configs?|configurations?|` +
	`storage|databases?|indexeddb|localstorage|sessionstorage|logs?|cache|cloudstorage|icloud|dropbox|onedrive|googledrive|google drive|` +
	`clients?|contracts?|customers?|invoices?|finance|personal|confidential|business|payroll|tax|contacts?|mail|keys?|certificates?|vault|antigravity` +
	`)(?:[ ._-]|$)|聊天|对话|会话|私密|隐私|个人|账号|账户|密钥|凭据|密码|证件|商业|机密|客户|合同|财务|发票|账单|保留|网盘|云盘|坚果云`)

func originSafe(name string) bool {
	return name != "~" && taskName(name) && goalComponent(name) && backupName(name) && !unsafeLibName.MatchString(name) &&
		!originPrivate.MatchString(name) && (strings.EqualFold(name, "outputs") || !protectedArtifactPart(name))
}

func originChild(name string) bool {
	lower := strings.ToLower(name)
	switch lower {
	case "work", "outputs", "lib", "bin", "app", "code", "repos", "resources", "packages", "plugins", "extensions",
		"data", "docs", "documents", "files", "downloads", "containers", "application support", "user data", "user",
		"venv", "site-packages", "third_party", "testdata", "target", "build", "dist", "deriveddata", "temp", "tmp",
		"mobile-updates", "composer", "memory", "chatstorage", "workspacestorage", "globalstorage":
		return false
	}
	switch filepath.Ext(lower) {
	case ".appex", ".plugin", ".xpc", ".kext", ".xcarchive", ".component", ".xcframework", ".prefpane":
		return false
	}
	return !strings.Contains(lower, ".app.") && projectDirectory(name)
}

func originOutput(name string) bool {
	switch strings.ToLower(name) {
	case "outputs", "output", "out", "renders", "render", "exports", "export", "results", "artifacts", "deliverables",
		"preview", "previews", "playblasts", "drafts", "proxies", "渲染", "渲染输出", "预览", "试渲", "导出", "输出", "帧序列":
		return true
	}
	return frameFolder.MatchString(name)
}

func originMarker(name string) bool {
	switch strings.ToLower(name) {
	case "project.json", "project.yaml", "project.yml", "project.godot", "workspace.json", "workflow.json", "render.py", "agents.md",
		"claude.md", "gemini.md", "package.json", "pyproject.toml", "go.mod", "cargo.toml", "pom.xml", "build.gradle":
		return true
	}
	switch strings.ToLower(filepath.Ext(name)) {
	case ".code-workspace", ".uproject":
		return true
	}
	return false
}

func originCreative(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".blend", ".prproj", ".aep", ".aepx", ".drp", ".fcpxml", ".otio", ".c4d", ".kra", ".psd", ".als", ".hip", ".hiplc":
		return true
	}
	return false
}

// Positive list, including in paired work trees. Never count scripts, chat
// transcripts, documents, databases, installed software or opaque archives.
func originMedia(name string) bool {
	switch volumeFormat(name) {
	case "media", "image":
		return true
	}
	switch strings.ToLower(filepath.Ext(name)) {
	case ".glb", ".gltf", ".usdz", ".apng", ".avif", ".tif", ".m4a", ".ogg", ".aiff", ".avi", ".mxf", ".hevc", ".rgba":
		return true
	}
	return originCreative(name)
}

type originDir struct {
	path string
	ino  uint64
}

type taskOrigins struct {
	*taskWalk
	until       time.Time
	limit, dirs int
	buf         []byte
}

// Run after the indexed roots. Share physical identities but never enter
// their evidence maps, output matching, content probes or cleanup paths.
func (w *taskWalk) discoverWorkOrigins() {
	if w.stop() {
		return
	}
	o := taskOrigins{taskWalk: w, buf: make([]byte, 64<<10),
		until: minDeadline(w.g.deadline, min(3*time.Second, time.Until(w.g.deadline)/5)),
		limit: w.out.Visited + min(120000, (2000000-w.out.Visited)/5)}
	for _, root := range []string{"WorkBuddy", "IdeaProjects", "Documents"} {
		if o.done() {
			return
		}
		o.probe(originDir{path: w.g.e.rel(root)}, 0)
	}
}

func (o *taskOrigins) done() bool {
	if o.err != nil || o.ctx.Err() != nil || o.out.Visited >= o.limit || o.dirs >= 1800 || len(o.areas) >= 2048 || time.Now().After(o.until) {
		o.out.OriginLimited = true
		return true
	}
	return false
}

// Only directories are opened. The same bulk APFS metadata and pause identity
// used in taskWalk.walk are sufficient for both recognition and accounting.
// Callbacks collect child identities; traversal happens after this FD closes.
func (o *taskOrigins) read(d originDir, limit int, visit func(volumeEntry)) (unix.Stat_t, bool) {
	var st unix.Stat_t
	if o.done() || len(d.path) > 2400 || o.seen[d.ino] || o.reserved[d.ino] || !o.folder(d.path) {
		return st, false
	}
	dir, err := (directoryScope{dev: o.g.dev, reserved: o.reserved, seen: o.seen, forbidMode: 0022, forbidFlags: ^uint32(0)}).open(d.path, d.ino)
	if err != nil {
		if err != errExcludedDirectory {
			o.out.OriginLimited = true
		}
		return dir.st, false
	}
	defer unix.Close(dir.fd)
	st = dir.st
	o.dirs++
	check := protectedBy(o.g.e.userAvoid, d.path, true)
	for v, ok := range dir.records(o.buf, o.done) {
		o.out.Visited++
		limit--
		if o.out.Visited%10000 == 0 {
			o.g.e.inspectionProgress("taskWalk", o.out.Visited, 0)
			o.err = o.guard()
		}
		if limit < 0 || o.done() {
			o.out.OriginLimited = true
			return st, false
		}
		if !ok || v.dev != st.Dev || v.uid != st.Uid || v.flags != 0 || o.reserved[v.inode] ||
			(v.kind != vmDirectory && (v.kind != vmRegular || v.links != 1 || !v.certain || v.logical <= 0)) ||
			check && protectedBy(o.g.e.userAvoid, d.path+"/"+v.name, false) {
			continue
		}
		visit(v)
	}
	if dir.current() {
		return st, true
	}
	o.out.OriginLimited = true
	return st, false
}

func (o *taskOrigins) area(d originDir) *taskDir {
	a := &taskDir{base: "unindexed"} // cannot match a 64-hex receipt or an empty base
	a.bucket.path, a.bucket.Kind = d.path, "work"
	a.Folder = strings.TrimPrefix(d.path, o.g.e.rel("Documents")+"/")
	if a.Folder == d.path {
		a.Folder = "~/" + strings.TrimPrefix(d.path, o.g.e.Home+"/")
	}
	a.Origin = taskOriginLabel(a.Folder)
	return a
}

func (o *taskOrigins) add(a *taskDir, st unix.Stat_t, layout string) {
	if a.Files == 0 || o.done() || protectedBy(o.g.e.userAvoid, a.bucket.path, true) {
		return
	}
	if !o.folder(a.bucket.path) || !stableEvidence(a.bucket.path, st) {
		o.out.OriginLimited = true
		return
	}
	a.Layout, a.Incomplete = layout, true
	a.born, a.stamp = st.Btim.Sec, taskStamp(&st)
	a.Changed = max(a.Changed, st.Btim.Sec, st.Mtim.Sec, st.Ctim.Sec)
	o.areas = append(o.areas, a)
}

func (o *taskOrigins) probe(d originDir, depth int) {
	var children, products []originDir
	var work, outputs originDir
	var creative, marked bool
	a := o.area(d)
	st, ok := o.read(d, 2048, func(v volumeEntry) {
		if v.kind == vmRegular {
			if depth == 0 {
				return
			}
			if !marked && originMarker(v.name) && originSafe(v.name) {
				marked = true
			}
			if originCreative(v.name) && originSafe(v.name) {
				creative = true
				o.account(a, d.path, v)
			}
			return
		}
		if !originSafe(v.name) {
			return
		}
		sub := originDir{d.path + "/" + v.name, v.inode}
		switch strings.ToLower(v.name) {
		case "codex", "chatgpt":
			if depth == 0 {
				return // existing walks own their complete roots
			}
		case "work":
			work = sub
			return
		case "outputs":
			outputs = sub
		}
		if originOutput(v.name) {
			products = append(products, sub)
		} else if originChild(v.name) {
			children = append(children, sub)
		}
	})
	if !ok {
		return
	}
	if d.path != o.g.e.rel("Documents") && work.ino != 0 && outputs.ino != 0 {
		if !o.seen[work.ino] && o.folder(outputs.path) && !protectedBy(o.g.e.userAvoid, outputs.path, true) {
			o.tasks(work, "paired")
		}
		if depth > 0 {
			return
		}
	}
	// The known animation editor stores one render per child, even when
	// its parent also contains project markers. Keep its app state out.
	if d.path == filepath.Dir(o.g.e.rel(animationWork)) {
		for _, product := range products {
			if product.path == o.g.e.rel(animationWork) {
				o.tasks(product, "project")
			}
		}
	} else if depth > 0 && (creative || marked && len(products) != 0) {
		if protectedBy(o.g.e.userAvoid, d.path, true) {
			return
		}
		layout := "workspace"
		if creative {
			layout = "project"
		}
		for _, product := range products {
			o.collect(a, product, 1)
		}
		o.add(a, st, layout)
		return
	}
	if depth >= 2 {
		switch strings.ToLower(filepath.Base(d.path)) {
		case "projects", "workspace", "workspaces", "项目", "工作区":
			if depth >= 3 {
				return
			}
		default:
			return
		}
	}
	for _, child := range children {
		if o.done() {
			return
		}
		o.probe(child, depth+1)
	}
}

func (o *taskOrigins) tasks(d originDir, layout string) {
	var tasks []originDir
	_, ok := o.read(d, 2048, func(v volumeEntry) {
		if v.kind == vmDirectory && originSafe(v.name) && originChild(v.name) {
			tasks = append(tasks, originDir{d.path + "/" + v.name, v.inode})
		}
	})
	if !ok {
		return
	}
	for _, task := range tasks {
		if o.done() {
			return
		}
		if protectedBy(o.g.e.userAvoid, task.path, true) {
			continue
		}
		a := o.area(task)
		if st, ok := o.collect(a, task, 0); ok {
			o.add(a, st, layout)
		}
	}
}

func (o *taskOrigins) collect(a *taskDir, d originDir, depth int) (unix.Stat_t, bool) {
	var children []originDir
	st, ok := o.read(d, 24000, func(v volumeEntry) {
		if v.kind == vmRegular {
			if originMedia(v.name) && originSafe(v.name) {
				o.account(a, d.path, v)
			}
		} else if originSafe(v.name) && originChild(v.name) {
			children = append(children, originDir{d.path + "/" + v.name, v.inode})
		}
	})
	if !ok {
		a.Partial = true
		return st, false
	}
	a.Changed = max(a.Changed, st.Btim.Sec, st.Mtim.Sec, st.Ctim.Sec)
	for _, child := range children {
		if depth >= 6 || o.done() {
			o.out.OriginLimited, a.Partial = true, true
			break
		}
		o.collect(a, child, depth+1)
	}
	return st, true
}
