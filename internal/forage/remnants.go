package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	kindPartial    = "partial_download"
	kindBuildCache = "build_cache"
	derivedData    = "Library/Developer/Xcode/DerivedData"
	gradleCaches   = ".gradle/caches"
)

// Only consider abandoned transfers in the two drop folders. A .download
// package can contain a file called Installer.dmg; never offer that child.
func partialName(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".crdownload", ".opdownload", ".part", ".filepart", ".download":
		return true
	}
	return false
}

func safariTransfer(p string) bool {
	if !strings.EqualFold(filepath.Ext(p), ".download") {
		return false
	}
	entries, err := os.ReadDir(p)
	if err != nil || len(entries) != 2 {
		return false
	}
	for _, entry := range entries {
		if !entry.Type().IsRegular() {
			return false
		}
	}
	return anyExists(p, "Info.plist")
}

// Keep the same checks at discovery and at the last user-confirmed move.
func (e *Env) remnantRisk(kind, p string, m Measure, now time.Time) string {
	if !m.Complete || m.Files == 0 || m.Links || m.Unsafe != "" || m.HasUserState || len(m.Repos) != 0 ||
		e.inCheckout(p) || !locallyAvailable(p) {
		return "目录包含链接、项目或无法确认的内容"
	}
	idle := 14 * 24 * time.Hour
	switch kind {
	case kindPartial:
		idle = 7 * 24 * time.Hour
		root := filepath.Dir(p)
		if (root != e.rel("Downloads") && root != e.rel("Desktop")) || !partialName(p) ||
			(m.Print.IsDir && !safariTransfer(p)) || m.Bytes < lim.installer {
			return "无法确认下载残留"
		}
	case kindBuildCache:
		rel, err := filepath.Rel(e.Home, p)
		xcode, _ := filepath.Match(derivedData+"/*/Build/Intermediates.noindex", rel)
		if err != nil || !m.Print.IsDir || m.Bytes < lim.snack ||
			(!xcode && rel != derivedData+"/ModuleCache.noindex" && rel != gradleCaches+"/build-cache-1") {
			return "无法确认构建缓存位置"
		}
	default:
		return "未知类型"
	}
	if now.Sub(m.lastChange()) < idle {
		return "最近有变动"
	}
	return e.activityRisk(p, m.Print.IsDir, idle)
}

func (f *evidenceCatalog) remnant(kind, path, label string) {
	if !f.eligible(path) {
		return
	}
	m := f.measure(path, nil)
	if why := f.env.remnantRisk(kind, path, m, f.now); why != "" {
		if kind == kindPartial {
			if why == "最近有变动" {
				f.recent++
			} else {
				f.uncertain++
			}
		}
		return
	}
	days := f.days(m.lastChange())
	reason := fmt.Sprintf("已闲置 %d 天，当前未发现占用。下次编译可能需要重新生成。", days)
	if kind == kindPartial {
		reason = fmt.Sprintf("疑似中断下载，已有 %d 天没有变化。若还要续传，请保留。", days)
	}
	f.add(TierMaybe, kind, label, reason, []string{path}, m.Bytes, true, m.Newest)
}

func (f *evidenceCatalog) finishRemnants() {
	if f.recent > 0 {
		f.note("下载残留已跳过 %d 项，最近 7 天内文件内容或属性有变化。", f.recent)
	}
	if f.uncertain > 0 {
		f.note("下载残留已跳过 %d 项，可能仍在使用、分配空间不足 1 MiB 或无法确认下载状态。", f.uncertain)
	}
	f.remnant(kindBuildCache, f.env.rel(gradleCaches, "build-cache-1"), "Gradle 本机构建缓存")
	f.remnant(kindBuildCache, f.env.rel(derivedData, "ModuleCache.noindex"), "Xcode 模块缓存")
	for _, dir := range f.readDir(f.env.rel(derivedData)) {
		if dir.IsDir() && !strings.HasPrefix(dir.Name(), ".") {
			project := dir.Name()
			if i := strings.LastIndexByte(project, '-'); i > 0 {
				project = project[:i]
			}
			f.remnant(kindBuildCache, f.env.rel(derivedData, dir.Name(), "Build/Intermediates.noindex"), project+" 的 Xcode 中间产物")
		}
	}
}
