package forage

import (
	"path/filepath"
	"slices"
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
	Review     string `json:"review,omitempty"`
	Group      string `json:"group"`
	Name       string `json:"name"`
	Path       string `json:"path"`
	Bytes      int64  `json:"bytes"`
	DeltaBytes int64  `json:"delta_bytes"`
	Exact      bool   `json:"exact"`
	Anomaly    bool   `json:"anomaly"`
}

func category(name string) string {
	if partialName(name) {
		return "未完成下载"
	}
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
		rel, _ := filepath.Rel(f.env.Home, p)
		isStore := slices.Contains(reviewStores, rel)
		if m.Unsafe != "" && !isStore && !f.env.knownCache(p) && cacheReviewReason(rel) == "" {
			continue
		}
		dir, name := filepath.Dir(p), filepath.Base(p)
		switch {
		case p == f.env.rel(gradleCaches, "build-cache-1"):
			if _, whole := f.mcache[f.env.rel(gradleCaches)]; !whole {
				add("app", filepath.Base(p), p, m)
			}
		case contains(f.env.rel(derivedData), p):
			add("app", filepath.Base(p), p, m)
		case isStore || dir == f.env.rel("Library", "Caches") || f.env.knownCache(p):
			if strings.HasSuffix(strings.ToLower(name), ".bundlemigration") {
				name = strings.TrimSuffix(name, ".BundleMigration") + " 更新与备份"
			}
			switch rel {
			case ".m2/repository":
				name = "Maven 本地仓库"
			case ".gradle/caches":
				name = "Gradle 缓存"
			case ".gradle/wrapper/dists":
				name = "Gradle 发行包"
			case ".npm/_npx":
				name = "npx 临时工具"
			case ".cargo/registry/src":
				name = "Cargo 包源码"
			case "go/pkg/mod":
				name = "Go 模块仓库"
			}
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
		if item.Group == "app" {
			rel, _ := filepath.Rel(f.env.Home, item.Path)
			item.Review = cacheReviewReason(rel)
		}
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
