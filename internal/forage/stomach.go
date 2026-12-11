package forage

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Entry states.
const (
	StateInStomach = "in_stomach"
	StateDigested  = "digested"
	StateSpat      = "spat"
)

// Bite is one path that was eaten.
type Bite struct {
	Orig   string `json:"orig"`
	Stored string `json:"stored"`
	Bytes  int64  `json:"bytes"`
	Gone   bool   `json:"gone,omitempty"` // digested or put back
}

// Entry is one candidate that was eaten.
type Entry struct {
	ID          string    `json:"id"`
	CandidateID string    `json:"candidate_id"`
	Title       string    `json:"title"`
	Reason      string    `json:"reason"`
	Tier        Tier      `json:"tier"`
	Kind        string    `json:"kind"`
	EatenAt     time.Time `json:"eaten_at"`
	DigestAt    time.Time `json:"digest_at"`
	Bytes       int64     `json:"bytes"`
	Bites       []Bite    `json:"bites"`
	State       string    `json:"state"`
	Note        string    `json:"note,omitempty"`
}

// Ledger is the stomach's record, ~/.dustkeeper-pet/stomach/ledger.json.
type Ledger struct {
	Entries []Entry `json:"entries"`
}

func loadLedger(env *Env) (*Ledger, error) {
	var l Ledger
	err := readJSON(env.ledgerPath(), &l)
	if errors.Is(err, os.ErrNotExist) {
		return &l, nil
	}
	return &l, err
}

func saveLedger(env *Env, l *Ledger) error { return writeJSON(env.ledgerPath(), l) }

func newID() string {
	b := make([]byte, 5)
	_, _ = rand.Read(b)
	return time.Now().Format("20060102-150405-") + hex.EncodeToString(b)
}

// Skip is a candidate (or part of one) that was not eaten, and why.
type Skip struct {
	ID    string `json:"id"`
	Title string `json:"title"`
	Path  string `json:"path,omitempty"`
	Why   string `json:"why"`
}

// EatResult says what happened.
type EatResult struct {
	Eaten    []Entry `json:"eaten"`
	Skipped  []Skip  `json:"skipped"`
	Bytes    int64   `json:"bytes"`
	Fullness int     `json:"fullness"`
}

// Eat moves the chosen candidates of the last scan into the stomach. With
// snacks=true it eats every snack and nothing else. Nothing is deleted here.
func Eat(env *Env, ids []string, snacks bool) (*EatResult, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	menu, err := LoadMenu(env)
	if err != nil {
		return nil, err
	}
	now := env.Now()
	if now.Sub(menu.ScannedAt) > MenuMaxAge {
		return nil, errors.New("菜单是一天前的了，先重新找一次食物（scan）")
	}
	if menu.Home != env.Home {
		return nil, errors.New("菜单不是这个用户目录的")
	}
	want := map[string]bool{}
	for _, id := range ids {
		want[id] = true
	}
	var chosen []Candidate
	for _, c := range menu.Candidates {
		if (snacks && c.Tier == TierSnack) || want[c.ID] {
			chosen = append(chosen, c)
			delete(want, c.ID)
		}
	}
	res := &EatResult{}
	for id := range want {
		res.Skipped = append(res.Skipped, Skip{ID: id, Why: "菜单里没有这一项（可能已经吃过了）"})
	}
	ledger, err := loadLedger(env)
	if err != nil {
		return nil, err
	}
	eatenIDs := map[string]bool{}
	for _, c := range chosen {
		entry, skips := eatOne(env, c, now, menu.ScannedAt)
		res.Skipped = append(res.Skipped, skips...)
		if entry == nil {
			continue
		}
		ledger.Entries = append(ledger.Entries, *entry)
		if err := saveLedger(env, ledger); err != nil {
			return res, fmt.Errorf("记账失败（东西已在胃里：%s）: %w", filepath.Join(env.stomachDir(), entry.ID), err)
		}
		res.Eaten = append(res.Eaten, *entry)
		res.Bytes += entry.Bytes
		eatenIDs[c.ID] = true
		appendLog(env, "eat", map[string]any{"entry": entry.ID, "title": entry.Title, "bytes": entry.Bytes, "paths": len(entry.Bites)})
	}
	st, _ := loadState(env)
	if len(res.Eaten) > 0 {
		st.feed(now, res.Bytes, len(res.Eaten))
		_ = saveState(env, st)
		var left []Candidate
		for _, c := range menu.Candidates {
			if !eatenIDs[c.ID] {
				left = append(left, c)
			}
		}
		menu.Candidates = left
		_ = writeJSON(env.menuPath(), menu)
	}
	res.Fullness = int(st.fullnessAt(now) + 0.5)
	return res, nil
}

