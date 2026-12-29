package forage

import (
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

const (
	kindToolCache = "tool_cache"
	brewFolder    = "Library/Caches/Homebrew/downloads"
	npxFolder     = ".npm/_npx"
	npxIdle       = 14 * 24 * time.Hour
)

var (
	npxID      = regexp.MustCompile("^[0-9a-f]{16}$")
	brewBottle = regexp.MustCompile("^[0-9a-f]{64}--([a-zA-Z0-9@_+.-]+)[.]bottle([.][0-9]+)?[.]tar[.]gz$")
)

// Mixed stores are never single cleanup units. Each archive or scratch
// installation must pass the same structural checks at scan and at staging.
func (e *Env) toolCacheRisk(p string, m Measure, now time.Time, deadline time.Time) string {
	if !e.insideHome(p) || e.isProtected(p) || !plainPath(p, false) ||
		m.Print.Path != p || !m.Complete || m.Files == 0 || m.Unsafe != "" || m.HasUserState || len(m.Repos) != 0 ||
		e.inCheckout(p) || !locallyAvailable(p) || time.Now().After(deadline) {
		return "路径、文件内容或项目状态无法确认"
	}
	parent, name := filepath.Dir(p), filepath.Base(p)
	switch parent {
	case e.rel(brewFolder):
		if !brewBottle.MatchString(name) || m.Print.IsDir || m.Links || m.Bytes < lim.installer ||
			now.Sub(m.lastChange()) < diskIdle || !gzipArchive(p, m.Print) {
			return "仅核对至少 3 天没有变化的 Homebrew 安装包"
		}
	case e.rel(npxFolder):
		if !npxID.MatchString(name) || !m.Print.IsDir || m.Bytes < lim.snack || now.Sub(m.lastChange()) < npxIdle ||
			!npxLayout(p, deadline) {
			return "npx 目录可能在使用，或含有共享、修改过的文件"
		}
	default:
		return "不是已识别的工具缓存"
	}
	return ""
}

func gzipArchive(p string, fp Fingerprint) bool {
	f, err := os.OpenFile(p, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	fi, err := f.Stat()
	fp.Tree = ""
	if err != nil || !fi.Mode().IsRegular() || !fp.matches(filePrint(p, fi)) {
		return false
	}
	var head [10]byte
	_, err = io.ReadFull(f, head[:])
	return err == nil && head[0] == 0x1f && head[1] == 0x8b && head[2] == 8 && head[3]&0xe0 == 0
}

// npx creates relative wrappers in .bin. Do not follow them during the
// walk. Verify their destinations are regular files within the same tree.
// A package with external links, hardlinks or extra top-level files stays.
func npxLayout(root string, deadline time.Time) bool {
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 3 {
		return false
	}
	for _, e := range entries {
		switch e.Name() {
		case "node_modules":
			if !e.IsDir() {
				return false
			}
		case "package.json", "package-lock.json":
			if !e.Type().IsRegular() {
				return false
			}
		default:
			return false
		}
	}
	modules := filepath.Join(root, "node_modules")
	return filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || time.Now().After(deadline) {
			return fs.ErrInvalid
		}
		if d.IsDir() {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			if filepath.Base(filepath.Dir(path)) != ".bin" {
				return fs.ErrInvalid
			}
			dest, err := os.Readlink(path)
			if err != nil || filepath.IsAbs(dest) {
				return fs.ErrInvalid
			}
			target := filepath.Join(filepath.Dir(path), dest)
			if !strings.HasPrefix(target, modules+"/") || !plainPath(target, false) {
				return fs.ErrInvalid
			}
			fi, err := os.Lstat(target)
			if err != nil || !fi.Mode().IsRegular() {
				return fs.ErrInvalid
			}
			return nil
		}
		fi, err := d.Info()
		if err != nil || !fi.Mode().IsRegular() || fi.Sys().(*syscall.Stat_t).Nlink != 1 {
			return fs.ErrInvalid
		}
		return nil
	}) == nil
}

func (f *finder) ruleToolCaches() {
	root := f.env.rel(brewFolder)
	deadline := time.Now().Add(f.budget)
	var paths []string
	for _, file := range f.readDir(root) {
		if time.Now().After(deadline) {
			f.note("Homebrew 缓存未在限定时间内核对完。")
			break
		}
		if !file.Type().IsRegular() || !brewBottle.MatchString(file.Name()) {
			continue
		}
		p := filepath.Join(root, file.Name())
		m := f.measure(p, nil)
		if f.env.toolCacheRisk(p, m, f.now, deadline) == "" {
			paths = append(paths, p)
		}
	}
	busy := f.env.busyPaths(paths, false, deadline, diskIdle)
	for _, p := range paths {
		if inUse, known := busy[p]; !known || inUse {
			continue
		}
		m := f.measure(p, nil)
		name := brewBottle.FindStringSubmatch(filepath.Base(p))[1]
		f.add(TierMaybe, kindToolCache, "Homebrew · "+name,
			fmt.Sprintf("预编译安装包，已 %d 天没有变化。重装时需重新下载，离线使用请保留。", f.days(m.lastChange())), []string{p}, m.Bytes, true, m.Newest)
	}
	deadline = time.Now().Add(f.budget)
	for _, dir := range f.readDir(f.env.rel(npxFolder)) {
		if time.Now().After(deadline) {
			f.note("npx 缓存未在限定时间内核对完。")
			break
		}
		if !dir.IsDir() || !npxID.MatchString(dir.Name()) {
			continue
		}
		p := f.env.rel(npxFolder, dir.Name())
		m := f.measure(p, nil)
		if why := f.env.toolCacheRisk(p, m, f.now, deadline); why != "" || f.env.activityRisk(p, true, npxIdle) != "" {
			if m.Bytes >= lim.snack {
				f.note("npx 缓存 · 保留含共享文件、受保护内容或未能确认闲置的工具目录。")
			}
			continue
		}
		f.add(TierMaybe, kindToolCache, "npx 临时工具 · "+dir.Name()[:8],
			fmt.Sprintf("已 %d 天没有变化。下次可能需要重新安装。若固定使用这个路径或修改过依赖，请保留。", f.days(m.lastChange())), []string{p}, m.Bytes, true, m.Newest)
	}
}
