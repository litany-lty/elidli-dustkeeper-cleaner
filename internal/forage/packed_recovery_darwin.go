package forage

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

const objectStore = "object-recovery"

var objectDigest = regexp.MustCompile(`^[0-9a-f]{64}$`)

type objectRecipe struct {
	Folder, Name, Keeper                   string
	Hash, Origin                           string
	Device                                 int32
	Directory, Archive, File               uint64
	Size, Offset, KeeperSize               int64
	Birth, Modified, Accessed, ArchiveTime int64
	Mode                                   uint16
	UID, GID                               uint32
}

func objectHash(b []byte) string { return fmt.Sprintf("%x", sha256.Sum256(b)) }
func makeObjectRecipe(folder, name, lib string, s, a unix.Stat_t, x objectRange, h, prov string) objectRecipe {
	return objectRecipe{Folder: folder, Name: name, Keeper: lib, Hash: h, Origin: objectHash([]byte(prov)), Device: s.Dev, Archive: a.Ino, File: s.Ino, Size: s.Size, Offset: x.pos, KeeperSize: a.Size, Birth: s.Btim.Nano(), Modified: s.Mtim.Nano(), Accessed: s.Atim.Nano(), ArchiveTime: a.Mtim.Nano(), Mode: s.Mode, UID: s.Uid, GID: s.Gid}
}
func (m objectRecipe) id() string {
	b, _ := json.Marshal(m)
	h := sha256.Sum256(b)
	return "O1." + base64.RawURLEncoding.EncodeToString(h[:])
}
func (m objectRecipe) snapshot() string {
	return "lib-" + objectHash([]byte(fmt.Sprintf("%d:%d:%d:%d:%s/%s", m.Device, m.Archive, m.KeeperSize, m.ArchiveTime, m.Folder, m.Keeper)))
}
func (m objectRecipe) valid() bool {
	if !filepath.IsLocal(m.Folder) || filepath.Clean(m.Folder) != m.Folder || !strings.HasSuffix(m.Folder, "/release/deps") || !strings.Contains(m.Folder, "/build/") || len(m.Folder) > 2048 {
		return false
	}
	parts := strings.Split(m.Folder, "/")
	switch parts[0] {
	case "Documents", "Developer", "Projects", "IdeaProjects", "WorkBuddy", "workspace", "code", "src", "repos":
	default:
		return false
	}
	for _, p := range parts[1:] {
		if !goalComponent(p) || !backupName(p) {
			return false
		}
	}
	stem := packedStem(m.Name)
	return stem != "" && (m.Keeper == "lib"+stem+".rlib" || m.Keeper == "lib"+stem+".a") && m.UID == uint32(os.Getuid()) && m.Mode&unix.S_IFMT == unix.S_IFREG && m.Mode&07133 == 0 && m.Mode&0600 == 0600 && m.Size >= 1024 && m.Size <= 192<<20 && m.KeeperSize <= 256<<20 && m.Offset > 0 && m.Offset <= m.KeeperSize-m.Size && m.File != 0 && m.Archive != 0 && m.Directory != 0 && m.File != m.Archive && m.Modified > 0 && m.Birth > 0 && m.Accessed > 0 && m.ArchiveTime > 0 && objectDigest.MatchString(m.Hash) && objectDigest.MatchString(m.Origin)
}
func (m objectRecipe) correct(fd int, lib bool) bool {
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || s.Mode != m.Mode || s.Uid != m.UID || s.Gid != m.GID || s.Nlink != 1 || s.Flags != 0 || s.Dev != m.Device {
		return false
	}
	if _, ok := goalAttributes(fd, s.Ino); !ok {
		return false
	}
	p, ok := goalProvenance(fd)
	if !ok || objectHash([]byte(p)) != m.Origin {
		return false
	}
	if lib {
		return s.Size == m.KeeperSize
	}
	return s.Size == m.Size && s.Btim.Nano() == m.Birth && s.Mtim.Nano() == m.Modified
}
func (r *workRun) openSnapshot(d *fsops.Dir, m objectRecipe) (*os.File, bool) {
	fd, e := unix.Openat(d.DirFD(), m.snapshot(), goalRead|unix.O_SHLOCK, 0)
	if e != nil {
		return nil, false
	}
	f := os.NewFile(uintptr(fd), filepath.Join(r.e.DataDir, objectStore, m.snapshot()))
	if !m.correct(fd, true) {
		f.Close()
		return nil, false
	}
	idx, ok := readRustMembers(f, m.KeeperSize, strings.HasSuffix(m.Keeper, ".rlib"), packedStem)
	if !ok || idx[m.Name] != (objectRange{m.Offset, m.Size}) {
		f.Close()
		return nil, false
	}
	return f, true
}

