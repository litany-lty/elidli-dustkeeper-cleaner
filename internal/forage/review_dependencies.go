package forage

import (
	"bytes"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"dustkeeper/internal/strictjson"
)

// A hidden npm lock describes the set actually installed on this platform.
// The project lock can also contain optional packages for other platforms.
// Do not execute npm, use registry URLs, or follow any path in either lock.
type dependencyLock struct {
	LockfileVersion int
	Packages        map[string]struct {
		Version, Integrity     string
		Link, HasInstallScript bool
	}
}

// Both package locks and updater manifests are untrusted local observations.
// A caller chooses the schema and byte limit. Manifest strings never choose
// which file to open.
func reviewManifest[T any](path string, limit int, deadline time.Time) (T, Fingerprint, bool) {
	var value T
	if time.Now().After(deadline) || !plainPath(path, false) || !locallyAvailable(path) {
		return value, Fingerprint{}, false
	}
	raw, fp, ok := reviewBytes(path, int64(limit), nil)
	opts := strictjson.Defaults()
	opts.MaxBytes = limit
	opts.StrictStruct = false
	opts.IntegerOnly = false
	ok = ok && strictjson.Unmarshal(raw, &value, opts) == nil && unchangedLocal(fp)
	return value, fp, ok
}

func readDependencyLock(path string, deadline time.Time) (dependencyLock, Fingerprint, bool) {
	lock, fp, ok := reviewManifest[dependencyLock](path, 4<<20, deadline)
	return lock, fp, ok && (lock.LockfileVersion == 2 || lock.LockfileVersion == 3) && len(lock.Packages) > 0 && len(lock.Packages) <= 4096
}

// Bound both the per-file read and the total work across a set of payloads.
// Failed comparisons also consume the shared budget.
type payloadBudget struct {
	deadline time.Time
	left     int64
}

func (b *payloadBudget) matches(path string, sum []byte, limit int64) bool {
	if b.left <= 0 || !plainPath(path, false) || !locallyAvailable(path) || time.Now().After(b.deadline) {
		return false
	}
	f, fp, ok := localReviewFile(path, min(b.left, limit))
	if !ok {
		return false
	}
	defer f.Close()
	h := sha512.New()
	for left := fp.Size; left > 0; {
		if time.Now().After(b.deadline) {
			return false
		}
		n, err := io.CopyN(h, f, min(left, 1<<20))
		b.left -= n
		if err != nil || n <= 0 {
			return false
		}
		left -= n
	}
	return bytes.Equal(h.Sum(nil), sum) && unchangedLocal(fp)
}

func (e *Env) dependencyEvidence(b Bite, deadline time.Time) (string, string) {
	parent := filepath.Dir(b.Orig)
	if !plainPath(parent, false) || e.protected(parent, false) || !plainPath(b.Stored, false) || !plainPath(b.Orig, true) || time.Now().After(deadline) {
		return "", ""
	}
	switch filepath.Base(b.Orig) {
	case "node_modules":
		project := filepath.Join(parent, "package-lock.json")
		hidden := filepath.Join(b.Stored, ".package-lock.json")
		if e.isProtected(project) || e.excludedStored(hidden) {
			return "", ""
		}
		source, one, ok := readDependencyLock(project, deadline)
		if !ok {
			return "", ""
		}
		installed, two, ok := readDependencyLock(hidden, deadline)
		if !ok || one.sameObject(two) {
			return "", ""
		}
		matched, total, scripts, local := 0, 0, 0, 0
		budget := payloadBudget{deadline, 256 << 20}
		checked := map[string]bool{}
		// A bounded offline check must be repeatable even when the byte limit is reached.
		for _, name := range slices.Sorted(maps.Keys(installed.Packages)) {
			pkg := installed.Packages[name]
			if time.Now().After(deadline) {
				return "", ""
			}
			if name == "" {
				continue
			}
			total++
			ref, ok := source.Packages[name]
			if !ok || !strings.HasPrefix(name, "node_modules/") || !filepath.IsLocal(name) || filepath.Clean(name) != name || pkg.Link || ref.Link || pkg.Version == "" || ref.Version != pkg.Version ||
				pkg.Integrity != ref.Integrity || !strings.HasPrefix(pkg.Integrity, "sha512-") {
				continue
			}
			hash, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(pkg.Integrity, "sha512-"))
			if err != nil || len(hash) != sha512.Size {
				continue
			}
			matched++
			if pkg.HasInstallScript || ref.HasInstallScript {
				scripts++
			}
			if _, seen := checked[pkg.Integrity]; !seen {
				k := hex.EncodeToString(hash)
				p := e.rel(".npm/_cacache/content-v2/sha512", k[:2], k[2:4], k[4:])
				checked[pkg.Integrity] = !e.isProtected(p) && budget.matches(p, hash, 128<<20)
			}
			if checked[pkg.Integrity] {
				local++
			}
		}
		if total == 0 || time.Now().After(deadline) || !unchangedLocal(one) || !unchangedLocal(two) {
			return "", ""
		}
		why := fmt.Sprintf("已装清单中 %d/%d 项与项目锁定的版本和完整性值一致，其中 %d 项在本机找到校验通过的安装数据。", matched, total, local)
		if matched != total {
			return "dependency_gap", why + "有依赖无法对应，保留原目录。"
		}
		if scripts > 0 {
			why += fmt.Sprintf("%d 项含安装脚本。", scripts)
		}
		if local < total {
			why += "离线重装条件未核实。"
		}
		return "dependency_match", why + "清单不能排除本地修改，保留暂存。"
	case ".venv", "venv":
		old, live := filepath.Join(b.Stored, "pyvenv.cfg"), filepath.Join(b.Orig, "pyvenv.cfg")
		if e.excludedStored(old) || e.isProtected(live) {
			return "", ""
		}
		a, ok1 := smallRegular(old)
		c, ok2 := smallRegular(live)
		if ok1 && ok2 && !a.sameObject(c) {
			return "environment", "原位置已有独立的 Python 环境。环境配置文件存在，仍未核实第三方库和本地改动是否齐全。"
		}
	case "target":
		if e.isProtected(filepath.Join(parent, "pom.xml")) {
			return "", ""
		}
		if _, ok := smallRegular(filepath.Join(parent, "pom.xml")); ok {
			return "build_output", "识别到 Maven 构建目录。打包产物、生成源码和内嵌资源可能没有独立副本，保留整组。"
		}
	}
	return "", ""
}

func smallRegular(p string) (Fingerprint, bool) {
	if !plainPath(p, false) {
		return Fingerprint{}, false
	}
	fi, err := os.Lstat(p)
	if err != nil || !fi.Mode().IsRegular() || fi.Size() <= 0 || fi.Size() > 4<<20 {
		return Fingerprint{}, false
	}
	return filePrint(p, fi), true
}
