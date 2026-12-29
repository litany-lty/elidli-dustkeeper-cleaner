package forage

import (
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Cache composition is advisory, never an input to the release allowlist.
// Keep no file names, account names, browsing keys, or individual timestamps.
type cacheComposition struct {
	bins   map[string]int64
	recent int64
}

type CacheBreakdown struct {
	Main   string `json:"main"`
	Bytes  int64  `json:"bytes"`
	Recent int64  `json:"recent"`
	Files  int    `json:"files"`
}

const unknownStoreReason = "内容用途需要核对，可在访达中查看。"

func footprintClass(name string) string {
	path := "/" + strings.ToLower(name)
	ext := filepath.Ext(path)
	switch {
	case containsAny(path, "/service worker/", "/indexeddb/", "/local storage/", "/session storage/", "/localhistory/"):
		return "本地记录与离线内容"
	case strings.Contains(path, "/code cache/js/") || strings.Contains(path, "/code cache/wasm/"):
		return "网页代码缓存"
	case strings.Contains(path, "/cache/cache_data/"):
		return "网页资源缓存"
	case strings.Contains(path, "/fscacheddata/"):
		return "应用网络数据"
	case containsAny(path, "/include/node/", "/node_modules/", "/site-packages/", "/wrapper/dists/", "/modules-2/"):
		return "开发环境与依赖"
	case strings.Contains(path, "/plugins/") || strings.Contains(path, "/frameworks/"):
		return "插件与运行组件"
	case strings.Contains(path, "/blobs/") || strings.Contains(path, "/snapshots/"):
		return "本地资源与数据块"
	}
	switch ext {
	case ".gguf", ".safetensors", ".onnx", ".ckpt", ".tflite":
		return "模型权重"
	case ".dmg", ".pkg", ".xip", ".zip", ".7z", ".apk", ".app", ".tar", ".gz":
		return "安装与压缩文件"
	case ".so", ".dylib", ".jar", ".aar", ".class", ".py", ".pyc", ".h", ".framework":
		return "开发环境与依赖"
	case ".sqlite", ".db", ".sqlite3", ".wal", ".db-wal", ".db-shm", ".sqlite-wal":
		return "数据库与记录"
	case ".png", ".jpg", ".jpeg", ".mp3", ".webp", ".mp4", ".wav", ".mov", ".m4a":
		return "图像与音视频"
	case ".crdownload", ".download", ".part", ".aria2":
		return "未完成下载"
	}
	return ""
}

func (p *cacheComposition) sample(rel string, fi os.FileInfo, now time.Time) {
	n := diskBytes(fi)
	if n <= 0 {
		return
	}
	if now.Sub(mostRecent(fi)) < 30*24*time.Hour {
		p.recent += n
	}
	if key := footprintClass(rel); key != "" {
		p.bins[key] += n
	}
}

func cacheDescription(t diskTarget, m Measure) (string, *CacheBreakdown) {
	why := t.reason
	if why == unknownStoreReason {
		switch {
		case m.Unsafe != "", m.HasUserState:
			why = "含数据库、配置或其他本地数据，不能整组清理。"
		case m.Links || len(m.Repos) > 0:
			why = "可能与项目或其他目录共享，保留整组。"
		case m.profile != nil && m.profile.bins["网页资源缓存"]+m.profile.bins["网页代码缓存"] > 0:
			why = "缓存分布在应用子目录中，未逐条核验索引。保留原目录。"
		case m.profile != nil && m.profile.bins["开发环境与依赖"] > 0:
			why = "可能是构建必需的版本或离线依赖，保留整组。"
		case m.profile != nil && m.profile.recent > 0:
			why = "近 30 天有活动，无法确认能否重建。"
		default:
			why = "无法证明内容能重建，即使很久没更新也会保留。"
		}
	}
	if !m.Complete {
		why = "只统计了可读取的部分。" + why
	}
	if m.profile == nil || m.Files == 0 {
		return why, nil
	}
	var main string
	var n int64
	for k, val := range m.profile.bins {
		if val > n || val == n && k < main {
			n = val
			main = k
		}
	}
	return why, &CacheBreakdown{Main: main, Bytes: n, Recent: m.profile.recent, Files: m.Files}
}
