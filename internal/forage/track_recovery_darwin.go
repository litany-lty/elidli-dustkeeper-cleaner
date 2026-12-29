package forage

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

const trackDir = "track-recovery"
const maxTrackRecords = 1024

// Both recovery stores are private and durable. Recipes bind existing
// evidence only. An untrusted receipt neither supplies a storage root nor
// selects the operation used to reproduce a missing file.
type recoveryRecipe interface {
	comparable
	id() string
}

type recoveryStore[T recoveryRecipe] struct {
	name    string
	id      *regexp.Regexp
	limit   int64
	invalid error
	valid   func(*workRun, T) bool
}

var trackStore = recoveryStore[trackRecipe]{trackDir, trackID, 16384, errTrack, func(_ *workRun, m trackRecipe) bool { return m.good() }}
var objectRecords = recoveryStore[objectRecipe]{objectStore, objectID, 8192, errObject, func(r *workRun, m objectRecipe) bool { return m.valid() && m.Device == r.dev }}

func (s recoveryStore[T]) open(r *workRun, create bool) (*fsops.Dir, error) {
	store, invalid := s.name, s.invalid
	if store != trackDir && store != objectStore {
		return nil, invalid
	}
	base, err := filepath.Rel(r.e.Home, r.e.DataDir)
	if err != nil || base == "." || !filepath.IsLocal(base) {
		return nil, invalid
	}
	private := fsops.PrivateExpect{OwnerUID: uint32(os.Getuid()), MaxPerm: 0700, RootDev: r.root.Dev()}
	data, err := r.root.OpenDir([]byte(base))
	if err != nil {
		return nil, invalid
	}
	defer data.Close()
	if data.VerifyPrivate(private) != nil || !goalSameDir(data.DirFD(), r.e.DataDir) {
		return nil, invalid
	}
	if create {
		if err := unix.Mkdirat(data.DirFD(), store, 0700); err != nil && err != unix.EEXIST {
			return nil, invalid
		}
		if fsops.DurableDir(data) != nil {
			return nil, invalid
		}
	}
	dir, err := r.root.OpenDir([]byte(filepath.Join(base, store)))
	if err != nil {
		return nil, invalid
	}
	if dir.VerifyPrivate(private) != nil || !goalSameDir(dir.DirFD(), filepath.Join(r.e.DataDir, store)) {
		dir.Close()
		return nil, invalid
	}
	return dir, nil
}
func (s recoveryStore[T]) read(r *workRun, d *fsops.Dir, id string) (T, bool) {
	var m T
	if !s.id.MatchString(id) || !goalSameDir(d.DirFD(), filepath.Join(r.e.DataDir, s.name)) {
		return m, false
	}
	entry, ok := webFile(d, id+".json", s.limit, r.root.Dev())
	if !ok || entry.token.Mode&07777 != 0600 {
		return m, false
	}
	valid := webRead(d, &entry, func(f io.ReaderAt) bool {
		data := make([]byte, int(entry.token.Size))
		return goalArrayRead(f, data, 0) && strictjson.Unmarshal(data, &m, strictjson.Defaults()) == nil && s.valid(r, m) && m.id() == id
	})
	return m, valid
}

func (s recoveryStore[T]) save(r *workRun, d *fsops.Dir, m T) bool {
	b, err := json.Marshal(m)
	if err != nil || int64(len(b)) > s.limit || !s.valid(r, m) {
		return false
	}
	id := m.id()
	if _, err = fsops.InstallPrivate(d, d, id+".json", b, 0600); err != nil && !errors.Is(err, fsops.ErrExists) {
		return false
	}
	if fsops.DurableDir(d) != nil {
		return false
	}
	saved, ok := s.read(r, d, id)
	return ok && saved == m
}

func (s recoveryStore[T]) each(r *workRun, stop func() bool, visit func(*fsops.Dir, T)) (limited bool, err error) {
	if _, err := os.Lstat(filepath.Join(r.e.DataDir, s.name)); os.IsNotExist(err) {
		return false, nil
	}
	d, err := s.open(r, false)
	if err != nil {
		return false, s.invalid
	}
	defer d.Close()
	names, ok := trackNames(d)
	if !ok {
		return true, s.invalid
	}
	for _, name := range names {
		if stop != nil && stop() {
			return true, nil
		}
		if !strings.HasSuffix(name, ".json") {
			continue
		}
		m, ok := s.read(r, d, strings.TrimSuffix(name, ".json"))
		if !ok {
			limited = true
			continue
		}
		visit(d, m)
	}
	return limited, nil
}

