package forage

import (
	"bytes"
	"path/filepath"
	"strings"
	"time"
)

// Every old block is assigned to exactly one role before any filters are
// applied. A role describes what would be lost, not permission to delete.
func (a *VolumeAge) add(days, n int64) {
	if days >= 7 {
		a.Week += n
	}
	if days >= 30 {
		a.Month += n
	}
	if days >= 90 {
		a.Quarter += n
	}
}

func (e volumeEntry) idleDays(now int64) int64 {
	stamp := max(e.birth, e.mod, e.access, e.change)
	if min(e.birth, e.mod, e.access, e.change) <= 0 || stamp > now {
		return -1
	}
	return (now - stamp) / 86400
}

func volumeTrialKind(kind string) bool {
	switch kind {
	case "work", "delivery", "deliveries", "project", "frames", "downloads":
		return true
	}
	return false
}

func localJobRoot(rel string) bool {
	return strings.HasPrefix(rel, "Documents/Codex/") || strings.HasPrefix(rel, "Documents/ChatGPT/")
}

func volumeRole(a *volumeBucket, base, name string) string {
	switch a.Kind {
	case "delivery", "deliveries":
		return "delivery"
	case "downloads":
		return "download"
	case "frames":
		return "frames"
	}
	inside := strings.ToLower(strings.TrimPrefix(base, a.path) + "/" + name)
	if strings.Contains(inside, "/.") {
		return "internal"
	}
	if containsAny(inside, "/backups/", "/backup/", "/originals/", "/master/", "/masters/", "/original_media/", "/footage/", "/assets/", "/source/", "/inputs/", "/raw/", "/checkpoints/", "/models/", "/备份/", "/母版", "/成片/", "/原图/", "/原画/", "/素材/", "/存档/", "/snapshots/", "/history/", "/outputs/", "/releases/") {
		return "original"
	}
	ext := strings.ToLower(filepath.Ext(name))
	switch ext {
	// Explanatory metadata only. Do not broaden volumeFormat or the
	// allowed content-comparison and cleanup formats along with it.
	case ".json", ".jsonl", ".ndjson", ".xml", ".yaml", ".yml", ".toml", ".plist", ".csv", ".tsv", ".parquet", ".feather", ".meta", ".config", ".ini":
		return "record"
	case ".log", ".trace", ".logarchive", ".ips", ".crash":
		return "log"
	case ".bin", ".u16", ".u32", ".i16", ".i32", ".f16", ".f32", ".f64", ".dat":
		return "binary"
	case ".mesh", ".geo", ".vertices", ".indices", ".hgt", ".ply", ".stl", ".usdz", ".usda", ".usdc", ".abc", ".shadergraph", ".vdb", ".bgeo", ".las":
		return "geometry"
	case ".java", ".cs", ".ts", ".tsx", ".jsx", ".py", ".pyi", ".swift", ".kt", ".kts", ".go", ".rs", ".c", ".h", ".cpp", ".cc", ".hpp", ".m", ".mm", ".sh", ".zsh", ".vue", ".svelte", ".dart", ".metal", ".wgsl", ".shader", ".glsl", ".lua", ".rb":
		return "code"
	case ".bak", ".backup", ".old":
		return "original"
	case ".asset", ".prefab", ".anim", ".bvh", ".unity", ".unitypackage", ".shadersubgraph", ".scenetemplate", ".dds", ".bsp", ".pak", ".uasset", ".umap", ".mat", ".unity3d":
		return "scene"
	case ".pdf", ".md", ".txt", ".rtf", ".doc", ".docx", ".ppt", ".pptx", ".xls", ".xlsx", ".pages", ".numbers", ".keynote", ".epub", ".odt", ".ods":
		return "document"
	case ".tif", ".bmp", ".avif", ".heif", ".hdr", ".apng", ".ico", ".svg", ".jp2", ".dng", ".cr2", ".cr3", ".nef", ".arw", ".raf":
		return "image"
	case ".m4a", ".ogg", ".aif", ".aiff", ".avi", ".mpg", ".mpeg", ".opus", ".caf", ".mxf":
		return "media"
	case ".ttf", ".ttc", ".otf", ".woff", ".woff2":
		return "font"
	case ".dll", ".exe", ".aar", ".dylib", ".jar", ".so", ".a", ".lib", ".class", ".node", ".pyd":
		return "program"
	case ".npy", ".npz":
		return "array"
	case ".h264", ".gray", ".f32le", ".rgba", ".pcmraw", ".yuv", ".rgb", ".ppm", ".h265", ".hevc":
		return "raw"
	case ".html", ".htm", ".js", ".mjs", ".css", ".wasm":
		return "web"
	case ".pcm", ".swiftmodule", ".pyc", ".o", ".objcache":
		return "compiled"
	case ".part", ".partial", ".crdownload", ".download":
		return "partial"
	}
	switch volumeFormat(name) {
	case "model", "source", "disk", "database", "pack":
		return "source"
	case "installer", "archive":
		return "package"
	case "image":
		if frameImage.MatchString(name) || numberedStill.MatchString(name) || frameFolder.MatchString(filepath.Base(base)) {
			return "frames"
		}
		return "image"
	case "media":
		return "media"
	}
	return "other"
}