func eatOne(env *Env, c Candidate, now, scannedAt time.Time) (*Entry, []Skip) {
	var skips []Skip
	prints := map[string]Fingerprint{}
	for _, fp := range c.Prints {
		prints[fp.Path] = fp
	}
	digest := now.Add(time.Duration(env.Config.MealDigestDays) * 24 * time.Hour)
	if c.Tier == TierSnack {
		digest = now.Add(time.Duration(env.Config.SnackDigestHours) * time.Hour)
	}
	e := &Entry{ID: newID(), CandidateID: c.ID, Title: c.Title, Reason: c.Reason, Tier: c.Tier, Kind: c.Kind,
		EatenAt: now, DigestAt: digest, State: StateInStomach}
	dir := filepath.Join(env.stomachDir(), e.ID)
	for i, p := range c.Paths {
		if why := checkStillFood(env, p, prints[p], c, now, scannedAt); why != "" {
			skips = append(skips, Skip{ID: c.ID, Title: c.Title, Path: p, Why: why})
			continue
		}
		if err := os.MkdirAll(dir, 0o700); err != nil {
			skips = append(skips, Skip{ID: c.ID, Title: c.Title, Path: p, Why: "胃打不开: " + err.Error()})
			break
		}
		m := measure(p, time.Now().Add(5*time.Second), nil)
		dst := filepath.Join(dir, fmt.Sprintf("%03d-%s", i, filepath.Base(p)))
		if err := os.Rename(p, dst); err != nil {
			why := "挪不动: " + err.Error()
			if errors.Is(err, os.ErrPermission) {
				why = "没有权限挪动它"
			} else if strings.Contains(err.Error(), "cross-device") {
				why = "不在同一块磁盘上，没法放进胃里"
			}
			skips = append(skips, Skip{ID: c.ID, Title: c.Title, Path: p, Why: why})
			continue
		}
		bytes := m.Bytes
		if !m.Complete && len(c.Paths) == 1 && c.Bytes > bytes {
			bytes = c.Bytes
		}
		e.Bites = append(e.Bites, Bite{Orig: p, Stored: dst, Bytes: bytes})
		e.Bytes += bytes
	}
	if len(e.Bites) == 0 {
		os.Remove(dir)
		return nil, skips
	}
	if e.Bytes == 0 {
		e.Bytes = c.Bytes
	}
	if len(e.Bites) < len(c.Paths) {
		e.Note = fmt.Sprintf("只吃了 %d/%d 个", len(e.Bites), len(c.Paths))
	}
	return e, skips
}

// checkStillFood re-checks, right before eating, that p is still what the
// scan saw. It returns why not, or "".
func checkStillFood(env *Env, p string, fp Fingerprint, c Candidate, now, scannedAt time.Time) string {
	if !env.insideHome(p) || env.isProtected(p) {
		return "在受保护的位置"
	}
	if strings.HasPrefix(p, env.DataDir+string(filepath.Separator)) || p == env.DataDir {
		return "是鲸鱼娘自己的东西"
	}
	cur, err := os.Lstat(p)
	if err != nil {
		return "已经不在了"
	}
	if cur.Mode()&os.ModeSymlink != 0 {
		return "是一个链接"
	}
	if fp.Path == "" {
		return "扫描时没有记下它的样子"
	}
	if cur.IsDir() != fp.IsDir || !cur.ModTime().Equal(fp.ModTime) || (!cur.IsDir() && cur.Size() != fp.Size) {
		return "扫描之后被改动过，重新找一次再吃"
	}
	m := measure(p, time.Now().Add(10*time.Second), nil)
	if m.Newest.After(scannedAt) {
		return "扫描之后里面有新改动，重新找一次再吃"
	}
	if c.Tier == TierSnack && now.Sub(m.Newest) < activeWindow {
		return "正在被使用"
	}
	return ""
}

