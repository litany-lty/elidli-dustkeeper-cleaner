package forage

// Foreground inventory only. Its rows cannot be fed to stage, clear or
// maintenance. An ordinary file need not be a cache or have a replacement.
import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

type PersonalFile struct {
	Path     string `json:"path"`
	Device   int32  `json:"device"`
	Inode    uint64 `json:"inode"`
	Parent   uint64 `json:"parent"`
	Size     int64  `json:"size"`
	Private  int64  `json:"exclusive"`
	Changed  int64  `json:"changed"`
	Modified int64  `json:"modified"`
	Born     int64  `json:"born"`
	Days     int    `json:"days"`
	Quiet    int    `json:"quiet"`
	Block    string `json:"block"`
}
type PersonalGroup struct {
	Kind    string         `json:"kind"`
	Folder  string         `json:"folder"`
	Members []PersonalFile `json:"members"`
	Rank    int            `json:"rank"`
	Output  bool           `json:"output"`
	Peer    string         `json:"peer"`
	Size    int64          `json:"size"`
	Private int64          `json:"exclusive"`
}
type PersonalList struct {
	Rows      []PersonalGroup `json:"rows"`
	Visited   int             `json:"visited"`
	Limited   bool            `json:"limited"`
	Protected int             `json:"protected"`
	Skipped   int             `json:"skipped"`
	Activity  bool            `json:"activity"`
}
type personalWalk struct {
	timeline *historyCollector
	*workRun
	list         PersonalList
	groups       map[string]*PersonalGroup
	roots        map[uint64]bool
	visitedFiles map[uint64]bool
	delivered    map[string]bool
	hits         int
	buf          []byte
}
type personalFolder struct {
	rel   string
	ino   uint64
	depth int
}

var personalNumber = regexp.MustCompile(`[0-9]{3,9}$`)
var personalVersion = regexp.MustCompile(`(?i)([ ._-]v?[0-9]+(?:[.][0-9]+)+(?:[-_.][0-9]+)*)`)
var personalCopy = regexp.MustCompile(`(?i)(?:[ -]*(?:copy|副本)(?: ?[0-9]+)?| ?\([0-9]+\)| ?（[0-9]+）)$`)
var personalID = regexp.MustCompile(`(?i)^(?:[a-f0-9]{8}-[a-f0-9-]{24,}|[a-f0-9]{20,}|v?[0-9]+(?:[.-][0-9]+){1,5})$`)
var personalPhone = regexp.MustCompile(`(?i)(?:^|[-_. /])(?:ota|full[_-]?ota|firmware|rom|miui|payload)(?:[-_. /]|$)`)
var personalTry = regexp.MustCompile(`(?i)(?:^|[/_ .-])(?:preview|playblast|trial|test|proofs?|screenshots?|captures?|outtakes?|drafts?|proxies|samples?)(?:[0-9]*)(?:[ /_.-]|$)|试片|试录|试拍|试渲|样片|草稿|预览|测试|对照|试作|截图|截屏|录屏`)
var personalDelivery = regexp.MustCompile(`(?i)(?:^|[/_ .-])(?:final|deliver(?:ed|y|ables)?|outputs?)(?:[ /_.-]|$)|成片|交付|定稿|最终|母版|无水印|存档|master`)
var personalBuild = regexp.MustCompile(`(?i)(?:^|/)(build|builds|dist|release|releases|outputs|artifacts|exports|out|target)(?:/|$)`)
var personalSecret = regexp.MustCompile(`(?i)password|passwd|secret|credentials|keychain|private[-_ ]?key|wallet|密钥|密码|证件|身份证|助记词`)
var personalRoots = []string{"Downloads", "Desktop", "Documents", "Movies", "Pictures", "Developer", "Projects", "WorkBuddy", "IdeaProjects", "workspace", "code", "src", "repos", "Studio", "Work", "AndroidStudioProjects", "Videos", "Downloads.old"}

