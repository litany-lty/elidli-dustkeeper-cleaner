package forage

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"

	"dustkeeper/internal/assess"
)

// LegacyDevReport is a point-in-time inventory. It has no menu, selector,
// staging or release semantics. Bytes are allocated, not exclusive, bytes.
type LegacyDevReport struct {
	ScannedAt  time.Time       `json:"scanned_at"`
	DurationMs int64           `json:"duration_ms"`
	Items      []LegacyDevItem `json:"items"`
	Groups     int             `json:"groups"`
	Bytes      int64           `json:"bytes"`
	Skipped    int             `json:"skipped"`
	Notes      []string        `json:"notes"`
	Partial    bool            `json:"partial"`
	ReadOnly   bool            `json:"read_only"`
}

type LegacyDevItem struct {
	Kind        string    `json:"kind"`
	Project     string    `json:"project"`
	Group       string    `json:"group"`
	Path        string    `json:"path"`
	Files       int       `json:"files"`
	Bytes       int64     `json:"bytes"`
	IdleDays    int       `json:"idle_days"`
	Latest      time.Time `json:"latest"`
	Reason      string    `json:"reason"`
	Evidence    []string  `json:"evidence"`
	Fingerprint string    `json:"fingerprint"`
}

const (
	legacyQuiet   = 30 * 24 * time.Hour
	legacyRecent  = "近 30 天有活动或时间异常"
	legacyUnsafe  = "链接、受保护或已恢复的项目，或无法核实本机文件身份"
	legacyBusy    = "存在可见占用或无法确认占用状态"
	legacyChanged = "复核期间文件或参照版本发生变化"
	legacyLimit   = "到达时间或读取上限，未完成的项目不计入"
)

type legacyAnchor struct {
	proofs     []Fingerprint
	runtimeDir string
	hold       string
}

type legacyReview struct {
	anchors   map[string]*legacyAnchor
	e         *Env
	out       *LegacyDevReport
	deadline  time.Time
	device    uint64
	deny      []string
	reserved  map[fileKey]bool
	skips     map[string]int
	handles   map[string]bool
	handleOK  bool
	checks    map[string][]Fingerprint
	remaining int
	readLeft  int64
}

// ReviewLegacyDev is a foreground, read-only query. Do not acquire a mutation
// lock, recover a transaction, create state, or publish this as a food menu.
func ReviewLegacyDev(env *Env, budget time.Duration) (*LegacyDevReport, error) {
	if env == nil || env.Now == nil || env.Sys == nil || budget <= 0 {
		return nil, errors.New("复核需要有效的环境和时间预算")
	}
	start := time.Now()
	e := *env
	if e.Home == "/" || !plainPath(e.Home, false) || !plainPath(e.DataDir, true) || !plainPath(e.stomachDir(), true) {
		return nil, errors.New("无法核实本地目录和暂存记录的位置")
	}
	home, err := os.Lstat(e.Home)
	if err != nil || !home.IsDir() || home.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || !legacyLocalVolume(e.Home) {
		return nil, errors.New("仅复核本人持有的本机目录")
	}
	if err := e.refreshProtection(); err != nil {
		return nil, err
	}
	l, before, err := e.reviewLedger(errors.New("尚有中断的暂存操作，已保留全部项目"))
	if err != nil {
		return nil, err
	}
	out := &LegacyDevReport{ScannedAt: e.Now(), Items: []LegacyDevItem{}, ReadOnly: true}
	r := &legacyReview{
		e: &e, out: out, device: filePrint(e.Home, home).Device,
		deadline: start.Add(budget), remaining: 100000, readLeft: 16 << 30,
		reserved: map[fileKey]bool{}, skips: map[string]int{}, checks: map[string][]Fingerprint{}, anchors: map[string]*legacyAnchor{},
		deny: append([]string{}, e.userAvoid...),
	}
	// A previous dismissal, restored object or retained copy wins even
	// when its containing folder has been renamed or the file replaced.
	for p := range e.choices.Paths {
		r.deny = append(r.deny, pathKey(p))
	}
	for _, set := range []map[string]Fingerprint{e.choices.restored, e.choices.keepers} {
		for p, fp := range set {
			r.deny = append(r.deny, pathKey(p))
			if fp.Inode != 0 {
				r.reserved[fileKey{fp.Device, fp.Inode}] = true
			}
		}
	}
	for _, entry := range l.Entries {
		if entry.State == StateInStomach {
			for _, b := range entry.Bites {
				if b.Orig != "" {
					r.deny = append(r.deny, pathKey(b.Orig))
				}
			}
		}
	}
	end := r.deadline
	r.deadline = end.Add(-budget / 3)
	r.runtimes()
	r.deadline = end.Add(-min(budget/8, 3*time.Second))
	r.plugins()
	r.deadline = end
	r.recheck()
	if !before.reviewUnchanged(l) {
		return nil, errors.New("保护设置或暂存记录已改变，请重新复核")
	}
	sort.Slice(out.Items, func(i, j int) bool {
		return largerFirst(out.Items[i].Bytes, out.Items[j].Bytes, out.Items[i].Path, out.Items[j].Path)
	})
	out.Groups = len(out.Items)
	for _, item := range out.Items {
		out.Bytes += item.Bytes
	}
	for why, count := range r.skips {
		out.Notes = append(out.Notes, fmt.Sprintf("%s（%d）", why, count))
	}
	sort.Strings(out.Notes)
	out.Notes = append(out.Notes, "仅供人工复核。分配字节可能包含共享数据块，不能推算实际可释放空间。只检查已识别的本地运行目录和已安装 IDE 对应的旧插件。")
	if out.Groups > 0 {
		out.Notes = append(out.Notes, "闲置天数按读取内容前最晚的可见痕迹计算。系统可能因本次读取更新访问时间，缺少打开记录不代表从未使用。")
	}
	out.DurationMs = time.Since(start).Milliseconds()
	return out, nil
}

