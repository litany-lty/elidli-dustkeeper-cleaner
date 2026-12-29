package forage

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

// volumeLab is confined to the explicit local comparison. It never becomes
// a ReviewEvidence, goalFile, cleanup ticket or list of paths in the report.
type volumeLab struct {
	row           *volumeBucket
	scope, path   string
	ino           uint64
	goCache       bool
	checked       []Fingerprint
	bytes, latest int64
}

func (w *volumeWalk) noteLab(a *volumeBucket, path, name string, ino uint64) {
	if a.Area != "home" || a.Kind != "scratch" && a.Kind != "work" {
		return
	}
	goCache := goBuildName.MatchString(name) || strings.EqualFold(name, "buildcache") || name == "go" && strings.HasSuffix(path, "/cache/go")
	if !goCache && !swiftCacheName.MatchString(name) && !clangCacheName.MatchString(name) && !(name == "swift" && strings.HasSuffix(path, "/cache/swift")) {
		return
	}
	scope := a.path
	rel, ok := strings.CutPrefix(path, scope+"/")
	if !ok || !volumeMayCompare(a, strings.TrimPrefix(path, w.e.Home), "module.pcm") {
		return
	}
	if a.Kind == "scratch" {
		parts := strings.SplitN(rel, "/", 6)
		if a.Folder != ".codex/visualizations" || len(parts) != 6 || !visualTaskName.MatchString(parts[3]) {
			return
		}
		if _, err := time.Parse("2006/01/02", strings.Join(parts[:3], "/")); err != nil {
			return
		}
		scope += "/" + strings.Join(parts[:5], "/")
		rel = parts[5]
	} else if !a.paired && !localJobRoot(a.Folder) {
		return
	}
	if !goalFolderComponent(filepath.Base(scope)) || strings.Count(rel, "/") >= 6 {
		return
	}
	parts := strings.Split(rel, "/")
	for i, p := range parts {
		if p == ".cache" && strings.Join(parts[i:], "/") == ".cache/clang/ModuleCache" {
			continue
		}
		if !goalFolderComponent(p) {
			return
		}
	}
	if len(w.labs) >= 48 {
		w.out.CompareLimited = true
		return
	}
	w.labs = append(w.labs, volumeLab{row: a, scope: scope, path: path, ino: ino, goCache: goCache})
}

func (t *volumeLab) idle(w *volumeWalk) bool {
	if w.stop() || w.open[pathKey(t.scope)] || protectedBy(w.e.userAvoid, t.path, true) ||
		!plainPath(t.path, false) || temporaryCheckout(w.e.Home, t.path) {
		return false
	}
	if _, native := w.e.Sys.(realSystem); !native {
		if w.e.Sys == nil {
			return false
		}
		busy, ok := w.e.Sys.Open(t.scope, true)
		if !ok || busy {
			return false
		}
	}
	return true
}

type labReview struct {
	*volumeWalk
	end     time.Time
	left    int64
	entries int
	buf     []byte
}

func (r *labReview) stopped() bool {
	if r.stop() || time.Now().After(r.end) {
		r.out.CompareLimited = true
		return true
	}
	return false
}

// Re-open blobs only after every action record has been matched against
// the complete directory. An index and a same-sized blob aren't proof.
func (r *labReview) digest(fp Fingerprint) bool {
	fd, err := unix.Open(fp.Path, goalRead, 0)
	if err != nil {
		return false
	}
	f := os.NewFile(uintptr(fd), fp.Path)
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() || !fp.matches(filePrint(fp.Path, fi)) {
		return false
	}
	_, _ = unix.FcntlInt(uintptr(fd), unix.F_NOCACHE, 1)
	// inspectFile already reserved these bytes from both read budgets.
	var n int64
	proof := contentRead{fd, fp.Size, r.buf, &n, r.stopped, nil}
	sum, ok := proof.digest(0, false)
	return ok && n == fp.Size && hex.EncodeToString(sum[:]) == filepath.Base(fp.Path)[:64] && unchangedLocal(fp)
}

