package forage

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"syscall"
	"time"

	"dustkeeper/internal/strictjson"
)

// Require a fresh scan after changes to eligibility rules.
const currentMenuPolicy = 1

// MenuMaxAge is how long a scan result may be eaten from.
const MenuMaxAge = 24 * time.Hour

// Scan looks for food and saves the menu.
func Scan(env *Env, perPathBudget time.Duration) (*Menu, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	ledger, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	env.choices.rememberRestores(ledger)
	st, err := loadState(env)
	if err != nil {
		return nil, err
	}
	menu := inspectMenu(env, ledger, perPathBudget)
	if err := writeJSON(env.menuPath(), menu); err != nil {
		return nil, err
	}
	st.LastSnapshotID = menu.SnapshotID
	st.LastScanAt = menu.ScannedAt
	if len(menu.Candidates) == 0 {
		st.LastEmptyScanAt = menu.ScannedAt
	}
	if err := saveState(env, st); err != nil {
		return nil, err
	}
	return menu, nil
}

// Preview honours protections, restored files and keeper choices without
// locks, reconciliation, menu publication or automatic cleanup. Its IDs are
// not usable by Eat: only a published snapshot can authorise a move.
func Preview(env *Env, budget time.Duration) (*Menu, error) {
	if budget <= 0 {
		return nil, errors.New("预览时间需要大于零")
	}
	e := *env
	if err := e.refreshProtection(); err != nil {
		return nil, err
	}
	ledger, _, err := e.reviewLedger(errors.New("存在未完成的暂存操作，暂缓预览"))
	if err != nil {
		return nil, err
	}
	m := inspectMenu(&e, ledger, budget)
	m.SnapshotID = ""
	return m, nil
}

func inspectMenu(env *Env, ledger *Ledger, perPathBudget time.Duration) *Menu {
	var previous *Space
	if prior, err := LoadMenu(env); err == nil {
		previous = prior.Space
	}
	start := time.Now()
	f := &finder{env: env, now: env.Now(), budget: perPathBudget, mcache: map[string]Measure{}}
	issues, changed, err := reviewInventory(env, ledger)
	if err != nil {
		f.note("暂存文件核对失败：%s", err)
	} else if len(issues) > 0 {
		f.note("暂存文件与账本有 %d 项差异，可运行 audit 查看", len(issues))
	}
	if changed > 0 {
		f.note("%d 个暂存路径的磁盘设备号已变化，其余指纹已核对。可手动恢复，删除仍受限制。", changed)
	}
	rules := []func(){
		f.ruleSnacks, f.ruleToolCaches, f.ruleCatalog, f.ruleDuplicates, f.ruleDeps,
	}
	var wg sync.WaitGroup
	sem := make(chan struct{}, 4)
	for _, r := range rules {
		wg.Add(1)
		go func(r func()) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			r()
		}(r)
	}
	wg.Wait()

	menu := &Menu{
		SnapshotID:       newID(),
		PolicyVersion:    currentMenuPolicy,
		SnackDigestHours: env.Config.SnackDigestHours,
		MealDigestDays:   env.Config.MealDigestDays,
		ScannedAt:        env.Now(),
		Home:             env.Home,
		DurationMs:       time.Since(start).Milliseconds(),
		Candidates:       resolveOverlaps(f.found, f.duplicateReserved...),
		Notes:            dedupeStrings(f.notes),
	}
	for i := range menu.Candidates {
		c := &menu.Candidates[i]
		c.ID = candidateID(menu.SnapshotID, *c)
	}
	menu.Space = f.space(menu.ScannedAt, previous)
	return menu
}

// Prioritize verified duplicates and reserve their originals. Break other
// overlaps by tier (snack, meal, maybe), then prefer the larger candidate.
func resolveOverlaps(in []Candidate, reserved ...string) []Candidate {
	sort.SliceStable(in, func(i, j int) bool {
		// Keep the full-content and retained-file checks even when another
		// rule (e.g. installers) matches a larger enclosing candidate.
		if (in[i].Kind == KindDuplicate) != (in[j].Kind == KindDuplicate) {
			return in[i].Kind == KindDuplicate
		}
		if in[i].Tier.rank() != in[j].Tier.rank() {
			return in[i].Tier.rank() < in[j].Tier.rank()
		}
		if in[i].Bytes != in[j].Bytes {
			return in[i].Bytes > in[j].Bytes
		}
		if in[i].Kind != in[j].Kind {
			return in[i].Kind < in[j].Kind
		}
		return in[i].Paths[0] < in[j].Paths[0]
	})
	out := []Candidate{}
	taken := reserved
	// A retained original must also survive overlapping rules, e.g. two
	// duplicate installers that would otherwise both be offered for eating.
	for _, c := range in {
		if c.KeepPath != "" {
			taken = append(taken, c.KeepPath)
		}
	}
	for _, c := range in {
		clash := false
		for _, p := range c.Paths {
			for _, q := range taken {
				if overlaps(p, q) {
					clash = true
					break
				}
			}
			if clash {
				break
			}
		}
		if clash {
			continue
		}
		taken = append(taken, c.Paths...)
		out = append(out, c)
	}
	return out
}

