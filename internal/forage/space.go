package forage

import (
	"path/filepath"
	"sort"
	"strings"
	"time"
)

type Space struct {
	ScannedAt  time.Time   `json:"scanned_at"`
	PreviousAt *time.Time  `json:"previous_at,omitempty"`
	TotalBytes int64       `json:"total_bytes"`
	Items      []SpaceItem `json:"items"`
}

type SpaceItem struct {
	Group      string `json:"group"`
	Name       string `json:"name"`
	Path       string `json:"path"`
	Bytes      int64  `json:"bytes"`
	DeltaBytes int64  `json:"delta_bytes"`
	Exact      bool   `json:"exact"`
	Anomaly    bool   `json:"anomaly"`
}

func category(name string) string {
	if isInstaller(name, false, true) {
		return "安装包"
	}
	switch strings.ToLower(filepath.Ext(name)) {
	case ".zip", ".7z", ".tar", ".gz", ".bz2", ".xz", ".rar":
		return "压缩包"
	case ".jpg", ".jpeg", ".png", ".heic", ".webp", ".gif", ".tiff", ".raw":
		return "图片"
	case ".mp4", ".m4v", ".mov", ".mkv", ".webm", ".avi", ".flv":
		return "视频"
	case ".mp3", ".wav", ".flac", ".m4a", ".aac", ".ogg":
		return "音频"
	case ".doc", ".docx", ".pdf", ".xlsx", ".xls", ".pptx", ".ppt", ".pages", ".numbers", ".key", ".txt", ".md", ".csv":
		return "文档"
	}
	return "其他文件"
}

func (item SpaceItem) key() string { return item.Group + "\x00" + item.Path + "\x00" + item.Name }

// Use the completed rules' measurements, including fresh and small files.
// This is a snapshot of observed caches, dependency folders and top-level
// downloads/desktop files, independent of the set eligible for cleanup.
func (f *finder) space(at time.Time, prev *Space) *Space {
	report := &Space{ScannedAt: at, Items: []SpaceItem{}}
	before := map[string]SpaceItem{}
	if prev != nil && at.After(prev.ScannedAt) {
		report.PreviousAt = &prev.ScannedAt
		for _, item := range prev.Items {
			before[item.key()] = item
		}
	}
	groups := map[string]SpaceItem{}
	add := func(group, name, base string, m Measure) {
		item := SpaceItem{Group: group, Name: name, Path: base, Exact: true}
		key := item.key()
		if saved, ok := groups[key]; ok {
			item = saved
		}
		item.Bytes += m.Bytes
		item.Exact = item.Exact && m.Complete
		groups[key] = item
	}
	for p, m := range f.mcache {
		if m.Unsafe != "" {
			continue
		}
		dir, name := filepath.Dir(p), filepath.Base(p)
		switch {
		case dir == f.env.rel("Library", "Caches") || f.env.knownCache(p):
			for _, s := range snackCaches {
				if f.env.rel(s.glob) == p {
					name = s.label
					break
				}
			}
			add("app", name, p, m)
		case dir == f.env.rel("Library", "Logs"):
			add("category", "应用日志", dir, m)
		case dir == f.env.rel("Movies") && m.Print.IsDir:
			add("category", "影片文件夹", dir, m)
		case (dir == f.env.rel("Downloads") || dir == f.env.rel("Desktop")) && !m.Print.IsDir && !strings.HasPrefix(name, "."):
			add("category", category(name), dir, m)
		}
	}
	for proj, deps := range f.projects {
		for _, p := range dedupeStrings(deps) {
			if contains(f.env.rel("Movies"), p) || contains(f.env.rel("Library", "Caches"), p) || contains(f.env.rel("Library", "Logs"), p) {
				continue
			}
			add("project", filepath.Base(proj), proj, f.mcache[p])
		}
	}
	for key, item := range groups {
		if old, ok := before[key]; ok && item.Exact && old.Exact {
			item.DeltaBytes = item.Bytes - old.Bytes
			item.Anomaly = item.DeltaBytes >= gb || item.DeltaBytes >= 256*mb && item.DeltaBytes >= old.Bytes/2
		}
		report.TotalBytes += item.Bytes
		if item.Bytes > 0 || item.DeltaBytes != 0 {
			report.Items = append(report.Items, item)
		}
	}
	sort.Slice(report.Items, func(i, j int) bool {
		a, b := report.Items[i], report.Items[j]
		if a.Bytes != b.Bytes {
			return a.Bytes > b.Bytes
		}
		return a.key() < b.key()
	})
	return report
}
