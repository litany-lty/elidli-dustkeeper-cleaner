package forage

// A read-only inventory. Families never carry an action token. Rechecking a
// family walks its project again, including both keeper generations, small
// frames and scripts that may have appeared since the first pass.
import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

type historyRevision struct {
	Label  string         `json:"label"`
	Reason string         `json:"reason"`
	Sample string         `json:"sample"`
	Count  int            `json:"count"`
	Bytes  int64          `json:"bytes"`
	Days   int            `json:"days"`
	Files  []PersonalFile `json:"files,omitempty"`
}
type historyFamily struct {
	Root      string            `json:"root"`
	Title     string            `json:"title"`
	Role      string            `json:"role"`
	Stamp     string            `json:"stamp"`
	Dated     bool              `json:"dated"`
	Revisions []historyRevision `json:"revisions"`
}
type historyReport struct {
	Families []historyFamily `json:"families"`
	Visited  int             `json:"visited"`
	Limited  bool            `json:"limited"`
	Activity bool            `json:"activity"`
}
type historyCollector struct {
	output  historyReport
	parts   map[string]*revisionSet
	scripts []string
	gaps    map[string]bool
	count   int
}
type revisionKey struct {
	root, name, role, version, label, token string
	dated                                   bool
}
type revisionSet struct {
	key      revisionKey
	entries  map[string]*historyStage
	conflict bool
}
type historyStage struct {
	label, token string
	files        []PersonalFile
	last         int64
	blocked      string
}

var historyMark = regexp.MustCompile(`(?i)(?:^|[ _.-]|[\p{Han}])((?:v(?:er(?:sion)?)?|rev(?:ision)?|iteration|iter|round|take|pass|版本|迭代|第)[ ._-]*([0-9]{1,5}(?:\.[0-9]{1,4}){0,3})(?:版|轮|次|稿)?)(?:$|[ _.-]|[\p{Han}])`)
var historyLoose = regexp.MustCompile(`(?i)(?:^|[/_. -])(?:lookdev|turntable|previz|playblast|storyboards?|workprints?|proofs?|thumbnails?|previews?|contact[_ -]?sheet|screen[_ -]?tests?|drafts?|outtakes?|pose[_ -]?tests?|test[_ -]?renders?)(?:[/_. -]|$)|试片|试稿|试渲|预览图|小样|姿态测试|试拍|试录|测试渲染|验收截图`)
var historyMarkType = regexp.MustCompile(`(?i)[^a-z\p{Han}]`)
var historyFrameFolder = regexp.MustCompile(`(?i)(?:^|[ /_.-])(?:frames?|seq|sequence|plates?|(?:f|frame)[0-9]{3,9})(?:$|[ /_.-])|序列帧|渲染帧`)
var historyTrial = regexp.MustCompile(`(?i)(?:^|[ /_.-])(?:lookdev|turntable|previz|animatic|storyboards?|tests?|renders?|previews?|playblasts?|proofs?|trials?|drafts?|outtakes?|frames?|shots?|draft|proxies|benchmark|wip|review|captures?|workprints?|rough|export|exports|passes|animatics?)(?:[0-9]*)(?:[ /_.-]|$)|渲染|初稿|草稿|试稿|试片|试录|试拍|试渲|预览|样片|验收|测试|序列帧|分镜|工作帧`)
var historyComparison = regexp.MustCompile(`(?i)(?:^|[ /_.-])(?:compare|comparison|comparisons|contact[_ -]?sheets?|diffs?|side[_ -]?by[_ -]?side|before[_ -]?after|a[_ -]?b[_ -]?test|proofs?|montages?)(?:[0-9]*)(?:$|[ /_.-])|比对|对比|对照|并排|联系表|差异图|比较图|验收图|测试拼图`)
var historyNumberedFolder = regexp.MustCompile(`(?i)(?:^|[-._ ])(?:preview|render|test|compare|review|proof|draft|trial|playblast|pose|shot_test|试渲|测试|对比|对照|比对|试稿)[-_ ]*([0-9]{1,4})$`)
var historyFinal = regexp.MustCompile(`(?i)(?:^|[ /_.-])(?:originals?|finals?|masters?|delivered|delivery|deliverables|archive|backup|approved|keepers?|assets?|textures?|footage|sources?|raw|refs?|references?|baseline|reference|inputs?|restore|golden|locked)(?:$|[ /_.-]|[0-9]+)|成片|定稿|终稿|最终|原图|原始|原片|原件|底片|素材|母版|无水印|存档|交付|备份|基准|已验收|保留|留档|回退|参考图`)
var historyFrame = regexp.MustCompile(`(?i)(?:^|[_ .-]|frame)([0-9]{3,9})$`)
var historyDay = regexp.MustCompile(`(?:^|[ _.-])((?:20[0-9]{2})[-_.]?[01][0-9][-_.]?[0-3][0-9])(?:$|[ _.-])`)

