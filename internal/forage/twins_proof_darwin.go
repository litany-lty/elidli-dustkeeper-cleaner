package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"dustkeeper/internal/assess"
	"dustkeeper/internal/domain"
	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

type twinPin struct {
	path       string
	fd         int
	stat       unix.Stat_t
	print      Fingerprint
	allocation allocation
}
type twinGroup struct {
	choice   TwinChoice
	entry    *Entry
	dir      *fsops.Dir
	folder   string
	dirStat  unix.Stat_t
	drop     string
	dropStat unix.Stat_t
	pins     []*twinPin // first is always the keeper
}

func (g *twinGroup) close() {
	for _, p := range g.pins {
		if p.fd >= 0 {
			unix.Close(p.fd)
			p.fd = -1
		}
	}
	if g.dir != nil {
		g.dir.Close()
		g.dir = nil
	}
}

// A browser may leave provenance or download metadata. Finder labels,
// comments, resource forks, ACLs and arbitrary extra streams are not
// covered by a byte comparison of the ordinary data fork.
var twinBrowserKeys = []string{"com.apple.provenance", "com.apple.quarantine",
	"com.apple.metadata:kMDItemDownloadedDate", "com.apple.metadata:kMDItemWhereFroms", "com.apple.lastuseddate#PS"}

func twinAttributes(fd int) (uint32, bool) {
	var list [4096]byte
	n, err := unix.Flistxattr(fd, list[:])
	if err != nil || n < 0 || n > len(list) {
		return 0, false
	}
	var mask uint32
	for _, name := range strings.Split(string(list[:n]), "\x00") {
		if name == "" {
			continue
		}
		i := slices.Index(twinBrowserKeys, name)
		if i < 0 || mask&(1<<i) != 0 {
			return 0, false
		}
		mask |= 1 << i
	}
	return mask, true
}

// Do not serialize, hash, log or keep attribute values. Compare a bounded
// pair of data buffers only within this call, then immediately zero them.
func twinSameAttribute(a, b int, key string) bool {
	var x, y [16 << 10]byte
	defer func() {
		clear(x[:])
		clear(y[:])
		runtime.KeepAlive(&x)
		runtime.KeepAlive(&y)
	}()
	n, err := unix.Fgetxattr(a, key, x[:])
	if err != nil || n <= 0 || n > len(x) {
		return false
	}
	m, err := unix.Fgetxattr(b, key, y[:])
	return err == nil && n == m && bytes.Equal(x[:n], y[:m])
}
func twinSameMetadata(a, b int) bool {
	x, ok := twinAttributes(a)
	y, ok2 := twinAttributes(b)
	if !ok || !ok2 || x != y {
		return false
	}
	for i, k := range twinBrowserKeys {
		if x&(1<<i) != 0 && !twinSameAttribute(a, b, k) {
			return false
		}
	}
	return true
}

func (p *twinPin) current(path string, changed int64) bool {
	var s unix.Stat_t
	if p.fd < 0 || unix.Fstat(p.fd, &s) != nil || !goalSame(s, p.stat) || s.Ctim.Nano() != changed ||
		!goalLive(path, s, true) || !plainPath(path, false) {
		return false
	}
	if _, err := os.Lstat(path + ".aria2"); !os.IsNotExist(err) {
		return false
	}
	a, ok := goalAttributes(p.fd, s.Ino)
	return ok && a == p.allocation && !a.shared && a.private == s.Blocks*512
}

