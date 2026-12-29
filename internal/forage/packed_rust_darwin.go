package forage

import (
	"bytes"
	"crypto/sha256"
	"dustkeeper/internal/fsops"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// A release copy is a different contract from the debug OSO rule. It
// requires an independently restorable member and an explicit selection.
var packedName = regexp.MustCompile(`^([a-zA-Z_][a-zA-Z0-9_]{0,96})-([0-9a-f]{16})\.([a-zA-Z_][a-zA-Z0-9_]{0,96})\.[a-f0-9]{12,16}-cgu\.[0-9]{1,4}\.rcgu\.o$`)
var rustTriple = regexp.MustCompile(`^[a-zA-Z0-9_]{2,24}-apple-[a-zA-Z0-9_-]{2,30}$`)

func packedStem(name string) string {
	m := packedName.FindStringSubmatch(name)
	if m == nil || m[1] != m[3] {
		return ""
	}
	return m[1] + "-" + m[2]
}

// Find Cargo's native cache signatures under build directories. Never
// import a workspace list, follow a link or run a build tool to locate one.
func (r *workRun) packedProjects() {
	// A previous recovery recipe is a protect decision for the original
	// path, including after a restore or a rebuild to that same filename.
	protected := map[string]bool{}
	limited, err := objectRecords.each(r, r.stop, func(_ *fsops.Dir, m objectRecipe) {
		protected[pathKey(filepath.Join(r.e.rel(m.Folder), m.Name))] = true
	})
	if limited || err != nil {
		r.hold("packed", "恢复记录有变化或无法完整读取，暂时保留。")
		return
	}
	type place struct {
		dir   string
		depth int
		work  bool
	}
	var queue []place
	for _, d := range []string{"Documents", "Developer", "Projects", "IdeaProjects", "WorkBuddy", "workspace", "code", "src", "repos"} {
		root := r.e.rel(d)
		if r.directory(root) {
			queue = append(queue, place{root, 0, false})
		}
	}
	left := 16000
	for len(queue) > 0 {
		node := queue[0]
		queue = queue[1:]
		if r.stop() {
			return
		}
		if left <= 0 {
			r.report.Limited = true
			return
		}
		left--
		names, ok := r.names(node.dir, 4096)
		if !ok {
			continue
		}
		for _, name := range names {
			n := strings.ToLower(name)
			if !goalComponent(name) || !backupName(name) {
				continue
			}
			switch n {
			case "outputs", "testdata", "node_modules", "dist", "vendor", "target", "assets", "resources", "android", "frames", "data", "cache", "release", "debug", "bin", "lib", "docs", "temp", "packages", "generated", "plugins", "fixtures", "tests", "renders", "third_party", "antigravity", "downloads", "scripts":
				continue
			}
			path := filepath.Join(node.dir, name)
			if n == "build" && name == "build" {
				if !r.directory(path) {
					continue
				}
				if _, e := os.Lstat(filepath.Join(path, "CACHEDIR.TAG")); e == nil {
					r.packedRoot(node.dir, path, protected)
				}
				children, fit := r.names(path, 128)
				if fit {
					for _, c := range children {
						if !goalComponent(c) || !backupName(c) {
							continue
						}
						base := filepath.Join(path, c)
						if _, e := os.Lstat(filepath.Join(base, "CACHEDIR.TAG")); e == nil && r.directory(base) {
							r.packedRoot(node.dir, base, protected)
						}
					}
				}
				continue
			}
			if node.depth >= 5 && !node.work && n != "work" || node.depth >= 8 {
				continue
			}
			if len(queue) > 16000 {
				r.report.Limited = true
				continue
			}
			var s unix.Stat_t
			if unix.Lstat(path, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFDIR || !r.allowed(path, s) {
				continue
			}
			queue = append(queue, place{path, node.depth + 1, node.work || n == "work"})
		}
	}
}
func (r *workRun) packedRoot(project, base string, protected map[string]bool) {
	if protectedBy(r.e.userAvoid, base, true) || !r.directory(base) {
		return
	}
	info := filepath.Join(base, ".rustc_info.json")
	var rustc struct {
		Compiler uint64 `json:"rustc_fingerprint"`
		Outputs  map[string]struct {
			Success bool
			Stdout  string
		}
	}
	if json.Unmarshal(r.small(info, 1<<20), &rustc) != nil || rustc.Compiler == 0 {
		return
	}
	known := false
	for _, o := range rustc.Outputs {
		if o.Success && strings.HasPrefix(o.Stdout, "rustc ") && rustVersion.MatchString(strings.TrimPrefix(strings.SplitN(o.Stdout, "\n", 2)[0], "rustc ")) {
			known = true
		}
	}
	if !known {
		return
	}
	names, ok := r.names(base, 128)
	if !ok {
		return
	}
	for _, n := range append([]string{""}, names...) {
		if n != "" && !rustTriple.MatchString(n) {
			continue
		}
		target := filepath.Join(base, n)
		mode := filepath.Join(target, "release")
		deps := filepath.Join(mode, "deps")
		if !r.directory(deps) {
			continue
		}
		r.packedProfile(project, base, target, mode, deps, protected)
	}
}
func (r *workRun) packedProfile(project, base, target, mode, dir string, protected map[string]bool) {
	v := r.newGroup("packed", dir, project)
	v.objects = map[string]objectRecipe{}
	lock := filepath.Join(mode, ".cargo-lock")
	if !r.idle(project) || !r.toolIdle("packed") || !r.anchorDirs(v, project, filepath.Join(project, "build"), base, target, mode, filepath.Join(mode, ".fingerprint"), filepath.Join(mode, "build")) || !r.anchor(v, lock, true) || !lockAvailable(lock, v.anchors[lock]) || !r.anchor(v, filepath.Join(base, ".rustc_info.json"), false) {
		r.hold("packed", "发布构建仍有活动，或编译记录与锁不完整。")
		return
	}
	if s := v.anchors[lock]; max(s.Mtim.Sec, s.Btim.Sec, s.Ctim.Sec) > r.stamp-7*86400 {
		return
	}
	for _, root := range []string{base, target} {
		tag := filepath.Join(root, "CACHEDIR.TAG")
		if !r.anchor(v, tag, false) || !bytes.HasPrefix(r.small(tag, 4096), []byte("Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.")) {
			return
		}
	}
	names, ok := r.names(dir, 8192)
	if !ok {
		return
	}
	by := map[string][]string{}
	var stems []string
	for _, name := range names {
		stem := packedStem(name)
		if stem != "" {
			if protected[pathKey(filepath.Join(dir, name))] {
				r.hold("packed", "已有恢复记录，保留原位置的新文件。")
				continue
			}
			if by[stem] == nil {
				stems = append(stems, stem)
			}
			by[stem] = append(by[stem], name)
			continue
		}
		if !strings.HasSuffix(name, ".rlib") && !strings.HasSuffix(name, ".a") && !strings.HasSuffix(name, ".rmeta") && !strings.HasSuffix(name, ".d") {
			r.hold("packed", "编译目录混有其他文件，整组保留。")
			return
		}
		p := filepath.Join(dir, name)
		var st unix.Stat_t
		if unix.Lstat(p, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || !r.allowed(p, st) {
			return
		}
		if strings.HasSuffix(name, ".d") {
			text := r.small(p, 4<<20)
			if len(text) == 0 || bytes.Contains(text, []byte(".rcgu.o")) || !r.anchor(v, p, false) {
				r.hold("packed", "构建清单可能直接使用散文件，保留整组。")
				return
			}
		}
	}
	if len(stems) == 0 || len(stems) > 256 {
		return
	}
	if !r.packedReferences(v, base, project) {
		r.hold("packed", "脚本、版本库或链接记录可能仍需要独立对象，保留整组。")
		return
	}
	sort.Strings(stems)
	for _, stem := range stems {
		if r.stop() || len(v.pieces) > 512 || r.guard() != nil {
			return
		}
		if !r.packMembers(v, dir, stem, by[stem]) {
			r.hold("packed", "有对象的来源、闲置时间、权限或库内完整内容未能核实。")
		}
	}
	if len(v.pieces) == 0 || len(v.pieces) > 512 {
		return
	}
	v.Evidence = "发布构建的同名库成员已逐字节核对，未发现直接引用。只处理下列独占副本。"
	v.Retain = "保留源码、编译库和构建记录。逐份试恢复后才移除。自定义脚本若另行引用散文件，需先恢复。"
	for _, part := range v.pieces {
		if part.stat.Ctim.Sec > r.stamp-7*86400 {
			v.Evidence += " 近期文件属性有变化，清理前会重新核对。"
			break
		}
	}
	r.add(v)
}
func (r *workRun) packMembers(v *verifiedWork, dir, stem string, names []string) bool {
	dep := filepath.Join(dir, stem+".d")
	b := r.small(dep, 4<<20)
	if !bytes.HasPrefix(b, []byte(dep+": ")) {
		return false
	}
	src := strings.Fields(strings.SplitN(string(b[len(dep)+2:]), "\n", 2)[0])
	if len(src) == 0 || !strings.HasSuffix(src[0], ".rs") || !r.localRustSource(src[0]) || !r.anchor(v, src[0], false) {
		return false
	}
	// Package names may use hyphens while crate names use underscores.
	fp := filepath.Join(filepath.Dir(dir), ".fingerprint")
	suffix := stem[len(stem)-17:]
	pkg := stem[:len(stem)-17]
	folders, fit := r.names(fp, 4096)
	if !fit {
		return false
	}
	match := ""
	for _, name := range folders {
		if strings.HasSuffix(name, suffix) && strings.ReplaceAll(strings.TrimSuffix(name, suffix), "-", "_") == pkg {
			if match != "" {
				return false
			}
			match = filepath.Join(fp, name)
		}
	}
	if match == "" || !r.anchorDirs(v, match) {
		return false
	}
	archive := filepath.Join(dir, "lib"+stem+".rlib")
	if _, e := os.Lstat(archive); os.IsNotExist(e) {
		archive = filepath.Join(dir, "lib"+stem+".a")
	} else {
		meta := strings.TrimSuffix(archive, ".rlib") + ".rmeta"
		if !r.anchor(v, meta, false) || !bytes.Contains(b, []byte("\n"+meta+": ")) {
			return false
		}
	}
	if !bytes.Contains(b, []byte("\n"+archive+": ")) || !r.anchor(v, archive, false) {
		return false
	}
	a, s, ok := r.witness(archive, 256<<20)
	if !ok {
		return false
	}
	defer a.Close()
	if max(s.Btim.Sec, s.Mtim.Sec) > r.stamp-7*86400 || s.Mode&07111 != 0 || !lockAvailable(archive, s) {
		return false
	}
	if _, ok := goalAttributes(int(a.Fd()), s.Ino); !ok {
		return false
	}
	prov, ok := goalProvenance(int(a.Fd()))
	if !ok {
		return false
	}
	index, ok := readRustMembers(a, s.Size, strings.HasSuffix(archive, ".rlib"), packedStem)
	if !ok {
		return false
	}
	var parts []workPiece
	for _, n := range names {
		x, found := index[n]
		if !found || x.size < 1024 || x.size > 192<<20 || r.stop() {
			return false
		}
		path := filepath.Join(dir, n)
		var before unix.Stat_t
		if unix.Lstat(path, &before) != nil || before.Mode != s.Mode || before.Gid != s.Gid || before.Uid != s.Uid || before.Nlink != 1 ||
			max(before.Btim.Sec, before.Mtim.Sec) > r.stamp-7*86400 || before.Atim.Sec > r.stamp-3*86400 || before.Ctim.Sec > r.stamp-3600 {
			return false
		}
		var hash string
		part, good := r.piece(path, 0, 192<<20, func(fd int, size int64) bool {
			p, ok := goalProvenance(fd)
			if !ok || p != prov || x.size != size {
				return false
			}
			attr := readWorkExtent(fd, before)
			if !attr.known || attr.refs != 1 || attr.private != attr.bytes {
				return false
			}
			hash = comparePacked(fd, a, x, r.stop)
			return hash != ""
		})
		if !good || !goalSame(before, part.stat) || before.Ctim != part.stat.Ctim || !stableEvidence(archive, s) {
			return false
		}
		parts = append(parts, part)
		recipe := makeObjectRecipe(v.Folder, n, filepath.Base(archive), part.stat, s, x, hash, prov)
		recipe.Directory = part.folder.id.Inode
		v.objects[n] = recipe
	}
	if !r.unchanged(a, s) {
		return false
	}
	v.pieces = append(v.pieces, parts...)
	v.locks = append(v.locks, archive)
	return true
}
func (r *workRun) localRustSource(p string) bool {
	if !filepath.IsAbs(p) || !r.e.insideHome(p) || filepath.Clean(p) != p || !plainPath(p, false) || protectedBy(r.e.userAvoid, p, true) {
		return false
	}
	var s unix.Stat_t
	if unix.Lstat(p, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Dev != r.dev || s.Flags&0x40000000 != 0 || s.Uid != uint32(os.Getuid()) || s.Size == 0 {
		return false
	}
	return true
}
func comparePacked(fd int, a io.ReaderAt, x objectRange, stop func() bool) string {
	h := sha256.New()
	var left, right [65536]byte
	for off := int64(0); off < x.size; {
		if stop() {
			return ""
		}
		n := min(int64(len(left)), x.size-off)
		if got, e := unix.Pread(fd, left[:n], off); e != nil || int64(got) != n {
			return ""
		}
		if off == 0 {
			le := binary.LittleEndian
			switch le.Uint32(left[:]) {
			case 0xfeedfacf:
				if cpu := le.Uint32(left[4:]); cpu != 0x100000c && cpu != 0x1000007 || le.Uint32(left[12:]) != 1 {
					return ""
				}
			case 0x0b17c0de:
				length := int64(le.Uint32(left[12:]))
				if le.Uint32(left[4:]) != 0 || le.Uint32(left[8:]) != 20 || length < 4 || length+20 > x.size || x.size-length-20 > 15 || le.Uint32(left[20:]) != 0xdec04342 {
					return ""
				}
				var pad [16]byte
				if count := int(x.size - length - 20); count > 0 {
					if m, err := unix.Pread(fd, pad[:count], length+20); err != nil || m != count || pad != [16]byte{} {
						return ""
					}
				}
			default:
				return ""
			}
		}
		if got, e := a.ReadAt(right[:n], x.pos+off); e != nil || int64(got) != n || !bytes.Equal(left[:n], right[:n]) {
			return ""
		}
		h.Write(left[:n])
		off += n
	}
	return fmt.Sprintf("%x", h.Sum(nil))
}