func (r *legacyReview) skip(why string) {
	r.skips[why]++
	r.out.Skipped++
}

func (r *legacyReview) stopped() bool {
	if r.remaining < 1 || r.readLeft < 1 || !time.Now().Before(r.deadline) {
		if !r.out.Partial {
			r.skip(legacyLimit)
		}
		r.out.Partial = true
		return true
	}
	return false
}

func legacyName(name string) bool {
	return plainComponent(name) && utf8.ValidString(name) && strings.TrimSpace(name) == name &&
		!strings.ContainsRune(name, ':') && strings.IndexFunc(name, func(c rune) bool {
		return unicode.IsControl(c) || unicode.Is(unicode.Cf, c)
	}) == -1
}

// Validate each component before descending. An empty path or a missing,
// blocked, off-volume, protected or multiply linked file cannot supply proof.
func (r *legacyReview) stat(p string, whole bool) (os.FileInfo, bool) {
	if r.stopped() || !r.e.insideHome(p) || protectedBy(r.deny, p, whole) {
		return nil, false
	}
	dir := r.e.Home
	var info os.FileInfo
	for _, name := range strings.Split(p[len(dir)+1:], "/") {
		dir = filepath.Join(dir, name)
		var err error
		info, err = os.Lstat(dir)
		if err != nil || !legacyLocalStat(info) || info.Mode()&os.ModeSymlink != 0 ||
			(!info.IsDir() && (!info.Mode().IsRegular() || dir != p)) {
			return nil, false
		}
		st := info.Sys().(*syscall.Stat_t)
		if fileDevice(st.Dev) != r.device || st.Uid != uint32(os.Getuid()) ||
			r.reserved[fileKey{fileDevice(st.Dev), uint64(st.Ino)}] || info.Mode().Perm()&0400 == 0 ||
			(info.IsDir() && info.Mode().Perm()&0100 == 0) || (!info.IsDir() && st.Nlink != 1) {
			return nil, false
		}
	}
	return info, info != nil
}

func (r *legacyReview) listing(p string, maxEntries int) ([]os.DirEntry, bool) {
	info, ok := r.stat(p, false)
	if !ok || !info.IsDir() {
		return nil, false
	}
	rows, ok := apkEntries(p, min(maxEntries, r.remaining))
	if !ok {
		r.out.Partial = true
		r.skip("目录过大或无法取得完整清单")
		return nil, false
	}
	r.remaining -= len(rows)
	return rows, unchangedLocal(filePrint(p, info))
}

func (r *legacyReview) smallFile(p string, maxBytes int64) ([]byte, Fingerprint, bool) {
	info, ok := r.stat(p, true)
	if !ok || info.IsDir() || info.Size() > maxBytes {
		return nil, Fingerprint{}, false
	}
	return r.readSmall(filePrint(p, info), maxBytes)
}

func (r *legacyReview) readSmall(before Fingerprint, maxBytes int64) ([]byte, Fingerprint, bool) {
	if r.stopped() {
		return nil, Fingerprint{}, false
	}
	return reviewBytes(before.Path, maxBytes, &before)
}

// Cache a bounded visible-handle snapshot. Alternate homes and tests never
// cause an enumeration of processes or applications on the host.
func (r *legacyReview) busy(path string, dir bool) bool {
	if r.stopped() {
		return true
	}
	if _, real := r.e.Sys.(realSystem); !real {
		busy, known := r.e.Sys.Open(path, dir)
		return busy || !known
	}
	if !r.e.nativeUser() {
		return true
	}
	if r.handles == nil {
		ctx, cancel := context.WithDeadline(context.Background(), r.deadline)
		defer cancel()
		obs := assess.ProbeOpenFiles(ctx, r.e.Home, visibleHandlesUnder(r.e.Home))
		r.handles = map[string]bool{}
		r.handleOK = obs.Coverage == "visible_processes_only"
		for p := range obs.Paths {
			for q := pathKey(p); q != "/" && !r.handles[q]; q = filepath.Dir(q) {
				r.handles[q] = true
			}
		}
	}
	return !r.handleOK || r.handles[pathKey(path)]
}

