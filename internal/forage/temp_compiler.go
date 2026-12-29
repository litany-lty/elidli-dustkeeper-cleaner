package forage

import (
	"bytes"
	"context"
	"io"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/assess"
	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

var (
	goBuildName    = regexp.MustCompile(`(?i)^go[-_]?(?:build(?:[-_]?cache)?|cache)$`)
	clangCacheName = regexp.MustCompile(`(?i)^clang[-_]?(?:module[-_]?)?cache(?:[.]noindex)?$`)
	goBucket       = regexp.MustCompile(`^[0-9a-f]{2}$`)
	goAction       = regexp.MustCompile(`^v1 ([a-f0-9]{64}) ([a-f0-9]{64}) ([ 0-9]{20}) ([ 0-9]{20})\n$`)
	swiftSidecar   = regexp.MustCompile(`^[_A-Za-z0-9.]+-[A-Z0-9]{6,18}[.]swiftmodule$`)
)

type compilerLayout struct {
	goCache          bool
	readme, index    bool
	data, refs       map[string]int64
	modules, buckets int
	lastAction       time.Time
}

// Read just the format marker or small index record. Never open the Go
// output blobs, unmarshal modules or follow paths from a cache record.
func compilerHeader(dir *fsops.Dir, fp Fingerprint, limit int64) []byte {
	fd, err := unix.Openat(dir.DirFD(), filepath.Base(fp.Path), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil
	}
	f := os.NewFile(uintptr(fd), fp.Path)
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() || !fp.matches(filePrint(fp.Path, fi)) {
		return nil
	}
	b := make([]byte, min(limit, fp.Size))
	if _, err := io.ReadFull(f, b); err != nil {
		return nil
	}
	return b
}

func (c *compilerLayout) goFile(dir *fsops.Dir, bucket, name string, fp Fingerprint) bool {
	if bucket == "" {
		if fp.Size > 1024 {
			return false
		}
		switch name {
		case "README":
			const heading = "This directory holds cached build artifacts from the Go build system.\n"
			const readme = heading + `Run "go clean -cache" if the directory is getting too large.
Run "go clean -fuzzcache" to delete the fuzz cache.
See go.dev to learn more about Go.
`
			data := string(compilerHeader(dir, fp, 1024))
			c.readme = data == heading || data == readme
			return c.readme
		case "trim.txt", "testexpire.txt":
			n, err := strconv.ParseUint(strings.TrimSpace(string(compilerHeader(dir, fp, 64))), 10, 63)
			return fp.Size <= 32 && err == nil && n > 0
		}
		return false
	}
	if !goBuild.accepts(bucket+"/"+name) || !strings.HasPrefix(name, bucket) {
		return false
	}
	if strings.HasSuffix(name, "-d") {
		c.data[name[:64]] = fp.Size
		return true
	}
	if fp.Size != 175 {
		return false
	}
	m := goAction.FindSubmatch(compilerHeader(dir, fp, 175))
	if m == nil || string(m[1]) != name[:64] {
		return false
	}
	key := string(m[2])
	stamp, err := strconv.ParseInt(strings.TrimLeft(string(m[4]), " "), 10, 64)
	if err != nil || stamp <= 0 {
		return false
	}
	if at := time.Unix(0, stamp); at.After(c.lastAction) {
		c.lastAction = at
	}
	size, err := strconv.ParseInt(strings.TrimLeft(string(m[3]), " "), 10, 64)
	if old, ok := c.refs[key]; err != nil || ok && old != size {
		return false
	}
	c.refs[key] = size
	return true
}

func (c *compilerLayout) clangFile(dir *fsops.Dir, bucket, name string, fp Fingerprint) bool {
	switch {
	case bucket == "" && name == "modules.timestamp":
		return fp.Size == 0
	case bucket == "" && swiftSidecar.MatchString(name):
		// Swift can place a binary module or a dependency manifest here.
		h := compilerHeader(dir, fp, 1024)
		return bytes.HasPrefix(h, []byte{0xe2, 0x9c, 0xa8, 0x0e}) ||
			bytes.HasPrefix(h, []byte("---\npath:")) && bytes.Contains(h, []byte("\ndependencies:"))
	case bucket != "" && name == "modules.idx":
		c.index = fp.Size > 4 && string(compilerHeader(dir, fp, 4)) == "BCGI"
		return c.index
	case bucket != "" && moduleFile.MatchString(name) && fp.Size > 4:
		h := compilerHeader(dir, fp, 4096)
		// Clang emits raw ASTs and Mach-O objects containing a clangast section.
		if bytes.HasPrefix(h, []byte("CPCH")) ||
			bytes.HasPrefix(h, []byte{0xcf, 0xfa, 0xed, 0xfe}) && bytes.Contains(h, []byte("__clangast\x00")) && bytes.Contains(h, []byte("CPCH")) {
			c.modules++
			return true
		}
	}
	return false
}

func (c *compilerLayout) valid() bool {
	if c.goCache {
		return c.buckets == 256 && c.readme && len(c.data) >= 2 && maps.Equal(c.data, c.refs)
	}
	return c.index && c.modules >= 3
}

// Check the subdirectory separately. A sibling checkout can make inventory
// incomplete, but a checkout enclosing this cache always rules it out.
func inspectCompiler(e *Env, workspace, path string, deadline time.Time) (ReviewEvidence, bool) {
	name := filepath.Base(path)
	goCache := goBuildName.MatchString(name)
	if (!goCache && !clangCacheName.MatchString(name) && !swiftCacheName.MatchString(name)) || e.isProtected(path) || protectedBy(e.userAvoid, path, true) ||
		!contains(workspace, path) || time.Now().After(deadline) || !plainPath(path, false) {
		return ReviewEvidence{}, false
	}
	fp, err := fingerprint(path)
	if err != nil || !fp.IsDir {
		return ReviewEvidence{}, false
	}
	if hide, demote := e.choices.decision(fp, TierSnack); hide || demote {
		return ReviewEvidence{}, false
	}
	ev, recent := readCompilerLayout(e, workspace, path, goCache, deadline)
	if ev.Bytes > 0 && swiftCacheName.MatchString(name) {
		ev.Kind = "swift_modules"
		ev.Reason = "已核对 Swift 编译模块、索引和依赖清单格式，至少 72 小时无变化。"
	}
	return ev, recent
}

// readCompilerLayout also handles renamed, privately stored cache entries.
// Callers decide whether the path is eligible and idle. Zero bytes means
// unverified. The second result reports activity inside the 72-hour window.
func readCompilerLayout(e *Env, workspace, path string, goCache bool, deadline time.Time) (ReviewEvidence, bool) {
	return compilerLayoutEvidence(e, workspace, path, goCache, deadline, false)
}

// A stamp without an index is useful as read-only evidence in the
// volume inventory. It must never qualify for automatic maintenance.
func compilerLayoutEvidence(e *Env, workspace, path string, goCache bool, deadline time.Time, volumeOnly bool) (ReviewEvidence, bool) {
	var none ReviewEvidence
	rel, err := filepath.Rel(workspace, path)
	if err != nil || rel == "." || !filepath.IsLocal(rel) || strings.Count(rel, "/") >= 6 ||
		time.Now().After(deadline) || !plainPath(workspace, false) || !plainPath(path, false) || temporaryCheckout(workspace, path) {
		return none, false
	}
	c := compilerLayout{goCache: goCache}
	if c.goCache {
		c.data, c.refs = map[string]int64{}, map[string]int64{}
	}
	root, err := fsops.OpenRoot(workspace)
	if err != nil {
		return none, false
	}
	defer root.Close()
	var checked []Fingerprint
	var total int64
	var newest time.Time
	uid := uint32(os.Getuid())
	for p := path; ; p = filepath.Dir(p) {
		switch strings.ToLower(filepath.Ext(p)) {
		case ".app", ".bundle", ".framework", ".plugin", ".appex", ".mlpackage", ".mlmodelc", ".mlmodel", ".sparsebundle", ".xcarchive", ".xcodeproj", ".xcworkspace":
			return none, false
		}
		switch strings.ToLower(filepath.Base(p)) {
		case "backup", "backups", "rollback", "original", "restore", "pgdata":
			return none, false
		}
		info, err := os.Lstat(p)
		if err != nil || !info.IsDir() || info.Sys().(*syscall.Stat_t).Uid != uid || !locallyAvailable(p) {
			return none, false
		}
		fp := filePrint(p, info)
		if fp.Device != root.Dev() {
			return none, false
		}
		if p == path {
			newest = maxCompilerTime(newest, fp)
		}
		checked = append(checked, fp)
		if p == workspace {
			break
		}
	}
	// Both formats have a flat root and one level of buckets.
	acceptBucket, acceptFile := moduleBucket.MatchString, c.clangFile
	if goCache {
		acceptBucket, acceptFile = goBucket.MatchString, c.goFile
	}
	left := 32768
	var hasStamp bool
	var swiftCount int
	if volumeOnly {
		left = 2048
	}
	var walk func(string) bool
	walk = func(bucket string) bool {
		d, err := root.OpenDir([]byte(filepath.Join(rel, bucket)))
		if err != nil {
			return false
		}
		defer d.Close()
		entries, err := d.Readdir(left + 1)
		if err != nil && err != io.EOF || len(entries) > left {
			return false
		}
		left -= len(entries)
		before := c.modules
		for _, entry := range entries {
			if time.Now().After(deadline) {
				return false
			}
			name := entry.Name()
			id, tok, blocked, err := d.StatEntryWithBlocked(name)
			if err != nil || blocked || tok.UID != uid || id.Device != root.Dev() {
				return false
			}
			info, err := entry.Info()
			if err != nil {
				return false
			}
			fp := filePrint(filepath.Join(path, bucket, name), info)
			if fp.Inode != id.Inode || fp.Device != id.Device || fp.ChangeNS != tok.CTimeNS {
				return false
			}
			checked = append(checked, fp)
			newest = maxCompilerTime(newest, fp)
			if info.IsDir() {
				if bucket != "" || !acceptBucket(name) || !walk(name) {
					return false
				}
				c.buckets++
				continue
			}
			if !info.Mode().IsRegular() || tok.NLink != 1 || !acceptFile(d, bucket, name, fp) {
				return false
			}
			if volumeOnly && bucket == "" {
				if name == "modules.timestamp" {
					hasStamp = true
				}
				if swiftSidecar.MatchString(name) && bytes.HasPrefix(compilerHeader(d, fp, 4), []byte{0xe2, 0x9c, 0xa8, 0x0e}) {
					swiftCount++
				}
			}
			total += diskBytes(info)
		}
		return bucket == "" || c.goCache || c.modules > before
	}
	if !walk("") || total <= 0 {
		return none, false
	}
	if volumeOnly {
		if goCache || !swiftCacheName.MatchString(filepath.Base(path)) || !hasStamp || swiftCount < 2 || c.modules < 3 || c.buckets < 1 {
			return none, false
		}
	} else if !c.valid() {
		return none, false
	}
	if c.lastAction.After(newest) {
		newest = c.lastAction
	}
	now := e.Now()
	if now.Sub(newest) >= diskIdle {
		if _, native := e.Sys.(realSystem); native {
			ctx, cancel := context.WithDeadline(context.Background(), deadline)
			defer cancel()
			if last := assess.ProbeLastUsed(ctx, path, nil); last.Status == "observed" && last.At.After(newest) {
				newest = last.At
			}
		} else if e.Sys != nil {
			if last, ok := e.Sys.LastUsed(path); ok && last.After(newest) {
				newest = last
			}
		}
	}
	// Re-check every child, including in-place rewrites that do not change
	// the parent directory. Check the workspace and enclosing paths last.
	for i := len(checked) - 1; i >= 0; i-- {
		if time.Now().After(deadline) {
			return none, false
		}
		after, err := fingerprint(checked[i].Path)
		if err != nil || !checked[i].matches(after) {
			return none, false
		}
	}
	if !plainPath(path, false) || temporaryCheckout(workspace, path) || time.Now().After(deadline) {
		return none, false
	}
	result := ReviewEvidence{recentAt: newest, Kind: "clang_modules", Path: path, Bytes: total, Reason: "已核对 Clang 模块和索引格式，至少 72 小时无变化。"}
	if c.goCache {
		result.Kind = "go_build"
		result.Reason = "Go 构建索引与全部数据文件的名称、大小相符，至少 72 小时无变化。"
	}
	if now.Sub(newest) < diskIdle {
		result.Reason = "近 72 小时有活动，暂不纳入复核。"
		return result, true
	}
	return result, false
}

func maxCompilerTime(t time.Time, fp Fingerprint) time.Time {
	if fp.ModTime.After(t) {
		t = fp.ModTime
	}
	if ct := time.Unix(0, fp.ChangeNS); ct.After(t) {
		t = ct
	}
	return t
}