func (r *twinRun) pin(path string, execute bool) (*twinPin, string) {
	if !r.timeOK() || !plainPath(path, false) || !locallyAvailable(path) {
		return nil, "changed"
	}
	var s unix.Stat_t
	if unix.Lstat(path, &s) != nil || !goalRegularFloor(s, r.dev, 1<<63-1, 1) {
		return nil, "scope"
	}
	if max(s.Ctim.Nano(), s.Mtim.Nano(), s.Btim.Nano()) > time.Unix(r.at, 0).Add(-7*24*time.Hour).UnixNano() {
		return nil, "age"
	}
	if r.pauses[pauseKey(&goalFile{stat: s})] != 0 {
		return nil, "busy"
	}
	if _, err := os.Lstat(path + ".aria2"); !os.IsNotExist(err) {
		return nil, "busy"
	}
	fp := measure(path, r.until, nil)
	if !fp.Complete || fp.Links || fp.HasUserState || len(fp.Repos) != 0 || fp.Unsafe != "" || fp.otherOwner ||
		fp.Files != 1 || fp.Print.IsDir || fp.Print.Inode != s.Ino || fp.Print.Device != fileDevice(r.dev) ||
		fp.Bytes != s.Blocks*512 || fp.Print.ChangeNS != s.Ctim.Nano() {
		return nil, "changed"
	}
	fd, err := unix.Open(path, goalRead, 0)
	if err != nil {
		return nil, "changed"
	}
	fail := func(why string) (*twinPin, string) { unix.Close(fd); return nil, why }
	lk := unix.Flock_t{Type: unix.F_WRLCK}
	if unix.FcntlFlock(uintptr(fd), unix.F_GETLK, &lk) != nil || lk.Type != unix.F_UNLCK ||
		execute && unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB) != nil {
		return fail("busy")
	}
	a, ok := goalAttributes(fd, s.Ino)
	if !ok || a.shared || a.private != fp.Bytes || a.private <= 0 {
		return fail("allocation")
	}
	if _, ok := twinAttributes(fd); !ok {
		return fail("metadata")
	}
	p := &twinPin{path, fd, s, fp.Print, a}
	if !p.current(path, s.Ctim.Nano()) {
		return fail("changed")
	}
	return p, ""
}

// A prior st_dev is not a persistent volume ID. The ordinary Digest guard
// never changes. A foreground review may independently prove a pre-boot
// move: the private directory must date from the recorded transaction, the
// file's inode, mode, ctime, size, tree and original content hash must all
// match and every current endpoint must be on the same identified APFS
// volume. The original ledger fingerprints are never rewritten.
func (r *twinRun) priorMount(g *twinGroup) bool {
	if !domain.HasPersistentVolumeID(r.volume.VolumeID) {
		return false
	}
	var boot time.Time
	if _, real := r.e.Sys.(realSystem); real {
		tv, err := unix.SysctlTimeval("kern.boottime")
		if err != nil {
			return false
		}
		boot = time.Unix(tv.Sec, int64(tv.Usec)*1000)
	} else if fixture, ok := r.e.Sys.(interface{ twinBoot() time.Time }); ok {
		boot = fixture.twinBoot()
	}
	v := g.entry
	base := time.Unix(0, g.dirStat.Btim.Nano())
	if boot.IsZero() || boot.After(r.e.Now()) || !v.EatenAt.Before(boot) || !base.Before(boot) ||
		base.Before(v.EatenAt.Add(-time.Second)) || base.After(v.EatenAt.Add(30*time.Minute)) {
		return false
	}
	for _, b := range v.Bites {
		ct := time.Unix(0, b.Print.ChangeNS)
		if !ct.Before(boot) || ct.Before(base.Add(-time.Second)) || ct.After(v.EatenAt.Add(30*time.Minute)) {
			return false
		}
	}
	return true
}

func (r *twinRun) directories(g *twinGroup) bool {
	e := r.e
	g.folder = filepath.Join(e.stomachDir(), g.entry.ID)
	g.drop = filepath.Dir(g.entry.KeepPath)
	for _, path := range []string{e.DataDir, e.stomachDir(), g.folder, g.drop} {
		rel, err := filepath.Rel(e.Home, path)
		if err != nil || !filepath.IsLocal(rel) || !plainPath(path, false) {
			return false
		}
		d, err := r.home.OpenDir([]byte(rel))
		if err != nil {
			return false
		}
		id, _, err := d.Stat()
		var s unix.Stat_t
		if err != nil || id.VolumeID != r.volume.VolumeID || id.Device != r.volume.Device ||
			unix.Fstat(d.DirFD(), &s) != nil || s.Dev != r.dev || s.Uid != uint32(os.Getuid()) ||
			s.Mode&0022 != 0 || s.Flags&0x40000000 != 0 || !goalSameDir(d.DirFD(), path) || !goalLocalFolder(path, s.Ino) ||
			path == g.folder && s.Mode&07777 != 0700 {
			d.Close()
			return false
		}
		if path == g.folder {
			g.dir = d
			g.dirStat = s
		} else {
			d.Close()
		}
		if path == g.drop {
			g.dropStat = s
		}
	}
	return true
}