func (s recoveryStore[T]) restore(ctx context.Context, env *Env, id string, budget time.Duration, install func(*workRun, *fsops.Dir, T) (*TrackReceipt, error)) (*TrackReceipt, error) {
	if !s.id.MatchString(id) || ctx.Err() != nil {
		return nil, s.invalid
	}
	e := *env
	unlock, err := e.lock()
	if err != nil {
		if s.name == objectStore {
			return nil, s.invalid
		}
		return nil, err
	}
	defer unlock()
	r, err := newWorkRun(ctx, &e, budget, 0, "restore")
	if err != nil {
		return nil, s.invalid
	}
	defer r.root.Close()
	d, err := s.open(r, false)
	if err != nil {
		return nil, s.invalid
	}
	defer d.Close()
	m, ok := s.read(r, d, id)
	if !ok {
		return nil, s.invalid
	}
	return install(r, d, m)
}

// Publish exactly the temporary inode whose bytes and metadata the provider
// proved. A slow activity probe must never leave a stale source authorization.
// Once renamed, a failed post-check does not authorize a second installation.
func (r *workRun) publishRecovery(src *fsops.Dir, tmp string, fd int, want unix.Stat_t, dst *fsops.Dir, name string, receipt TrackReceipt) *TrackReceipt {
	from, to := r.e.rel(src.Rel()), r.e.rel(dst.Rel())
	var st unix.Stat_t
	if r.stop() || r.guard() != nil || goalInterrupted(r.e) || !goalSameDir(src.DirFD(), from) || !goalSameDir(dst.DirFD(), to) ||
		unix.Fstat(fd, &st) != nil || !goalSame(want, st) || want.Ctim != st.Ctim || !goalAt(src.DirFD(), tmp, st) ||
		fsops.RenameNoReplace(src, tmp, dst, name) != nil {
		return nil
	}
	syncErr := fsops.DurableDir(dst)
	if src != dst && fsops.DurableDir(src) != nil || syncErr != nil {
		receipt.Reason = "已写入原位置，但未能确认目录同步。请核对文件。"
	}
	receipt.Restored = unix.Fstat(fd, &st) == nil && goalSame(want, st) && goalSameDir(dst.DirFD(), to) && goalLive(filepath.Join(to, name), st, true)
	if !receipt.Restored {
		receipt.Reason = "写入后文件身份发生变化，请核对原位置。"
	}
	return &receipt
}

func (r *workRun) saved(m *trackRecipe, install bool) bool {
	if m == nil || !m.good() {
		return false
	}
	d, err := trackStore.open(r, install)
	if err != nil {
		return false
	}
	defer d.Close()
	id := m.id()
	names, fit := trackNames(d)
	if !fit || len(names) > maxTrackRecords || install && len(names) == maxTrackRecords && !slices.Contains(names, id+".json") {
		return false
	}
	if install {
		if !trackStore.save(r, d, *m) {
			return false
		}
	} else if a, ok := trackStore.read(r, d, id); !ok || a != *m {
		return false
	}
	names, fit = trackNames(d)
	return fit && len(names) <= maxTrackRecords && slices.Contains(names, id+".json")
}
func (r *workRun) trackPaths(m *trackRecipe) (raw, movie string, ok bool) {
	if m == nil || !m.good() {
		return "", "", false
	}
	raw = r.e.rel(m.Raw)
	movie = r.e.rel(m.Movie)
	dir := filepath.Dir(raw)
	if protectedBy(r.e.userAvoid, raw, true) || protectedBy(r.e.userAvoid, movie, true) || !r.directory(dir) {
		return "", "", false
	}
	for p := dir; p != r.e.Home; p = filepath.Dir(p) {
		if !r.e.eligibleFolder(p, r.dev) {
			return "", "", false
		}
	}
	var s unix.Stat_t
	return raw, movie, unix.Lstat(movie, &s) == nil && m.match(s) && s.Mode&unix.S_IFMT == unix.S_IFREG && s.Nlink == 1 && r.allowed(movie, s)
}

