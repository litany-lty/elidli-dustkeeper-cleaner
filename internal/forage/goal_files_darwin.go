package forage

import (
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"iter"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
	"unsafe"

	"golang.org/x/sys/unix"
)

const (
	goalRead      = unix.O_RDONLY | unix.O_NONBLOCK | unix.O_CLOEXEC | unix.O_NOFOLLOW_ANY
	goalDir       = goalRead | unix.O_DIRECTORY
	goalMinSize   = 1 << 20
	goalMinAge    = 72 * time.Hour
	goalMaxVisits = 600000
	goalMaxRead   = 192 << 30
)

// The local inventory supports a bounded manifest (limit > 0) or a paged
// stream. Both share the same pinned, no-follow directory as bulk discovery.
// A successful open does not certify a finished traversal: the caller must
// check err after walking. Cancellation cannot be mistaken for EOF.
type localDirectory struct {
	observedDirectory
	*os.File
	path  string
	names []string
}

func (s directoryScope) read(path string, want *unix.Stat_t, limit int) (*localDirectory, error) {
	dir, err := s.open(path, 0)
	if err != nil {
		return nil, err
	}
	d := &localDirectory{observedDirectory: dir, File: os.NewFile(uintptr(dir.fd), "local-inventory"), path: path}
	if want != nil && (want.Ino != dir.st.Ino || want.Dev != dir.st.Dev || want.Ctim != dir.st.Ctim) || !d.live() {
		err = unix.ESTALE
	} else if limit > 0 {
		d.names, err = d.Readdirnames(limit + 1)
		if err == io.EOF {
			err = nil
		}
		if len(d.names) > limit {
			err = unix.E2BIG
		}
		if !d.live() {
			err = unix.ESTALE
		}
	}
	if err != nil {
		d.Close()
		return nil, err
	}
	return d, nil
}

func (d *localDirectory) live() bool {
	return d.sameGeneration() && stableEvidence(d.path, d.st) && plainPath(d.path, false)
}

func (d *localDirectory) entries(batch int, stop func() bool) iter.Seq[string] {
	return func(yield func(string) bool) {
		d.err = unix.ECANCELED
		defer func() {
			if !d.live() {
				d.err = unix.ESTALE
			}
		}()
		for stop == nil || !stop() {
			if !d.live() {
				d.err = unix.ESTALE
				return
			}
			names, err := d.Readdirnames(batch)
			if err == io.EOF {
				d.err = nil
				return
			}
			if err != nil {
				d.err = err
				return
			}
			for _, name := range names {
				if !yield(name) {
					return
				}
			}
		}
	}
}

func (d *localDirectory) member(name string) (unix.Stat_t, error) {
	var st unix.Stat_t
	err := unix.Fstatat(d.fd, name, &st, unix.AT_SYMLINK_NOFOLLOW)
	if err == nil && (st.Dev != d.st.Dev || st.Uid != d.st.Uid || st.Flags&unix.SF_DATALESS != 0) {
		err = errExcludedDirectory
	}
	return st, err
}

type allocation struct {
	private int64
	clone   uint64
	shared  bool
}

// An incomplete attribute response must not be interpreted as either zero
// exclusive bytes or permission to replace a file. The ACL probe asks for
// the returned mask explicitly. APFS omits the bit for a missing ACL.
func goalAttributes(fd int, ino uint64) (allocation, bool) {
	req := unix.Attrlist{Bitmapcount: unix.ATTR_BIT_MAP_COUNT, Commonattr: unix.ATTR_CMN_RETURNED_ATTRS | unix.ATTR_CMN_FILEID | unix.ATTR_CMN_EXTENDED_SECURITY,
		Forkattr: 0x8 | 0x100 | 0x200}
	var b struct {
		Size         uint32
		Mask         [5]uint32
		Inode        uint64
		Private      int64
		Clone, Flags uint64
		_            uint64
	}
	_, _, errno := unix.Syscall6(unix.SYS_FGETATTRLIST, uintptr(fd), uintptr(unsafe.Pointer(&req)), uintptr(unsafe.Pointer(&b)), unsafe.Sizeof(b), unix.FSOPT_ATTR_CMN_EXTENDED, 0)
	if errno != 0 || (uintptr(b.Size) != unsafe.Sizeof(b) && b.Size != 56) || b.Mask[0] != unix.ATTR_CMN_RETURNED_ATTRS|unix.ATTR_CMN_FILEID || b.Mask[4] != req.Forkattr || b.Inode != ino || b.Private < 0 || b.Clone == 0 || b.Flags&0x3c != 0 || b.Flags&0x40 != 0 && b.Private != 0 {
		return allocation{}, false
	}
	return allocation{b.Private, b.Clone, b.Flags&0x40 != 0 && b.Private == 0}, true
}

