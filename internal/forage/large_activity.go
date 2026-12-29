package forage

import (
	"context"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/assess"
)

var blenderBackup = regexp.MustCompile(`\.blend(?:[1-9][0-9]?|@)$`)
var modelShard = regexp.MustCompile(`^(?:pytorch_model|adapter_model|diffusion_pytorch_model)(?:-[0-9]{5}-of-[0-9]{5})?\.bin$`)
var streamPart = regexp.MustCompile(`^(?:seg(?:ment)?|video|chunk|part|media|stream)?[-_]?\d{3,}\.ts$`)
var volumePart = regexp.MustCompile(`(?:\.z\d{2}|\.(?:zip|7z)\.\d{3}|\.r\d{2})$`)

// A display category never authorizes a move, even for a cache-like filename.
func largeCategory(name string) string {
	base := strings.ToLower(filepath.Base(name))
	switch {
	case strings.HasSuffix(base, ".bgeo.sc"):
		return "渲染与中间文件"
	case blenderBackup.MatchString(base):
		return "工程与模型"
	case modelShard.MatchString(base) || strings.HasSuffix(base, ".safetensors.index.json"):
		return "AI 模型"
	case volumePart.MatchString(base):
		return "压缩包"
	case streamPart.MatchString(base):
		return "视频"
	}
	switch strings.ToLower(filepath.Ext(base)) {
	case ".ts":
		if strings.HasSuffix(base, ".d.ts") {
			return "代码与笔记本"
		}
		return "类型待确认"
	case ".tsx", ".ipynb", ".js", ".mjs", ".py", ".swift", ".rs", ".cpp", ".java", ".go", ".jsx", ".wasm":
		return "代码与笔记本"
	case ".rgba", ".exr", ".dpx", ".bgeo", ".abc", ".vdb", ".bphys", ".bobj":
		return "渲染与中间文件"
	case ".mp4", ".avi", ".mov", ".mkv", ".m4v", ".webm", ".mxf", ".flv", ".mts", ".vob", ".hls", ".h264", ".h265", ".hevc", ".264", ".av1", ".m2ts", ".mjpeg":
		return "视频"
	case ".wav", ".mp3", ".aiff", ".m4a", ".flac", ".ogg", ".aac", ".opus", ".m4b", ".aif", ".caf", ".wma":
		return "音频"
	case ".jpg", ".jpeg", ".heic", ".png", ".tiff", ".tif", ".webp", ".raw", ".dng", ".psd", ".psb", ".kra", ".xcf", ".orf", ".nef", ".raf", ".arw", ".ai", ".svg", ".gif", ".avif", ".cr3":
		return "图片与设计"
	case ".blend", ".blend1", ".splat", ".sog", ".3dm", ".max", ".aep", ".prproj", ".c4d", ".fbx", ".usd", ".usdz", ".glb", ".obj", ".sketch", ".fig", ".stl", ".procreate", ".mesh", ".ply", ".gltf", ".usda", ".usdc":
		return "工程与模型"
	case ".dmg", ".xip", ".ipa", ".apk", ".pkg", ".deb", ".msi", ".exe":
		return "安装包"
	case ".zip", ".tar", ".gz", ".xz", ".rar", ".bz2", ".7z", ".tgz", ".zst", ".lz4":
		return "压缩包"
	case ".partial", ".aria2", ".td", ".bc!", ".!ut", ".opdownload", ".crdownload", ".download", ".part":
		return "未完成下载"
	case ".pt", ".pth", ".onnx", ".gguf", ".safetensors", ".ckpt", ".mlmodel", ".ggml", ".mlpackage", ".tflite", ".ptl", ".ggla", ".coreml":
		return "AI 模型"
	case ".iso", ".vmdk", ".vdi", ".vhdx", ".qcow2", ".img", ".sparseimage":
		return "镜像与虚拟磁盘"
	case ".db", ".sqlite", ".sqlite3", ".parquet", ".jsonl", ".ndjson", ".feather", ".orc", ".tsv", ".duckdb", ".csv", ".sql", ".hdf5", ".npz", ".npy", ".h5", ".arrow", ".mat":
		return "数据与数据库"
	case ".pdf", ".key", ".ppt", ".pptx", ".numbers", ".pages", ".doc", ".docx", ".epub", ".xls", ".xlsx", ".rtf":
		return "文档"
	case ".html", ".htm", ".mhtml", ".webarchive":
		return "网页与交互作品"
	case ".bin", ".dat":
		return "二进制数据"
	case ".log", ".ips", ".crash", ".dmp":
		return "运行记录"
	default:
		return "其他大文件"
	}
}

