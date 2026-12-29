package forage

// Creator inventories are for inspection only. Neither their paths nor
// duplicate proofs can become a staging token or a cleanup selector.
import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

type creatorSource struct{ root, label string }
type creatorScan struct {
	e                *Env
	deadline         time.Time
	device           uint64
	seen             map[string]bool
	sequences        map[string]bool
	rows             []DiskItem
	refs             map[string]int
	named            map[string]int
	groups           map[string]*DiskItem
	limited          bool
	visits, metadata int
}

func (e *Env) creatorFolder(path string) bool {
	if !e.insideHome(path) || !plainPath(path, false) || protectedBy(e.userAvoid, path, false) {
		return false
	}
	rel, err := filepath.Rel(e.Home, path)
	if err != nil || !filepath.IsLocal(rel) {
		return false
	}
	for _, p := range strings.Split(rel, string(os.PathSeparator)) {
		if strings.HasPrefix(p, ".") || p == "node_modules" || p == "vendor" || !utf8.ValidString(p) {
			return false
		}
		switch strings.ToLower(filepath.Ext(p)) {
		case ".app", ".bundle", ".photoslibrary", ".framework", ".fcpbundle", ".vmwarevm":
			return false
		}
	}
	for _, root := range builtinProtect {
		if root != "Documents" && root != "Pictures" && root != "Music" && overlaps(e.rel(root), path) {
			return false
		}
	}
	if overlaps(e.rel("Library"), path) || overlaps(e.rel("Applications"), path) {
		return false
	}
	h, err := fingerprint(e.Home)
	if err != nil {
		return false
	}
	p, err := fingerprint(path)
	return err == nil && p.IsDir && p.Device == h.Device && locallyAvailable(path)
}