// Spit puts an entry back where it came from. Nothing is overwritten.
func Spit(env *Env, entryID string) (*Entry, []Skip, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, nil, err
	}
	defer unlock()
	l, err := loadLedger(env)
	if err != nil {
		return nil, nil, err
	}
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.ID != entryID {
			continue
		}
		if e.State != StateInStomach {
			return nil, nil, fmt.Errorf("这一项已经%s，吐不出来了", map[string]string{StateDigested: "消化掉", StateSpat: "吐出来过"}[e.State])
		}
		var skips []Skip
		left := 0
		for j := range e.Bites {
			b := &e.Bites[j]
			if b.Gone {
				continue
			}
			if _, err := os.Lstat(b.Orig); err == nil {
				skips = append(skips, Skip{ID: e.ID, Title: e.Title, Path: b.Orig, Why: "原来的位置已经有同名的东西，不覆盖"})
				left++
				continue
			}
			if err := os.MkdirAll(filepath.Dir(b.Orig), 0o755); err != nil {
				skips = append(skips, Skip{ID: e.ID, Title: e.Title, Path: b.Orig, Why: err.Error()})
				left++
				continue
			}
			if err := os.Rename(b.Stored, b.Orig); err != nil {
				skips = append(skips, Skip{ID: e.ID, Title: e.Title, Path: b.Orig, Why: err.Error()})
				left++
				continue
			}
			b.Gone = true
		}
		if left == 0 {
			e.State = StateSpat
			os.Remove(filepath.Join(env.stomachDir(), e.ID))
		}
		if err := saveLedger(env, l); err != nil {
			return e, skips, err
		}
		appendLog(env, "spit", map[string]any{"entry": e.ID, "title": e.Title, "left": left})
		return e, skips, nil
	}
	return nil, nil, errors.New("胃里没有这一项")
}

// DigestResult says what was deleted for good.
type DigestResult struct {
	Digested []Entry `json:"digested"`
	Bytes    int64   `json:"bytes"`
	Errors   []Skip  `json:"errors"`
}

// Digest deletes, for good, entries whose time has come. With ids it digests
// exactly those entries now, whatever their time.
func Digest(env *Env, ids []string) (*DigestResult, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	l, err := loadLedger(env)
	if err != nil {
		return nil, err
	}
	want := map[string]bool{}
	for _, id := range ids {
		want[id] = true
	}
	now := env.Now()
	res := &DigestResult{}
	stomach := env.stomachDir() + string(filepath.Separator)
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.State != StateInStomach {
			continue
		}
		if len(ids) > 0 && !want[e.ID] || len(ids) == 0 && now.Before(e.DigestAt) {
			continue
		}
		ok := true
		for j := range e.Bites {
			b := &e.Bites[j]
			if b.Gone {
				continue
			}
			if !strings.HasPrefix(b.Stored, stomach) {
				res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Path: b.Stored, Why: "不在胃里，拒绝删除"})
				ok = false
				continue
			}
			if err := removeAllForce(b.Stored); err != nil {
				res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Path: b.Stored, Why: err.Error()})
				ok = false
				continue
			}
			b.Gone = true
		}
		if ok {
			e.State = StateDigested
			os.Remove(filepath.Join(env.stomachDir(), e.ID))
			res.Digested = append(res.Digested, *e)
			res.Bytes += e.Bytes
			appendLog(env, "digest", map[string]any{"entry": e.ID, "title": e.Title, "bytes": e.Bytes})
		}
	}
	if err := saveLedger(env, l); err != nil {
		return res, err
	}
	return res, nil
}

