package forage

import (
	"bytes"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A full match proves equality of content, not that either workflow is done.
// Keep one reason per extra allocation. No path, proof or selector escapes
// through this summary. Every plan reconstructs it from local evidence.
var watchReason = map[string]string{
	"origin":    "系统无法原样保留文件来源，保留两份。文件变化后再判断。",
	"dates":     "系统无法原样保留文件时间，保留两份。文件变化后再判断。",
	"task":      "任务内有近期变化、保护内容或未查全的子目录。",
	"reference": "发现指向副本或所在目录的链接，可能被其他工作引用。",
	"role":      "副本用途不同或缺少对应交付件，暂不共享。",
	"quiet":     "这些工作副本要两边都满 7 天未见读写和变更。",
	"format":    "未能确认格式或对应的交付内容，保留原件。",
	"project":   "同一任务有剪辑或工程文件，可能依赖原文件标识。",
	"activity":  "上次发现活动或无法确认空闲，先保留 24 小时。",
	"delivery":  "其中一份在任务的交付目录内，保留两份。",
	"updated":   "同一任务近 3 天仍有文件更新，收工后再查。",
	"read":      "其中一份近 24 小时有读取记录，暂时无法确认用途。",
	"unknown":   "读不到可靠的使用时间，暂时保留。",
	"sequence":  "文件名像逐帧素材，替换可能影响剪辑引用。",
	"raw":       "音画中间文件缺少还原证据，保留两份。",
	"script":    "脚本或页面的生成来源不明确，先保留。",
	"media":     "两份影音都在工作区，近 7 天内生成或修改过，先保留。",
}

// Use metadata already encountered on the normal walk, including small
// manifests and non-media writes. No second recursive walk, no following
// links and no opening a protected project package to inspect its contents.
func (g *goalScan) noteTask(project, path, why string) {
	area := goalWorkArea(&goalFile{project: project, path: path})
	if area == "" {
		return
	}
	k := pathKey(area)
	if g.taskHold == nil {
		g.taskHold = make(map[string]string)
	}
	if g.taskHold[k] == "" || why == "project" {
		g.taskHold[k] = why
	}
}
func projectMarker(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".fcpbundle", ".fcpxml", ".logicx", ".band", ".prproj", ".aep", ".aepx", ".als", ".xcodeproj", ".drp", ".otio":
		return true
	}
	return false
}

var numberedStill = regexp.MustCompile(`(?i)(?:^|[-_. ]|frame|render)[0-9]{3,}\.(?:png|jpe?g|webp|apng|gif)$`)

// Only a narrow packaged data wrapper is recognised. Treat the bytes as
// data. Never evaluate scripts. This can disqualify a match but cannot
// replace the full digest, open-file probes or final byte comparison.
func packagedPreview(f *goalFile) bool {
	fd := f.open(false)
	if fd < 0 {
		return false
	}
	defer unix.Close(fd)
	var header [1536]byte
	n, err := unix.Pread(fd, header[:], 0)
	if err != nil || n != len(header) || !f.check(fd, true) {
		return false
	}
	prefix := bytes.TrimSpace(bytes.TrimPrefix(header[:], []byte{0xef, 0xbb, 0xbf}))
	if f.ext == ".js" {
		return bytes.HasPrefix(prefix, []byte("document.currentScript.accept("))
	}
	prefix = bytes.ToLower(prefix)
	return bytes.HasPrefix(prefix, []byte("<!doctype html")) || bytes.HasPrefix(prefix, []byte("<html"))
}

func (g *goalScan) waitReason(a, b *goalFile) string {
	if a == nil || b == nil || g.cutoff <= 0 {
		return "unknown"
	}
	if g.linkVeto(a, b) {
		return "reference"
	}
	if len(g.pairVeto) != 0 {
		if why := g.pairVeto[pairVetoKey(a, b)]; why != "" {
			return why
		}
	}
	var taskReason string
	for _, f := range []*goalFile{a, b} {
		if _, held := g.pauses[pauseKey(f)]; held {
			return "activity"
		}
		if area := goalWorkArea(f); area != "" {
			rel, err := filepath.Rel(area, f.path)
			if name, _, nested := strings.Cut(rel, string(filepath.Separator)); err == nil && nested && strings.EqualFold(name, "outputs") {
				return "delivery"
			}
			if taskReason == "" {
				taskReason = g.taskHold[pathKey(area)]
			}
		}
	}
	// Use the snapshot before our own sampling, not an access time from
	// after the digest. A missing or old access time never grants permission.
	scanAt := time.Unix(0, g.cutoff).Add(goalMinAge)
	for _, f := range []*goalFile{a, b} {
		at := f.stat.Atim.Nano()
		if at <= 0 || at > scanAt.Add(time.Minute).UnixNano() {
			return "unknown"
		}
		if at > scanAt.Add(-24*time.Hour).UnixNano() {
			return "read"
		}
	}
	// A direct read is more precise than a task-wide observation.
	if taskReason != "" {
		return taskReason
	}
	if why := g.creativeReason(a, b, scanAt); why != "" {
		return why
	}
	if why := g.artifactReason(a, b, scanAt); why != "" {
		return why
	}
	if a.kind == "图像副本" {
		for _, f := range []*goalFile{a, b} {
			name := filepath.Base(f.path)
			if frameImage.MatchString(name) || numberedStill.MatchString(name) {
				return "sequence"
			}
		}
	}
	if a.ext == ".rgba" || a.ext == ".f32le" {
		return "raw"
	}
	if a.kind == "离线预览" {
		if a.ext == ".js" && (filepath.Base(a.path) != filepath.Base(b.path) || !packagedPreview(a)) {
			return "script"
		}
		if a.ext == ".html" && !b.output && !packagedPreview(a) {
			return "script"
		}
	}
	if a.kind == "影音副本" && !b.output && max(a.taken(), b.taken()) > scanAt.Add(-7*24*time.Hour).UnixNano() {
		return "media"
	}
	return ""
}
func (p *GoalPlan) watch(a, b *goalFile, code string) {
	if p.watching == nil {
		p.watching = make(map[string]string)
	}
	if _, seen := p.watching[a.path]; seen {
		return
	}
	p.watching[a.path] = code
	p.retained[a.path] = b.path
	for i := range p.Observations {
		row := &p.Observations[i]
		if row.Code == code {
			row.Count++
			row.Bytes += a.bytes()
			return
		}
	}
	p.Observations = append(p.Observations, GoalObservation{code, watchReason[code], 1, a.bytes()})
}
func (p *GoalPlan) orderObservations() {
	sort.Slice(p.Observations, func(i, j int) bool {
		a, b := p.Observations[i], p.Observations[j]
		return largerFirst(a.Bytes, b.Bytes, a.Code, b.Code)
	})
}
