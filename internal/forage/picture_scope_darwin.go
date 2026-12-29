package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"

	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const photoBatch = 16
const photoLimit = 4096

func picturePath(rel string) bool {
	if !deepPath(rel, false) || deepMaster.MatchString(rel) || deepConfig.MatchString(rel) {
		return false
	}
	root := deepMount(rel)
	if root != "Documents" && root != ".codex/visualizations" && root != ".minimax/bunny/spaces" && root != ".workbuddy/workspace/sessions" && root != "WorkBuddy" {
		return false
	}
	kind := deepKind(rel, 65536)
	if kind != "test" && kind != "sequence" {
		return false
	}
	for _, n := range strings.Split(strings.ToLower(rel), "/") {
		switch n {
		case "original", "originals", "source", "sources", "outputs", "output", "delivery", "deliverables", "inputs", "input", "exports", "archive", "backup", "backups", "src", "photos", "成片", "交付", "原图", "源文件":
			return false
		}
	}
	switch strings.ToLower(filepath.Ext(rel)) {
	case ".png", ".jpg", ".jpeg":
		return true
	}
	return false
}
func pictureSignature(fd int, ext string) bool {
	var b [16]byte
	if n, err := unix.Pread(fd, b[:], 0); n != len(b) || err != nil {
		return false
	}
	if ext == ".png" {
		return bytes.Equal(b[:8], []byte("\x89PNG\r\n\x1a\n")) && string(b[12:]) == "IHDR"
	}
	return bytes.Equal(b[:3], []byte{0xff, 0xd8, 0xff})
}
func visitPicture(d *deepRun, ref DeepRef, keep bool) (*goalFile, bool) {
	if !picturePath(ref.Path) || ref.Size < 32<<10 || ref.Size > 128<<20 || ref.Private <= 0 {
		return nil, false
	}
	item, _ := d.inspect(ref, keep, true)
	if item == nil || item.open || item.output || !d.idle(filepath.Dir(item.path)) {
		return nil, false
	}
	st := item.st
	cut := time.Unix(d.stamp, 0).Add(-24 * time.Hour).UnixNano()
	if !goalRegularFloor(st, d.dev, cut, 32<<10) || st.Atim.Nano() <= 0 || st.Ctim.Nano() <= 0 || max(st.Ctim.Nano(), st.Atim.Nano()) > cut || ref.Private != st.Blocks*512 {
		return nil, false
	}
	v := &goalFile{path: item.path, stat: st, ext: strings.ToLower(filepath.Ext(item.path)), kind: "图像副本", allocation: allocation{private: ref.Private}}
	if !d.e.goalAncestors(v) {
		return nil, false
	}
	fd := d.file(item)
	if fd == nil {
		return nil, false
	}
	defer fd.Close()
	p, ok := goalProvenance(int(fd.Fd()))
	if !ok || !pictureSignature(int(fd.Fd()), v.ext) {
		return nil, false
	}
	v.provenance = p
	return v, true
}

type pictureEntry struct {
	f       *goalFile
	support bool
	rel     string
}

func pictureMatches(d *deepRun, in *DeepScope, result *PictureReport, g *goalScan) ([]goalMatch, error) {
	type hint struct {
		ext, provenance string
		mode            uint16
		gid             uint32
		size            int64
	}
	sizes := map[int64]int{}
	for _, part := range [][]DeepRef{in.Files, in.References} {
		for _, r := range part {
			if picturePath(r.Path) {
				sizes[r.Size]++
			}
		}
	}
	sets := map[hint][]pictureEntry{}
	for i, part := range [][]DeepRef{in.Files, in.References} {
		for _, ref := range part {
			if d.stop() {
				return nil, errPicture
			}
			if sizes[ref.Size] < 2 || !picturePath(ref.Path) {
				continue
			}
			f, ok := visitPicture(d, ref, i == 1)
			if !ok {
				continue
			}
			k := hint{f.ext, f.provenance, f.stat.Mode, f.stat.Gid, f.stat.Size}
			sets[k] = append(sets[k], pictureEntry{f, i == 1, ref.Path})
			result.Checked++
		}
	}
	var total int64
	var pairs []goalMatch
	for _, set := range sets {
		if len(set) < 2 {
			continue
		}
		sort.Slice(set, func(i, j int) bool {
			a, b := set[i], set[j]
			if a.support != b.support {
				return a.support
			}
			return largerFirst(a.f.stat.Mtim.Nano(), b.f.stat.Mtim.Nano(), a.rel, b.rel)
		})
		seen := map[[32]byte]*goalFile{}
		for _, x := range set {
			total += x.f.stat.Size
			if d.stop() || total > 64<<30 {
				return nil, errPicture
			}
			h, ok := g.digest(x.f, true)
			if !ok || !goalReadUnchanged(x.f) {
				continue
			}
			prev := seen[h]
			if prev == nil {
				seen[h] = x.f
				continue
			}
			if x.support || !goalCompatible(x.f, prev) || g.pairVeto[pairVetoKey(x.f, prev)] != "" {
				continue
			}
			pairs = append(pairs, goalMatch{f: x.f, keep: prev, digest: h})
		}
	}
	sort.Slice(pairs, func(i, j int) bool {
		a, b := pairs[i].f, pairs[j].f
		return largerFirst(a.bytes(), b.bytes(), a.path, b.path)
	})
	if len(pairs) > photoLimit {
		pairs = pairs[:photoLimit]
	}
	for _, m := range pairs {
		a, b := m.f, m.keep
		pa, _ := filepath.Rel(g.e.Home, a.path)
		pb, _ := filepath.Rel(g.e.Home, b.path)
		h := sha256.Sum256([]byte(fmt.Sprintf("image:1:%s/%s/%x", a.key(result.At), b.key(result.At), m.digest)))
		result.Options = append(result.Options, PictureOption{pa, pb, a.bytes(), hex.EncodeToString(h[:])})
		result.Bytes += a.bytes()
	}
	result.NonCandidates = len(in.Files) - len(result.Options)
	return pairs, nil
}
func pictureSeal(in *DeepScope, result *PictureReport) string {
	h := sha256.New()
	w := json.NewEncoder(h)
	if w.Encode(in) != nil || w.Encode(result.Options) != nil || len(result.Options) == 0 {
		return ""
	}
	return fmt.Sprintf("I1.%d.%x", result.At, h.Sum(nil))
}