// Recipes are local untrusted input. A corrupt index freezes the
// affected scan scope; it cannot grant a new permission or arbitrary path.
func (e *Env) trackProtections() []string {
	path := filepath.Join(e.DataDir, trackDir)
	if _, err := os.Lstat(path); os.IsNotExist(err) {
		return nil
	}
	stop := []string{pathKey(e.rel("Documents"))}
	if !plainPath(path, false) {
		return stop
	}
	root, err := fsops.OpenRoot(e.Home)
	if err != nil {
		return stop
	}
	defer root.Close()
	r := workRun{root: root, volumeWalk: &volumeWalk{e: e}}
	var out []string
	limited, err := trackStore.each(&r, nil, func(_ *fsops.Dir, m trackRecipe) {
		out = append(out, pathKey(e.rel(m.Raw)), pathKey(e.rel(m.Movie)))
	})
	if limited || err != nil {
		return stop
	}
	return out
}
func listRecovery(ctx context.Context, e *Env, budget time.Duration) (*TrackList, error) {
	r, err := newWorkRun(ctx, e, budget, 0, "list")
	if err != nil {
		return nil, errTrack
	}
	defer r.root.Close()
	r.report.Tracks = []TrackRecord{}
	r.listTracks()
	if r.guard() != nil {
		return nil, errTrack
	}
	return &TrackList{Tracks: r.report.Tracks, Limited: r.report.Limited}, nil
}
func trackNames(d *fsops.Dir) ([]string, bool) {
	// Dup shares the previous directory enumeration offset. Re-open
	// the pinned directory itself to start each validation at entry 0.
	fd, err := unix.Openat(d.DirFD(), ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, false
	}
	unix.CloseOnExec(fd)
	file := os.NewFile(uintptr(fd), "recovery")
	defer file.Close()
	names, err := file.Readdirnames(4097)
	if err != nil && err != io.EOF || len(names) > 4096 {
		return nil, false
	}
	sort.Strings(names)
	return names, true
}
func (r *workRun) listTracks() {
	stop := func() bool { return r.stop() || len(r.report.Tracks) >= maxTrackRecords }
	limited, err := trackStore.each(r, stop, func(_ *fsops.Dir, m trackRecipe) {
		raw, _, valid := r.trackPaths(&m)
		var s unix.Stat_t
		occupied := false
		if raw != "" {
			err := unix.Lstat(raw, &s)
			occupied = err == nil
			valid = valid && err == unix.ENOENT
		}
		r.report.Tracks = append(r.report.Tracks, TrackRecord{ID: m.id(), Path: m.Raw, Keeper: m.Movie, Size: m.Bytes, Available: valid, Occupied: occupied})
	})
	r.report.Limited = r.report.Limited || limited || err != nil
}

// All media and both identities are checked again under pins. Failure to
// durably save and re-read the exact recipe is a veto, including on ENOSPC.
func (r *workRun) pinTrack(v *verifiedWork, src, keeper int) bool {
	if v.track == nil || len(v.pieces) != 1 || len(v.locks) != 1 {
		return false
	}
	a, b, ok := r.trackPaths(v.track)
	if !ok || a != v.pieces[0].path || b != v.locks[0] || !v.stable() {
		return false
	}
	ctx, cancel := context.WithDeadline(r.ctx, r.until)
	defer cancel()
	n := int64(0)
	m := *v.track
	if trackBytes(ctx, trackReadAt{keeper, &n, 10 << 30}, io.NewSectionReader(trackReadAt{src, &n, 10 << 30}, 0, m.Bytes), nil, &m) != nil || m != *v.track {
		return false
	}
	return r.quietTrack(v) && r.saved(v.track, true) && v.stable()
}
func (r *workRun) quietTrack(v *verifiedWork) bool {
	if v.track == nil {
		return v.Kind != "stream"
	}
	if v.Kind != "stream" || !v.stable() || len(v.locks) != 1 {
		return false
	}
	g := &goalScan{e: r.e, dev: r.dev, streamOnly: true, deadline: r.until, reviewCanceled: func() bool { return r.ctx.Err() != nil }, cutoff: time.Unix(r.stamp-3*86400, 0).UnixNano()}
	left := 30000
	if !g.quietTree(v.scope, 0, &left) || g.referenced(&goalFile{path: r.e.rel(v.track.Raw)}) || g.referenced(&goalFile{path: r.e.rel(v.track.Movie)}) {
		return false
	}
	ok, known := g.onlyUs(v.locks, []uint64{v.track.MovieID})
	return ok && known
}

