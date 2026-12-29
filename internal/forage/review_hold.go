package forage

import (
	"bytes"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// Evidence about a child never promotes its parent, changes a fingerprint,
// or supplies a target for digest. Never inspect arbitrary stored app data.
func (e *reviewPass) inspectLayout(v Entry, b Bite, r *StoredAdvice) {
	deadline := e.deadline
	if v.Kind == KindDeps {
		r.Reason = "可能依赖本地修改或离线组件，暂不建议清理。"
		parent := filepath.Dir(b.Orig)
		if !plainPath(parent, false) || e.protected(parent, false) {
			return
		}
		var markers []string
		switch filepath.Base(b.Orig) {
		case "node_modules":
			markers = []string{"package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock"}
		case "target":
			markers = []string{"pom.xml"}
		case "venv", ".venv":
			markers = []string{"uv.lock", "poetry.lock", "requirements.txt"}
		}
		for _, name := range markers {
			p := filepath.Join(parent, name)
			if e.isProtected(p) {
				continue
			}
			if f, err := os.Lstat(p); err == nil && f.Mode().IsRegular() && f.Size() > 0 {
				r.Reason = "找到了 " + name + "。还未验证依赖能否重装或构建产物能否重现，请保留。"
				return
			}
		}
		return
	}
	installer := v.Kind == KindInstaller
	if installer {
		r.Reason = "未核实安装版本或回退用途，保留安装包。"
		if !strings.HasSuffix(b.Orig, ".app") || (b.Print.Inode != 0 && !b.Print.IsDir) || !contains(e.rel("Downloads"), b.Orig) {
			return
		}
	} else {
		r.Reason = "未确认缓存用途，可能含迁移、更新或用户数据。"
		if (b.Print.Inode != 0 && !b.Print.IsDir) || !(filepath.Dir(b.Orig) == e.rel("Library/Caches") || b.Orig == e.rel(".gradle/caches") || b.Orig == e.rel(".cache/go-build")) {
			return
		}
	}
	if !plainPath(b.Stored, false) || !plainPath(b.Orig, true) || time.Now().After(deadline) {
		return
	}
	info, err := os.Lstat(b.Stored)
	if err != nil || !info.IsDir() || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return
	}
	before := filePrint(b.Stored, info)
	// Early ledgers recorded the stored path itself without a tree digest.
	legacyPath := b.Print.Tree == "" && b.Print.Path == b.Stored
	if b.Print.Inode != 0 && (b.Print.Inode != before.Inode || (!legacyPath && b.Print.Path != b.Orig) || b.Print.ChangeNS != before.ChangeNS || b.Print.Size != before.Size || !b.Print.ModTime.Equal(before.ModTime)) {
		r.Changed = true
		r.Reason = "暂存目录标识或时间发生变化，保留整组。"
		return
	}
	// Only run a full tree check on known layouts. Avoid probing unrelated
	// application caches, and never execute a package or follow an app link.
	var why string
	var children []ReviewEvidence
	switch {
	case installer, strings.HasSuffix(b.Orig, ".BundleMigration"), strings.HasSuffix(b.Orig, "-updater"), strings.HasSuffix(b.Orig, ".update"), pendingArchives(b.Stored):
		why = e.explainBundle(b, installer, deadline, r)
	case b.Orig == e.rel(".gradle/caches"):
		children = e.gradleCopies(b.Stored, deadline)
		if len(children) > 0 {
			why = "生成的 Gradle API 包在本机有相同副本。保留目录里的其他依赖和索引。"
		}
	case b.Orig == e.rel("Library/Caches/go-build") || b.Orig == e.rel(".cache/go-build"):
		if ev, recent := readCompilerLayout(e.Env, filepath.Dir(b.Stored), b.Stored, true, deadline); !recent && ev.Bytes == v.Bytes && ev.Bytes > 0 {
			why = "Go 构建缓存，索引中的文件名和长度与输出文件逐项相符，可重新编译。"
			children = []ReviewEvidence{ev}
		}
	default:
		if fp, err := fingerprint(filepath.Join(b.Stored, "Default")); err == nil && fp.IsDir {
			children = browserParts(b.Stored, e.Now(), deadline)
			if len(children) > 0 {
				why = "仅以下网页和脚本缓存通过格式检查。其余图片、数据库和用户状态保留。"
			}
		}
	}
	if why == "" {
		return
	}
	if b.Print.Inode != 0 && b.Print.Tree != "" {
		m := measure(b.Stored, deadline, nil)
		want := b.Print
		want.Device = m.Print.Device
		if !m.Complete || m.Unsafe != "" || m.Bytes != v.Bytes || !want.matches(m.Print) {
			r.Changed = true
			r.Reason = "暂存内容有变动或未能完整核对，请保留。"
			return
		}
		if len(children) > 0 && (m.Links || m.HasUserState || len(m.Repos) > 0) {
			return
		}
	} else {
		why += " 旧记录缺少完整指纹，保留原件。"
	}
	after, err := fingerprint(b.Stored)
	if err != nil || !before.matches(after) || time.Now().After(deadline) {
		return
	}
	remaining := v.Bytes
	for _, part := range children {
		if part.Bytes <= 0 || part.Bytes > remaining || !contains(b.Stored, part.Path) {
			return
		}
		remaining -= part.Bytes
	}
	r.Reason = why
	r.Details = children
}