// The client can add one explicitly picked local folder for this inquiry.
// It is not persisted, indexed by the agent or passed to ordinary disk actions.
func CreatorOverview(env *Env, budget time.Duration, folder string, compare bool) (*DiskReport, error) {
	c := *env
	c.creatorFolderOnce = folder
	c.compareModels = compare
	return diskReport(&c, budget, true)
}
func (r *DiskReport) inspectCreators(e *Env, deadline time.Time) {
	home, err := fingerprint(e.Home)
	if err != nil {
		return
	}
	s := creatorScan{e: e, sequences: map[string]bool{}, device: home.Device, deadline: deadline, seen: map[string]bool{}, refs: map[string]int{}, named: map[string]int{}, groups: map[string]*DiskItem{}}
	for i := range r.Items {
		v := &r.Items[i]
		s.seen[pathKey(v.Path)] = true
		if v.Group == "sequence" {
			s.sequences[pathKey(v.Path)] = true
		}
		if v.Category != "" && creatorModelBin(v.Path) {
			v.Category = "模型数据块"
		}
		if v.Category != "" && (isCreatorProject(v.Path) || (e.creatorFolderOnce != "" && contains(e.creatorFolderOnce, v.Path))) {
			v.ReviewOnly = true
			v.Origin = "自选工作区"
			v.Reason = "创作文件只查看，不移动或删除。"
			if strings.Contains(pathKey(v.Path), "/comfyui/") {
				v.Origin = "ComfyUI"
			}
		}
		if v.isModel() && v.Composition == nil {
			v.ReviewOnly = true
			if !finishedModel(v.Path) {
				v.Category = "未完成下载"
				v.Reason = "仍有下载标记，不能判作完整模型。"
				v.Origin = "下载中"
				continue
			}
		}
		if v.Origin == "" && (v.Category == "AI 模型" || v.Category == "模型数据块") {
			v.Origin = "独立模型文件"
			v.ReviewOnly = true
		} else if v.Category != "" && (contains(e.rel(codexWork), v.Path) || contains(e.rel(chatWork), v.Path)) {
			v.Origin = "创作工作区"
		}
	}
	sources := []creatorSource{
		{".ollama/models", "Ollama"}, {".lmstudio/models", "LM Studio"},
		{".cache/lm-studio/models", "LM Studio"}, {".cache/huggingface/hub", "Hugging Face"},
		{"Documents/ComfyUI", "ComfyUI"}, {"ComfyUI", "ComfyUI"}, {"Desktop/ComfyUI", "ComfyUI"},
		{"stable-diffusion-webui", "Stable Diffusion"}, {"Documents/stable-diffusion-webui", "Stable Diffusion"},
		{"Documents/InvokeAI", "InvokeAI"}, {"Documents/Studio/work", "Studio 工作区"},
	}
	if e.creatorFolderOnce != "" {
		rel, _ := filepath.Rel(e.Home, e.creatorFolderOnce)
		sources = append(sources, creatorSource{rel, "自选工作区"})
	}
	// Walk only known outputs below the same projects as our work inventory.
	// They are never candidates for a move.
	for _, pair := range []struct {
		root, label string
		depth       int
	}{{chatWork, "ChatGPT 交付目录", 1}, {codexWork, "Codex 交付目录", 2}} {
		base := e.rel(pair.root)
		if protectedBy(e.userAvoid, base, false) || !plainPath(base, false) {
			continue
		}
		_ = filepath.WalkDir(base, func(p string, d fs.DirEntry, err error) error {
			if time.Now().After(deadline) || len(sources) > 300 {
				s.limited = true
				return fs.SkipAll
			}
			if err != nil || !d.IsDir() {
				return nil
			}
			if strings.HasPrefix(d.Name(), ".") || protectedBy(e.userAvoid, p, false) || !locallyAvailable(p) {
				return fs.SkipDir
			}
			if p == base {
				return nil
			}
			sub, _ := filepath.Rel(base, p)
			if pair.depth == 2 && !strings.Contains(sub, "/") && !visibleForReview(sub, true, true) {
				return fs.SkipDir
			}
			if strings.Count(sub, "/")+1 >= pair.depth {
				sources = append(sources, creatorSource{filepath.Join(pair.root, sub, "outputs"), pair.label})
				return fs.SkipDir
			}
			return nil
		})
	}
	for _, source := range sources {
		if time.Now().After(deadline) || s.visits >= 120000 {
			s.limited = true
			break
		}
		s.walk(source)
	}
	// Eliminate overlapping summary rows (notably .cache/huggingface).
	// Do not turn the remainder of a mixed cache into an actionable target.
	items := make([]DiskItem, 0, len(r.Items))
	for _, v := range r.Items {
		if v.Composition != nil && !v.Actionable {
			var represented int64
			for _, w := range s.rows {
				if contains(v.Path, w.Path) {
					represented += w.Bytes
				}
			}
			if represented > 0 {
				if v.Bytes <= represented {
					continue
				}
				v.Bytes -= represented
				v.Composition = nil
				v.Title += " · 其余内容"
				v.Reason = "已扣除单列的模型文件。其余内容留在原处。"
			}
		}
		if c := v.Composition; c != nil && c.Main == "模型权重" && !v.Actionable && c.Bytes > 0 && c.Bytes <= v.Bytes {
			model := v
			model.Bytes = c.Bytes
			model.ReviewOnly = true
			model.Origin = "缓存中的模型"
			model.Title += " · 模型权重"
			model.Composition = &CacheBreakdown{Main: c.Main, Bytes: c.Bytes}
			items = append(items, model)
			if v.Bytes == c.Bytes {
				continue
			}
			v.Bytes -= c.Bytes
			v.Composition = nil
			v.Title += " · 其余内容"
			v.Reason = "已扣除单列的模型权重。其余内容留在原处。"
		}
		items = append(items, v)
	}
	r.Items = items
	for _, row := range s.groups {
		if row.Bytes >= 16*mb && !s.seen[pathKey(row.Path)] {
			row.Reason = fmt.Sprintf("同目录 %d 个较小的生成文件。按类型合计，保留全部内容。", row.FileCount)
			row.Exact = !s.limited
			r.Items = append(r.Items, *row)
		}
	}
	annotateClones(s.rows, deadline)
	r.Items = append(r.Items, s.rows...)
	for i := range r.Items {
		v := &r.Items[i]
		if !v.isModel() {
			continue
		}
		v.RefCount = s.refs[pathKey(v.Path)]
		switch {
		case v.RefCount > 0:
			v.Reason = fmt.Sprintf("发现 %d 处清单或快照引用，建议保留。", v.RefCount)
		case s.named[strings.ToLower(filepath.Base(v.Path))] > 0:
			v.Reason = "工作流提到同名模型，可能仍在使用，建议保留。"
			v.Mentioned = true
		default:
			v.Reason = "未确认引用关系。仅凭时间无法判断模型是否有用，先保留。"
		}
	}
	if e.compareModels {
		s.compare(r.Items)
	}
	if s.limited {
		r.Notes = append(r.Notes, "部分创作目录、模型引用或副本未能完整核实，按保留处理。")
	}
	r.ModelsChecked = e.compareModels
}