// Reproduce the member in the private directory before permitting even
// the first unlink. The clone of the library carries the original mode
// and provenance. Never try to forge, strip, or repair security metadata.
func (r *workRun) reproduce(d *fsops.Dir, m objectRecipe, install func(string, int, unix.Stat_t) bool) bool {
	f, ok := r.openSnapshot(d, m)
	if !ok {
		return false
	}
	defer f.Close()
	var nonce [16]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return false
	}
	tmp := fmt.Sprintf("trial-%x", nonce)
	if unix.Fclonefileat(int(f.Fd()), d.DirFD(), tmp, 0) != nil {
		return false
	}
	fd, e := unix.Openat(d.DirFD(), tmp, unix.O_RDWR|unix.O_CLOEXEC|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_EXLOCK, 0)
	if e != nil {
		return false
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Ino == m.Archive || st.Ino == m.File || st.Nlink != 1 || st.Uid != m.UID {
		return false
	}
	moved := false
	defer func() {
		if !moved {
			var cur unix.Stat_t
			if unix.Fstat(fd, &cur) == nil && cur.Ino == st.Ino && cur.Nlink == 1 && goalAt(d.DirFD(), tmp, cur) {
				_ = unix.Unlinkat(d.DirFD(), tmp, 0)
			}
		}
	}()
	if !m.correct(fd, true) || unix.Ftruncate(fd, 0) != nil {
		return false
	}
	var b [65536]byte
	for pos := int64(0); pos < m.Size; {
		if r.stop() {
			return false
		}
		n := min(int64(len(b)), m.Size-pos)
		if k, e := f.ReadAt(b[:n], m.Offset+pos); e != nil || int64(k) != n {
			return false
		}
		if k, e := unix.Pwrite(fd, b[:n], pos); e != nil || int64(k) != n {
			return false
		}
		pos += n
	}
	if unix.Fsync(fd) != nil || comparePacked(fd, f, objectRange{m.Offset, m.Size}, r.stop) != m.Hash {
		return false
	}
	stamp := unix.Stat_t{Btim: unix.NsecToTimespec(m.Birth), Mtim: unix.NsecToTimespec(m.Modified), Atim: unix.NsecToTimespec(m.Accessed)}
	var final unix.Stat_t
	if !goalTime(fd, stamp) || unix.Fsync(fd) != nil || !m.correct(fd, false) || unix.Fstat(fd, &final) != nil || final.Ino != st.Ino || !goalAt(d.DirFD(), tmp, final) || r.stop() || r.guard() != nil {
		return false
	}
	if install == nil {
		return true
	}
	moved = install(tmp, fd, final)
	return moved
}
func (r *workRun) saveObject(v *verifiedWork, p workPiece, original int, pins []int) bool {
	m, ok := v.objects[filepath.Base(p.path)]
	if !ok || !m.valid() || m.Directory != p.folder.id.Inode || m.File != p.stat.Ino || !m.correct(original, false) || !v.stable() || !r.freshlyIdle(v) {
		return false
	}
	k := -1
	for i, path := range v.locks {
		if path == filepath.Join(filepath.Dir(p.path), m.Keeper) {
			k = i
		}
	}
	if k < 1 || k >= len(pins) || !m.correct(pins[k], true) {
		return false
	}
	free, e := freeSpace(r.e.Home)
	if e != nil || free < m.Size+(128<<20) {
		return false
	}
	d, e := objectRecords.open(r, true)
	if e != nil {
		return false
	}
	defer d.Close()
	names, fit := trackNames(d)
	if !fit || len(names) > 2045 {
		return false
	}
	if err := unix.Fclonefileat(pins[k], d.DirFD(), m.snapshot(), 0); err != nil && err != unix.EEXIST {
		return false
	}
	f, ok := r.openSnapshot(d, m)
	if !ok {
		return false
	}
	var stat unix.Stat_t
	valid := unix.Fstat(int(f.Fd()), &stat) == nil && stat.Ino != m.Archive && stat.Ino != m.File
	a, ok := goalAttributes(int(f.Fd()), stat.Ino)
	valid = valid && ok && a.shared && a.private == 0 && comparePacked(original, f, objectRange{m.Offset, m.Size}, r.stop) == m.Hash
	f.Close()
	if !valid || !r.reproduce(d, m, nil) || !v.stable() || !r.freshlyIdle(v) {
		return false
	}
	return objectRecords.save(r, d, m)
}