func goalProvenance(fd int) (string, bool) {
	var names [512]byte
	n, err := unix.Flistxattr(fd, names[:])
	if err != nil || n < 0 || n > len(names) {
		return "", false
	}
	if n == 0 {
		return "", true
	}
	if string(names[:n]) != "com.apple.provenance\x00" {
		return "", false
	}
	var value [1024]byte
	n, err = unix.Fgetxattr(fd, "com.apple.provenance", value[:])
	if err != nil || n <= 0 || n > len(value) {
		return "", false
	}
	return string(value[:n]), true
}

func goalTime(fd int, s unix.Stat_t) bool {
	req := unix.Attrlist{Bitmapcount: unix.ATTR_BIT_MAP_COUNT, Commonattr: unix.ATTR_CMN_CRTIME | unix.ATTR_CMN_MODTIME | unix.ATTR_CMN_ACCTIME}
	times := [3]unix.Timespec{s.Btim, s.Mtim, s.Atim}
	_, _, err := unix.Syscall6(unix.SYS_FSETATTRLIST, uintptr(fd), uintptr(unsafe.Pointer(&req)), uintptr(unsafe.Pointer(&times)), unsafe.Sizeof(times), 0, 0)
	return err == 0
}

func goalVolume(e *Env) (int32, error) {
	var st unix.Stat_t
	var volume unix.Statfs_t
	if unix.Lstat(e.Home, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFDIR || st.Uid != uint32(os.Getuid()) || st.Flags&0x40000000 != 0 ||
		unix.Statfs(e.Home, &volume) != nil || volume.Flags&unix.MNT_LOCAL == 0 || unix.ByteSliceToString(volume.Fstypename[:]) != "apfs" {
		return 0, errors.New("仅支持自己的本机 APFS 工作目录，未变动文件")
	}
	return st.Dev, nil
}

func goalComponent(name string) bool {
	if name == "" || strings.HasPrefix(name, ".") || !utf8.ValidString(name) || strings.TrimSpace(name) != name ||
		strings.IndexFunc(name, func(r rune) bool { return r == '/' || r == ':' || unicode.IsControl(r) || unicode.Is(unicode.Cf, r) }) >= 0 {
		return false
	}
	lower := strings.ToLower(name)
	switch lower {
	case "assets", "masters", "master", "original_media", "footage", "原画", "母版", "素材", "成片", "交付件", "工程源文件", "node_modules", "vendor", "__pycache__", "src", "source", "sources", "input", "inputs", "raw", "raws", "original", "originals", "backups", "backup", "private", "credentials", "secrets", "library", "caches", "pods", "models", "checkpoints", "loras", "assets-original", "keys", "icloud drive", "dropbox", "onedrive", "google drive", "原件", "源文件", "原始素材", "原始文件", "原图", "源代码", "备份":
		return false
	}
	switch filepath.Ext(lower) {
	case ".app", ".bundle", ".pkg", ".framework", ".xcodeproj", ".xcworkspace", ".photoslibrary", ".photolibrary", ".fcpbundle", ".vmwarevm", ".sparsebundle", ".git", ".icloud", ".rtfd", ".playground", ".logicx", ".band", ".pages", ".key", ".numbers", ".bak":
		return false
	}
	return true
}

func goalKind(path string, output bool) string {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".mp4", ".m4v", ".mov", ".webm", ".mkv", ".h264", ".m4a", ".mp3", ".wav", ".aac", ".f32le":
		return "影音副本"
	case ".png", ".jpeg", ".jpg", ".webp", ".gif", ".apng", ".rgba":
		return "图像副本"
	case ".js", ".html":
		// Never assume every script or page is a generated deliverable.
		if output {
			return "离线预览"
		}
		for _, part := range strings.Split(strings.ToLower(filepath.Dir(path)), "/") {
			switch part {
			case "outputs", "unpacked", "build", "dist", "export", "preview", "previews", "repro", "release", "rehearsal", "render", "renders", "验收版", "预览", "离线版":
				return "离线预览"
			}
			if strings.HasPrefix(part, "unpacked") || strings.HasPrefix(part, "repro-") || strings.HasSuffix(part, "验收版") || strings.HasSuffix(part, "离线版") {
				return "离线预览"
			}
		}
	}
	return ""
}

type goalFile struct {
	path, project, kind, ext string
	output                   bool
	stat                     unix.Stat_t
	allocation               allocation
	provenance               string
}