func personalDir(name string, n int) bool {
	if name == "" || (strings.HasPrefix(name, ".") && !(name == ".local" && n >= 2)) || personalSecret.MatchString(name) {
		return false
	}
	switch strings.ToLower(name) {
	case "incremental", "intermediates", "cmakefiles", "ipch", "generated", "gradle", "frameworks", "platforms", "site-packages-offline", "node_modules", "__pycache__", "site-packages", "venv", "vendor", "bower_components", "deriveddata", "dependencies", "debugsymbols", "library", "applications", "mobile documents", "icloud drive", "backups.backupdb", "icloud", "onedrive", "dropbox", "google drive", "backups", "time machine", "keys", "cache", "caches", "containers", "sdk", "cloudstorage", "recovery", "object-recovery", "trash", "quarantine":
		return false
	}
	switch strings.ToLower(filepath.Ext(name)) {
	case ".download", ".crdownload", ".part", ".app", ".xcodeproj", ".xcworkspace", ".photoslibrary", ".photolibrary", ".bundle", ".framework", ".plugin", ".musiclibrary", ".sparsebundle", ".vmwarevm", ".pvm", ".vm", ".utm", ".vbox", ".fcpbundle", ".logicx", ".band", ".cache", ".migratedphotolibrary", ".lrdata", ".imovielibrary", ".dsym", ".rtfd", ".xcodearchive", ".xcarchive", ".pkg", ".pages", ".key", ".numbers", ".playground", ".vst", ".kext", ".appex":
		return false
	}
	return true
}
func personalClass(rel string, n int64, days int) (string, string) {
	if n < 32768 || strings.HasPrefix(filepath.Base(rel), ".") {
		return "", ""
	}
	ext := strings.ToLower(filepath.Ext(rel))
	switch ext {
	case ".zip", ".rar", ".tar", ".gz", ".tgz", ".7z", ".xz", ".zst", ".dmg", ".pkg", ".ipsw", ".apk", ".ipa", ".aab", ".exe", ".msi", ".img", ".iso", ".vhd", ".vmdk", ".qcow2", ".raw", ".bin", ".mov", ".mp4", ".m4v", ".avi", ".mkv", ".webm", ".png", ".jpg", ".jpeg", ".exr", ".webp", ".tiff", ".tif", ".psd", ".blend", ".wav", ".pdf", ".safetensors", ".gguf":
	default:
		return "", ""
	}
	if personalSecret.MatchString(rel) {
		return "", ""
	}
	folder, leaf := filepath.Dir(rel), filepath.Base(rel)
	stem := strings.TrimSuffix(leaf, filepath.Ext(leaf))
	download := strings.HasPrefix(rel, "Downloads/")
	lower := strings.ToLower(rel)
	if strings.HasPrefix(strings.ToLower(leaf), "dustkeeperpet-") || strings.HasPrefix(leaf, "鲸鱼娘-") && strings.Contains(leaf, "回退") || containsAny(lower, "/mobile-updates/dist/", "/ota-server/", "/app-store/") {
		return "", ""
	}
	local := strings.Contains(rel, "/.local/")
	if local && ext != ".dmg" && ext != ".pkg" && ext != ".apk" && ext != ".ipa" && ext != ".exe" && ext != ".msi" {
		return "", ""
	}
	switch ext {
	case ".dmg", ".pkg", ".apk", ".ipa", ".aab", ".exe", ".msi":
		if n >= 1<<20 {
			return "installer", folder
		}
	case ".zip", ".rar", ".tar", ".gz", ".tgz", ".7z", ".xz", ".zst", ".ipsw":
		if n >= 1<<20 && (ext == ".ipsw" || personalPhone.MatchString(rel)) {
			return "update", rel
		}
		if n >= 1<<20 && download {
			return "download", rel
		}
		if personalDelivery.MatchString(leaf) || strings.Contains(leaf, "工程") || strings.Contains(leaf, "源码") || containsAny(lower, "/outputs/", "backup", "source") {
			return "archive", rel
		}
		if n >= 4<<20 && personalBuild.MatchString(folder) {
			return "build", folder
		}
		if n >= 8<<20 {
			return "archive", rel
		}
	case ".img", ".iso", ".vhd", ".vmdk", ".qcow2", ".raw", ".bin":
		if n >= 8<<20 && (ext != ".bin" || n >= 512<<20) {
			return "image", rel
		}
	case ".png", ".jpg", ".jpeg", ".exr", ".webp", ".tiff", ".tif":
		if days >= 2 && (strings.HasPrefix(strings.ToLower(stem), "screenshot") || hasAnyPrefix(stem, "截屏", "截图", "屏幕快照")) {
			return "screens", folder
		}
		if strings.HasPrefix(rel, "Pictures/") && !personalTry.MatchString(rel) {
			break
		}
		if days >= 2 && personalNumber.MatchString(stem) && (personalTry.MatchString(rel) || personalBuild.MatchString(folder) || strings.Contains(strings.ToLower(folder), "/frames") || strings.Contains(folder, "帧") || strings.Contains(strings.ToLower(folder), "render") || strings.Contains(folder, "渲染")) {
			return "frames", folder + "/" + personalNumber.ReplaceAllString(stem, "#") + ext
		}
		if days >= 2 && personalTry.MatchString(rel) && !personalDelivery.MatchString(leaf) {
			return "screens", folder
		}
	case ".mov", ".mp4", ".m4v", ".avi", ".mkv", ".webm":
		if n >= 32<<20 && personalDelivery.MatchString(leaf) {
			return "export", rel
		}
		if n >= 2<<20 && personalTry.MatchString(rel) && !personalDelivery.MatchString(leaf) {
			return "trial", folder
		}
		if n >= 32<<20 && days >= 7 && personalBuild.MatchString(folder) {
			return "export", rel
		}
		if n >= 128<<20 && (days >= 7 || download) {
			return "video", rel
		}
	}
	if n >= 512<<20 && days >= 3 {
		return "large", rel
	}
	return "", ""
}
func (w *personalWalk) note(f personalFolder, v volumeEntry) {
	if v.alloc <= 0 || v.logical < 32768 || v.logical > 1<<47 || v.uid != uint32(os.Getuid()) || v.flags&0x40000000 != 0 || v.links != 1 || w.reserved[v.inode] || w.visitedFiles[v.inode] {
		return
	}
	rel := f.rel + "/" + v.name
	if len(rel) > 900 || v.mod <= 0 || v.mod > w.now+30 {
		return
	}
	days := int(max(0, w.now-v.mod) / 86400)
	if v.logical >= 1<<20 && personalDelivery.MatchString(rel) {
		switch strings.ToLower(filepath.Ext(rel)) {
		case ".mp4", ".mov", ".webm", ".mkv":
			w.delivered[filepath.Dir(f.rel)] = true
			w.delivered[f.rel] = true
		}
	}
	kind, k := personalClass(rel, v.logical, days)
	if kind == "" {
		return
	}
	if kind == "installer" {
		base := f.rel
		if personalID.MatchString(filepath.Base(base)) && strings.Count(base, "/") > 0 {
			base = filepath.Dir(base)
		}
		k = base + "/" + strings.ToLower(personalCopy.ReplaceAllString(v.name[:len(v.name)-len(filepath.Ext(v.name))], "")) + strings.ToLower(filepath.Ext(v.name))
	}
	path := filepath.Join(w.e.Home, rel)
	if protectedBy(w.e.userAvoid, path, false) || protectedBy(w.e.trackReserve, path, false) {
		w.list.Protected++
		return
	}
	key := kind + "\x00" + k
	g := w.groups[key]
	if (g != nil && len(g.Members) >= 2048) || w.hits >= 60000 {
		w.list.Limited = true
		return
	}
	var s unix.Stat_t
	if unix.Lstat(path, &s) != nil || s.Dev != w.dev || s.Ino != v.inode || s.Size != v.logical || s.Nlink != 1 || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Uid != v.uid || s.Mtim.Sec != v.mod || s.Ctim.Sec != v.change || s.Flags != v.flags || !v.certain {
		w.list.Skipped++
		return
	}
	if w.pauses[pauseKey(&goalFile{stat: s})] != 0 {
		w.list.Protected++
		return
	}
	b := ""
	if v.flags&0x00028002 != 0 || unix.Access(path, unix.R_OK) != nil || unix.Access(filepath.Dir(path), unix.W_OK|unix.X_OK) != nil {
		b = "access"
	}
	if w.open[pathKey(path)] || !w.list.Activity {
		b = "open"
	}
	if !w.list.Activity {
		b = "unknown"
	}
	if g == nil {
		g = &PersonalGroup{Kind: kind, Folder: f.rel}
		w.groups[key] = g
	}
	if g.Folder != f.rel && filepath.Dir(g.Folder) == filepath.Dir(f.rel) {
		g.Folder = filepath.Dir(f.rel)
	}
	w.hits++
	w.visitedFiles[v.inode] = true
	g.Members = append(g.Members, PersonalFile{rel, v.dev, v.inode, f.ino, v.logical, v.private, s.Ctim.Nano(), s.Mtim.Nano(), s.Btim.Nano(), days, int(max(0, w.now-max(v.access, v.mod, v.birth)) / 86400), b})
}
func (w *personalWalk) walk(d personalFolder) []personalFolder {
	path := filepath.Join(w.e.Home, d.rel)
	if protectedBy(w.e.userAvoid, path, false) || protectedBy(w.e.trackReserve, path, false) {
		if w.timeline != nil {
			w.timeline.gaps[d.rel] = true
		}
		w.list.Protected++
		return nil
	}
	dir, err := (directoryScope{dev: w.dev, reserved: w.reserved, seen: w.roots}).open(path, d.ino)
	if err != nil {
		if w.timeline != nil && !w.roots[dir.st.Ino] && (err != unix.ENOENT || d.ino != 0) {
			w.timeline.gaps[d.rel] = true
		}
		if err != unix.ENOENT && err != errExcludedDirectory {
			w.list.Skipped++
			w.list.Limited = true
		}
		return nil
	}
	defer unix.Close(dir.fd)
	d.ino = dir.st.Ino
	var next []personalFolder
	for v, ok := range dir.records(w.buf, func() bool { return w.stop() || w.list.Visited >= 2400000 }) {
		w.list.Visited++
		w.out.Visited++
		if w.list.Visited%16000 == 0 {
			w.e.inspectionProgress("pickWalk", w.list.Visited, 0)
		}
		if w.timeline != nil && (!ok || v.dev != w.dev || v.flags&0x40000000 != 0 || v.kind != vmRegular && v.kind != vmDirectory) {
			w.timeline.noteGap(d.rel, v)
		}
		if !ok || v.dev != w.dev || v.flags&0x40000000 != 0 {
			continue
		}
		if v.kind == vmRegular {
			if w.timeline != nil {
				w.noteHistory(d, v)
			} else {
				w.note(d, v)
			}
		}
		if v.kind == vmDirectory && personalDir(v.name, d.depth) {
			if d.depth >= 16 || len(next) >= 24000 {
				w.list.Limited = true
				continue
			}
			next = append(next, personalFolder{d.rel + "/" + v.name, v.inode, d.depth + 1})
		}
	}
	if dir.err != nil && dir.err != unix.ECANCELED {
		w.list.Limited = true
		w.list.Skipped++
		return nil
	}
	return next
}
func (w *personalWalk) match(file PersonalFile) (string, bool) {
	if file.Block != "" || w.stop() {
		return "", false
	}
	fd, err := unix.Open(filepath.Join(w.e.Home, file.Path), unix.O_RDONLY|unix.O_NOFOLLOW_ANY|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return "", false
	}
	f := os.NewFile(uintptr(fd), "download")
	defer f.Close()
	var s unix.Stat_t
	check := func() bool {
		return unix.Fstat(fd, &s) == nil && s.Dev == w.dev && s.Ino == file.Inode && s.Size == file.Size && s.Ctim.Nano() == file.Changed && s.Mode&unix.S_IFMT == unix.S_IFREG
	}
	if !check() {
		return "", false
	}
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(f, file.Size+1))
	if err != nil || n != file.Size || !check() {
		return "", false
	}
	return hex.EncodeToString(h.Sum(nil)), true
}
func (w *personalWalk) finish() {
	// A later modification date is not proof of a newer installed version.
	latest := map[string]PersonalFile{}
	family := func(f PersonalFile) string {
		leaf := filepath.Base(f.Path)
		if !personalVersion.MatchString(leaf) {
			return ""
		}
		return filepath.Dir(f.Path) + "/" + personalVersion.ReplaceAllString(strings.ToLower(leaf), "#")
	}
	for _, g := range w.groups {
		if g.Kind != "installer" || len(g.Members) != 1 {
			continue
		}
		m := g.Members[0]
		if k := family(m); k != "" && latest[k].Modified < m.Modified {
			latest[k] = m
		}
	}
	sizes := map[int64][]*PersonalGroup{}
	for _, g := range w.groups {
		if g.Kind == "download" && len(g.Members) == 1 && g.Members[0].Size <= 128<<20 {
			f := g.Members[0]
			sizes[f.Size] = append(sizes[f.Size], g)
		}
	}
	budget := int64(384 << 20)
	ordered := duplicateSizes(sizes, nil)
	for _, size := range ordered {
		rows := sizes[size]
		sort.Slice(rows, func(i, j int) bool { return rows[i].Members[0].Path < rows[j].Members[0].Path })
		known := map[string]*PersonalGroup{}
		for _, g := range rows {
			if w.stop() || budget < size {
				break
			}
			budget -= size
			key, ok := w.match(g.Members[0])
			if !ok {
				continue
			}
			if first := known[key]; first != nil {
				orig, copy := first, g
				if personalCopy.MatchString(strings.TrimSuffix(orig.Members[0].Path, filepath.Ext(orig.Members[0].Path))) {
					orig, copy = g, first
				}
				if first.Kind == "anchor" {
					orig, copy = first, g
				}
				orig.Kind = "anchor"
				known[key] = orig
				copy.Kind = "duplicate"
				copy.Peer = orig.Members[0].Path
			} else {
				known[key] = g
			}
		}
	}
	for _, g := range w.groups {
		if g.Kind == "anchor" || len(g.Members) == 0 {
			continue
		}
		sort.Slice(g.Members, func(i, j int) bool { return g.Members[i].Path < g.Members[j].Path })
		days, quiet, selectable := 100000, 100000, 0
		for _, m := range g.Members {
			if m.Block == "" {
				g.Private += m.Private
				selectable++
			}
			g.Size += m.Size
			days = min(days, m.Days)
			quiet = min(quiet, m.Quiet)
		}
		if (g.Size < 2<<20 && (g.Kind != "duplicate" || g.Size < 1<<20)) || g.Kind == "frames" && len(g.Members) < 3 || g.Kind == "screens" && len(g.Members) < 2 && g.Size < 8<<20 {
			continue
		}
		for p, i := g.Folder, 0; i < 4 && p != "." && strings.Count(p, "/") >= 2; i, p = i+1, filepath.Dir(p) {
			if w.delivered[p] {
				g.Output = true
				break
			}
		}
		g.Rank = int(11*math.Log2(1+float64(g.Private)/(64<<20))) + min(days/5, 14) + min(quiet/5, 12)
		g.Rank += map[string]int{"duplicate": 62, "update": 37, "installer": 23, "trial": 27, "screens": 18, "frames": 16, "image": -2, "video": -6, "export": -10, "large": -12, "build": 24, "archive": 13, "download": 20}[g.Kind]
		if g.Output && (g.Kind == "frames" || g.Kind == "trial" || g.Kind == "screens") {
			g.Rank += 11
		}
		if g.Kind == "installer" && len(g.Members) == 1 {
			m := g.Members[0]
			if newer := latest[family(m)]; newer.Modified > m.Modified && pathKey(newer.Path) != pathKey(m.Path) {
				g.Peer = newer.Path
				g.Rank += 17
			}
		}
		if g.Private == 0 {
			g.Rank -= 75
		}
		if selectable == 0 {
			g.Rank -= 180
		}
		if days < 4 && (g.Kind == "frames" || g.Kind == "trial" || g.Kind == "screens" || g.Kind == "installer") {
			g.Rank -= 22
		}
		if days == 0 {
			g.Rank -= 20
		}
		w.list.Rows = append(w.list.Rows, *g)
	}
	sort.Slice(w.list.Rows, func(i, j int) bool {
		a, b := &w.list.Rows[i], &w.list.Rows[j]
		if a.Rank != b.Rank {
			return a.Rank > b.Rank
		}
		return a.Members[0].Path < b.Members[0].Path
	})
	total := 0
	kept := w.list.Rows[:0]
	for _, g := range w.list.Rows {
		if len(kept) >= 340 || total+len(g.Members) > 24000 {
			w.list.Limited = true
			continue
		}
		total += len(g.Members)
		kept = append(kept, g)
	}
	w.list.Rows = kept
}