// Re-open the private receipt and archive after the original has been
// isolated under a random name, immediately before committing removal.
func (r *workRun) pinnedObject(v *verifiedWork, p workPiece, fd int) bool {
	if v.Kind != "packed" {
		return true
	}
	m, ok := v.objects[filepath.Base(p.path)]
	if !ok || !m.correct(fd, false) {
		return false
	}
	d, e := objectRecords.open(r, false)
	if e != nil {
		return false
	}
	defer d.Close()
	record, ok := objectRecords.read(r, d, m.id())
	if !ok || m != record {
		return false
	}
	f, ok := r.openSnapshot(d, m)
	if !ok {
		return false
	}
	defer f.Close()
	var s unix.Stat_t
	if unix.Fstat(int(f.Fd()), &s) != nil || s.Ino == m.Archive || s.Ino == m.File {
		return false
	}
	if comparePacked(fd, f, objectRange{m.Offset, m.Size}, r.stop) != m.Hash {
		return false
	}
	record, ok = objectRecords.read(r, d, m.id())
	return ok && record == m && goalAt(d.DirFD(), m.snapshot(), s) && r.unchanged(f, s)
}

func (r *workRun) objectReady(d *fsops.Dir, m objectRecipe) bool {
	dir := r.e.rel(m.Folder)
	var s unix.Stat_t
	if !r.directory(dir) || unix.Lstat(dir, &s) != nil || s.Ino != m.Directory || protectedBy(r.e.userAvoid, filepath.Join(dir, m.Name), true) {
		return false
	}
	if _, e := os.Lstat(filepath.Join(dir, m.Name)); !os.IsNotExist(e) {
		return false
	}
	f, ok := r.openSnapshot(d, m)
	if ok {
		f.Close()
	}
	return ok
}
func objectList(ctx context.Context, e *Env, budget time.Duration) (*ObjectList, error) {
	r, err := newWorkRun(ctx, e, budget, 0, "list")
	if err != nil {
		return nil, errObject
	}
	defer r.root.Close()
	out := &ObjectList{Rows: []ObjectEntry{}}
	out.Limited, err = objectRecords.each(r, r.stop, func(d *fsops.Dir, m objectRecipe) {
		if r.objectReady(d, m) {
			out.Rows = append(out.Rows, ObjectEntry{m.id(), m.Folder, m.Name, m.Keeper, m.Size})
		}
	})
	if err != nil || r.guard() != nil {
		return nil, errObject
	}
	return out, nil
}
func restoreObject(ctx context.Context, env *Env, id string, budget time.Duration) (*TrackReceipt, error) {
	return objectRecords.restore(ctx, env, id, budget, (*workRun).installObject)
}
func (r *workRun) installObject(v *fsops.Dir, m objectRecipe) (*TrackReceipt, error) {
	e := r.e
	if !r.objectReady(v, m) {
		return nil, errObject
	}
	d, err := r.root.OpenDir([]byte(m.Folder))
	if err != nil {
		return nil, errObject
	}
	defer d.Close()
	dir := e.rel(m.Folder)
	scope := filepath.Dir(dir)
	lock := filepath.Join(scope, ".cargo-lock")
	fd, err := unix.Open(lock, goalRead|unix.O_EXLOCK, 0)
	if err != nil {
		return nil, errObject
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Nlink != 1 || st.Size != 0 || st.Mode&unix.S_IFMT != unix.S_IFREG || !r.allowed(lock, st) {
		return nil, errObject
	}
	safe := func() bool {
		n, err := freeSpace(e.Home)
		return err == nil && n >= 128<<20 && !r.stop() && r.guard() == nil && stableEvidence(lock, st) && goalSameDir(d.DirFD(), dir) && r.objectReady(v, m) && r.freshlyIdle(r.newGroup("packed", dir, scope))
	}
	if free, er := freeSpace(e.Home); er != nil || free < m.Size+(128<<20) || !safe() {
		return nil, errObject
	}
	var out *TrackReceipt
	if !r.reproduce(v, m, func(name string, fd int, final unix.Stat_t) bool {
		record, ok := objectRecords.read(r, v, m.id())
		if !ok || record != m || !safe() {
			return false
		}
		out = r.publishRecovery(v, name, fd, final, d, m.Name, TrackReceipt{ID: m.id(), Size: m.Size, Reason: "已从共享的库副本恢复到原位置。文件编号会变化。"})
		return out != nil
	}) {
		return nil, errObject
	}
	return out, nil
}