func historyOrder(number string) string {
	p := strings.Split(number, ".")
	if len(p) > 4 {
		return ""
	}
	var key string
	for i := 0; i < 4; i++ {
		n := 0
		if i < len(p) {
			v, err := strconv.Atoi(p[i])
			if err != nil || v > 99999 {
				return ""
			}
			n = v
		}
		key += fmt.Sprintf("%05d", n)
	}
	return key
}
func historyIdentity(rel string, mod int64) (revisionKey, bool) {
	var out revisionKey
	ext := strings.ToLower(filepath.Ext(rel))
	media := true
	switch ext {
	case ".jpg", ".jpeg", ".png", ".webp", ".exr", ".tif", ".tiff", ".bmp", ".gif", ".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".heic", ".avif":
	case ".blend", ".psd", ".aep", ".prproj", ".kra", ".fig", ".ai", ".svg", ".docx", ".pptx", ".pdf", ".zip", ".7z", ".apk", ".dmg", ".pkg", ".ipa", ".glb", ".fbx", ".wav", ".blend1", ".html", ".ppt", ".doc", ".xlsx", ".sketch", ".indd", ".flac", ".unitypackage":
		media = false
	default:
		return out, false
	}
	if mod <= 0 || len(rel) > 900 || strings.Contains(rel, "/.") || personalSecret.MatchString(rel) || strings.Contains(rel, "/mobile-updates/") || strings.Contains(rel, "/ota-server/") {
		return out, false
	}
	comps := strings.Split(rel, "/")
	last := len(comps) - 1
	if last < 2 || last > 16 {
		return out, false
	}
	comps[last] = strings.TrimSuffix(comps[last], filepath.Ext(rel))
	role := "other"
	if media {
		role = "media"
		if historyComparison.MatchString(rel) {
			role = "compare"
		} else if historyTrial.MatchString(rel) {
			role = "render"
		}
	}
	index := -1
	for i := last; i >= 1; i-- {
		part := comps[i]
		start, end := -1, -1
		if m := historyMark.FindStringSubmatchIndex(part); m != nil {
			start, end = m[2], m[3]
			label := part[start:end]
			if strings.HasPrefix(label, "第") && !(hasAnySuffix(label, "版", "次", "轮", "稿")) {
				continue
			}
			out.version = historyOrder(part[m[4]:m[5]])
		} else if m := historyDay.FindStringSubmatchIndex(part); m != nil && role != "other" && role != "media" {
			start, end = m[2], m[3]
			raw := strings.NewReplacer("-", "", "_", "", ".", "").Replace(part[start:end])
			when, e := time.Parse("20060102", raw)
			if e != nil || when.Unix() > mod+86400 {
				continue
			}
			out.version = "d" + raw
		} else if m := historyNumberedFolder.FindStringSubmatchIndex(part); m != nil && i != last && role != "other" && role != "media" {
			start, end = m[2], m[3]
			out.version = "f" + historyOrder(part[start:end])
		}
		if start < 0 || out.version == "" {
			continue
		}
		index = i
		out.token = part
		if i == last {
			out.token = filepath.Base(rel)
		}
		out.label = part[start:end]
		comps[i] = part[:start] + "…" + part[end:]
		break
	}
	if index < 0 {
		// Unnumbered comparisons and explicit trial output only. A day is an observation, never an inferred revision number.
		if role != "compare" && (role != "render" || !historyLoose.MatchString(rel)) {
			return out, false
		}
		index = last
		out.label = time.Unix(mod, 0).UTC().Format("2006-01-02")
		out.version = "t" + out.label
		out.token = filepath.Base(rel)
		out.dated = true
		comps[last] = "对比图"
		if role == "render" {
			comps[last] = "试稿"
			if m := historyFrame.FindStringSubmatchIndex(filepath.Base(strings.TrimSuffix(rel, filepath.Ext(rel)))); m != nil || historyFrameFolder.MatchString(rel) {
				return out, false
			}
		} else if historyFrameFolder.MatchString(rel) {
			return out, false
		}
	}
	if index < 2 {
		return out, false
	}
	if media && index < last && (role == "render" || historyFrameFolder.MatchString(rel)) {
		if mark := historyFrame.FindStringSubmatchIndex(comps[last]); mark != nil {
			comps[last] = comps[last][:mark[2]] + "#"
		}
	}
	if media && index == last && !out.dated && role == "render" && historyFrameFolder.MatchString(rel) {
		if m := historyFrame.FindStringSubmatchIndex(comps[last]); m != nil {
			comps[last] = comps[last][:m[2]] + "#"
		}
	}
	root := index
	for root > 2 && (historyTrial.MatchString(comps[root-1]) || historyComparison.MatchString(comps[root-1]) || comps[root-1] == "out" || comps[root-1] == "exports" || comps[root-1] == "output") {
		root--
	}
	out.root = strings.Join(comps[:root], "/")
	out.name = strings.Join(comps[root:], "/") + ext
	out.role = role
	return out, true
}