// Recheck accepts only folder names inside the same fixed root set. It cannot
// mutate, mint tickets, or cause a full disk walk on a malformed selection.
func PersonalChoices(ctx context.Context, e *Env, budget time.Duration, focus []string) (*PersonalList, error) {
	return scanPersonal(ctx, e, budget, focus, nil)
}
func scanPersonal(ctx context.Context, e *Env, budget time.Duration, focus []string, history *historyCollector) (*PersonalList, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute {
		return nil, errWorkInput
	}
	r, err := newWorkRun(ctx, e, budget+4*time.Second, 0, "picks")
	if err != nil {
		return nil, err
	}
	defer r.root.Close()
	w := personalWalk{timeline: history, workRun: r, list: PersonalList{Rows: []PersonalGroup{}}, groups: map[string]*PersonalGroup{}, roots: map[uint64]bool{}, visitedFiles: map[uint64]bool{}, delivered: map[string]bool{}, buf: make([]byte, 128<<10)}
	w.list.Activity = r.handles()
	w.until = w.until.Add(-4 * time.Second)
	reserve := time.Duration(0)
	if history != nil {
		reserve = min(budget/6, 15*time.Second)
		w.until = w.until.Add(-reserve)
	}
	q := []personalFolder{}
	if focus != nil && (len(focus) < 1 || len(focus) > 2048) {
		return nil, errWorkInput
	}
	paths := personalRoots
	if focus != nil {
		paths = focus
	}
	for _, name := range paths {
		parts := strings.Split(name, "/")
		good := false
		for _, root := range personalRoots {
			if parts[0] == root {
				good = true
				break
			}
		}
		if !good || len(name) > 900 || len(parts) > 16 {
			return nil, errWorkInput
		}
		for i, part := range parts {
			if !volumeName(part) || !personalDir(part, i) {
				return nil, errWorkInput
			}
		}
		q = append(q, personalFolder{name, 0, len(parts)})
	}
	for len(q) > 0 && w.list.Visited < 2400000 && !w.stop() {
		front := q[0]
		q = q[1:]
		children := w.walk(front)
		if history != nil {
			var urgent []personalFolder
			for _, c := range children {
				if c.depth <= 12 && (historyTrial.MatchString(c.rel) || historyComparison.MatchString(c.rel) || historyMark.MatchString(filepath.Base(c.rel))) {
					urgent = append(urgent, c)
				} else {
					q = append(q, c)
				}
			}
			if len(urgent) > 0 {
				q = append(urgent, q...)
			}
		} else if focus == nil {
			// Prefer build evidence and release media before going into large generated trees.
			urgent := children[:0]
			for _, child := range children {
				name := strings.ToLower(filepath.Base(child.rel))
				if name == ".local" || name == "upstream" || name == "installers" || name == "releases" || strings.Contains(name, "evidence") || strings.Contains(child.rel, "/.local/") && strings.Contains(strings.ToLower(child.rel), "evidence") {
					urgent = append(urgent, child)
				} else {
					q = append(q, child)
				}
			}
			if len(urgent) > 0 {
				q = append(urgent[:len(urgent):len(urgent)], q...)
			}
		}
		if len(q) > 160000 {
			w.list.Limited = true
			break
		}
	}
	if len(q) > 0 || w.out.Limited {
		w.list.Limited = true
	}
	if ctx.Err() != nil || r.guard() != nil || goalInterrupted(r.e) {
		return nil, errWorkChanged
	}
	// Leave room for validating duplicate claims even on a partial traversal.
	w.until = w.until.Add(3*time.Second + reserve)
	if history != nil {
		w.finishHistory()
	} else {
		w.finish()
	}
	if ctx.Err() != nil || r.guard() != nil {
		return nil, errWorkChanged
	}
	return &w.list, nil
}
