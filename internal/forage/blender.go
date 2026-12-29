package forage

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

var blenderCaches = []struct{ name, title string }{
	{"com.apple.gpuarchiver", "Blender · GPU 编译缓存"},
	{"com.apple.metal", "Blender · Metal 着色器缓存"},
	{"com.apple.metalfe", "Blender · Metal 前端缓存"},
}

// blenderCacheBase resolves the user's Blender cache root. In production it
// must be the resolved C directory under /private/var/folders. Tests can point
// this at a disposable tree.
func (env *Env) blenderCacheBase(deadline time.Time) (string, bool) {
	if env.blenderCacheOverride != "" {
		base := env.blenderCacheOverride
		if !plainPath(base, false) {
			return "", false
		}
		return base, true
	}
	if runtime.GOOS != "darwin" {
		return "", false
	}
	home, err := os.UserHomeDir()
	if err != nil || home != env.Home {
		return "", false
	}
	timeout := time.Second
	if !deadline.IsZero() {
		timeout = min(timeout, time.Until(deadline))
	}
	location, err := runQuiet(timeout, "/usr/bin/getconf", "DARWIN_USER_CACHE_DIR")
	if err != nil || location == "" {
		return "", false
	}
	location, err = filepath.EvalSymlinks(location)
	if err != nil || !strings.HasPrefix(location, "/private/var/folders/") || filepath.Base(location) != "C" {
		return "", false
	}
	base := filepath.Join(location, "org.blenderfoundation.blender")
	if !plainPath(base, false) {
		return "", false
	}
	return base, true
}

func (env *Env) blenderCachePath(p string) bool {
	if !filepath.IsAbs(p) || filepath.Clean(p) != p {
		return false
	}
	base, ok := env.blenderCacheBase(time.Now().Add(time.Second))
	if !ok {
		return false
	}
	for _, sub := range blenderCaches {
		if p == filepath.Join(base, sub.name) {
			return true
		}
	}
	return false
}

func (env *Env) stageablePath(p string) bool {
	return env.insideHome(p) || env.blenderCachePath(p)
}

func (env *Env) stageRoot(p string) (string, bool) {
	if env.insideHome(p) {
		return env.Home, true
	}
	base, ok := env.blenderCacheBase(time.Now().Add(time.Second))
	if !ok {
		return "", false
	}
	for _, sub := range blenderCaches {
		if p == filepath.Join(base, sub.name) {
			return base, true
		}
	}
	return "", false
}

// macOS puts Blender's Metal and GPU archives outside the home directory.
// Keep these out of automatic cleanup target lists; the user can still stage
// them explicitly from the disk review page.
func (r *DiskReport) inspectBlender(env *Env, deadline time.Time) {
	if env.blenderCacheOverride == "" && (runtime.GOOS != "darwin" || !env.fromDisk) {
		return
	}
	base, ok := env.blenderCacheBase(deadline)
	if !ok {
		return
	}
	root, err := fingerprint(env.Home)
	if err != nil {
		return
	}
	for _, sub := range blenderCaches {
		p := filepath.Join(base, sub.name)
		if protectedBy(env.userAvoid, p, true) || !plainPath(p, false) {
			continue
		}
		fp, err := fingerprint(p)
		if err != nil || !fp.IsDir || fp.Device != root.Device {
			continue
		}
		m := measure(p, deadline, nil)
		if !m.Complete {
			r.Notes = append(r.Notes, sub.title+" 仅统计了可读取的部分。")
		}
		if m.Bytes < lim.snack {
			continue
		}
		reason := "系统管理的渲染缓存。清理后 Blender 需要重新编译。"
		if env.Now().Sub(m.lastChange()) < diskIdle {
			reason = "最近 3 天有渲染活动，建议保留。"
		}
		held := env.blenderHold(m, env.Now())
		if held != "" {
			reason = held
		}
		r.Items = append(r.Items, DiskItem{Title: sub.title, Path: p, Bytes: m.Bytes, Exact: m.Complete, Reason: reason, ReviewOnly: held != "", Group: "render", inventory: &m.Print})
	}
}