var gradleAPI = regexp.MustCompile("^[0-9]+([.][0-9]+){1,3}$")

func (e *Env) gradleCopies(dir string, deadline time.Time) []ReviewEvidence {
	entries, ok := apkEntries(dir, 64)
	if !ok {
		return nil
	}
	var found []ReviewEvidence
	for _, v := range entries {
		if !v.IsDir() || !gradleAPI.MatchString(v.Name()) || time.Now().After(deadline) {
			continue
		}
		rel := filepath.Join(v.Name(), "generated-gradle-jars", "gradle-api-"+v.Name()+".jar")
		file, ref := filepath.Join(dir, rel), e.rel(".gradle/caches", rel)
		if e.isProtected(ref) || !plainPath(file, false) || !plainPath(ref, false) {
			continue
		}
		n, ok := sameLocalFile(file, ref, deadline)
		if !ok {
			continue
		}
		found = append(found, ReviewEvidence{Kind: "gradle_copy", Path: file, Reference: ref, Bytes: n, Reason: "同版本 Gradle 生成包已逐字节核对。"})
	}
	return found
}

// Compare independent regular files, never links. APFS may
// still share their underlying blocks, so these bytes are not a promise.
func sameLocalFile(a, b string, deadline time.Time) (int64, bool) {
	var ids [2]Fingerprint
	var n int64
	for i, p := range []string{a, b} {
		if time.Now().After(deadline) || !plainPath(p, false) {
			return 0, false
		}
		info, err := os.Lstat(p)
		if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > 1<<30 || info.Sys().(*syscall.Stat_t).Nlink != 1 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
			return 0, false
		}
		ids[i] = filePrint(p, info)
		if i == 0 {
			n = diskBytes(info)
		}
	}
	if ids[0].sameObject(ids[1]) || ids[0].Size != ids[1].Size || n <= 0 {
		return 0, false
	}
	cmp := duplicateBudget{deadline: deadline, left: 2 << 30, compareFileBytes: true}
	x, ok := cmp.hash(a)
	if !ok {
		return 0, false
	}
	y, ok := cmp.hash(b)
	if !ok || x != y {
		return 0, false
	}
	for _, fp := range ids {
		if after, err := fingerprint(fp.Path); err != nil || !fp.matches(after) || !plainPath(fp.Path, false) {
			return 0, false
		}
	}
	return n, true
}

func browserParts(dir string, now, deadline time.Time) []ReviewEvidence {
	var found []ReviewEvidence
	for _, rel := range []string{"Default/Cache/Cache_Data", "Default/Code Cache/js", "Default/Code Cache/wasm"} {
		root := filepath.Join(dir, rel)
		if n := simpleCachePayload(root, now, deadline); n > 0 {
			found = append(found, ReviewEvidence{Kind: "browser_payload", Path: root, Bytes: n, Reason: "只计匹配浏览器缓存文件头的数据块，未计入索引。"})
		}
	}
	return found
}

var simplePayload = regexp.MustCompile("^[a-f0-9]{16}_[01s]$")