func (g *twinGroup) places(e *Env) bool {
	var s unix.Stat_t
	if !goalSameDir(g.dir.DirFD(), g.folder) || unix.Fstat(g.dir.DirFD(), &s) != nil ||
		s.Mode != g.dirStat.Mode || s.Uid != g.dirStat.Uid || s.Gid != g.dirStat.Gid || s.Flags != g.dirStat.Flags ||
		s.Dev != g.dirStat.Dev || s.Ino != g.dirStat.Ino || !stableEvidence(g.drop, g.dropStat) ||
		!plainPath(g.drop, false) || e.inCheckout(g.entry.KeepPath) || e.duplicateProject(g.drop) {
		return false
	}
	for _, b := range g.entry.Bites {
		if _, err := os.Lstat(b.Orig); !os.IsNotExist(err) {
			return false
		}
		if _, err := os.Lstat(b.Stored + ".aria2"); !os.IsNotExist(err) {
			return false
		}
		if _, err := os.Lstat(b.Orig + ".aria2"); !os.IsNotExist(err) {
			return false
		}
	}
	return true
}

// A hash alone is insufficient. Compare both pinned streams byte by byte
// and independently verify the exact hash format recorded by duplicateBudget.
func (r *twinRun) equal(a, b *twinPin, hash string) bool {
	if a.stat.Mode != b.stat.Mode || a.stat.Gid != b.stat.Gid || a.stat.Size != b.stat.Size || a.stat.Ino == b.stat.Ino {
		return false
	}
	h := sha256.New()
	fmt.Fprintf(h, "%d:\x00%d:", a.stat.Mode&0777, a.stat.Size)
	var x, y [128 << 10]byte
	for pos := int64(0); pos < a.stat.Size; {
		if !r.timeOK() {
			return false
		}
		if pos%(4<<20) == 0 {
			r.progress(false)
		}
		want := int(min(int64(len(x)), a.stat.Size-pos))
		n, err := unix.Pread(a.fd, x[:want], pos)
		if err != nil || n != want {
			return false
		}
		n, err = unix.Pread(b.fd, y[:want], pos)
		if err != nil || n != want || !bytes.Equal(x[:want], y[:want]) {
			return false
		}
		h.Write(x[:want])
		pos += int64(want)
	}
	return fmt.Sprintf("%x", h.Sum(nil)) == hash
}

// Positive evidence is required for every pinned inode. A missing or
// truncated process listing cannot authorize deletion. A known recent
// opening vetoes a file even after its last handle has closed.
func (r *twinRun) idle(pins []*twinPin) bool {
	var paths []string
	var inos []uint64
	_, real := r.e.Sys.(realSystem)
	for _, p := range pins {
		if p.fd < 0 {
			continue
		}
		if !r.timeOK() {
			return false
		}
		r.progress(false)
		var used time.Time
		var known bool
		if real {
			obs := assess.ProbeLastUsed(r.ctx, p.path, func(ctx context.Context, _ string, args ...string) ([]byte, error) {
				return assess.RunBoundedCommand(ctx, "/usr/bin/mdls", args...)
			})
			used, known = obs.At, obs.Status == "observed"
		} else {
			used, known = r.e.Sys.LastUsed(p.path)
			if busy, ok := r.e.Sys.Open(p.path, false); busy || !ok {
				return false
			}
		}
		if known && daysSince(time.Unix(r.at, 0), used) < 7 {
			return false
		}
		paths = append(paths, p.path)
		inos = append(inos, p.stat.Ino)
	}
	if !real {
		return r.timeOK()
	}
	ctx, cancel := context.WithTimeout(r.ctx, 8*time.Second)
	defer cancel()
	args := append([]string{"-nP", "-w", "-F0pDi", "--"}, paths...)
	raw, err := assess.RunBoundedCommand(ctx, "/usr/sbin/lsof", args...)
	busy, ok := goalOccupant(raw, r.dev, inos)
	return err == nil && ctx.Err() == nil && ok && !busy && r.timeOK()
}

