package forage

import (
	"bytes"
	"encoding/binary"
	"golang.org/x/sys/unix"
	"io"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// Some macOS debug builds leave unpacked .o files next to a Rust archive.
// Even a bit-identical member is unsafe to remove if the debugger uses the
// loose path. Require positive, exact N_OSO evidence in a built program,
// the matching Cargo dep-info, and an unchanged byte-for-byte archive member.
// This pass cannot remove archives, build recipes, metadata or executables.
var looseRustName = regexp.MustCompile(`^([A-Za-z_][A-Za-z0-9_]{0,96})-([a-f0-9]{16})\.([A-Za-z_][A-Za-z0-9_]{0,96})\.[a-f0-9]{16}-cgu\.[0-9]{1,4}\.rcgu\.o$`)
var cargoBuildName = regexp.MustCompile(`^[a-zA-Z_][a-zA-Z_0-9-]{0,126}(?:\.dylib)?$`)

type rustWitness struct {
	archive string
	direct  bool
}

func rustObjectStem(name string) string {
	m := looseRustName.FindStringSubmatch(name)
	if m == nil || m[1] != m[3] {
		return ""
	}
	return m[1] + "-" + m[2]
}
func rustOSO(entries map[string]rustWitness, dir, path string) {
	if strings.HasSuffix(path, ".rcgu.o") {
		name := filepath.Base(path)
		if rustObjectStem(name) != "" {
			entries[name] = rustWitness{direct: true}
		}
		return
	}
	if !strings.HasSuffix(path, ".rcgu.o)") {
		return
	}
	i := strings.LastIndexByte(path, '(')
	if i <= 0 {
		return
	}
	name := path[i+1 : len(path)-1]
	stem := rustObjectStem(name)
	if stem == "" || path[:i] != filepath.Join(dir, "lib"+stem+".rlib") || entries[name].direct {
		return
	}
	entries[name] = rustWitness{archive: path[:i]}
}

// Bound both allocations and total symbol processing; never load or launch
// the application being inspected, nor follow the paths in a symbol table.
func readRustSymbols(f io.ReaderAt, size int64, dir string, entries map[string]rustWitness) bool {
	if size < 64 || size > 512<<20 {
		return false
	}
	var h [32]byte
	le := binary.LittleEndian
	if _, err := f.ReadAt(h[:], 0); err != nil || le.Uint32(h[:]) != 0xfeedfacf {
		return false
	}
	cpu := le.Uint32(h[4:])
	kind := le.Uint32(h[12:])
	if cpu != 0x100000c && cpu != 0x1000007 || kind != 2 && kind != 6 {
		return false
	}
	count, n := le.Uint32(h[16:]), le.Uint32(h[20:])
	if count < 1 || count > 2048 || n < 24 || n > 1<<20 || int64(n)+32 > size {
		return false
	}
	cmds := make([]byte, n)
	if _, err := f.ReadAt(cmds, 32); err != nil {
		return false
	}
	var offset, num, stringsAt, length int64
	for range count {
		if len(cmds) < 8 {
			return false
		}
		op, z := le.Uint32(cmds), le.Uint32(cmds[4:])
		if z < 8 || int(z) > len(cmds) {
			return false
		}
		if op == 2 {
			if z != 24 || offset != 0 {
				return false
			}
			offset = int64(le.Uint32(cmds[8:]))
			num = int64(le.Uint32(cmds[12:]))
			stringsAt = int64(le.Uint32(cmds[16:]))
			length = int64(le.Uint32(cmds[20:]))
			if offset < 32+int64(n) || num < 1 || num > 2<<20 || length < 1 || length > 48<<20 || offset+16*num > stringsAt || stringsAt+length > size {
				return false
			}
		}
		cmds = cmds[z:]
	}
	if len(cmds) != 0 || offset == 0 {
		return false
	}
	tab := make([]byte, length)
	if _, err := f.ReadAt(tab, stringsAt); err != nil {
		return false
	}
	buf := make([]byte, 128<<10)
	seen := 0
	for num > 0 {
		chunk := min(num, int64(len(buf)/16))
		if _, err := f.ReadAt(buf[:chunk*16], offset); err != nil {
			return false
		}
		for i := int64(0); i < chunk*16; i += 16 {
			if buf[i+4] != 0x66 {
				continue
			}
			seen++
			if seen > 32000 {
				return false
			}
			at := int64(le.Uint32(buf[i:]))
			if at <= 0 || at >= length {
				return false
			}
			end := bytes.IndexByte(tab[at:min(at+4096, length)], 0)
			if end <= 0 {
				return false
			}
			rustOSO(entries, dir, string(tab[at:at+int64(end)]))
		}
		offset += 16 * chunk
		num -= chunk
	}
	return true
}

type objectRange struct{ pos, size int64 }

func bsdRustMembers(reader io.ReaderAt, size int64) (map[string]objectRange, bool) {
	return readRustMembers(reader, size, true, rustObjectStem)
}
func readRustMembers(reader io.ReaderAt, size int64, needMeta bool, stem func(string) string) (map[string]objectRange, bool) {
	var head [60]byte
	if size < 68 || size > 256<<20 {
		return nil, false
	}
	if _, err := reader.ReadAt(head[:8], 0); err != nil || string(head[:8]) != "!<arch>\n" {
		return nil, false
	}
	objects := map[string]objectRange{}
	at := int64(8)
	meta := false
	for count := 0; at < size; count++ {
		if count >= 4096 || size-at < 60 {
			return nil, false
		}
		if _, err := reader.ReadAt(head[:], at); err != nil || string(head[58:]) != "`\n" {
			return nil, false
		}
		tag := strings.TrimSpace(string(head[:16]))
		if !strings.HasPrefix(tag, "#1/") {
			return nil, false
		}
		tail, e1 := strconv.ParseUint(tag[3:], 10, 16)
		total, e2 := strconv.ParseUint(strings.TrimSpace(string(head[48:58])), 10, 32)
		at += 60
		if e1 != nil || e2 != nil || tail == 0 || tail > 512 || total <= tail || int64(total) > size-at {
			return nil, false
		}
		b := make([]byte, tail)
		if _, err := reader.ReadAt(b, at); err != nil {
			return nil, false
		}
		name := string(bytes.TrimRight(b, "\x00"))
		if name == "" || strings.ContainsAny(name, "/\\\x00") {
			return nil, false
		}
		if name == "lib.rmeta" {
			if meta {
				return nil, false
			}
			meta = true
		}
		if stem(name) != "" {
			if _, dup := objects[name]; dup {
				return nil, false
			}
			objects[name] = objectRange{at + int64(tail), int64(total - tail)}
		}
		at += int64(total + total%2)
	}
	return objects, at == size && (!needMeta || meta) && len(objects) > 0
}
func matchObject(fd int, size int64, f io.ReaderAt, x objectRange) bool {
	if x.size != size || size < 256<<10 || size > 64<<20 {
		return false
	}
	var left, right [65536]byte
	for off := int64(0); off < size; {
		n := min(int64(len(left)), size-off)
		if got, err := unix.Pread(fd, left[:n], off); err != nil || int64(got) != n {
			return false
		}
		if off == 0 && (binary.LittleEndian.Uint32(left[:]) != 0xfeedfacf || binary.LittleEndian.Uint32(left[12:]) != 1) {
			return false
		}
		if got, err := f.ReadAt(right[:n], x.pos+off); err != nil || int64(got) != n || !bytes.Equal(left[:n], right[:n]) {
			return false
		}
		off += n
	}
	return true
}
func (r *workRun) cargoObjects(project string) {
	base := filepath.Join(project, "target")
	mode := filepath.Join(base, "debug")
	dir := filepath.Join(mode, "deps")
	if !r.directory(dir) || !r.idle(project) || protectedBy(r.e.userAvoid, base, true) {
		return
	}
	tag := filepath.Join(base, "CACHEDIR.TAG")
	lock := filepath.Join(mode, ".cargo-lock")
	v := r.newGroup("rustobj", dir, project)
	src := filepath.Join(project, "src")
	if !r.anchorDirs(v, project, base, mode, src) || !r.anchor(v, lock, true) || !r.anchor(v, tag, false) ||
		!r.anchor(v, filepath.Join(project, "Cargo.toml"), false) || !r.anchor(v, filepath.Join(project, "Cargo.lock"), false) ||
		!r.anchor(v, filepath.Join(base, ".rustc_info.json"), false) ||
		!bytes.HasPrefix(r.small(tag, 4096), []byte("Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.")) ||
		!r.anchor(v, filepath.Join(src, "main.rs"), false) && !r.anchor(v, filepath.Join(src, "lib.rs"), false) {
		return
	}
	if s := v.anchors[lock]; max(s.Mtim.Sec, s.Ctim.Sec, s.Btim.Sec) > r.stamp-7*86400 {
		return
	}
	names, ok := r.names(mode, 256)
	if !ok {
		return
	}
	entries := map[string]rustWitness{}
	programs := 0
	for _, name := range names {
		if !cargoBuildName.MatchString(name) {
			continue
		}
		p := filepath.Join(mode, name)
		var st unix.Stat_t
		if unix.Lstat(p, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Mode&0111 == 0 {
			continue
		}
		dep := strings.TrimSuffix(p, ".dylib") + ".d"
		if unix.Lstat(dep, &st) == unix.ENOENT {
			continue
		}
		if programs >= 12 || !r.anchor(v, dep, false) || !r.anchor(v, p, false) {
			return
		}
		f, s, ok := r.witness(p, 512<<20)
		if !ok {
			return
		}
		// Cargo may emit a single .d for a crate built as both rlib
		// and dylib. A sibling without its own record can veto a loose
		// object, but cannot contribute positive evidence.
		positive := bytes.HasPrefix(r.small(dep, 8<<20), []byte(p+": "))
		extra := map[string]rustWitness{}
		checked := readRustSymbols(f, s.Size, dir, extra) && r.unchanged(f, s)
		for n, h := range extra {
			if h.direct || positive && !entries[n].direct {
				entries[n] = h
			}
		}
		f.Close()
		if !checked {
			return
		}
		programs++
	}
	if programs == 0 || len(entries) == 0 || len(entries) > 16384 {
		return
	}
	items, ok := r.names(dir, 32768)
	if !ok {
		return
	}
	byArchive := map[string][]string{}
	for _, name := range items {
		proof := entries[name]
		if proof.direct || proof.archive == "" || rustObjectStem(name) == "" {
			continue
		}
		var st unix.Stat_t
		if unix.Lstat(filepath.Join(dir, name), &st) != nil || st.Nlink != 1 || st.Size < 256<<10 || st.Size > 64<<20 || st.Atim.Sec > r.stamp-3*86400 || max(st.Mtim.Sec, st.Btim.Sec, st.Ctim.Sec) > r.stamp-7*86400 {
			continue
		}
		byArchive[proof.archive] = append(byArchive[proof.archive], name)
	}
	paths := sortedNames(byArchive)
	if len(paths) > 512 {
		r.report.Limited = true
		return
	}
	for _, p := range paths {
		if r.stop() || r.guard() != nil {
			return
		}
		if !r.proveObjects(v, p, byArchive[p]) {
			r.hold("rustobj", "库内成员、编译记录或原路径未能核实，保留对应目标文件。")
		}
	}
	if len(v.pieces) == 0 {
		return
	}
	if len(v.pieces) > 1024 {
		r.report.Limited = true
		return
	}
	v.Evidence = "已逐字节核对同名库成员。程序调试记录指向 .rlib 内的成员，没有指向散落的副本。"
	v.Retain = "只处理已核实的 .rcgu.o。保留源码、程序、.rlib、.rmeta 和编译记录。自行引用散文件的脚本可能要重新编译。"
	r.add(v)
}
func (r *workRun) proveObjects(v *verifiedWork, archive string, names []string) bool {
	dir := filepath.Dir(archive)
	stem := rustObjectStem(names[0])
	dep := filepath.Join(dir, stem+".d")
	meta := strings.TrimSuffix(archive, ".rlib") + ".rmeta"
	if stem == "" || archive != filepath.Join(dir, "lib"+stem+".rlib") || !r.anchor(v, archive, false) || !r.anchor(v, dep, false) || !r.anchor(v, meta, false) {
		return false
	}
	text := r.small(dep, 2<<20)
	if !bytes.HasPrefix(text, []byte(dep+": ")) || !bytes.Contains(text, []byte("\n"+archive+": ")) || !bytes.Contains(text, []byte("\n"+meta+": ")) || !bytes.Contains(text, []byte("/registry/src/")) || bytes.Contains(text, []byte(".rcgu.o")) {
		return false
	}
	f, s, ok := r.witness(archive, 256<<20)
	if !ok {
		return false
	}
	defer f.Close()
	if max(s.Btim.Sec, s.Mtim.Sec, s.Ctim.Sec) > r.stamp-7*86400 || !goalSame(s, v.anchors[archive]) {
		return false
	}
	index, ok := bsdRustMembers(f, s.Size)
	if !ok {
		return false
	}
	var parts []workPiece
	for _, n := range names {
		if r.stop() || rustObjectStem(n) != stem {
			return false
		}
		x, ok := index[n]
		if !ok {
			return false
		}
		p, ok := r.piece(filepath.Join(dir, n), 7, 64<<20, func(fd int, size int64) bool { return matchObject(fd, size, f, x) })
		if !ok || p.stat.Atim.Sec > r.stamp-3*86400 {
			return false
		}
		parts = append(parts, p)
	}
	if !r.unchanged(f, s) || !stableEvidence(archive, v.anchors[archive]) {
		return false
	}
	v.pieces = append(v.pieces, parts...)
	return true
}