func mostRecent(info os.FileInfo) time.Time {
	st := info.Sys().(*syscall.Stat_t)
	latest := info.ModTime()
	for _, at := range []time.Time{time.Unix(0, changeTime(st)), birthTime(info), accessTime(st)} {
		if at.After(latest) {
			latest = at
		}
	}
	return latest
}

func lastOpen(e *Env, path string, deadline time.Time) (time.Time, bool) {
	if time.Now().After(deadline) {
		return time.Time{}, false
	}
	if _, real := e.Sys.(realSystem); real {
		ctx, cancel := context.WithDeadline(context.Background(), deadline)
		defer cancel()
		u := assess.ProbeLastUsed(ctx, path, nil)
		return u.At, !u.At.IsZero()
	}
	return e.Sys.LastUsed(path)
}

func describeLargeFiles(e *Env, items []DiskItem, deadline time.Time) {
	now := e.Now()
	// Local evidence of recent activity is sufficient to retain a file.
	// Spend Spotlight's limited budget only on unresolved, potentially idle files.
	sort.SliceStable(items, func(i, j int) bool { return items[i].Bytes > items[j].Bytes })
	deadline = minTime(deadline, time.Now().Add(2200*time.Millisecond))
	for i := range items {
		it := &items[i]
		it.Category = largeCategory(it.Path)
		it.IdleDays = 0
		it.Activity = "unknown"
		it.Usage = "使用记录不全"
		info, err := os.Lstat(it.Path)
		if err != nil || !info.Mode().IsRegular() || it.inventory != nil && !it.inventory.matches(filePrint(it.Path, info)) {
			it.ReviewOnly = true
			it.Usage = "扫描时已变化"
			it.Reason = "无法确认仍为原文件，请重新扫描。"
			continue
		}
		if it.inventory != nil && !it.ReviewOnly {
			if why := e.diskFileHold(*it.inventory, info); why != "" {
				it.ReviewOnly = true
				it.Reason = why
			}
		}
		latest := mostRecent(info)
		if !latest.After(now) && now.Sub(latest) < 30*24*time.Hour {
			it.Activity = "recent"
			it.Usage = "近 30 天有活动"
			it.IdleDays = int(now.Sub(latest) / (24 * time.Hour))
			continue
		}
		opened, known := lastOpen(e, it.Path, deadline)
		if it.inventory != nil {
			after, err := fingerprint(it.Path)
			if err != nil || !it.inventory.matches(after) {
				it.ReviewOnly = true
				it.Usage = "扫描时已变化"
				it.Reason = "无法确认仍为原文件，请重新扫描。"
				continue
			}
		}
		if it.inventory != nil && known && now.Sub(opened) < 2*time.Hour {
			it.ReviewOnly = true
			it.Reason = "最近打开过或时间异常，先留在原处。"
		}
		if opened.After(latest) {
			latest = opened
		}
		days := int(now.Sub(latest) / (24 * time.Hour))
		if latest.After(now) {
			it.Usage = "时间异常，先保留"
			continue
		}
		it.IdleDays = days
		switch {
		case days < 30:
			it.Activity = "recent"
			it.Usage = "近 30 天有活动"
		case !known || opened.IsZero():
			it.Usage = "未取得打开记录"
		case days >= 90:
			it.Activity = "cold"
			it.Usage = "长期未见使用"
		default:
			it.Activity = "quiet"
			it.Usage = "近期未见活动"
		}
	}
}

func minTime(a, b time.Time) time.Time {
	if b.Before(a) {
		return b
	}
	return a
}