func (f *goalFile) bytes() int64 { return f.stat.Blocks * 512 }
func (f *goalFile) taken() int64 { return max(f.stat.Mtim.Nano(), f.stat.Btim.Nano()) }
func (f *goalFile) candidate() bool {
	return (f.kind == goalScene || f.kind == goalOffline || f.kind == goalLight || f.looseReview() || f.kind == goalArray || f.kind == "离线预览" || f.kind == "图像副本" || f.kind == "影音副本") && f.ownWork()
}
func (f *goalFile) ownWork() bool {
	return !f.output && f.allocation.private == f.bytes() && f.bytes() > 0
}
func (f *goalFile) key(at int64) string {
	s := f.stat
	sum := sha256.Sum256([]byte(fmt.Sprintf("goal:v1:%d:%d:%d:%d:%d:%d:%d:%d:%d:%d:%d:%s\x00%s", at, s.Dev, s.Ino, s.Size, s.Mode, s.Uid, s.Gid, s.Btim.Nano(), s.Mtim.Nano(), s.Ctim.Nano(), s.Blocks, f.path, f.provenance)))
	return base64.RawURLEncoding.EncodeToString(sum[:20])
}

func goalSame(a, b unix.Stat_t) bool {
	return a.Dev == b.Dev && a.Ino == b.Ino && a.Gen == b.Gen && a.Nlink == 1 && b.Nlink == 1 &&
		a.Uid == b.Uid && a.Gid == b.Gid && a.Mode == b.Mode && a.Flags == 0 && b.Flags == 0 &&
		a.Size == b.Size && a.Blocks == b.Blocks && a.Btim == b.Btim && a.Mtim == b.Mtim
}
func goalLive(path string, s unix.Stat_t, strict bool) bool {
	var q unix.Stat_t
	return unix.Lstat(path, &q) == nil && goalSame(s, q) && (!strict || q.Ctim == s.Ctim)
}

func goalRegular(s unix.Stat_t, dev int32, cut int64) bool {
	return goalRegularFloor(s, dev, cut, goalMinSize)
}
func goalRegularFloor(s unix.Stat_t, dev int32, cut, minimum int64) bool {
	return s.Dev == dev && s.Uid == uint32(os.Getuid()) && s.Mode&unix.S_IFMT == unix.S_IFREG &&
		(s.Mode&07777 == 0644 || s.Mode&07777 == 0600 || s.Mode&07777 == 0640) &&
		s.Nlink == 1 && s.Flags == 0 && s.Size >= minimum && s.Size <= 8<<30 &&
		s.Blocks > 0 && s.Blocks*512 >= s.Size && s.Blocks*512-s.Size < 65536 &&
		s.Btim.Nano() > 0 && s.Mtim.Nano() > 0 && s.Btim.Nano() <= cut && s.Mtim.Nano() <= cut
}

func (f *goalFile) check(fd int, strict bool) bool {
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || !goalSame(f.stat, s) || strict && s.Ctim != f.stat.Ctim || !goalLive(f.path, f.stat, strict) {
		return false
	}
	a, ok := goalAttributes(fd, s.Ino)
	prov, good := goalProvenance(fd)
	return ok && good && prov == f.provenance && (a.shared || a.private == f.bytes())
}

func (f *goalFile) unchangedWork(fd int) bool {
	a, ok := goalAttributes(fd, f.stat.Ino)
	return f.candidate() && f.check(fd, true) && ok && a.private == f.bytes()
}
func (f *goalFile) open(lock bool) int {
	flags := goalRead
	fd, err := unix.Open(f.path, flags, 0)
	if err != nil {
		return -1
	}
	if lock {
		lk := unix.Flock_t{Type: unix.F_WRLCK, Whence: 0}
		if unix.FcntlFlock(uintptr(fd), unix.F_GETLK, &lk) != nil || lk.Type != unix.F_UNLCK || unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB) != nil {
			unix.Close(fd)
			return -1
		}
	}
	if !f.check(fd, true) {
		unix.Close(fd)
		return -1
	}
	return fd
}

func goalLocalFolder(path string, ino uint64) bool {
	name, err := unix.BytePtrFromString(path)
	if err != nil {
		return false
	}
	req := unix.Attrlist{Bitmapcount: unix.ATTR_BIT_MAP_COUNT, Commonattr: unix.ATTR_CMN_RETURNED_ATTRS | unix.ATTR_CMN_FILEID, Forkattr: 0x200}
	var b struct {
		Size         uint32
		Mask         [5]uint32
		Inode, Flags uint64
	}
	_, _, errno := unix.Syscall6(unix.SYS_GETATTRLIST, uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&req)), uintptr(unsafe.Pointer(&b)), unsafe.Sizeof(b), unix.FSOPT_ATTR_CMN_EXTENDED|unix.FSOPT_NOFOLLOW, 0)
	return errno == 0 && uintptr(b.Size) == unsafe.Sizeof(b) && b.Mask[0] == req.Commonattr && b.Mask[4] == req.Forkattr && b.Inode == ino && b.Flags&0x3c == 0
}

