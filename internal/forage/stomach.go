package forage

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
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
	Orig       string      `json:"orig"`
	Stored     string      `json:"stored"`
	Bytes      int64       `json:"bytes"`
	Print      Fingerprint `json:"fingerprint"`
	RestoredTo string      `json:"restored_to,omitempty"`
	PendingTo  string      `json:"pending_to,omitempty"`
	Gone       bool        `json:"gone,omitempty"` // digested or put back
}

// Entry is one candidate that was eaten.
type Entry struct {
	BatchID      string    `json:"batch_id,omitempty"`
	DigestPaused bool      `json:"digest_paused"`
	Pending      string    `json:"pending,omitempty"`
	KeepPath     string    `json:"keep_path,omitempty"`
	ContentHash  string    `json:"content_hash,omitempty"`
	ID           string    `json:"id"`
	CandidateID  string    `json:"candidate_id"`
	Title        string    `json:"title"`
	Reason       string    `json:"reason"`
	Tier         Tier      `json:"tier"`
	Kind         string    `json:"kind"`
	EatenAt      time.Time `json:"eaten_at"`
	DigestAt     time.Time `json:"digest_at"`
	Bytes        int64     `json:"bytes"`
	Bites        []Bite    `json:"bites"`
	State        string    `json:"state"`
	Note         string    `json:"note,omitempty"`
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
	if err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.ID == "" || e.ID == "." || e.ID == ".." || filepath.Base(e.ID) != e.ID || seen[e.ID] || len(e.Bites) == 0 {
			return nil, errors.New("账本条目不完整，暂停操作")
		}
		seen[e.ID] = true
		if e.State == StateInStomach && e.Pending == "" {
			// Apply the confirmation rule to older ledgers too. Never
			// unpause entries left by an interrupted or disputed move.
			if !env.stagedCache(e) {
				e.DigestPaused = true
			}
			for _, b := range e.Bites {
				if !b.Gone && b.Print.Tree == "" {
					// The old format cannot prove what moved. Retain it until
					// the owner explicitly restores or digests this entry.
					e.DigestPaused = true
					e.Note = "旧版记录缺少文件指纹，已暂停自动消化"
					e.finish(StateSpat)
					break
				}
			}
		}
	}
	return &l, nil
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
	BatchID  string  `json:"batch_id,omitempty"`
	Eaten    []Entry `json:"eaten"`
	Skipped  []Skip  `json:"skipped"`
	Bytes    int64   `json:"bytes"`
	Fullness int     `json:"fullness"`
}

// Standard folders that are never eaten whole, even when fed by hand.
var neverFeedWhole = []string{"Desktop", "Downloads", "Documents", "Movies", "Music", "Pictures", "Library", "Applications", "Public", "WorkBuddy", "IdeaProjects"}