func scopedPictures(parent context.Context, e *Env, in *DeepScope, approval string, target int64, budget time.Duration) (*PictureReport, error) {
	if !deepScopeValid(in) {
		return nil, errPicture
	}
	ctx, cancel := context.WithTimeout(parent, budget)
	defer cancel()
	stamp := e.Now().Unix()
	if approval != "" {
		v := strings.Split(approval, ".")
		if len(v) != 3 || v[0] != "I1" {
			return nil, errPicture
		}
		n, err := strconv.ParseInt(v[1], 10, 64)
		if err != nil || n <= 0 || n > stamp || stamp-n >= 900 {
			return nil, errPicture
		}
		stamp = n
		unlock, err := e.lock()
		if err != nil {
			return nil, err
		}
		defer unlock()
	}
	run, err := newWorkRun(ctx, e, budget, stamp, "picks")
	if err != nil {
		return nil, err
	}
	defer run.root.Close()
	d := &deepRun{workRun: run, seen: map[uint64]bool{}}
	d.result.Activity = run.handles()
	if !d.result.Activity {
		return nil, errPicture
	}
	observed := run.evidence()
	g := &observed
	g.blocked = map[string]bool{}
	g.cutoff = time.Unix(stamp, 0).Add(-goalMinAge).UnixNano()
	g.pairVeto, err = run.e.readPairs()
	if err != nil {
		return nil, errPicture
	}
	guard := run.e.changeGuard([]string{filepath.Join(run.e.DataDir, "personal-holds-v1.json"), run.e.pairPath()}, run.until, func() bool { return ctx.Err() == nil })
	result := &PictureReport{At: stamp, Warning: "仅共享完全相同的本机图片。保留路径、内容和每一帧，副本文件编号会改变，依赖编号的收藏或工具可能要重选。", Skip: map[string]int{}}
	pairs, err := pictureMatches(d, in, result, g)
	if err != nil || guard() != nil || run.guard() != nil {
		return nil, errPicture
	}
	seal := pictureSeal(in, result)
	if approval == "" {
		result.Confirmation = seal
		return result, nil
	}
	if seal == "" || approval != seal {
		return nil, errPicture
	}
	stop := run.e.capacity(ctx, target, 128<<20, freeSpace, func() error {
		now := e.Now().Unix()
		if run.guard() != nil || guard() != nil || now < stamp || now-stamp >= 900 {
			return errors.New("范围、保护或时限变化，已停止")
		}
		return nil
	}).reason
	executePictureBatches(d, g, pairs, result, stop)
	return result, nil
}

// Every image still goes through goalScan.commit, with its own recovery note,
// locks, pinned source, clone, byte and attribute comparison and atomic swap.
// Only the open-handle probes are coalesced. No participant swaps before the
// first barrier. No participant retires an old inode before the second.
type photoCheck struct {
	paths  []string
	ids    []uint64
	answer chan [2]bool
	index  int
	result goalOutcome
}
type imageSlot struct {
	parent     int
	path, name string
	index      int
	match      goalMatch
	events     chan photoCheck
}