func (r *twinRun) inspect(v *Entry, execute bool) (*twinGroup, string) {
	if why := r.scope(v); why != "" {
		return nil, why
	}
	g := &twinGroup{entry: v}
	fail := func(why string) (*twinGroup, string) { g.close(); return nil, why }
	if !r.directories(g) {
		return fail("volume")
	}
	old := v.Bites[0].Print.Device != r.volume.Device
	if old && !r.priorMount(g) {
		return fail("volume")
	}
	keep, why := r.pin(v.KeepPath, execute)
	if why != "" {
		return fail(why)
	}
	g.pins = append(g.pins, keep)
	if !r.e.duplicateLocation(keep.print) || keep.stat.Ctim.Nano() > v.EatenAt.UnixNano() || keep.stat.Btim.Nano() > v.EatenAt.UnixNano() || keep.print.ModTime.After(v.EatenAt) {
		return fail("keeper")
	}
	if v.KeepPrint != nil {
		fp := *v.KeepPrint
		if fp.Device != v.Bites[0].Print.Device {
			return fail("volume")
		}
		fp.Device = r.volume.Device
		if !fp.matches(keep.print) {
			return fail("keeper")
		}
	}
	pref := r.e.choices
	pref.keepers = nil
	if hide, lower := pref.decision(keep.print, TierSnack); hide || lower {
		return fail("history")
	}
	latest := maxCompilerTime(v.EatenAt, keep.print)
	if born := time.Unix(0, keep.stat.Btim.Nano()); born.After(latest) {
		latest = born
	}
	clones := map[uint64]bool{keep.allocation.clone: true}
	g.choice = TwinChoice{Keep: strings.TrimPrefix(v.KeepPath, r.e.Home+"/"), Bytes: v.Bytes, Reverified: old || v.KeepPrint == nil}
	for _, b := range v.Bites {
		p, why := r.pin(b.Stored, execute)
		if why != "" {
			return fail(why)
		}
		g.pins = append(g.pins, p)
		want := b.Print
		if old {
			if !execute {
				audited, ok := r.e.verifiedDeviceChange(v.ID, b)
				if !ok || !p.print.matches(audited) {
					return fail("volume")
				}
			}
			want.Device = r.volume.Device
		}
		if !p.print.matches(want) || p.allocation.private != b.Bytes || p.print.ModTime.After(v.EatenAt) {
			return fail("changed")
		}
		if hide, lower := r.e.choices.decision(want, TierSnack); hide || lower {
			return fail("history")
		}
		if !twinSameMetadata(keep.fd, p.fd) {
			return fail("metadata")
		}
		if clones[p.allocation.clone] {
			return fail("allocation")
		}
		clones[p.allocation.clone] = true
		latest = maxCompilerTime(latest, p.print)
		if born := time.Unix(0, p.stat.Btim.Nano()); born.After(latest) {
			latest = born
		}
		g.choice.Originals = append(g.choice.Originals, strings.TrimPrefix(b.Orig, r.e.Home+"/"))
	}
	g.choice.Days = daysSince(time.Unix(r.at, 0), latest)
	if g.choice.Days < 7 {
		return fail("age")
	}
	if !r.idle(g.pins) {
		return fail("busy")
	}
	for _, p := range g.pins[1:] {
		if !r.equal(keep, p, v.ContentHash) {
			return fail("changed")
		}
	}
	if !g.places(r.e) || r.ready() != nil {
		return fail("changed")
	}
	h := sha256.New()
	key := r.key(v)
	enc := json.NewEncoder(h)
	if enc.Encode([]any{key, g.choice}) != nil {
		return fail("changed")
	}
	for _, p := range g.pins {
		if !p.current(p.path, p.stat.Ctim.Nano()) {
			return fail("changed")
		}
		s := p.stat
		s.Atim = unix.Timespec{} // ordinary reads can change atime
		if enc.Encode([]any{p.print, s, p.allocation.clone, p.allocation.private}) != nil {
			return fail("changed")
		}
	}
	for _, s := range []unix.Stat_t{g.dirStat, g.dropStat} {
		s.Atim = unix.Timespec{}
		if enc.Encode(s) != nil {
			return fail("changed")
		}
	}
	g.choice.ID = key + fmt.Sprintf("%x", h.Sum(nil))[:48]
	return g, ""
}