func (r *labReview) inspectFile(d *fsops.Dir, name string, fp Fingerprint, t *volumeLab) bool {
	fd, err := unix.Openat(d.DirFD(), name, goalRead, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || s.Dev != r.dev || s.Ino != fp.Inode || s.Ctim.Nano() != fp.ChangeNS || s.Size != fp.Size ||
		s.Mode&unix.S_IFMT != unix.S_IFREG || s.Uid != uint32(os.Getuid()) || s.Nlink != 1 || s.Flags != 0 || s.Mode&0022 != 0 ||
		min(s.Atim.Sec, s.Btim.Sec, s.Ctim.Sec, s.Mtim.Sec) <= 0 || len(r.pauses) > 0 && r.pauses[pauseKey(&goalFile{stat: s})] > 0 {
		return false
	}
	if _, ok := goalProvenance(fd); !ok {
		return false
	}
	if s.Size > 0 {
		a, ok := goalAttributes(fd, s.Ino)
		if !ok || a.private != s.Blocks*512 || a.private < s.Size || a.private > t.row.Private-t.bytes {
			return false
		}
		t.bytes += a.private
	} else if s.Blocks != 0 {
		return false
	}
	t.latest = max(t.latest, s.Atim.Sec, s.Btim.Sec, s.Ctim.Sec, s.Mtim.Sec)
	want := min(s.Size, int64(4096))
	if swiftSidecar.MatchString(name) {
		want = min(s.Size, int64(1024)) + min(s.Size, int64(3072))
	}
	if t.goCache && strings.HasSuffix(name, "-d") {
		want = s.Size
	}
	if want > 512<<20 || want > r.left || want > 64<<30-r.read {
		r.out.CompareLimited = true
		return false
	}
	r.left -= want
	r.read += want
	return true
}

func (r *labReview) inspect(t *volumeLab) bool {
	if !t.idle(r.volumeWalk) {
		return false
	}
	for p := t.path; ; p = filepath.Dir(p) {
		if !r.e.eligibleFolder(p, r.dev) {
			return false
		}
		fp, err := fingerprint(p)
		if err != nil || !fp.IsDir || p == t.path && fp.Inode != t.ino {
			return false
		}
		if hide, demote := r.e.choices.decision(fp, TierSnack); hide || demote {
			return false
		}
		t.checked = append(t.checked, fp)
		if p == t.path {
			t.latest = max(fp.ModTime.Unix(), time.Unix(0, fp.ChangeNS).Unix())
		}
		if p == t.scope {
			break
		}
	}
	root, err := fsops.OpenRoot(t.path)
	if err != nil {
		return false
	}
	defer root.Close()
	c := compilerLayout{goCache: t.goCache, data: map[string]int64{}, refs: map[string]int64{}}
	bucketOK, accept := moduleBucket.MatchString, c.clangFile
	if t.goCache {
		bucketOK, accept = goBucket.MatchString, c.goFile
	}
	left, swift, stamp, trim := 8192, 0, false, false
	var blobs []Fingerprint
	var walk func(string) bool
	walk = func(bucket string) bool {
		d, err := root.OpenDir([]byte(bucket))
		if err != nil {
			return false
		}
		defer d.Close()
		entries, err := d.Readdir(min(left, r.entries) + 1)
		if len(entries) > min(left, r.entries) {
			r.out.CompareLimited = true
			return false
		}
		if err != nil && err != io.EOF {
			return false
		}
		left -= len(entries)
		r.entries -= len(entries)
		before := c.modules
		for _, entry := range entries {
			if r.stopped() {
				return false
			}
			name := entry.Name()
			id, tok, blocked, err := d.StatEntryWithBlocked(name)
			if err != nil || blocked || id.Device != root.Dev() || tok.UID != uint32(os.Getuid()) || r.reserved[id.Inode] {
				return false
			}
			fi, err := entry.Info()
			if err != nil || fi.Mode().Perm()&0022 != 0 {
				return false
			}
			fp := filePrint(filepath.Join(t.path, bucket, name), fi)
			if fp.Inode != id.Inode || fp.Device != id.Device || fp.ChangeNS != tok.CTimeNS {
				return false
			}
			t.checked = append(t.checked, fp)
			if fi.IsDir() {
				if bucket != "" || !bucketOK(name) || !walk(name) {
					return false
				}
				t.latest = max(t.latest, fp.ModTime.Unix(), time.Unix(0, fp.ChangeNS).Unix())
				c.buckets++
				continue
			}
			if strings.HasPrefix(name, ".") {
				return false
			}
			if !fi.Mode().IsRegular() || tok.NLink != 1 || !r.inspectFile(d, name, fp, t) || !accept(d, bucket, name, fp) {
				return false
			}
			if t.goCache {
				if bucket != "" && strings.HasSuffix(name, "-d") {
					blobs = append(blobs, fp)
				}
				trim = trim || name == "trim.txt"
			} else if bucket == "" {
				stamp = stamp || name == "modules.timestamp"
				if swiftSidecar.MatchString(name) {
					h := compilerHeader(d, fp, 3072)
					if !bytes.HasPrefix(h, []byte{0xe2, 0x9c, 0xa8, 0x0e}) && !bytes.Contains(h, []byte("/Contents/Developer/")) {
						return false
					}
					swift++
				}
			}
		}
		return bucket == "" || t.goCache || c.modules > before
	}
	if !walk("") || t.bytes <= 0 {
		return false
	}
	if !t.goCache {
		return c.modules >= 3 && c.buckets >= 1 && stamp && swift >= 2
	}
	if !trim || !c.valid() || c.lastAction.Unix() > r.now+300 {
		return false
	}
	t.latest = max(t.latest, c.lastAction.Unix())
	for _, fp := range blobs {
		if !r.digest(fp) {
			return false
		}
	}
	return true
}

func (w *volumeWalk) inspectLabs() {
	if !w.out.Compared || !w.out.ActivityKnown || w.out.Limited || len(w.labs) == 0 {
		return
	}
	r := labReview{volumeWalk: w, end: minDeadline(w.until, 10*time.Second), left: 1 << 30, entries: 32768, buf: make([]byte, 128<<10)}
	valid := w.labs[:0]
	for _, t := range w.labs {
		if r.stopped() || w.guard() != nil {
			break
		}
		if r.inspect(&t) {
			valid = append(valid, t)
		}
	}
	clear(w.labs[len(valid):])
	w.labs = valid
}

// Called after the final open-file probe. Verify every fingerprint anew.
func (w *volumeWalk) finishLabs() {
	if !w.out.Compared || !w.out.ActivityKnown || w.out.Limited {
		return
	}
	type summary struct {
		goCount, swift, recent int
		bytes                  int64
	}
	totals := map[*volumeBucket]*summary{}
next:
	for _, t := range w.labs {
		if t.bytes <= 0 || t.row.Evidence == "swiftModules" || !t.idle(w) {
			continue
		}
		for i := len(t.checked) - 1; i >= 0; i-- {
			if w.stop() {
				return
			}
			fp := t.checked[i]
			after, err := fingerprint(fp.Path)
			if err != nil || !fp.matches(after) {
				continue next
			}
		}
		s := totals[t.row]
		if s == nil {
			s = &summary{}
			totals[t.row] = s
		}
		if t.goCache {
			s.goCount++
		} else {
			s.swift++
		}
		if w.now-t.latest < 72*3600 {
			s.recent++
		}
		s.bytes += t.bytes
	}
	for a, s := range totals {
		if s.bytes > a.Private {
			continue
		}
		var kinds []string
		if s.goCount > 0 {
			kinds = append(kinds, fmt.Sprintf("Go 构建缓存 %d 处", s.goCount))
		}
		if s.swift > 0 {
			kinds = append(kinds, fmt.Sprintf("Swift / Clang 模块缓存 %d 处", s.swift))
		}
		a.labNote = fmt.Sprintf("已核实%s，共 %.2f MiB。其中 %d 处最近 72 小时有活动。重新编译需要时间，尚未确认任务已完成，未计入可清理量。", strings.Join(kinds, "、"), float64(s.bytes)/(1<<20), s.recent)
	}
}