// Build once per walk. A name change never lifts an existing hold.
func (e *Env) reservedInodes(dev int32) map[uint64]bool {
	reserved := map[uint64]bool{}
	for _, records := range []map[string]Fingerprint{e.choices.keepers, e.choices.restored} {
		for _, prior := range records {
			if prior.Device == fileDevice(dev) {
				reserved[prior.Inode] = true
			}
		}
	}
	return reserved
}

func (e *Env) excludedFolders() (map[string]bool, map[string]bool) {
	paths, parents := map[string]bool{}, map[string]bool{}
	for _, p := range e.userAvoid {
		key := pathKey(p)
		paths[key] = true
		parents[filepath.Dir(key)] = true
	}
	return paths, parents
}

// A restored object or retained duplicate can move without changing its
// identity. Preserve the protection on renamed directories as well.
func (e *Env) goalReserved(s unix.Stat_t) bool {
	fp := Fingerprint{Inode: s.Ino, Device: fileDevice(s.Dev), IsDir: s.Mode&unix.S_IFMT == unix.S_IFDIR}
	for _, prior := range e.choices.keepers {
		if prior.sameObject(fp) {
			return true
		}
	}
	for _, prior := range e.choices.restored {
		if prior.sameObject(fp) {
			return true
		}
	}
	return false
}
func (e *Env) eligibleFolder(path string, dev int32) bool {
	var s unix.Stat_t
	if unix.Lstat(path, &s) != nil || s.Dev != dev || s.Mode&unix.S_IFMT != unix.S_IFDIR || s.Mode&0022 != 0 ||
		s.Uid != uint32(os.Getuid()) || s.Flags&0x40000000 != 0 || e.goalReserved(s) || !goalLocalFolder(path, s.Ino) {
		return false
	}
	for _, n := range []string{".git", ".hg", ".svn"} {
		if unix.Lstat(filepath.Join(path, n), &s) != unix.ENOENT {
			return false
		}
	}
	return true
}

func goalCompatible(a, b *goalFile) bool {
	return a != nil && b != nil && a.candidate() && a.project == b.project && a.ext == b.ext && (a.kind == b.kind || a.looseReview() && b.output && b.kind == "离线预览") &&
		a.stat.Ino != b.stat.Ino && a.stat.Dev == b.stat.Dev && a.stat.Size == b.stat.Size &&
		a.stat.Uid == b.stat.Uid && a.stat.Gid == b.stat.Gid && a.stat.Mode == b.stat.Mode &&
		a.provenance == b.provenance
}

func (e *Env) inspectedVolume() (int32, error) {
	if e.fromDisk {
		if err := e.loadConfig(); err != nil {
			return 0, err
		}
	}
	if err := e.goalGuard(); err != nil {
		return 0, err
	}
	return goalVolume(e)
}

func (e *Env) goalGuard() error { return e.guardWithRecovery(false) }
func (e *Env) guardWithRecovery(recovering bool) error {
	if err := e.loadProtection(); err != nil {
		return err
	}
	if _, _, err := e.reviewLedger(errors.New("请先处理上一次暂存中断，再检查工作副本")); err != nil {
		return err
	}
	avoid := append([]string{}, e.userAvoid...)
	if !recovering {
		avoid = append(avoid, e.trackReserve...)
	}
	// A restore, a retained reference and any manual rejection override a
	// suggestion to optimise that copy. Do not change the general protections.
	for path := range e.choices.Paths {
		avoid = append(avoid, pathKey(path))
	}
	for path := range e.choices.restored {
		avoid = append(avoid, pathKey(path))
	}
	for path := range e.choices.keepers {
		avoid = append(avoid, pathKey(path))
	}
	for _, name := range builtinProtect {
		if strings.HasPrefix(name, "Documents/") {
			avoid = append(avoid, pathKey(e.rel(name)))
		}
	}
	e.userAvoid = avoid
	return nil
}

func (e *Env) goalAncestors(f *goalFile) bool {
	if e.goalReserved(f.stat) || !plainPath(f.path, false) || !e.insideHome(f.path) || protectedBy(e.userAvoid, f.path, true) {
		return false
	}
	for p := filepath.Dir(f.path); p != e.Home; p = filepath.Dir(p) {
		if p == "/" || !e.eligibleFolder(p, f.stat.Dev) {
			return false
		}
	}
	return true
}