func (v DiskItem) isModel() bool {
	return v.Category == "AI 模型" || v.Category == "模型数据块" || v.Composition != nil && v.Composition.Main == "模型权重"
}

func (s *creatorScan) walk(source creatorSource) {
	root := s.e.rel(source.root)
	if protectedBy(s.e.userAvoid, root, false) || !plainPath(root, false) {
		return
	}
	isHF := source.label == "Hugging Face"
	isOllama := source.label == "Ollama"
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		s.visits++
		if time.Now().After(s.deadline) || s.visits > 120000 {
			s.limited = true
			return fs.SkipAll
		}
		if err != nil {
			s.limited = true
			return nil
		}
		if protectedBy(s.e.userAvoid, p, false) || !utf8.ValidString(p) || p != root && strings.HasPrefix(d.Name(), ".") {
			if d.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		rel, _ := filepath.Rel(root, p)
		lower := "/" + strings.ToLower(rel) + "/"
		if d.Type()&os.ModeSymlink != 0 {
			if isHF && strings.Contains(lower, "/snapshots/") {
				if dest, err := os.Readlink(p); err == nil && !filepath.IsAbs(dest) {
					target := filepath.Clean(filepath.Join(filepath.Dir(p), dest))
					repo := filepath.Join(root, strings.Split(rel, "/")[0], "blobs")
					if filepath.Dir(target) == repo {
						s.refs[pathKey(target)]++
					}
				}
			}
			return nil
		}
		if d.IsDir() {
			if strings.Count(rel, "/") > 10 {
				s.limited = true
				return fs.SkipDir
			}
			if p != root {
				switch strings.ToLower(d.Name()) {
				case "node_modules", "__pycache__", "vendor", "backups", "venv", "venv_linux", "site-packages", "python_embeded", "custom_nodes", "extensions":
					return fs.SkipDir
				}
				switch strings.ToLower(filepath.Ext(d.Name())) {
				case ".app", ".framework", ".bundle", ".photoslibrary", ".fcpbundle", ".vmwarevm", ".sparsebundle":
					return fs.SkipDir
				}
			}
			fp, err := fingerprint(p)
			if err != nil || !fp.IsDir || fp.Device != s.device || !plainPath(p, false) || !locallyAvailable(p) {
				return fs.SkipDir
			}
			return nil
		}
		if p == root || s.seen[pathKey(p)] || s.sequences[pathKey(filepath.Dir(p))] && frameImage.MatchString(d.Name()) {
			return nil
		}
		info, err := d.Info()
		if err != nil || !info.Mode().IsRegular() {
			return nil
		}
		st := info.Sys().(*syscall.Stat_t)
		if fileDevice(st.Dev) != s.device || st.Nlink != 1 || st.Uid != uint32(os.Getuid()) {
			return nil
		}
		if isOllama && strings.HasPrefix(rel, "manifests/") || source.label == "ComfyUI" && strings.Contains(lower, "/workflows/") && strings.HasSuffix(lower, ".json/") {
			s.references(p, info, isOllama)
			return nil
		}
		cat := largeCategory(p)
		size := diskBytes(info)
		if size <= 0 {
			return nil
		}
		if (isOllama && strings.HasPrefix(rel, "blobs/") && strings.HasPrefix(d.Name(), "sha256-")) || (isHF && strings.HasPrefix(rel, "models--") && strings.Contains(lower, "/blobs/")) {
			cat = "模型数据块"
		}
		if creatorModelBin(p) {
			cat = "模型数据块"
		}
		if (cat == "AI 模型" || cat == "模型数据块") && !finishedModel(p) {
			cat = "未完成下载"
		}
		switch cat {
		case "AI 模型", "模型数据块":
			if size < mb {
				return nil
			}
		case "图片与设计", "视频", "音频", "渲染与中间文件", "工程与模型", "未完成下载":
			if cat != "未完成下载" && (isOllama || isHF) {
				return nil
			}
		default:
			return nil
		}
		if !locallyAvailable(p) {
			s.limited = true
			return nil
		}
		usage := "使用记录不全"
		activity := "unknown"
		if age := s.e.Now().Sub(mostRecent(info)); age >= 0 && age < 30*24*time.Hour {
			usage = "近 30 天有活动"
			activity = "recent"
		}
		reason := "生成文件可能是原件，留在原位。"
		if cat == "未完成下载" {
			reason = "存在下载标记，不参加模型查重。"
		}
		if strings.Contains(lower, "/temp/") || strings.Contains(lower, "/tmp/") {
			reason = "临时目录中可能有尚未导出的作品，先保留。"
		}
		if strings.Contains(lower, "/output/") || strings.Contains(lower, "/outputs/") || strings.Contains(source.label, "交付") {
			reason = "可能是交付成片或导出作品，保留原件。"
		}
		v := DiskItem{Group: "creator", Origin: source.label, Title: d.Name(), Path: p, Category: cat, Reason: reason, Bytes: size, Exact: true, ReviewOnly: true, Activity: activity, Usage: usage}
		if size < 16*mb && !v.isModel() {
			key := filepath.Dir(p) + "\x00" + cat
			if s.groups[key] == nil {
				if len(s.groups) >= 160 {
					s.limited = true
					return nil
				}
				v.Path = filepath.Dir(p)
				v.Title = filepath.Base(v.Path) + " · " + cat
				v.Bytes = 0
				v.Activity = "unknown"
				v.Usage = "按目录汇总"
				s.groups[key] = &v
			}
			group := s.groups[key]
			group.Bytes += size
			group.FileCount++
			s.seen[pathKey(p)] = true
			return nil
		}
		if len(s.rows) >= 1200 {
			s.limited = true
			return nil
		}
		s.seen[pathKey(p)] = true
		s.rows = append(s.rows, v)
		return nil
	})
}