func (h *historyCollector) noteGap(dir string, v volumeEntry) {
	if len(h.gaps) >= 20000 {
		h.output.Limited = true
		return
	}
	if _, ok := historyIdentity(dir+"/"+v.name, v.mod); ok || v.name == "" {
		h.gaps[dir] = true
	}
}
func (w *personalWalk) noteHistory(d personalFolder, v volumeEntry) {
	h := w.timeline
	path := d.rel + "/" + v.name
	if strings.HasPrefix(v.name, ".") || strings.Contains(path, "/.") || len(path) > 900 {
		return
	}
	switch strings.ToLower(filepath.Ext(v.name)) {
	case ".py", ".sh", ".js", ".mjs", ".jsx", ".html", ".htm", ".ts", ".tsx", ".xml", ".fcpxml", ".edl", ".otio", ".json", ".md", ".csv", ".ffconcat", ".lua", ".yaml", ".yml", ".prproj", ".aep", ".drp":
		if v.logical == 0 {
			break
		}
		if len(h.scripts) < 120000 {
			h.scripts = append(h.scripts, path)
		} else {
			h.gaps[d.rel] = true
			h.output.Limited = true
		}
	}
	key, ok := historyIdentity(path, v.mod)
	if !ok {
		return
	}
	if h.count >= 180000 {
		w.list.Limited = true
		h.gaps[d.rel] = true
		return
	}
	h.count++
	style := historyMarkType.ReplaceAllString(strings.ToLower(key.label), "")
	if key.dated {
		style = "comparison-date"
	} else if strings.HasPrefix(key.version, "d") {
		style = "date"
	} else if strings.HasPrefix(key.version, "f") {
		style = "numbered-folder"
	}
	id := key.root + "\x00" + key.name + "\x00" + key.role + "\x00" + style
	group := h.parts[id]
	if group == nil {
		group = &revisionSet{key: key, entries: make(map[string]*historyStage)}
		h.parts[id] = group
	}
	stage := group.entries[key.version]
	if stage == nil {
		stage = &historyStage{label: key.label, token: key.token}
		group.entries[key.version] = stage
	}
	if stage.label != key.label {
		group.conflict = true
	}
	if v.mod > stage.last {
		stage.last = v.mod
	}
	full := w.e.rel(path)
	if v.logical <= 0 || v.logical > 1<<47 || v.alloc <= 0 || v.uid != uint32(os.Getuid()) || v.links != 1 || !v.certain || v.mod > w.now+30 || v.flags&0x40028002 != 0 || w.reserved[v.inode] || v.private <= 0 || protectedBy(w.e.userAvoid, full, false) || protectedBy(w.e.trackReserve, full, false) {
		stage.blocked = "protected"
		return
	}
	var s unix.Stat_t
	if unix.Lstat(full, &s) != nil || s.Dev != w.dev || s.Ino != v.inode || s.Size != v.logical || s.Nlink != 1 || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Uid != v.uid || s.Mtim.Sec != v.mod || s.Ctim.Sec != v.change || s.Flags != v.flags || s.Btim.Nano() <= 0 || w.pauses[pauseKey(&goalFile{stat: s})] != 0 || w.e.choices.personalUnavailable ||
		w.e.choices.personal[personalStamp(Fingerprint{Inode: s.Ino, Size: s.Size, ModTime: time.Unix(s.Mtim.Sec, s.Mtim.Nsec), ChangeNS: s.Ctim.Nano()})] {
		stage.blocked = "protected"
		return
	}
	if unix.Access(full, unix.R_OK) != nil || unix.Access(filepath.Dir(full), unix.W_OK|unix.X_OK) != nil {
		stage.blocked = "protected"
	}
	if historyFinal.MatchString(path) || strings.Contains(strings.ToLower(v.name), "master") || strings.Contains(strings.ToLower(v.name), "final") {
		stage.blocked = "master"
	}
	days, quiet := int(max(0, w.now-v.mod)/86400), int(max(0, w.now-max(v.access, v.mod, v.birth))/86400)
	stage.files = append(stage.files, PersonalFile{path, v.dev, v.inode, d.ino, v.logical, v.private, s.Ctim.Nano(), s.Mtim.Nano(), s.Btim.Nano(), days, quiet, ""})
}