func restoreTrack(ctx context.Context, env *Env, id string, budget time.Duration) (*TrackReceipt, error) {
	return trackStore.restore(ctx, env, id, budget, (*workRun).installTrack)
}
func (r *workRun) installTrack(_ *fsops.Dir, m trackRecipe) (*TrackReceipt, error) {
	e := r.e
	raw, k, ok := r.trackPaths(&m)
	if !ok || !r.handles() || !r.idle(filepath.Dir(raw)) {
		return nil, errTrack
	}
	// Keep an additional reserve. No pre-existing name (including a broken
	// symlink) may ever be overwritten, even if it appears during extraction.
	safe := func(need int64) bool {
		free, err := freeSpace(e.Home)
		return err == nil && free >= need+512<<20 && !r.stop() && r.guard() == nil && !goalInterrupted(r.e)
	}
	if !safe(m.Bytes) {
		return nil, errors.New("尚无足够的写入余量，恢复还需额外预留 512 MiB。")
	}
	d, err := r.root.OpenDir([]byte(filepath.Dir(m.Raw)))
	if err != nil {
		return nil, errTrack
	}
	defer d.Close()
	dest := filepath.Base(raw)
	var s unix.Stat_t
	absent := func() bool { return unix.Fstatat(d.DirFD(), dest, &s, unix.AT_SYMLINK_NOFOLLOW) == unix.ENOENT }
	if !absent() {
		return nil, errors.New("原路径已有文件，已保留现有内容。")
	}
	fd, err := unix.Open(k, goalRead, 0)
	if err != nil {
		return nil, errTrack
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || !m.match(st) || !r.allowed(k, st) || st.Nlink != 1 || st.Mode&unix.S_IFMT != unix.S_IFREG || unix.Flock(fd, unix.LOCK_SH|unix.LOCK_NB) != nil {
		return nil, errTrack
	}
	if _, plain := goalProvenance(fd); !plain {
		return nil, errTrack
	}
	tmp := ".dustkeeper-restore-" + r.nonce
	file, err := fsops.CreateExclusive(d, tmp, 0600)
	if err != nil {
		return nil, errTrack
	}
	defer file.Close()
	ident, _, err := file.Stat()
	if err != nil {
		return nil, errTrack
	}
	completed := false
	defer func() {
		if completed {
			return
		}
		if got, t, blocked, e := d.StatEntryWithBlocked(tmp); e == nil && !blocked && got.Equal(ident) && t.NLink == 1 && t.UID == uint32(os.Getuid()) {
			_ = fsops.UnlinkAt(d, tmp)
		}
	}()
	ctx2, cancel := context.WithDeadline(r.ctx, r.until)
	defer cancel()
	var cost int64
	if trackBytes(ctx2, trackReadAt{fd, &cost, 6 << 30}, nil, file, &m) != nil || fsops.DurableFile(file.FD()) != nil {
		return nil, errTrack
	}
	entry, ok := webFile(d, tmp, m.Bytes, r.root.Dev())
	if !ok || entry.token.Size != m.Bytes || !ident.Equal(entry.id) || !webRead(d, &entry, func(src io.ReaderAt) bool {
		h := sha256.New()
		n, err := io.Copy(h, io.NewSectionReader(src, 0, m.Bytes))
		return err == nil && n == m.Bytes && base64.RawURLEncoding.EncodeToString(h.Sum(nil)) == m.Digest
	}) {
		return nil, errTrack
	}
	var final unix.Stat_t
	if unix.Fstat(file.FD(), &final) != nil || final.Ino != entry.id.Inode || final.Ctim.Nano() != entry.token.CTimeNS || !r.freshlyIdle(&verifiedWork{scope: filepath.Dir(raw)}) {
		return nil, errTrack
	}
	if _, _, ok := r.trackPaths(&m); !ok || !r.saved(&m, false) || !goalSameDir(d.DirFD(), filepath.Dir(raw)) || !absent() || !safe(0) || !webSame(d, entry) {
		return nil, errTrack
	}
	out := r.publishRecovery(d, tmp, file.FD(), final, d, dest, TrackReceipt{ID: m.id(), Size: m.Bytes, Reason: "已在原位置恢复相同内容，仅当前用户可读写。"})
	if out == nil {
		return nil, errTrack
	}
	completed = true
	if out.Restored && e.operationID != "" {
		appendLog(e, "goal_restore_track", map[string]any{"restored_bytes": m.Bytes})
	}
	return out, nil
}
