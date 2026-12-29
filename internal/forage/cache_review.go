package forage

import (
	"path/filepath"
	"strings"
	"time"
)

// Inventory only. These roots can hold pinned binaries, private builds,
// model weights or shared dependencies. Never pass them to Release.
var reviewStores = []string{
	".m2/repository", ".gradle/wrapper/dists", ".gradle/caches", "go/pkg/mod", ".npm/_npx",
	".cargo/registry/src", ".cache/glosstrace", ".cache/magpie",
}

func cacheReviewReason(rel string) string {
	name := strings.ToLower(filepath.Base(rel))
	switch {
	case strings.HasSuffix(name, ".shipit") || strings.HasSuffix(name, "-updater") ||
		strings.HasSuffix(name, ".bundlemigration") || name == "com.google.antigravity":
		return "更新目录可能含待安装的软件和回退备份，留给原应用管理。"
	case rel == "Library/Caches/JetBrains":
		return "可能含本地历史、索引和插件，请从开发工具内管理。"
	case rel == "Library/Caches/Google":
		return "浏览器目录含多种数据，仅在磁盘急救中核对可再生缓存。"
	case rel == "Library/Caches/Homebrew":
		return "仅逐个核对预编译安装包，保留未完成下载和其他资源。"
	case rel == "Library/pnpm/store" || rel == "Library/Caches/pnpm" || rel == ".cache/uv" || rel == ".bun/install/cache":
		return "缓存可能与项目、虚拟环境共享文件，请用对应的包管理器核对。"
	case rel == ".m2/repository":
		return "可能含从未发布过的本地 Maven 依赖，已保留。"
	case rel == ".gradle/caches" || rel == ".gradle/wrapper/dists" || rel == "go/pkg/mod" || rel == ".cargo/registry/src":
		return "项目构建可能依赖这些版本，已保留共享仓库。"
	case rel == npxFolder:
		return "仅逐项核对闲置至少 14 天的临时安装目录。"
	case rel == ".cache/glosstrace" || rel == ".cache/magpie":
		return "可能含本地模型、会话记录或正在使用的工具，已保留。"
	}
	return ""
}

// Apply even to a manual selection from an older menu.
func (e *Env) cacheReview(p string, m Measure, now time.Time) string {
	rel, _ := filepath.Rel(e.Home, p)
	if why := cacheReviewReason(rel); why != "" {
		return why
	}
	if !m.Complete || m.Unsafe != "" || m.HasUserState || m.Links || len(m.Repos) > 0 || m.UnknownContent || e.inCheckout(p) {
		return "内容不完整，或含链接、用户数据和未识别的文件。"
	}
	if now.Sub(m.lastChange()) < diskIdle {
		return "最近 3 天内有改动，暂时保留。"
	}
	return ""
}

func (e *Env) recheckCache(p string, m Measure, c Candidate, now time.Time) string {
	deadline := time.Now().Add(15 * time.Second)
	switch c.Kind {
	case kindToolCache:
		if c.Tier != TierMaybe || len(c.Paths) != 1 {
			return "工具缓存需要逐项确认"
		}
		if why := e.toolCacheRisk(p, m, now, deadline); why != "" {
			return why
		}
		window := diskIdle
		if m.Print.IsDir {
			window = npxIdle
		}
		return e.activityRisk(p, m.Print.IsDir, window)
	case KindCache:
		if why := e.cacheReview(p, m, now); why != "" {
			return why
		}
		if c.Tier == TierSnack {
			if !e.autoCache(p) {
				return "无法确认内容可以重新生成"
			}
			return e.cacheRisk(p, m, now, deadline)
		}
		return e.activityRisk(p, m.Print.IsDir, diskIdle)
	default:
		if c.Tier == TierSnack {
			return "无法确认内容可以重新生成"
		}
	}
	return ""
}
