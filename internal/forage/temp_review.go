package forage

import (
	"context"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"dustkeeper/internal/assess"
)

func temporaryHandles(ctx context.Context, name string, args ...string) ([]byte, error) {
	return visibleHandlesUnder("/private/tmp")(ctx, name, args...)
}

type temporaryClues struct {
	repo, db, sql, image, source, model, backup, packages bool
	caches, compilers                                     []string
}

// A familiar directory name is only a lead. The entire module tree still
// has to pass the same checks, including every directory's change time.
var swiftCacheName = regexp.MustCompile(`(?i)^(swift[-_]?cache|(?:swift[-_]?)?module[-_]?cache)(?:[.]noindex)?$`)

func (c *temporaryClues) note(root, path string, d fs.DirEntry) {
	name := strings.ToLower(d.Name())
	switch name {
	case ".git", ".hg", ".svn":
		c.repo = true
	case ".devdb", "pgdata", "pg_version":
		c.db = true
	case "backup", "backups", "rollback", "original", "restore":
		c.backup = true
	}
	if d.IsDir() {
		if strings.Count(path[len(root):], "/") <= 6 {
			if len(c.caches) < 12 && strings.Contains(name, "cache") && swiftCacheName.MatchString(name) {
				c.caches = append(c.caches, path)
			} else if path != root && len(c.compilers) < 12 && (goBuildName.MatchString(name) || clangCacheName.MatchString(name)) {
				c.compilers = append(c.compilers, path)
			}
		}
		return
	}
	switch filepath.Ext(name) {
	case ".sql":
		c.sql = true
	case ".sqlite", ".sqlite3", ".db", ".db-wal", ".ibd":
		c.db = true
	case ".img", ".vdi", ".sparsebundle", ".sparseimage", ".iso":
		c.image = true
	case ".swift", ".kt", ".java", ".go", ".py", ".tsx", ".rs", ".c", ".cpp", ".patch", ".blend", ".psd":
		c.source = true
	case ".gguf", ".safetensors", ".mlmodel", ".onnx", ".tflite":
		c.model = true
	case ".apk", ".aab", ".pkg", ".dmg", ".ipa", ".xip":
		c.packages = true
	case ".bak", ".backup":
		c.backup = true
	}
}

func workspaceInUse(root string, obs assess.OpenObservation) bool {
	for path := range obs.Paths {
		if contains(root, path) {
			return true
		}
	}
	return false
}

func (c temporaryClues) summary(e *Env, root string, deadline, newest time.Time, complete bool, obs assess.OpenObservation) (string, []ReviewEvidence) {
	if workspaceInUse(root, obs) {
		return "有进程正在使用。保留整个工作目录。", nil
	}
	var why string
	switch {
	case c.db:
		why = "含数据库或数据库目录，请保留。"
	case c.image:
		why = "含磁盘镜像，请保留。"
	case c.repo:
		why = "包含版本库，可能有未提交的修改，请保留。"
	case c.backup:
		why = "含备份或回退材料，请保留。"
	case c.sql:
		why = "含 SQL 脚本或导出文件，需保留工程和数据。"
	case c.source:
		why = "含源码或工程文件，保留工作目录。"
	case c.model:
		why = "含模型文件，保留工作目录。"
	case c.packages:
		why = "含安装包，请确认是否还需安装或回退。"
	case !complete:
		why = "未能完整盘点，仅统计部分占用。"
	case newest.IsZero() || e.Now().Sub(newest) < 7*24*time.Hour:
		why = "近 7 天有变化或时间不明，建议保留。"
	default:
		why = fmt.Sprintf("%d 天未观察到改动，仍可能有工作成果。", int(e.Now().Sub(newest).Hours()/24))
	}
	if obs.Coverage != "visible_processes_only" {
		return why + " 未能完整检查占用。", nil
	}
	if time.Now().After(deadline) {
		return why, nil
	}
	var evidence []ReviewEvidence
	var size int64
	for _, dir := range c.caches {
		cache, recent := inspectCompiler(e, root, dir, deadline)
		if cache.Bytes >= 32*mb && !recent {
			evidence = append(evidence, cache)
			size += cache.Bytes
		}
	}
	if len(evidence) > 0 {
		why += fmt.Sprintf(" 可单独核对 %d 处 Swift 编译缓存（%.1f MB），至少 3 天无变化。", len(evidence), float64(size)/1e6)
	}
	for _, dir := range c.compilers {
		cache, recent := inspectCompiler(e, root, dir, deadline)
		if cache.Bytes < 32*mb {
			continue
		}
		name := "Go 构建缓存"
		if cache.Kind == "clang_modules" {
			name = "Clang 编译缓存"
		}
		if recent {
			why += fmt.Sprintf(" %s %.1f MB，%s", name, float64(cache.Bytes)/1e6, cache.Reason)
			continue
		}
		why += fmt.Sprintf(" 可单独核对 %s %.1f MB，至少 72 小时无变化。", name, float64(cache.Bytes)/1e6)
		evidence = append(evidence, cache)
	}
	if len(evidence) > 0 {
		return why, evidence
	}
	if complete && !c.repo && c.packages && !c.db && !c.sql && !c.image && !c.source && !c.backup && !c.model {
		if items := matchingAPKSet(e, root, deadline); len(items) > 0 {
			return fmt.Sprintf("全部 %d 个 APK 在下载目录有内容相同的独立文件。仍请确认是否依赖这里的路径。", len(items)), items
		}
	}
	return why, nil
}

// An unrelated nested checkout makes the parent incomplete, but should
// not hide a separately checked compiler cache in another subtree.
func temporaryCheckout(root, dir string) bool {
	for p := filepath.Dir(dir); contains(root, p); p = filepath.Dir(p) {
		for _, name := range []string{".git", ".hg", ".svn"} {
			if _, err := os.Lstat(filepath.Join(p, name)); !os.IsNotExist(err) {
				return true
			}
		}
		if p == root || filepath.Dir(p) == p {
			break
		}
	}
	return false
}

var moduleBucket = regexp.MustCompile("^[A-Z0-9]{8,16}$")
var moduleFile = regexp.MustCompile("^[_A-Za-z0-9.]+-[A-Z0-9]{6,18}[.]pcm$")