func (s *imageSlot) probe(paths []string, ids []uint64) (bool, bool) {
	ch := make(chan [2]bool, 1)
	s.events <- photoCheck{paths: paths, ids: ids, answer: ch, index: s.index}
	p := <-ch
	return p[0], p[1]
}
func (s *imageSlot) vault() (int, string) {
	if !goalSameDir(s.parent, s.path) || unix.Mkdirat(s.parent, s.name, 0700) != nil || !goalSync(s.parent) {
		return -1, ""
	}
	fd, err := unix.Openat(s.parent, s.name, goalDir, 0)
	if err != nil {
		return -1, ""
	}
	p := filepath.Join(s.path, s.name)
	var st unix.Stat_t
	if !goalSameDir(fd, p) || unix.Fstat(fd, &st) != nil || st.Mode&07777 != 0700 || st.Uid != uint32(os.Getuid()) {
		unix.Close(fd)
		return -1, ""
	}
	return fd, p
}
func (s *imageSlot) release(fd int, out *goalOutcome) {
	if out.pending {
		return
	}
	if !goalSameDir(s.parent, s.path) || !goalSameDir(fd, filepath.Join(s.path, s.name)) || unix.Unlinkat(s.parent, s.name, unix.AT_REMOVEDIR) != nil || !goalSync(s.parent) {
		out.pending = true
	}
}
func (s *imageSlot) authorized(m goalMatch) bool {
	return s != nil && s.match == m && m.f != nil && m.keep != nil && m.f.kind == "图像副本" && m.keep.kind == m.f.kind && goalCompatible(m.f, m.keep)
}

func (d *deepRun) batchReady(m goalMatch) bool {
	for _, f := range []*goalFile{m.f, m.keep} {
		if !d.idle(f.path) || !d.idle(filepath.Dir(f.path)) || !goalReadUnchanged(f) || !d.e.goalAncestors(f) {
			return false
		}
	}
	return true
}

func runPictureWindow(d *deepRun, g *goalScan, pairs []goalMatch, ids []int, r *PictureReport, stop func() string) {
	if !d.handles() {
		r.Stop = goalBlocked
		return
	}
	parent, path := goalVault(g.e, g.dev)
	if parent < 0 {
		r.Stop = "无法建立中断保护"
		return
	}
	defer unix.Close(parent)
	events := make(chan photoCheck, len(ids))
	live := 0
	for _, i := range ids {
		m := pairs[i]
		if !d.batchReady(m) {
			r.Skip["活动或文件版本变化"]++
			continue
		}
		worker := *g
		worker.photo = &imageSlot{parent: parent, path: path, name: fmt.Sprintf("image-%04d", i), events: events, index: i, match: m}
		live++
		go func() {
			out := worker.commit(m, stop)
			events <- photoCheck{index: i, result: out}
		}()
	}
	for live > 0 {
		var batch []photoCheck
		var paths []string
		var inodes []uint64
		expected := live
		for j := 0; j < expected; j++ {
			op := <-events
			if op.answer != nil {
				batch = append(batch, op)
				paths = append(paths, op.paths...)
				inodes = append(inodes, op.ids...)
				continue
			}
			live--
			o := op.result
			if o.complete {
				r.Done = append(r.Done, op.index)
				r.Shared += pairs[op.index].f.bytes()
			} else if o.skip != "" {
				r.Skip[o.skip]++
			}
			if o.halt != "" {
				r.Stop = o.halt
			}
			if o.pending {
				r.Pending = true
				r.Stop = goalPending
			}
		}
		if len(batch) == 0 {
			break
		}
		ok, known := g.onlyUs(paths, inodes)
		if !known {
			r.Stop = goalBlocked
		}
		for _, op := range batch {
			op.answer <- [2]bool{ok, known}
		}
	}
	if goalInterrupted(g.e) {
		r.Stop = goalPending
		r.Pending = true
	}
}
func executePictureBatches(d *deepRun, g *goalScan, pairs []goalMatch, r *PictureReport, stop func() string) {
	var todo []int
	for i := range pairs {
		todo = append(todo, i)
	}
	size := photoBatch
	var lim unix.Rlimit
	if unix.Getrlimit(unix.RLIMIT_NOFILE, &lim) != nil || lim.Cur < 128 {
		size = 4
	}
	for len(todo) > 0 {
		if reason := stop(); reason != "" {
			r.Stop = reason
			break
		}
		used := map[uint64]bool{}
		var now, later []int
		for _, i := range todo {
			m := pairs[i]
			if len(now) >= size || used[m.f.stat.Ino] || used[m.keep.stat.Ino] {
				later = append(later, i)
				continue
			}
			used[m.f.stat.Ino] = true
			used[m.keep.stat.Ino] = true
			now = append(now, i)
		}
		runPictureWindow(d, g, pairs, now, r, stop)
		todo = later
		g.e.inspectionProgress("pictureShare", len(pairs)-len(todo), len(pairs))
		if r.Stop != "" || r.Pending {
			break
		}
	}
	sort.Ints(r.Done)
}
