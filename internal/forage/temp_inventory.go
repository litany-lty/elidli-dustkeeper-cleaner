package forage

import (
	"context"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/assess"
)

// Scratch work stays outside move, release and digest. Only a confirmed
// care plan or the separate idle-cache opt-in can process an independently
// verified compiler cache. Neither operation removes its parent directory.
func (r *DiskReport) inspectTemporary(e *Env, deadline time.Time) {
	if _, testing := e.Sys.(interface{ compilerFixture() }); testing && !e.fromDisk {
		r.reviewTemporary(e, e.compilerBase(), deadline, 32*mb, assess.OpenObservation{Coverage: "visible_processes_only"})
		return
	}
	if runtime.GOOS != "darwin" || !e.fromDisk {
		return
	}
	h, err := os.UserHomeDir()
	if err != nil || e.Home != h {
		return
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	obs := assess.ProbeOpenFiles(ctx, "/private/tmp", temporaryHandles)
	r.reviewTemporary(e, "/private/tmp", deadline, 200*mb, obs)
}

func (r *DiskReport) temporaryFolders(e *Env, base string, deadline time.Time, minimum int64) {
	r.reviewTemporary(e, base, deadline, minimum, assess.OpenObservation{})
}

func (r *DiskReport) reviewTemporary(e *Env, base string, deadline time.Time, minimum int64, obs assess.OpenObservation) {
	if !plainPath(base, false) || protectedBy(e.userAvoid, base, false) {
		return
	}
	root, err := fingerprint(base)
	if err != nil {
		return
	}
	uid := uint32(os.Getuid())
	entries, err := os.ReadDir(base)
	if err != nil {
		return
	}
	links := map[fileKey]bool{}
	for _, d := range entries {
		if time.Now().After(deadline) {
			r.Notes = append(r.Notes, "临时工作目录只统计了部分占用。")
			return
		}
		if !d.IsDir() || strings.HasPrefix(d.Name(), ".") {
			continue
		}
		p := filepath.Join(base, d.Name())
		if protectedBy(e.userAvoid, p, true) || !plainPath(p, false) {
			continue
		}
		fi, err := d.Info()
		if err != nil || fi.Sys().(*syscall.Stat_t).Uid != uid || uint64(fi.Sys().(*syscall.Stat_t).Dev) != root.Device {
			continue
		}
		var clues temporaryClues
		var gradleRoots []string
		var bytes int64
		classes := map[string]int64{}
		var newest time.Time
		complete := true
		err = filepath.WalkDir(p, func(path string, ent fs.DirEntry, err error) error {
			if time.Now().After(deadline) {
				return os.ErrDeadlineExceeded
			}
			if err != nil {
				complete = false
				return nil
			}
			if ent.Type()&os.ModeSymlink != 0 {
				complete = false
				return nil
			}
			info, err := ent.Info()
			if err != nil {
				complete = false
				if ent.IsDir() {
					return fs.SkipDir
				}
				return nil
			}
			st := info.Sys().(*syscall.Stat_t)
			if st.Uid == uid && fileDevice(st.Dev) == root.Device {
				clues.note(p, path, ent)
				if ent.IsDir() && ent.Name() == "caches" && filepath.Base(filepath.Dir(path)) == "gradle" && len(gradleRoots) < 4 {
					gradleRoots = append(gradleRoots, path)
				}
			}
			if st.Uid != uid || fileDevice(st.Dev) != root.Device || ent.IsDir() && strings.HasPrefix(ent.Name(), ".") {
				complete = false
				if ent.IsDir() {
					return fs.SkipDir
				}
				return nil
			}
			if info.ModTime().After(newest) {
				newest = info.ModTime()
			}
			if ct := time.Unix(0, changeTime(st)); ct.After(newest) {
				newest = ct
			}
			if !info.Mode().IsRegular() {
				return nil
			}
			if st.Nlink > 1 {
				key := fileKey{fileDevice(st.Dev), uint64(st.Ino)}
				if links[key] {
					return nil
				}
				links[key] = true
			}
			size := diskBytes(info)
			bytes += size
			if label := temporaryType(path[len(p):]); label != "" {
				classes[label] += size
			}
			return nil
		})
		// Small workspaces with their own large compiler cache would
		// otherwise fall below the normal 200 MiB inventory threshold.
		small := bytes < minimum
		if small && (bytes < 32*mb || len(clues.caches)+len(clues.compilers) == 0) {
			continue
		}
		exact := complete && err == nil
		// An automatic job may inspect only the compiler layouts. Do not
		// compare installers, shared dependencies or any personal files.
		// A model alongside a verified cache, like a sibling source file,
		// remains outside the manifest. A model *inside* it invalidates
		// the layout, and a cache inside a bundle is never eligible.
		manualOnly := !exact || clues.repo || clues.db || clues.image || clues.backup || clues.sql
		if r.compilerOnly || small {
			if r.compilerOnly && manualOnly || len(clues.caches)+len(clues.compilers) == 0 {
				continue
			}
			clues.packages = false
		}
		reason, evidence := clues.summary(e, p, deadline, newest, exact, obs)
		// A generated jar inside a developer workspace may also exist in
		// the user cache. Even a match is not permission to remove the project.
		if small && len(evidence) == 0 {
			continue
		}
		if !small && !r.compilerOnly && obs.Coverage == "visible_processes_only" && !clues.repo {
			for _, dir := range gradleRoots {
				if e.isProtected(dir) || temporaryCheckout(p, dir) || workspaceInUse(p, obs) {
					continue
				}
				for _, x := range e.gradleCopies(dir, deadline) {
					reason += fmt.Sprintf(" 本机另有相同的 Gradle 生成包（%.1f MB）。", float64(x.Bytes)/1e6)
					if !newest.IsZero() && e.Now().Sub(newest) >= diskIdle && !clues.db && !clues.sql && !clues.image && !clues.backup && exact {
						evidence = append(evidence, x)
					} else {
						reason += "仍可能供本次工作使用，先保留。"
					}
				}
			}
		}
		reason += temporaryBreakdown(classes, bytes)
		for i := range evidence {
			evidence[i].manualOnly = manualOnly
		}
		var hints []string
		for _, ev := range evidence {
			if ev.Kind == "swift_modules" {
				hints = append(hints, ev.Path)
			}
		}
		r.Items = append(r.Items, DiskItem{Path: p, Title: "临时工作目录 · " + d.Name(), Bytes: bytes, Exact: exact, Reason: reason, Group: "temporary", ReviewOnly: true, ReviewPaths: hints, Evidence: evidence})
	}
}

// Composition describes visible files, not eligibility. Classify once, in
// priority order, so an APK in a build folder never also counts as an object.
func temporaryType(rel string) string {
	p := strings.ToLower(rel)
	switch {
	case strings.Contains(p, "/backup/"), strings.Contains(p, "/backups/"), strings.Contains(p, ".app.bak/"), strings.Contains(p, "/rollback"), strings.Contains(p, "/original/"):
		return "回退与备份"
	case strings.Contains(p, "/go-cache/"), strings.Contains(p, "/gocache/"), strings.Contains(p, "/clang-cache/"), strings.Contains(p, "/swift-cache/"):
		return "编译缓存目录"
	case strings.Contains(p, "/gradle/caches/"), strings.Contains(p, "/gradle/wrapper/"):
		return "Gradle 依赖和缓存"
	case strings.Contains(p, "/node_modules/"), strings.Contains(p, "/vendor/"), strings.Contains(p, "/site-packages/"):
		return "项目依赖"
	}
	switch filepath.Ext(p) {
	case ".img", ".iso", ".vdi", ".sparseimage":
		return "镜像"
	case ".apk", ".aab", ".dmg", ".xip", ".pkg", ".ipa":
		return "安装包"
	case ".onnx", ".gguf", ".safetensors", ".mlmodel", ".tflite":
		return "模型文件"
	case ".zip", ".tar", ".bz2", ".gz", ".xz", ".zst":
		return "压缩包"
	case ".db", ".ibd", ".sqlite", ".sqlite3":
		return "数据库文件"
	case ".jar", ".aar", ".dex", ".o", ".dylib", ".so", ".a", ".class", ".pcm", ".swiftmodule":
		return "编译文件和库"
	}
	return ""
}

func temporaryBreakdown(sizes map[string]int64, total int64) string {
	var names []string
	for name, size := range sizes {
		if size >= 32*mb && size >= total/10 {
			names = append(names, name)
		}
	}
	sort.Slice(names, func(i, j int) bool {
		return largerFirst(sizes[names[i]], sizes[names[j]], names[i], names[j])
	})
	if len(names) == 0 {
		return ""
	}
	var parts []string
	for _, name := range names[:min(len(names), 2)] {
		parts = append(parts, fmt.Sprintf("%s %.1f MB", name, float64(sizes[name])/1e6))
	}
	return " 其中" + strings.Join(parts, "、") + "。"
}