// Only local structured metadata can supply a hint. Never emit workflow
// strings, prompts or manifest contents, never open a referenced path.
func (s *creatorScan) references(path string, info fs.FileInfo, ollama bool) {
	if info.Size() <= 0 || info.Size() > 1<<20 || s.metadata+int(info.Size()) > 12<<20 {
		s.limited = true
		return
	}
	s.metadata += int(info.Size())
	parent, err := localParent(path)
	if err != nil {
		return
	}
	defer parent.Close()
	fd, err := unix.Openat(parent.DirFD(), filepath.Base(path), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	same := func() bool {
		st, err := f.Stat()
		return err == nil && st.Mode().IsRegular() && filePrint(path, info).matches(filePrint(path, st))
	}
	if !same() {
		return
	}
	b, err := io.ReadAll(io.LimitReader(f, info.Size()+1))
	if err != nil || int64(len(b)) != info.Size() || !same() {
		return
	}
	if ollama {
		var manifest struct{ Layers []struct{ Digest string } }
		if json.Unmarshal(b, &manifest) != nil {
			return
		}
		for _, layer := range manifest.Layers {
			hex, ok := strings.CutPrefix(layer.Digest, "sha256:")
			if ok && len(hex) == 64 && strings.Trim(hex, "0123456789abcdef") == "" {
				s.refs[pathKey(s.e.rel(".ollama/models/blobs/sha256-"+hex))]++
			}
		}
		return
	}
	var wf any
	if json.Unmarshal(b, &wf) != nil {
		return
	}
	var walk func(any, int)
	walk = func(x any, depth int) {
		if depth > 18 {
			return
		}
		switch x := x.(type) {
		case map[string]any:
			for _, v := range x {
				walk(v, depth+1)
			}
		case []any:
			for _, v := range x {
				walk(v, depth+1)
			}
		case string:
			if len(x) <= 512 && largeCategory(x) == "AI 模型" {
				s.named[strings.ToLower(filepath.Base(strings.ReplaceAll(x, "\\", "/")))]++
			}
		}
	}
	walk(wf, 0)
}

// Compare only when explicitly requested. A size or prefix match is not
// evidence of duplication. Recheck every witness after hashing all peers.
func (s *creatorScan) compare(items []DiskItem) {
	bySize := map[int64][]string{}
	prints := map[string]Fingerprint{}
	indices := map[string]int{}
	for i, item := range items {
		if !item.isModel() || item.Composition != nil || item.FileCount > 0 || protectedBy(s.e.userAvoid, item.Path, false) {
			continue
		}
		fp, err := fingerprint(item.Path)
		if err != nil || fp.IsDir || fp.Size <= 0 || !plainPath(item.Path, false) || !finishedModel(item.Path) {
			s.limited = true
			continue
		}
		prints[item.Path] = fp
		indices[item.Path] = i
		bySize[fp.Size] = append(bySize[fp.Size], item.Path)
	}
	sizes := duplicateSizes(bySize, nil)
	slices.Reverse(sizes)
	budget := duplicateBudget{compareFileBytes: true, deadline: s.deadline, left: 32 << 30}
	group := 0
	for _, size := range sizes {
		paths := bySize[size]
		sort.Strings(paths)
		valid := func(p string) bool { return unchangedLocal(prints[p]) && finishedModel(p) }
		groups := equalContents(paths, nil, func(p string, full bool) (string, bool) {
			if time.Now().After(s.deadline) || !valid(p) {
				s.limited = true
				return "", false
			}
			hash, ok := budget.readHash(p, !full)
			s.limited = s.limited || !ok
			return hash, ok
		})
		sort.Slice(groups, func(i, j int) bool { return groups[i].digest < groups[j].digest })
		for _, result := range groups {
			matches := result.files
			if slices.ContainsFunc(matches, func(p string) bool { return !valid(p) }) {
				s.limited = true
				continue
			}
			group++
			for _, p := range matches {
				v := &items[indices[p]]
				v.Duplicate = group
				v.Reason = fmt.Sprintf("同内容第 %d 组 · 共 %d 份。", group, len(matches)) + v.Reason
				if v.CloneGroup != "" {
					v.Reason += " APFS 存在共享，不计作可释放。"
				}
			}
		}
	}
}

func isCreatorProject(p string) bool {
	lower := pathKey(p)
	return containsAny(lower, "/comfyui/", "/invokeai/", "/stable-diffusion-webui/", "/.lmstudio/", "/.ollama/")
}
func creatorModelBin(p string) bool {
	lower := pathKey(p)
	return strings.HasSuffix(lower, ".bin") && (strings.Contains(lower, "/models/") || strings.Contains(lower, "/checkpoints/"))
}
func finishedModel(p string) bool {
	low := strings.ToLower(filepath.Base(p))
	if partialName(low) || strings.HasSuffix(low, ".incomplete") || strings.Contains(low, "-partial") || hasAnySuffix(low, ".partial", ".tmp", ".aria2") {
		return false
	}
	return sortComplete(p)
}

var errCreatorFolder = errors.New("请选择个人目录内可读取、未受保护的本地工作文件夹，不能选择主目录、资料库、隐藏目录或链接")