func dedupeStrings(in []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range in {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	sort.Strings(out)
	return out
}

func candidateID(snapshot string, c Candidate) string {
	c.ID = ""
	b, _ := json.Marshal(c)
	return fmt.Sprintf("%x", sha256.Sum256(append([]byte(snapshot), b...)))[:24]
}

func (m *Menu) fresh(env *Env) bool {
	age := env.Now().Sub(m.ScannedAt)
	return age >= 0 && age <= MenuMaxAge && m.SnackDigestHours == env.Config.SnackDigestHours && m.MealDigestDays == env.Config.MealDigestDays
}

// LoadMenu reads the last scan. Older menus have no snapshot and need one
// rescan. Existing stomach entries are independent of the menu version.
func LoadMenu(env *Env) (*Menu, error) {
	var m Menu
	if err := readJSON(env.menuPath(), &m); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, errors.New("还没有找过食物，先运行 scan")
		}
		return nil, err
	}
	state, err := loadState(env)
	if err != nil {
		return nil, err
	}
	if m.PolicyVersion != currentMenuPolicy || m.SnapshotID == "" || m.Home != env.Home || m.SnapshotID != state.LastSnapshotID || !m.ScannedAt.Equal(state.LastScanAt) {
		return nil, errors.New("需要重新找一次食物（scan）")
	}
	for _, c := range m.Candidates {
		if c.ID != candidateID(m.SnapshotID, c) || len(c.Paths) == 0 || len(c.Paths) != len(c.Prints) ||
			c.Kind == KindDuplicate && !validDuplicateGroup(c) {
			return nil, errors.New("菜单内容已变化，请重新找一次食物")
		}
	}
	return &m, nil
}

// ---------------------------------------------------------------- files