type legacyActivity struct {
	latest   time.Time
	observed int
	total    int
}

// Observe before reading data or enumerating this directory. A recent access,
// write, inode change, creation or Spotlight date is independently a veto.
func (r *legacyReview) observe(path string, info os.FileInfo, a *legacyActivity) string {
	latest := mostRecent(info)
	st := info.Sys().(*syscall.Stat_t)
	if info.ModTime().Unix() <= 0 || accessTime(st).Unix() <= 0 || changeTime(st) <= 0 ||
		r.out.ScannedAt.Sub(latest) < legacyQuiet {
		return legacyRecent
	}
	if r.busy(path, info.IsDir()) {
		return legacyBusy
	}
	at, known := lastOpen(r.e, path, r.deadline)
	if r.stopped() {
		return legacyLimit
	}
	a.total++
	if known {
		if at.IsZero() || r.out.ScannedAt.Sub(at) < legacyQuiet {
			return legacyRecent
		}
		if at.After(latest) {
			latest = at
		}
		a.observed++
	}
	if latest.After(a.latest) {
		a.latest = latest
	}
	if !unchangedLocal(filePrint(path, info)) {
		return legacyChanged
	}
	return ""
}

func (r *legacyReview) add(item LegacyDevItem, a legacyActivity, proofs []Fingerprint) {
	if r.stopped() || a.total == 0 || item.Bytes <= 0 || item.Files == 0 || a.latest.IsZero() {
		return
	}
	item.Latest = a.latest
	item.IdleDays = int(r.out.ScannedAt.Sub(a.latest) / (24 * time.Hour))
	item.Evidence = append(item.Evidence, fmt.Sprintf("已检查 %d 项的访问、写入和变更时间，取得 %d 项打开记录，在可见进程中未发现占用。", a.total, a.observed))
	r.out.Items = append(r.out.Items, item)
	r.checks[item.Path] = proofs
}

func (r *legacyReview) still(proofs []Fingerprint) bool {
	for _, fp := range proofs {
		if r.stopped() {
			return false
		}
		var info os.FileInfo
		var ok bool
		if r.e.insideHome(fp.Path) {
			info, ok = r.stat(fp.Path, false)
		} else {
			info, ok = r.appInfo(fp.Path)
		}
		if !ok || !fp.matches(filePrint(fp.Path, info)) {
			return false
		}
	}
	return true
}

// Shared evidence (the three retained packages or the current plugin tree)
// needs one final verification for the entire set, not one per candidate.
func (r *legacyReview) bind(first int, proofs []Fingerprint, runtimeDir string) {
	if first >= len(r.out.Items) {
		return
	}
	anchor := &legacyAnchor{proofs: proofs, runtimeDir: runtimeDir}
	for _, item := range r.out.Items[first:] {
		r.anchors[item.Path] = anchor
	}
}

// Recheck with an independent handle snapshot. A file can be opened,
// replaced, or linked into the active IDE while other groups are inspected.
func (r *legacyReview) recheck() {
	r.handles = nil
	kept := r.out.Items[:0]
	for _, item := range r.out.Items {
		if r.stopped() {
			break
		}
		proofs := r.checks[item.Path]
		if len(proofs) == 0 || r.anchors[item.Path] == nil {
			r.skip(legacyChanged)
			continue
		}
		if r.busy(item.Path, item.Kind == "ide_plugin") {
			r.skip(legacyBusy)
			continue
		}
		if r.stopped() || !r.still(proofs) {
			r.skip(legacyChanged)
			continue
		}
		if item.Kind == "ide_plugin" && r.e.inCheckout(item.Path) {
			r.skip(legacyTracked)
			continue
		}
		kept = append(kept, item)
	}
	r.out.Items = kept[:0]
	for _, item := range kept {
		if r.stopped() {
			break
		}
		anchor := r.anchors[item.Path]
		if anchor.proofs != nil {
			if !r.still(anchor.proofs) {
				anchor.hold = legacyChanged
			} else if anchor.runtimeDir != "" && !r.untracked(anchor.runtimeDir) {
				anchor.hold = legacyTracked
			}
			anchor.proofs = nil
		}
		if anchor.hold != "" {
			r.skip(anchor.hold)
			continue
		}
		r.out.Items = append(r.out.Items, item)
	}
}