func simpleCachePayload(root string, now, deadline time.Time) int64 {
	entries, ok := apkEntries(root, 32000)
	if !ok || time.Now().After(deadline) {
		return 0
	}
	parent, err := localParent(filepath.Join(root, "index"))
	if err != nil {
		return 0
	}
	defer parent.Close()
	var index, folder bool
	var n int64
	for _, d := range entries {
		if time.Now().After(deadline) {
			return 0
		}
		if d.IsDir() && d.Name() == "index-dir" {
			list, ok := apkEntries(filepath.Join(root, d.Name()), 1)
			if !ok || len(list) != 1 || list[0].Name() != "the-real-index" || !list[0].Type().IsRegular() {
				return 0
			}
			folder = true
			continue
		}
		if d.Name() != "index" && !simplePayload.MatchString(d.Name()) {
			return 0
		}
		info, err := d.Info()
		if err != nil || !info.Mode().IsRegular() || info.Size() < 12 || info.Sys().(*syscall.Stat_t).Nlink != 1 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
			return 0
		}
		fp := filePrint(filepath.Join(root, d.Name()), info)
		id, tok, blocked, err := parent.StatEntryWithBlocked(d.Name())
		if err != nil || blocked || id.Inode != fp.Inode || id.Device != fp.Device || tok.CTimeNS != fp.ChangeNS || now.Sub(maxCompilerTime(time.Time{}, fp)) < diskIdle {
			return 0
		}
		if !bytes.Equal(compilerHeader(parent, fp, 8), []byte{0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc}) {
			return 0
		}
		if d.Name() == "index" {
			index = true
		} else {
			n += diskBytes(info)
		}
	}
	if !index || !folder {
		return 0
	}
	return n
}

var metalSlot = regexp.MustCompile("^[0-9]+(_[0-9]+)?$")
var metalFile = regexp.MustCompile("^(libraries|functions)[0-9]*[.](list|data)$")

func explainMetalChange(v Entry, b Bite, deadline time.Time) string {
	if b.Print.Tree == "" || v.EatenAt.IsZero() || !plainPath(b.Stored, false) || !plainPath(b.Orig, false) {
		return ""
	}
	changed := 0
	for _, root := range []string{b.Stored, b.Orig} {
		info, err := os.Lstat(root)
		if err != nil || !info.IsDir() || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || b.Print.sameObject(filePrint(root, info)) != (root == b.Stored) {
			return ""
		}
		pairs := map[string]int{}
		types := map[string]bool{}
		count := 0
		err = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			count++
			if err != nil || count > 8192 || time.Now().After(deadline) || d.Type()&os.ModeSymlink != 0 {
				return os.ErrInvalid
			}
			if p == root {
				return nil
			}
			name := d.Name()
			if d.IsDir() && filepath.Dir(p) == root && (name == "archiveUsage.db" || metalSlot.MatchString(name)) {
				return nil
			}
			if !d.Type().IsRegular() || filepath.Dir(filepath.Dir(p)) != root {
				return os.ErrInvalid
			}
			f, err := d.Info()
			if err != nil || f.Sys().(*syscall.Stat_t).Nlink != 1 || f.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
				return os.ErrInvalid
			}
			if root == b.Stored && time.Unix(0, changeTime(f.Sys().(*syscall.Stat_t))).After(v.EatenAt) {
				changed++
			}
			if filepath.Base(filepath.Dir(p)) == "archiveUsage.db" {
				if name == "lock.mdb" || name == "data.mdb" {
					return nil
				}
				return os.ErrInvalid
			}
			match := metalFile.FindStringSubmatch(name)
			if match == nil {
				return os.ErrInvalid
			}
			types[match[1]] = true
			pairs[strings.TrimSuffix(p, filepath.Ext(p))]++
			return nil
		})
		if err != nil || len(types) != 2 {
			return ""
		}
		for _, n := range pairs {
			if n != 2 {
				return ""
			}
		}
	}
	if changed == 0 {
		return ""
	}
	return fmt.Sprintf("原位置已生成新 Metal 缓存。暂存后有 %d 个文件的状态时间发生变化，无法确认内容未变，保留整组。", changed)
}