func writeJSON(path string, v any) error {
	dir := filepath.Dir(path)
	if !plainPath(dir, true) {
		return errors.New("数据目录不安全")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.tmp%d", path, os.Getpid())
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	_, err = f.Write(b)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(tmp, path); err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

func readJSON(path string, v any) error {
	if !plainPath(path, true) {
		return errors.New("数据路径不安全")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

// Observation records can withhold permission or carry a clock. Only an
// absent record is a fresh start. Never expose a partially decoded value.
// Legacy clocks forbid group/other writes (0022), private holds forbid
// all group/other access (0077). For holds, pin identity through validation.
func readObservation[T any](path string, limit int, forbidden os.FileMode, invalid error, validate func(T) bool) (T, bool, error) {
	var zero, value T
	if _, err := os.Lstat(path); os.IsNotExist(err) {
		return zero, false, nil
	}
	file, fp, ok := localReviewFile(path, int64(limit))
	if !ok {
		return zero, false, invalid
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Mode().Perm()&forbidden != 0 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return zero, false, invalid
	}
	raw, err := io.ReadAll(io.LimitReader(file, int64(limit)+1))
	opts := strictjson.Defaults()
	opts.MaxBytes = max(opts.MaxBytes, limit)
	if err != nil || validate == nil && !unchangedLocal(fp) || strictjson.Unmarshal(raw, &value, opts) != nil {
		return zero, false, invalid
	}
	if validate != nil && (!validate(value) || !unchangedLocal(fp)) {
		return zero, false, invalid
	}
	return value, true, nil
}

// A finite observation can update only its private history. It never
// advances an automatic-cleanup grant. A heartbeat can revisit a cohort
// started by the user, but cannot create or extend it.
const observationWindow = 30 * archiveDay

type observationMode uint8

const (
	observeOnce observationMode = iota
	observeHeartbeat
	observePreview
	observeStop
)

type observationPass struct {
	*Env
	now, started, deadline time.Time
	scope                  string
	active, continuous     bool
	ledger                 *Ledger
}

type observationRecord[R any] interface {
	valid() bool
	window(time.Time) (string, time.Time, time.Time, *R)
}

type observationTool[R any, H observationRecord[R]] struct {
	path    func(*Env) string
	invalid error
	off     H
	stopped func(time.Time) *R
	read    func(*Env) (H, error)
	sample  func(H, *observationPass) (H, error)
	web     bool
}

func (tool observationTool[R, H]) run(env *Env, budget time.Duration, mode observationMode) (*R, error) {
	e := *env
	path := tool.path(&e)
	periodic := mode == observeHeartbeat
	if periodic {
		if _, err := os.Lstat(path); os.IsNotExist(err) || budget <= 0 {
			return nil, nil
		}
	}
	if _, real := e.Sys.(realSystem); real && e.compilerBase() == "" {
		if periodic && tool.web {
			return nil, nil
		}
		return nil, errors.New("仅支持当前用户的默认暂存目录")
	}
	if mode == observePreview {
		if err := e.refreshProtection(); err != nil {
			return nil, err
		}
	} else {
		unlock, err := e.lock()
		if err != nil {
			return nil, err
		}
		defer unlock()
	}
	now := e.Now()
	if mode == observeStop {
		if err := stopObservation(path, tool.off, tool.invalid); err != nil {
			return nil, err
		}
		return tool.stopped(now), nil
	}
	permitted := func() bool { return !tool.web || e.Config.webConsent() == "" && e.Config.profileConsent() == "" }
	if !permitted() || tool.web && (env.Config.webConsent() != "" || env.Config.profileConsent() != "") {
		if periodic {
			return nil, nil
		}
		return nil, errors.New("请先关闭网页和分区脚本缓存的自动清理")
	}
	if budget <= 0 || !webObservationTime(now) {
		return nil, errCareChanged
	}
	p := observationPass{Env: &e, now: now, started: now, deadline: time.Now().Add(budget)}
	guard := e.changeGuard([]string{path, e.configPath(), e.preferencesPath(), e.ledgerPath()}, p.deadline, permitted)
	old, err := tool.read(&e)
	if err != nil {
		return nil, err
	}
	key, started, checked, prior := old.window(now)
	if now.Before(checked) {
		return nil, tool.invalid
	}
	p.scope = e.observationScope(tool.web)
	p.active = prior != nil && now.Before(started.Add(observationWindow))
	if !p.active && periodic {
		if prior != nil && tool.web {
			return nil, stopObservation(path, tool.off, tool.invalid)
		}
		return nil, nil
	}
	if p.active {
		p.started = started
		same := e.matchesObservation(key, p.scope)
		if same && now.Sub(checked) < webPeriod {
			if periodic && tool.web {
				return nil, nil
			}
			return prior, nil
		}
		p.continuous = same && now.Sub(checked) <= webMaxGap
	}
	before := e
	p.ledger, err = loadLedger(&e)
	if err != nil {
		return nil, err
	}
	if tool.web && !careReady(p.ledger) {
		return nil, errCareChanged
	}
	e.choices.rememberRestores(p.ledger)
	next, err := tool.sample(old, &p)
	if err != nil {
		return nil, err
	}
	if guard() != nil || p.scope != e.observationScope(tool.web) || !before.reviewUnchanged(p.ledger) {
		return nil, errCareChanged
	}
	if at := e.Now(); at.Before(now) || !at.Before(p.started.Add(observationWindow)) {
		return nil, errCareChanged
	}
	if !next.valid() {
		return nil, tool.invalid
	}
	if mode != observePreview {
		if err := writeJSON(path, next); err != nil {
			return nil, err
		}
	}
	_, _, _, result := next.window(now)
	return result, nil
}

func stopObservation(path string, off any, invalid error) error {
	if st, err := os.Lstat(path); err == nil {
		if !st.Mode().IsRegular() || st.Sys().(*syscall.Stat_t).Nlink != 1 || st.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
			return invalid
		}
	} else if !os.IsNotExist(err) {
		return invalid
	}
	return writeJSON(path, off)
}

// A finite observation and automatic maintenance share day arithmetic
// only. Each has its own scope, file, limits and revocable authorization.
func (v webVisit) advance(now time.Time, continuous bool) webVisit {
	n := now.UnixNano()
	if !continuous || v.Checks == 0 || v.Last > n {
		return webVisit{n, n, 1}
	}
	if n-v.Last >= int64(archiveDay) {
		v.Checks++
		v.Last = n
	}
	return v
}
func (v webVisit) within(first int64, checked time.Time, maxChecks int) bool {
	if v.Checks < 1 || v.Checks > maxChecks || v.First < first || v.Last < v.First || v.Last > checked.UnixNano() || checked.UnixNano()-v.Last >= int64(archiveDay) {
		return false
	}
	span, steps := time.Duration(v.Last-v.First), time.Duration(v.Checks-1)
	// Divide the upper bound to avoid overflowing a long-running clock.
	return span >= steps*archiveDay && (steps == 0 && span == 0 || steps > 0 && span/(webMaxGap+archiveDay) < steps)
}

// Automatic observers keep only clock keys. Old settings, a time reversal
// or an excessive gap reset the history. Invalid current data blocks the pass.
type trackingReceipt interface {
	observations() (time.Time, int)
}
type trackingHistory[R trackingReceipt, C any] struct {
	Scope string       `json:"scope"`
	Last  R            `json:"last"`
	Seen  map[string]C `json:"seen"`
}

// A recurring task owns one mutation lock, one verified grant and one
// observation window. An on-demand pass can consume mature observations
// only. Its history is never republished and an empty history does no I/O
// on the stomach ledger.
type historyPass[R trackingReceipt, C any] struct {
	old, next     trackingHistory[R, C]
	now, deadline time.Time
	before        Env
	ledger        *Ledger
}

type maintenancePolicy struct {
	interval time.Duration
	active   func() bool
	pending  error
}

func maintain[R trackingReceipt, C any](e *Env, budget time.Duration, policy maintenancePolicy, read func() (trackingHistory[R, C], error), run func(*historyPass[R, C]) (*R, error)) (*R, error) {
	unlock, err := e.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if !policy.active() {
		return nil, nil
	}
	old, err := read()
	if err != nil {
		return nil, err
	}
	now := e.Now()
	checked, _ := old.Last.observations()
	if policy.interval > 0 && !checked.IsZero() && now.Sub(checked) < policy.interval {
		return nil, nil
	}
	p := historyPass[R, C]{old: old, now: now}
	if policy.interval > 0 || len(old.Seen) > 0 {
		p.ledger, p.before, err = e.reviewLedger(policy.pending)
		if err != nil {
			return nil, policy.pending
		}
	}
	p.next = trackingHistory[R, C]{Scope: old.Scope, Seen: map[string]C{}}
	p.deadline = time.Now().Add(budget)
	return run(&p)
}

func (fresh trackingHistory[R, C]) resume(path string, now time.Time, gap time.Duration, entries int, private bool, invalid error, valid func(C, time.Time) bool) (trackingHistory[R, C], error) {
	limit, forbidden := 1<<20, os.FileMode(0022)
	if private {
		limit, forbidden = 16<<20, 0077
	}
	h, found, err := readObservation[trackingHistory[R, C]](path, limit, forbidden, invalid, nil)
	if !found {
		return fresh, err
	}
	checked, count := h.Last.observations()
	if checked.IsZero() || h.Seen == nil || len(h.Seen) != count || count > entries || h.Scope == "" {
		return fresh, invalid
	}
	if h.Scope != fresh.Scope || now.Before(checked) || now.Sub(checked) > gap {
		return fresh, nil
	}
	for key, clock := range h.Seen {
		if !webObservationDigest(key) || !valid(clock, checked) {
			return fresh, invalid
		}
	}
	return h, nil
}
func validWatchTime(stamp, checked time.Time) bool { return !stamp.IsZero() && !stamp.After(checked) }

func appendLog(env *Env, event string, fields map[string]any) {
	if fields == nil {
		fields = map[string]any{}
	}
	if env.operationID != "" {
		fields["operation_id"] = env.operationID
		auto, _ := fields["automatic"].(bool)
		switch {
		case auto || event == "archive_cache" || event == "renew_compiler":
			fields["origin"] = "automatic"
		case os.Getenv("DUSTKEEPER_INTERFACE") == "desktop":
			fields["origin"] = "desktop"
		default:
			fields["origin"] = "cli"
		}
	}
	fields["event"] = event
	fields["at"] = env.Now().Format(time.RFC3339)
	b, err := json.Marshal(fields)
	if err != nil {
		return
	}
	_ = os.MkdirAll(env.DataDir, 0o700)
	fh, err := os.OpenFile(env.logPath(), syscall.O_NOFOLLOW|syscall.O_NONBLOCK|os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer fh.Close()
	var st syscall.Stat_t
	if syscall.Fstat(int(fh.Fd()), &st) != nil || st.Mode&syscall.S_IFMT != syscall.S_IFREG || st.Nlink != 1 || int(st.Uid) != os.Getuid() {
		return
	}
	_, _ = fh.Write(append(b, '\n'))
}

// Kernel locks survive a long scan and are released immediately on exit,
// including a crash. Never unlink a live lock inode.
func (e *Env) lock() (func(), error) {
	e.DataDir = e.homePath(e.DataDir)
	if !plainPath(e.DataDir, true) || !plainPath(e.stomachDir(), true) {
		return nil, errors.New("数据目录经过符号链接")
	}
	if err := os.MkdirAll(e.DataDir, 0700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(e.lockPath(), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	unlock := func() { _ = f.Close() }
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		unlock()
		return nil, errors.New("鲸鱼娘正在忙，稍后再试")
	}
	if err := e.refreshProtection(); err != nil {
		unlock()
		return nil, err
	}
	e.operationID = rand.Text()
	return func() { e.operationID = ""; unlock() }, nil
}