func (a *volumeBucket) noteIdle(v volumeEntry, base string, days int64) {
	if days < 7 || v.private <= 0 || a.Area != "home" || !volumeTrialKind(a.Kind) {
		return
	}
	if a.Idle == nil {
		a.Idle = make(map[string]VolumeAge)
	}
	role := volumeRole(a, base, v.name)
	span := a.Idle[role]
	span.add(days, v.private)
	a.Idle[role] = span
}

func (w *volumeWalk) noteModule(a *volumeBucket, path, name string) {
	if !w.out.Compared || a.Kind != "work" || !localJobRoot(a.Folder) || filepath.Dir(path) != a.path ||
		!swiftCacheName.MatchString(name) || len(w.modules) >= 32 || !goalComponent(filepath.Base(a.path)) ||
		protectedBy(w.e.userAvoid, path, true) {
		return
	}
	w.modules = append(w.modules, volumeModule{a, path})
}

type volumeModule struct {
	a    *volumeBucket
	path string
}

// No automatic route accepts this evidence. A non-indexed cache is
// recognised only if it has a Swift stamp, binary Swift interfaces and
// multiple Clang module objects. Reuse all path, layout and activity checks.
func (w *volumeWalk) finishModules() {
	if !w.out.Compared || !w.out.ActivityKnown || w.out.Limited {
		return
	}
	end := minDeadline(w.until, 6*time.Second)
	for _, m := range w.modules {
		if w.stop() || time.Now().After(end) {
			return
		}
		a := m.a
		if a.Partial || a.Detail != "" || w.open[pathKey(a.path)] || protectedBy(w.e.userAvoid, m.path, true) ||
			!w.e.eligibleFolder(m.path, w.dev) || !w.e.eligibleFolder(a.path, w.dev) || temporaryCheckout(w.e.Home, m.path) {
			continue
		}
		n := a.Idle["compiled"]
		if n.Week == 0 {
			continue
		}
		facts, recent := compilerLayoutEvidence(w.e, a.path, m.path, false, end, true)
		if recent || facts.Bytes <= 0 || facts.Bytes != n.Week || a.Mix["compiled"] != n.Week || facts.recentAt.IsZero() ||
			w.now-facts.recentAt.Unix() < 7*86400 || w.stop() {
			continue
		}
		a.Idle["modules"] = n
		delete(a.Idle, "compiled")
		a.Evidence = "swiftModules"
		a.Detail = "已核对 " + filepath.Base(m.path) + " 的模块签名与目录结构。仅列出至少 7 天未见读写的编译模块。确认源工程和工具链能重新编译后再清理，保留同目录的脚本与作品。"
	}
}

