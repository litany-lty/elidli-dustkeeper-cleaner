package forage

import (
	"bytes"
	"compress/zlib"
	"context"
	"encoding/binary"
	"encoding/json"
	"golang.org/x/sys/unix"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// A read-only test. The destructive path separately pins both Cargo locks.
func lockAvailable(path string, prior unix.Stat_t) bool {
	fd, err := unix.Open(path, goalRead, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	l := unix.Flock_t{Type: unix.F_WRLCK, Whence: 0}
	return unix.Fstat(fd, &st) == nil && goalSame(st, prior) && st.Ctim == prior.Ctim && unix.FcntlFlock(uintptr(fd), unix.F_GETLK, &l) == nil && l.Type == unix.F_UNLCK
}
func (r *workRun) toolIdle(kind string) bool {
	if _, real := r.e.Sys.(realSystem); !real {
		return true
	}
	ctx, cancel := context.WithDeadline(r.ctx, minDeadline(r.until, 3*time.Second))
	defer cancel()
	p := exec.CommandContext(ctx, "/bin/ps", "-axo", "comm=")
	p.WaitDelay = time.Millisecond * 100
	data, err := p.Output()
	if err != nil || len(data) < 2 || len(data) > 4<<20 || ctx.Err() != nil {
		return false
	}
	for _, line := range strings.Split(string(data), "\n") {
		n := strings.ToLower(filepath.Base(strings.TrimSpace(line)))
		switch kind {
		case "clang":
			if n == "clangd" || n == "clang" || n == "clang++" || n == "cmake" || n == "ninja" || n == "xcodebuild" {
				return false
			}
		case "rust", "rustobj", "packed":
			if n == "rustc" || n == "cargo" || n == "rust-analyzer" || n == "rustdoc" || kind == "packed" && (n == "make" || n == "ninja" || n == "cmake" || n == "xcodebuild" || n == "ld" || n == "clang" || n == "lldb" || n == "ar") {
				return false
			}
		case "ide":
			if n == "idea" || n == "idea64" || n == "pycharm" || n == "clion" || n == "webstorm" || n == "goland" || n == "rustrover" || n == "rider" || n == "phpstorm" {
				return false
			}
		}
	}
	return true
}

var indexFile = regexp.MustCompile(`^([a-zA-Z0-9_+.-]{1,180}\.(?:c|cc|cpp|cxx|m|mm))\.[A-F0-9]{16}\.idx$`)

// A cache name is never a signature. Match a whole clangd RIFF index,
// including its bounded string table and source URI. Do not execute or
// import any command from a project compilation database.
func clangRecord(fd int, size int64, source string) bool {
	if size < 88 || size > 32<<20 {
		return false
	}
	var header [12]byte
	read := func(b []byte, offset int64) bool { n, e := unix.Pread(fd, b, offset); return e == nil && n == len(b) }
	le := binary.LittleEndian
	if !read(header[:], 0) || string(header[:4]) != "RIFF" || int64(le.Uint32(header[4:])) != size-8 || string(header[8:]) != "CdIx" {
		return false
	}
	off := int64(12)
	for _, tag := range []string{"meta", "stri", "symb", "refs", "rela", "srcs", "cmdl"} {
		if off+8 > size || !read(header[:8], off) || string(header[:4]) != tag {
			return false
		}
		n := int64(le.Uint32(header[4:]))
		off += 8
		if off+n > size || n == 0 && tag != "rela" && tag != "refs" {
			return false
		}
		switch tag {
		case "meta":
			if n != 4 || !read(header[:4], off) || le.Uint32(header[:]) != 20 {
				return false
			}
		case "stri":
			if n < 10 || n > 4<<20 {
				return false
			}
			blob := make([]byte, n)
			if !read(blob, off) {
				return false
			}
			capBytes := int64(le.Uint32(blob))
			if capBytes < 1 || capBytes > 16<<20 {
				return false
			}
			buf := bytes.NewReader(blob[4:])
			z, err := zlib.NewReader(buf)
			if err != nil {
				return false
			}
			table, err := io.ReadAll(io.LimitReader(z, capBytes+1))
			closeErr := z.Close()
			if err != nil || closeErr != nil || int64(len(table)) != capBytes || buf.Len() != 0 {
				return false
			}
			uri := (&url.URL{Scheme: "file", Path: source}).String()
			if !bytes.Contains(table, []byte("\x00"+uri+"\x00")) || !bytes.Contains(table, []byte("\x00"+source+"\x00")) {
				return false
			}
		}
		off += n + n%2
	}
	return off == size
}
func (r *workRun) clangIndex(project string) {
	root := filepath.Join(project, ".cache", "clangd", "index")
	if !r.directory(root) || protectedBy(r.e.userAvoid, project, true) {
		return
	}
	o := r.usage(root, "clang", 1024)
	o.State = "incomplete"
	defer func() {
		if r.only == "" {
			r.observe(o)
		}
	}()
	if !o.Complete || o.Linked > 0 || o.Shared > 0 || o.Unknown > 0 || o.Private == 0 {
		return
	}
	if !r.idle(project) || !r.toolIdle("clang") {
		o.State = "active"
		return
	}
	for _, d := range []string{project, filepath.Join(project, ".cache"), filepath.Dir(root)} {
		for _, name := range []string{".lock", "index.lock", "clangd.lock", ".clangd.lock", "build.lock", "compile_commands.json.lock"} {
			if _, err := os.Lstat(filepath.Join(d, name)); !os.IsNotExist(err) {
				o.State = "active"
				return
			}
		}
	}
	db := filepath.Join(project, "compile_commands.json")
	v := r.newGroup("clang", root, project)
	if !r.anchorDirs(v, project, filepath.Join(project, ".cache"), filepath.Dir(root)) || !r.anchor(v, db, false) {
		return
	}
	var rows []struct {
		Directory, File, Command string
		Arguments                []string
	}
	if json.Unmarshal(r.small(db, 4<<20), &rows) != nil || len(rows) == 0 || len(rows) > 8192 {
		return
	}
	byName := map[string]string{}
	for _, row := range rows {
		if row.Directory != project || row.File == "" || len(row.Arguments) == 0 && row.Command == "" {
			continue
		}
		src := row.File
		if !filepath.IsAbs(src) {
			if !filepath.IsLocal(src) {
				return
			}
			src = filepath.Join(project, src)
		}
		if !strings.HasPrefix(src, project+"/") || filepath.Clean(src) != src {
			continue
		}
		name := filepath.Base(src)
		if old, ok := byName[name]; ok && old != src {
			return
		}
		byName[name] = src
	}
	names, ok := r.names(root, 512)
	if !ok || len(names) == 0 || len(names) != o.Files {
		return
	}
	for _, n := range names {
		match := indexFile.FindStringSubmatch(n)
		if match == nil || strings.HasPrefix(n, ".") || !goalComponent(n) || byName[match[1]] == "" {
			return
		}
		src := byName[match[1]]
		if !r.directory(filepath.Dir(src)) || !r.anchor(v, src, false) {
			return
		}
		p := filepath.Join(root, n)
		var st unix.Stat_t
		if unix.Lstat(p, &st) != nil || st.Atim.Sec > r.stamp-3*86400 || max(st.Ctim.Sec, st.Btim.Sec, st.Mtim.Sec) > r.stamp-7*86400 {
			o.State = "recent"
			return
		}
		part, ok := r.piece(p, 7, 32<<20, func(fd int, size int64) bool { return clangRecord(fd, size, src) })
		if !ok || part.stat.Ino != st.Ino || part.stat.Ctim != st.Ctim {
			return
		}
		v.pieces = append(v.pieces, part)
	}
	v.Evidence = "每份索引都对应本机源码和编译清单，格式与内部源路径一致。"
	v.Retain = "保留工程与编译产物。下次打开工程会重新建立索引。"
	r.add(v)
	o.State = "index"
}

// The IDE owns the relationship between persistent indexes and its VFS.
// Show an estimate for a verified index separately. Never remove a loose
// storage file, a WAL, a project cache, or any part of LocalHistory.
var ideVersion = regexp.MustCompile(`^(IntelliJIdea|IdeaIC|PyCharm|PyCharmCE|GoLand|CLion|RustRover|WebStorm|Rider|PhpStorm|DataGrip|RubyMine)20[0-9]{2}\.[0-9]{1,2}(?:\.[0-9]{1,2})?$`)

func (r *workRun) inspectIDEs() {
	base := r.e.rel("Library/Caches/JetBrains")
	if !r.indexDirectory(base) {
		return
	}
	d, err := (directoryScope{dev: r.dev}).read(base, nil, 128)
	if err != nil {
		return
	}
	d.Close()
	for _, n := range d.names {
		if !ideVersion.MatchString(n) {
			continue
		}
		dir := filepath.Join(base, n)
		index := filepath.Join(dir, "index")
		if !r.indexDirectory(index) || protectedBy(r.e.userAvoid, index, true) {
			continue
		}
		o := r.usage(index, "ide", 30000)
		o.State = "incomplete"
		if !r.idle(dir) || !r.toolIdle("ide") {
			o.State = "active"
		} else if o.Complete && o.Private > 0 && o.Linked == 0 && o.Unknown == 0 && o.Shared == 0 && r.ideSource(dir, n) && r.indexShape(index) && r.indexFiles(index) {
			o.State = "owner"
		}
		r.observe(o)
	}
}
func (r *workRun) ideSource(dir, n string) bool {
	f := filepath.Join(dir, ".home")
	if !r.indexDirectory(dir) || !r.idle(dir) {
		return false
	}
	contents := strings.TrimSpace(string(r.small(f, 1024)))
	if !filepath.IsAbs(contents) || filepath.Clean(contents) != contents || !strings.HasSuffix(contents, ".app/Contents") || !strings.HasPrefix(contents, "/Applications/") && !strings.HasPrefix(contents, r.e.rel("Applications")+"/") {
		return false
	}
	var prod struct {
		DataDirectoryName string
		ProductCode       string
	}
	info := r.small(filepath.Join(contents, "Resources/product-info.json"), 2<<20)
	if json.Unmarshal(info, &prod) != nil || prod.DataDirectoryName != n || prod.ProductCode == "" {
		return false
	}
	return bytes.HasPrefix(r.small(filepath.Join(dir, ".appinfo"), 16384), []byte("protocol.version=")) && r.indexDirectory(filepath.Join(dir, "caches"))
}
func (r *workRun) indexShape(index string) bool {
	for _, name := range []string{".lock", "port", "lock", "write.lock"} {
		if _, err := os.Lstat(filepath.Join(filepath.Dir(index), name)); !os.IsNotExist(err) {
			return false
		}
	}
	for _, stem := range []string{"IdIndex", "Trigram.Index", "Stubs"} {
		dir := filepath.Join(index, strings.ToLower(stem))
		if !r.indexDirectory(dir) {
			return false
		}
		f := filepath.Join(dir, stem)
		ver := r.small(f+".ver", 128)
		length := r.small(f+".storage.len", 8)
		if len(ver) < 4 || len(length) != 8 {
			return false
		}
		file, s, ok := r.witness(f+".storage", 512<<20)
		if !ok {
			return false
		}
		var b [4]byte
		_, err := io.ReadFull(file, b[:])
		same := r.unchanged(file, s)
		file.Close()
		m := binary.LittleEndian.Uint32(b[:])
		if err != nil || !same || m != 0x0ebb4c9b && m != 0x0ebb4dd1 || binary.BigEndian.Uint64(length) == 0 || binary.BigEndian.Uint64(length) > uint64(s.Size) {
			return false
		}
	}
	return true
}

// The hidden bit on macOS's own ~/Library is cosmetic. This exception is
// read-only, restricted to this one ancestor, never shared by removal code.
func (r *workRun) indexDirectory(path string) bool {
	if (path != r.e.rel("Library/Caches/JetBrains") && !strings.HasPrefix(path, r.e.rel("Library/Caches/JetBrains")+"/")) || !plainPath(path, false) || r.stop() {
		return false
	}
	for d := path; d != r.e.Home; d = filepath.Dir(d) {
		var s unix.Stat_t
		if d == "/" || unix.Lstat(d, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFDIR || !goalLocalFolder(d, s.Ino) {
			return false
		}
		if d == r.e.rel("Library") {
			s.Flags &^= unix.UF_HIDDEN
		}
		if !r.allowed(d, s) {
			return false
		}
	}
	return true
}

var indexLeaf = regexp.MustCompile(`(?i)^[a-z0-9_.$-]{1,240}(?:\.ver|\.storage(?:_i)?|_inputs(?:_i)?|\.len|\.keystream|\.values(?:\.at|\.s)?|\.project|\.fast|\.next)$`)
var filterKey = regexp.MustCompile(`^(?:[^/]{1,120}\.)?[0-9a-f]{8}$`)

func indexOwnedFile(rel string) bool {
	switch rel {
	case "indices.config", "dirty-file-ids", "indices.enum", "rep.names", "rep.names_i", "rep.names.len", "rep.names_i.len", "rep.names.keystream", "rep.names.keystream.len", "registered", "write-ahead-log.wal", "write-ahead-log.paths",
		"stubs/.binary_builders", "stubs/.binary_builders_i", "fast_index_stamps/attributes", "fast_index_stamps/enumerator.mmapped", "fast_index_stamps/vfs.stamp", "fastAttributes/indexing.flag", "shared_indexes/version", "shared_indexes/descriptors", "shared_indexes/forward.index.versions", "shared_indexes/shared-index.chunks", "filetypes/filetypes.index.mmap", "filetypes/fileType.enum":
		return true
	}
	dir, name := filepath.Split(rel)
	if dir == "" || strings.Count(dir, "/") > 3 || strings.Contains(strings.ToLower(dir), "history") {
		return false
	}
	if dir == "dirty-file-queues/" || dir == "index-file-filters/" {
		return filterKey.MatchString(name)
	}
	if strings.HasSuffix(dir, "/.perFileVersion/indexed_versions/") && (name == "indexed_versions" || name == "indexed_versions_i") {
		return true
	}
	return indexLeaf.MatchString(name)
}
func (r *workRun) indexFiles(root string) bool {
	n := 0
	var walk func(string, int) bool
	walk = func(dir string, depth int) bool {
		if depth > 4 || !r.indexDirectory(dir) {
			return false
		}
		d, err := (directoryScope{dev: r.dev}).read(dir, nil, 4096)
		if err != nil {
			return false
		}
		defer d.Close()
		for _, name := range d.names {
			n++
			if n > 30000 || r.stop() {
				return false
			}
			path := filepath.Join(dir, name)
			s, err := d.member(name)
			if err != nil || !r.allowed(path, s) {
				return false
			}
			switch s.Mode & unix.S_IFMT {
			case unix.S_IFDIR:
				if strings.Contains(strings.ToLower(name), "history") || !walk(path, depth+1) {
					return false
				}
			case unix.S_IFREG:
				rel, err := filepath.Rel(root, path)
				if err != nil || s.Nlink != 1 || s.Mode&07111 != 0 || !indexOwnedFile(rel) {
					return false
				}
			default:
				return false
			}
		}
		return true
	}
	return walk(root, 0)
}