func feedable(env *Env, p string) string {
	if !env.stageablePath(p) || !plainPath(p, false) || strings.EqualFold(filepath.Base(p), ".git") {
		return "只吃你用户目录里的东西"
	}
	if p == env.DataDir || strings.HasPrefix(p, env.DataDir+string(filepath.Separator)) {
		return "这是鲸鱼娘自己的东西"
	}
	if env.isProtected(p) {
		return "这里受保护，不能吃"
	}
	for _, n := range neverFeedWhole {
		if pathKey(p) == pathKey(env.rel(n)) {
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

// Eat resolves only the IDs in this scan, never a previous selection with
// the same paths. All checks run under the same lock as the move.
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
	if !menu.fresh(env) {
		return nil, errors.New("菜单已过期或保留时间有变化，请重新找一次食物")
	}
	if snacks && len(ids) > 0 {
		return nil, errors.New("自动吃零食和指定编号需要分开操作")
	}
	if snacks && !env.Config.AutoSnacks {
		return nil, errors.New("自动吃零食已关闭")
	}
	want := map[string]bool{}
	for _, id := range ids {
		want[id] = true
	}
	var chosen []Candidate
	for _, c := range menu.Candidates {
		if c.Kind == kindFrames {
			continue
		}
		if snacks && c.Tier == TierSnack || want[c.ID] {
			chosen = append(chosen, c)
			delete(want, c.ID)
		}
	}
	var skips []Skip
	for id := range want {
		skips = append(skips, Skip{ID: id, Why: "菜单已更新，请重新选择"})
	}
	return serve(env, menu, chosen, skips)
}

// Feed receives files directly from a drag or CLI invocation. No old menu
// selection can authorize this explicit action.
func Feed(env *Env, paths []string) (*EatResult, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	var chosen []Candidate
	var skips []Skip
	for _, raw := range paths {
		p, err := filepath.Abs(raw)
		p = env.homePath(p)
		if err != nil || raw == "" {
			skips = append(skips, Skip{Title: raw, Path: raw, Why: "无法确定文件路径"})
			continue
		}
		title := filepath.Base(p)
		if why := feedable(env, p); why != "" {
			skips = append(skips, Skip{Title: title, Path: p, Why: why})
			continue
		}
		m := measure(p, time.Now().Add(15*time.Second), nil)
		chosen = append(chosen, Candidate{ID: "fed", Tier: TierMeal, Kind: "fed", Title: title, Reason: "你亲手喂的",
			Paths: []string{p}, Bytes: m.Bytes, Exact: m.Complete, Newest: m.Newest, Prints: []Fingerprint{m.Print}})
	}
	return serve(env, nil, chosen, skips)
}

func serve(env *Env, menu *Menu, chosen []Candidate, skips []Skip) (*EatResult, error) {
	ledger, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	env.choices.rememberRestores(ledger)
	st, err := loadState(env)
	if err != nil {
		return nil, err
	}
	used := map[string]bool{}
	for _, e := range ledger.Entries {
		used[e.CandidateID] = true
	}
	now := env.Now()
	batch := newID()
	res := &EatResult{Eaten: []Entry{}, Skipped: append([]Skip{}, skips...)}
	for _, c := range chosen {
		if menu != nil && used[c.ID] {
			res.Skipped = append(res.Skipped, Skip{ID: c.ID, Title: c.Title, Why: "这一项已经吃过了"})
			continue
		}
		e, skipped, err := eatOne(env, ledger, c, now, batch)
		res.Skipped = append(res.Skipped, skipped...)
		if err != nil {
			return res, err
		}
		if e == nil {
			continue
		}
		res.BatchID = batch
		res.Eaten = append(res.Eaten, *e)
		res.Bytes += e.Bytes
		used[c.ID] = true
		event := "eat"
		if menu == nil {
			event = "feed"
		}
		appendLog(env, event, map[string]any{"entry": e.ID, "batch": batch, "title": e.Title, "bytes": e.Bytes})
	}
	if len(res.Eaten) > 0 {
		st.feed(now, res.Bytes, len(res.Eaten))
		if err := saveState(env, st); err != nil {
			return res, err
		}
		if menu != nil {
			left := menu.Candidates[:0]
			for _, c := range menu.Candidates {
				if !used[c.ID] {
					left = append(left, c)
				}
			}
			menu.Candidates = left
			if err := writeJSON(env.menuPath(), menu); err != nil {
				return res, err
			}
		}
	}
	res.Fullness = int(st.fullnessAt(now) + 0.5)
	return res, nil
}

func eatOne(env *Env, l *Ledger, c Candidate, now time.Time, batch string) (*Entry, []Skip, error) {
	var skips []Skip
	skip := func(p, why string) { skips = append(skips, Skip{ID: c.ID, Title: c.Title, Path: p, Why: why}) }
	if !c.Exact || len(c.Paths) == 0 || len(c.Paths) != len(c.Prints) {
		skip("", "未能完整盘点")
		return nil, skips, nil
	}
	if c.Kind == KindDeps {
		if why := env.projectRisk(c, now); why != "" {
			skip(c.Paths[0], why)
			return nil, skips, nil
		}
	}
	digest := now.Add(time.Duration(env.Config.MealDigestDays) * 24 * time.Hour)
	if c.Tier == TierSnack {
		digest = now.Add(time.Duration(env.Config.SnackDigestHours) * time.Hour)
	}
	e := Entry{ID: newID(), BatchID: batch, CandidateID: c.ID, Title: c.Title, Reason: c.Reason, Tier: c.Tier, Kind: c.Kind,
		EatenAt: now, DigestAt: digest, State: StateInStomach, Pending: "eat", DigestPaused: true, KeepPath: c.KeepPath, ContentHash: c.ContentHash}
	dir := filepath.Join(env.stomachDir(), e.ID)
	for i, p := range c.Paths {
		m, why := env.checkStillFood(p, c.Prints[i], c, now)
		if why != "" {
			skip(p, why)
			continue
		}
		dest := filepath.Join(dir, fmt.Sprintf("%03d-%s", i, filepath.Base(p)))
		e.Bites = append(e.Bites, Bite{Orig: p, Stored: dest, Bytes: m.Bytes, Print: m.Print})
		e.Bytes += m.Bytes
	}
	if len(e.Bites) == 0 {
		return nil, skips, nil
	}
	// Commit all intents before any source name can disappear.
	l.Entries = append(l.Entries, e)
	if err := saveLedger(env, l); err != nil {
		return nil, skips, err
	}
	if err := os.Mkdir(dir, 0700); err != nil {
		return nil, skips, err
	}
	moved := e.Bites[:0]
	e.Bytes = 0
	for _, b := range e.Bites {
		if c.Kind == KindDuplicate {
			if why := env.duplicateRisk(c, b.Orig); why != "" {
				skip(b.Orig, why)
				continue
			}
		}
		root, ok := env.stageRoot(b.Orig)
		if !ok {
			skip(b.Orig, "位置受保护或不再支持暂存")
			continue
		}
		err := moveExclusive(root, b.Orig, env.stomachDir(), b.Stored, b.Print)
		if err != nil {
			// A failed directory sync can occur after a successful rename.
			// Keep the durable intent for reconciliation in that case.
			if _, statErr := os.Lstat(b.Stored); !errors.Is(statErr, os.ErrNotExist) {
				return nil, skips, err
			}
			skip(b.Orig, "挪不动: "+err.Error())
			continue
		}
		stored, err := fingerprint(b.Stored)
		if err != nil || !b.Print.sameObject(stored) {
			return nil, skips, errors.New("暂存文件身份有变化，已保留记录供核对")
		}
		// A rename can change only the root ctime. Keep the original tree
		// signature and use the new ctime to detect later modifications.
		b.Print.ChangeNS = stored.ChangeNS
		moved = append(moved, b)
		e.Bytes += b.Bytes
	}
	e.Bites = moved
	e.Pending = ""
	e.DigestPaused = !env.stagedCache(&e)
	if c.Kind == kindFrames {
		e.Note = "保留参考视频 · " + filepath.Base(c.KeepPath)
	}
	if len(moved) < len(c.Paths) {
		e.Note = fmt.Sprintf("只吃了 %d/%d 个", len(moved), len(c.Paths))
	}
	if len(moved) == 0 {
		l.Entries = l.Entries[:len(l.Entries)-1]
		_ = os.Remove(dir)
	} else {
		l.Entries[len(l.Entries)-1] = e
	}
	if err := saveLedger(env, l); err != nil {
		return nil, skips, err
	}
	if len(moved) == 0 {
		return nil, skips, nil
	}
	return &e, skips, nil
}

func (env *Env) checkStillFood(p string, fp Fingerprint, c Candidate, now time.Time) (Measure, string) {
	if c.Kind == kindFrames {
		return env.checkFrameMove(p, fp, c)
	}
	if !env.stageablePath(p) || env.isProtected(p) || !plainPath(p, false) || p != fp.Path || fp.Tree == "" {
		return Measure{}, "位置已变化或受保护"
	}
	if choice := env.choices.Paths[p]; choice.LastID == c.ID {
		return Measure{}, "已经选择保留"
	}
	m := env.measurePath(p, time.Now().Add(15*time.Second), nil)
	if !m.Complete || !fp.matches(m.Print) {
		return m, "盘点不完整或文件已经变化，请重新扫描"
	}
	if m.Unsafe != "" {
		return m, m.Unsafe
	}
	if c.Kind != "fed" {
		hide, demote := env.choices.decision(m.Print, c.Tier)
		if hide || demote && c.Tier != TierMaybe {
			return m, "之前已恢复或保留，请重新扫描"
		}
	}
	if c.Kind == kindDiskCache {
		if releaseExpired(c.ID, env.Now()) {
			return m, "盘点结果已过期，请重新盘点"
		}
		return m, env.cacheRisk(p, m, now, time.Now().Add(15*time.Second))
	}
	if why := env.repoRisk(m); why != "" {
		return m, why
	}
	if c.Tier == TierSnack {
		if c.Kind != KindCache || !m.Print.IsDir || !env.autoCache(p) || m.Links || len(m.Repos) > 0 || m.HasUserState || m.UnknownContent || env.inCheckout(p) {
			return m, "无法确认内容可以重新生成"
		}
		if now.Sub(m.Newest) < activeWindow {
			return m, "最近有写入"
		}
		if why := env.activityRisk(p, m.Print.IsDir, activeWindow); why != "" {
			return m, why
		}
	}
	return m, ""
}

func (env *Env) projectRisk(c Candidate, now time.Time) string {
	proj := filepath.Dir(c.Paths[0])
	if !env.insideHome(proj) || env.isProtected(proj) || !plainPath(proj, false) {
		return "项目位置有变化或受保护"
	}
	for _, p := range c.Paths {
		if filepath.Dir(p) != proj || !plainPath(p, false) || !depDir(proj, p, filepath.Base(p)) {
			return "无法确认依赖可以重新生成"
		}
	}
	m := measure(proj, time.Now().Add(15*time.Second), func(_ string, d os.DirEntry) bool { return d.Name() == ".git" })
	if !m.Complete || now.Sub(m.Newest) < idleProject*24*time.Hour {
		return "项目最近有改动或无法确认活跃状态"
	}
	return env.activityRisk(proj, true, idleProject*24*time.Hour)
}

// InStomach reconciles interrupted operations before showing recoverable files.
func InStomach(env *Env) ([]Entry, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	l, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	out := []Entry{}
	for _, e := range l.Entries {
		if e.State == StateInStomach {
			out = append(out, e)
		}
	}
	return out, nil
}