func (w *personalWalk) historyText(roots map[string]bool) map[string][]byte {
	h := w.timeline
	byRoot := map[string][]byte{}
	reader := deepRun{workRun: w.workRun}
	budget := int64(64 << 20)
	sort.Strings(h.scripts)
	for _, s := range h.scripts {
		var matching []string
		for parent := filepath.Dir(s); parent != "."; parent = filepath.Dir(parent) {
			if roots[parent] && !h.gaps[parent] {
				matching = append(matching, parent)
			}
		}
		if len(matching) == 0 {
			continue
		}
		var text []byte
		ext := strings.ToLower(filepath.Ext(s))
		if !w.stop() && budget > 0 && ext != ".aep" && ext != ".prproj" && ext != ".drp" && !personalSecret.MatchString(s) {
			text = reader.noteText(s, min(1<<20, budget))
		}
		for _, root := range matching {
			if len(text) == 0 || len(byRoot[root])+len(text) > 6<<20 || budget < int64(len(text)) {
				h.gaps[root] = true
				continue
			}
			budget -= int64(len(text))
			byRoot[root] = append(append(byRoot[root], '\n'), text...)
		}
	}
	return byRoot
}

func (w *personalWalk) finishHistory() {
	h := w.timeline
	rep := &h.output
	rep.Visited = w.list.Visited
	rep.Families = []historyFamily{}
	rep.Limited = rep.Limited || w.list.Limited
	rep.Activity = w.list.Activity && !w.e.choices.personalUnavailable
	roots := map[string]bool{}
	var names []string
	for id, g := range h.parts {
		if len(g.entries) < 2 && !(g.key.dated && g.key.role == "compare") {
			continue
		}
		names = append(names, id)
		if g.key.role != "other" && (len(g.entries) > 2 || g.key.dated && g.key.role == "compare") {
			roots[g.key.root] = true
		}
	}
	sort.Strings(names)
	for dir := range h.gaps {
		for p := filepath.Dir(dir); p != "."; p = filepath.Dir(p) {
			if roots[p] {
				h.gaps[p] = true
			}
		}
	}
	evidence := w.historyText(roots)
	nFiles, totalBytes := 0, 0
	for _, id := range names {
		g := h.parts[id]
		key := g.key
		if len(rep.Families) >= 2400 || len(g.entries) > 512 {
			rep.Limited = true
			continue
		}
		versions := sortedNames(g.entries)
		slices.Reverse(versions)
		family := historyFamily{Root: key.root, Title: key.name, Role: key.role, Dated: key.dated}
		hash := sha256.New()
		fmt.Fprintf(hash, "%s\x00", id)
		solo := key.dated && key.role == "compare" && len(versions) == 1
		unsafe := g.conflict || h.gaps[key.root]
		active := !rep.Activity || !w.idle(w.e.rel(key.root))
		for _, name := range versions {
			stage := g.entries[name]
			if len(stage.files) == 0 || stage.blocked == "protected" {
				unsafe = true
			}
		}
		for rank, name := range versions {
			stage := g.entries[name]
			files := stage.files
			if len(files) == 0 {
				continue
			}
			sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })
			item := historyRevision{Label: stage.label, Count: len(files), Sample: files[0].Path, Days: files[0].Days}
			minQuiet, cost := files[0].Quiet, 0
			fmt.Fprintf(hash, "%s|%s|%d\n", name, stage.label, len(files))
			for _, m := range files {
				fmt.Fprintf(hash, "%s\x00%d|%d|%d|%d|%d|%d|%d|%d\n", m.Path, m.Device, m.Inode, m.Parent, m.Modified, m.Changed, m.Born, m.Size, m.Private)
				item.Days = min(item.Days, m.Days)
				minQuiet = min(minQuiet, m.Quiet)
				cost += len(m.Path) + 260
				item.Bytes += m.Private
			}
			switch {
			case rank == 0 && !solo:
				item.Reason = "latest"
			case rank == 1:
				item.Reason = "rollback"
			case unsafe:
				item.Reason = "incomplete"
			case active:
				item.Reason = "busy"
			case stage.blocked != "":
				item.Reason = stage.blocked
			case key.role == "other":
				item.Reason = "source"
			case !solo && (stage.last >= g.entries[versions[0]].last || stage.last >= g.entries[versions[1]].last):
				item.Reason = "order"
			case item.Days < 14 || minQuiet < 7 || (key.dated || key.role == "media") && (item.Days < 30 || minQuiet < 14):
				item.Reason = "young"
			case len(files) > 4096:
				item.Reason = "large"
			case nFiles+len(files) > 42000 || totalBytes+cost > 20<<20:
				item.Reason = "limit"
				rep.Limited = true
			default:
				data := evidence[key.root]
				// Avoid multiplying an unbounded script pass by the frame count.
				if int64(len(data))*int64(len(files)) > 384<<20 {
					item.Reason = "incomplete"
					break
				}
				for _, f := range files {
					if !w.idle(w.e.rel(f.Path)) {
						item.Reason = "busy"
						break
					}
					if len(data) > 0 && (deepLiteral(data, []byte(filepath.Base(f.Path))) || deepLiteral(data, []byte(stage.token)) || bytes.Contains(data, []byte(strings.TrimPrefix(f.Path, key.root+"/")))) {
						item.Reason = "reference"
						break
					}
				}
				if item.Reason == "" {
					nFiles += len(files)
					totalBytes += cost
					item.Reason = "review"
					if key.role == "media" {
						item.Reason = "manual"
					} else if solo {
						item.Reason = "oneOff"
					}
					item.Files = files
				}
			}
			fmt.Fprintln(hash, item.Reason)
			family.Revisions = append(family.Revisions, item)
		}
		if len(family.Revisions) < 2 && !(solo && len(family.Revisions) == 1 && family.Revisions[0].Reason == "oneOff") {
			continue
		}
		family.Stamp = hex.EncodeToString(hash.Sum(nil))
		rep.Families = append(rep.Families, family)
	}
	rep.Limited = rep.Limited || w.out.Limited
}

func ProjectHistory(ctx context.Context, e *Env, budget time.Duration, focus []string) (*historyReport, error) {
	if focus != nil {
		if len(focus) > 96 {
			return nil, errWorkInput
		}
		for _, root := range focus {
			if !strings.Contains(root, "/") || strings.Contains(root, "/.") {
				return nil, errWorkInput
			}
		}
	}
	h := &historyCollector{parts: map[string]*revisionSet{}, gaps: map[string]bool{}}
	if _, err := scanPersonal(ctx, e, budget, focus, h); err != nil {
		return nil, err
	}
	return &h.output, nil
}