// removeAllForce is os.RemoveAll that also handles read-only folders (Go's
// module cache, some npm packages).
func removeAllForce(p string) error {
	if err := os.RemoveAll(p); err == nil {
		return nil
	}
	_ = filepath.WalkDir(p, func(q string, d fs.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			_ = os.Chmod(q, 0o700)
		}
		return nil
	})
	return os.RemoveAll(p)
}

// InStomach lists what is waiting to be digested.
func InStomach(env *Env) ([]Entry, error) {
	l, err := loadLedger(env)
	if err != nil {
		return nil, err
	}
	var out []Entry
	for _, e := range l.Entries {
		if e.State == StateInStomach {
			out = append(out, e)
		}
	}
	return out, nil
}

// Standard folders that are never eaten whole, even when fed by hand.
var neverFeedWhole = []string{"Desktop", "Downloads", "Documents", "Movies", "Music", "Pictures", "Library", "Applications", "Public", "WorkBuddy", "IdeaProjects"}

// Feed eats paths the user handed over directly (dragged onto the pet).
// They go into the stomach like a confirmed meal and can be spat out.
func Feed(env *Env, paths []string) (*EatResult, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	now := env.Now()
	ledger, err := loadLedger(env)
	if err != nil {
		return nil, err
	}
	res := &EatResult{}
	for _, raw := range paths {
		p, err := filepath.Abs(raw)
		if err != nil {
			res.Skipped = append(res.Skipped, Skip{Title: raw, Path: raw, Why: err.Error()})
			continue
		}
		p = filepath.Clean(p)
		title := filepath.Base(p)
		if why := feedable(env, p); why != "" {
			res.Skipped = append(res.Skipped, Skip{Title: title, Path: p, Why: why})
			continue
		}
		m := measure(p, time.Now().Add(15*time.Second), nil)
		fp, _ := fingerprint(p)
		c := Candidate{ID: "fed", Tier: TierMeal, Kind: "fed", Title: title, Reason: "你亲手喂的",
			Paths: []string{p}, Bytes: m.Bytes, Exact: m.Complete, Newest: m.Newest, Prints: []Fingerprint{fp}}
		entry, skips := eatOne(env, c, now, now.Add(time.Hour))
		res.Skipped = append(res.Skipped, skips...)
		if entry == nil {
			continue
		}
		ledger.Entries = append(ledger.Entries, *entry)
		if err := saveLedger(env, ledger); err != nil {
			return res, fmt.Errorf("记账失败（东西已在胃里：%s）: %w", filepath.Join(env.stomachDir(), entry.ID), err)
		}
		res.Eaten = append(res.Eaten, *entry)
		res.Bytes += entry.Bytes
		appendLog(env, "feed", map[string]any{"entry": entry.ID, "title": entry.Title, "bytes": entry.Bytes})
	}
	st, _ := loadState(env)
	if len(res.Eaten) > 0 {
		st.feed(now, res.Bytes, len(res.Eaten))
		_ = saveState(env, st)
	}
	res.Fullness = int(st.fullnessAt(now) + 0.5)
	return res, nil
}

func feedable(env *Env, p string) string {
	if !env.insideHome(p) {
		return "只吃你用户目录里的东西"
	}
	if p == env.DataDir || strings.HasPrefix(p, env.DataDir+string(filepath.Separator)) {
		return "这是鲸鱼娘自己的东西"
	}
	if env.isProtected(p) {
		return "这里受保护，不能吃"
	}
	for _, n := range neverFeedWhole {
		if p == env.rel(n) {
			return "整个「" + n + "」文件夹太大一口了，挑里面的东西喂我吧"
		}
	}
	if filepath.Dir(p) == env.Home && !strings.HasPrefix(filepath.Base(p), ".") {
		if fi, err := os.Lstat(p); err == nil && fi.IsDir() {
			// top-level folders in home are usually someone's whole world
			if m := measure(p, time.Now().Add(3*time.Second), nil); m.Bytes > 5*gb || !m.Complete {
				return "这个文件夹太大了，挑里面的东西喂我吧"
			}
		}
	}
	if _, err := os.Lstat(p); err != nil {
		return "找不到它"
	}
	return ""
}