func volumeWeb(a *volumeBucket, base, name string) bool {
	if (a.Kind != "work" && a.Kind != "delivery") || !localJobRoot(a.Folder) {
		return false
	}
	ext := strings.ToLower(filepath.Ext(name))
	if ext != ".html" && ext != ".js" {
		return false
	}
	rel := strings.TrimPrefix(base+"/"+name, "/")
	return goalKind(rel, a.Kind == "delivery") == "离线预览" || ext == ".html" && reportDirectory(rel)
}

func volumeWebHeader(name string, b []byte) bool {
	head := bytes.TrimSpace(bytes.TrimPrefix(b, []byte{0xef, 0xbb, 0xbf}))
	switch strings.ToLower(filepath.Ext(name)) {
	case ".html":
		return bytes.HasPrefix(bytes.ToLower(head), []byte("<!doctype html>")) || bytes.HasPrefix(bytes.ToLower(head), []byte("<html"))
	case ".js":
		return bytes.HasPrefix(head, []byte("document.currentScript.accept("))
	}
	return true
}

func volumeHasSize(a *volumeBucket, v volumeEntry, now int64) bool {
	if v.logical >= 1<<20 && v.logical <= 4<<30 {
		return true
	}
	if v.logical < 256<<10 || v.logical >= 1<<20 || v.idleDays(now) < 7 || volumeFormat(v.name) != "image" {
		return false
	}
	if a.Kind == "work" && localJobRoot(a.Folder) {
		return true
	}
	// For ordinary projects compare smaller images only after the same
	// sibling discovery as the goal scan. No expansion to arbitrary folders.
	return a.paired && v.logical >= goalFloor(strings.ToLower(filepath.Ext(v.name)))
}

// The labels describe the strongest caution anywhere in the group.
// In particular an in-use, backup or delivery path cannot turn into
// a candidate just because another path sorts ahead of it.
func (w *volumeWalk) copyReason(vs []volumeFile) string {
	if !w.out.ActivityKnown || w.out.Limited {
		return "unknown"
	}
	var small, active, system, sequence, asset, archive, project, recent, work, output, protected, program, raw, wave bool
	for _, v := range vs {
		n := v.e.name
		typ := volumeFormat(n)
		active = active || w.open[pathKey(v.path)] || w.open[pathKey(v.a.path)]
		system = system || v.a.Kind == "scratch" || v.a.Kind == "build"
		sequence = sequence || v.a.Kind == "frames" || typ == "image" && (numberedStill.MatchString(n) || frameImage.MatchString(n) || frameFolder.MatchString(filepath.Base(filepath.Dir(v.path))))
		low := strings.ToLower(v.path)
		ext := filepath.Ext(low)
		small = small || v.e.logical < goalFloor(ext)
		raw = raw || ext == ".f32le" || ext == ".rgba"
		wave = wave || ext == ".wav"
		protected = protected || containsAny(low, "/history/", "/archive", "/backup", "/snapshots/", "/备份", "/before-", "存档", "恢复点", "/versions/", "/快照")
		asset = asset || typ == "source" || typ == "disk" || typ == "model" && !strings.HasSuffix(low, ".npy") && !strings.HasSuffix(low, ".npz")
		archive = archive || typ == "installer" || typ == "archive"
		program = program || typ == "compiled"
		project = project || v.a.Kind == "project" || v.a.Kind == "downloads"
		recent = recent || v.e.idleDays(w.now) < 7
		work = work || v.a.Kind == "work"
		output = output || v.a.Kind == "delivery" || v.a.Kind == "deliveries"
	}
	switch {
	case active:
		return "busy"
	case protected:
		return "history"
	case system || program:
		return "runtime"
	case sequence:
		return "sequence"
	case asset:
		return "source"
	case archive:
		return "release"
	case project:
		return "project"
	case !work && output:
		return "delivery"
	case raw || wave && !output:
		return "raw"
	case work && small:
		return "small"
	case recent:
		return "recent"
	case work:
		return "work"
	default:
		return "unknown"
	}
}
