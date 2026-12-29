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

	"dustkeeper/internal/strictjson"
)

// Entry states.
const (
	StateInStomach = "in_stomach"
	StateDigested  = "digested"
	StateSpat      = "spat"
)

// Bite is one path that was eaten.
type Bite struct {
	TwinRestoreNS int64 `json:"twin_restore_ns,omitempty"` // restoration only after an interrupted isolation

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
	Dish            *DishProof   `json:"work_proof,omitempty"`
	Held            bool         `json:"held,omitempty"`
	ManualBlocked   bool         `json:"manual_blocked,omitempty"`
	ArchiveKind     string       `json:"archive_kind,omitempty"`
	ArchiveActive   bool         `json:"archive_active,omitempty"`
	ArchiveEarliest *time.Time   `json:"archive_earliest,omitempty"`
	SortActive      bool         `json:"sort_active,omitempty"`
	SortMarker      string       `json:"sort_marker,omitempty"`
	SnackMarker     string       `json:"snack_marker,omitempty"`
	BatchID         string       `json:"batch_id,omitempty"`
	DigestPaused    bool         `json:"digest_paused"`
	Pending         string       `json:"pending,omitempty"`
	KeepPath        string       `json:"keep_path,omitempty"`
	KeepPrint       *Fingerprint `json:"keep_fingerprint,omitempty"`
	ContentHash     string       `json:"content_hash,omitempty"`
	ID              string       `json:"id"`
	CandidateID     string       `json:"candidate_id"`
	Title           string       `json:"title"`
	Reason          string       `json:"reason"`
	Tier            Tier         `json:"tier"`
	Kind            string       `json:"kind"`
	EatenAt         time.Time    `json:"eaten_at"`
	DigestAt        time.Time    `json:"digest_at"`
	Bytes           int64        `json:"bytes"`
	Bites           []Bite       `json:"bites"`
	State           string       `json:"state"`
	Note            string       `json:"note,omitempty"`
}

// Ledger is the stomach's record, ~/.dustkeeper-pet/stomach/ledger.json.
type Ledger struct {
	Entries []Entry `json:"entries"`
}

func loadLedger(env *Env) (*Ledger, error) {
	var l Ledger
	err := readJSON(env.ledgerPath(), &l)
	if errors.Is(err, os.ErrNotExist) {
		dirs, failure := os.ReadDir(env.stomachDir())
		if failure != nil && !errors.Is(failure, os.ErrNotExist) {
			return nil, failure
		}
		for _, d := range dirs {
			if d.IsDir() || d.Type()&os.ModeSymlink != 0 {
				return nil, errors.New("暂存记录缺失，已保留原有内容，请先核对暂存目录")
			}
		}
		return &l, nil
	}
	if err != nil {
		return nil, err
	}
	if l.Entries == nil {
		return nil, errors.New("暂存记录不完整，已暂停操作")
	}
	seen := map[string]bool{}
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.ID == "" || e.ID == "." || e.ID == ".." || filepath.Base(e.ID) != e.ID || seen[e.ID] || len(e.Bites) == 0 {
			return nil, errors.New("账本条目不完整，暂停操作")
		}
		seen[e.ID] = true
		if e.State == StateInStomach && !env.scheduledSnack(e) {
			// No retroactive consent for previous versions, manual moves,
			// expired grants or pending transactions.
			e.DigestPaused = true
		}
		if e.State == StateInStomach && e.Pending == "" {
			for _, b := range e.Bites {
				if !b.Gone && b.Print.Tree == "" {
					// The old format cannot prove what moved. Retain it until
					// the owner explicitly restores this entry.
					e.DigestPaused = true
					if e.Note == "" {
						e.Note = legacyCacheNote
					}
					e.finish(StateSpat)
					break
				}
			}
		}
	}
	return &l, nil
}

func saveLedger(env *Env, l *Ledger) error {
	if l.Entries == nil {
		l.Entries = []Entry{}
	}
	return writeJSON(env.ledgerPath(), l)
}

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
	return EatWithDuplicates(env, ids, snacks, nil)
}

// EatWithDuplicates accepts overrides only for IDs in this request and
// applies them to the current menu inside the same lock as the moves.
func EatWithDuplicates(env *Env, ids []string, snacks bool, choices map[string]DuplicateChoice) (*EatResult, error) {
	var grant *autoGrant
	if snacks {
		if len(ids) > 0 || len(choices) > 0 {
			return nil, errors.New("自动吃零食和指定编号需要分开操作")
		}
		grant = env.Config.snacks()
		if !grant.current(env.Config) {
			return nil, errors.New("请先在本机开启自动暂存和到期清理")
		}
	}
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
	if snacks && !grant.current(env.Config) {
		return nil, errors.New("自动暂存授权已变化")
	}
	want := map[string]bool{}
	for _, id := range ids {
		if want[id] && len(choices) > 0 {
			return nil, errors.New("菜单编号重复，请重新选择")
		}
		want[id] = true
	}
	var chosen []Candidate
	applied := 0
	for _, c := range menu.Candidates {
		if c.Kind == kindFrames || c.Kind == kindWorkDish {
			continue
		}
		if snacks && c.Tier == TierSnack || want[c.ID] {
			if choice, ok := choices[c.ID]; ok {
				c, err = selectDuplicates(c, choice, env.Home)
				if err != nil {
					return nil, err
				}
				applied++
			}
			chosen = append(chosen, c)
			delete(want, c.ID)
		}
	}
	if len(choices) > 0 && (applied != len(choices) || len(want) != 0) {
		return nil, errors.New("重复文件选择与当前菜单不一致，请重新扫描")
	}
	var skips []Skip
	for id := range want {
		skips = append(skips, Skip{ID: id, Why: "菜单已更新，请重新选择"})
	}
	return serveWithGrant(env, menu, chosen, skips, grant)
}

// A Finder confirmation freezes both the selected object and its containing
// directory. These witnesses are private to the invocation and never enter
// the menu, ledger, preferences or assistant replies.
const FeedScopeLimit = 2 << 20

type feedSelection struct {
	Path         string `json:"path"`
	Device       uint64 `json:"device"`
	Inode        uint64 `json:"inode"`
	Changed      int64  `json:"changed_ns"`
	Modified     *int64 `json:"modified_ns"`
	ParentDevice uint64 `json:"parent_device"`
	ParentInode  uint64 `json:"parent_inode"`
	Tree         string `json:"tree,omitempty"`
	deadline     time.Time
}

var errFeedChanged = errors.New("拖入清单、文件或所在目录已变化，请重新选择并确认")

func (s *feedSelection) matches(fp Fingerprint) bool {
	return s != nil && s.Modified != nil && s.Path == fp.Path && s.Device != 0 && s.Device == fp.Device && s.Inode != 0 && s.Inode == fp.Inode &&
		s.Changed > 0 && s.Changed == fp.ChangeNS && *s.Modified == fp.ModTime.UnixNano()
}

func (s *feedSelection) parent(device, inode uint64) bool {
	return s.ParentDevice != 0 && s.ParentDevice == device && s.ParentInode != 0 && s.ParentInode == inode
}

// inspectFeed has no mutation capability. The preview only adds the tree
// witness to the original selection. The authorizing pass cannot replace it.
func (env *Env) inspectFeed(body []byte, preview bool) ([]feedSelection, []Candidate, error) {
	var inputs []feedSelection
	options := strictjson.Defaults()
	options.MaxBytes = FeedScopeLimit
	if strictjson.Unmarshal(body, &inputs, options) != nil || len(inputs) == 0 || len(inputs) > 2048 {
		return nil, nil, errFeedChanged
	}
	paths, keys := map[string]bool{}, map[fileKey]bool{}
	for _, v := range inputs {
		if len(v.Path) > 4096 || !filepath.IsAbs(v.Path) || filepath.Clean(v.Path) != v.Path || preview && v.Tree != "" {
			return nil, nil, errFeedChanged
		}
		k, id := pathKey(env.homePath(v.Path)), fileKey{v.Device, v.Inode}
		if paths[k] || keys[id] {
			return nil, nil, errFeedChanged
		}
		paths[k], keys[id] = true, true
	}
	for k := range paths {
		for parent := filepath.Dir(k); parent != "/"; parent = filepath.Dir(parent) {
			if paths[parent] {
				return nil, nil, errFeedChanged
			}
		}
	}
	deadline := time.Now().Add(25 * time.Second)
	if !preview {
		deadline = time.Now().Add(60 * time.Second)
	}
	var chosen []Candidate
	for i, v := range inputs {
		v.Path, v.deadline = env.homePath(v.Path), deadline
		if time.Now().After(deadline) || feedable(env, v.Path) != "" || !v.current(env) {
			return nil, nil, errFeedChanged
		}
		m := measure(v.Path, minDeadline(deadline, 15*time.Second), nil)
		if !m.Complete || m.Unsafe != "" || !v.matches(m.Print) {
			return nil, nil, errFeedChanged
		}
		tree := ""
		if m.Print.IsDir {
			tree = m.Print.Tree
		}
		if preview {
			inputs[i].Tree = tree
		} else if v.Tree != tree {
			return nil, nil, errFeedChanged
		}
		chosen = append(chosen, feedCandidate(v.Path, m, &v))
	}
	for _, c := range chosen {
		if !c.feed.current(env) {
			return nil, nil, errFeedChanged
		}
	}
	return inputs, chosen, nil
}

func PreviewFeed(env *Env, body []byte) ([]feedSelection, error) {
	e := *env
	if e.refreshProtection() != nil {
		return nil, errFeedChanged
	}
	ledger, before, err := e.reviewLedger(errFeedChanged)
	if err != nil {
		return nil, errFeedChanged
	}
	items, _, err := e.inspectFeed(body, true)
	if err != nil || !before.reviewUnchanged(ledger) {
		return nil, errFeedChanged
	}
	return items, nil
}

func FeedSnapshot(env *Env, body []byte) (*EatResult, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	_, chosen, err := env.inspectFeed(body, false)
	if err != nil {
		return nil, err
	}
	return serve(env, nil, chosen, nil)
}

func feedCandidate(path string, m Measure, s *feedSelection) Candidate {
	return Candidate{feed: s, ID: "fed", Tier: TierMeal, Kind: "fed", Title: filepath.Base(path), Reason: "你亲手喂的",
		Paths: []string{path}, Bytes: m.Bytes, Exact: m.Complete, Newest: m.Newest, Prints: []Fingerprint{m.Print}}
}

// The legacy CLI observes its positional paths once at invocation. A malformed
// desktop confirmation can never reach this entry point.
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
		} else if why := feedable(env, p); why != "" {
			skips = append(skips, Skip{Title: filepath.Base(p), Path: p, Why: why})
		} else {
			chosen = append(chosen, feedCandidate(p, measure(p, time.Now().Add(15*time.Second), nil), nil))
		}
	}
	return serve(env, nil, chosen, skips)
}

func (s *feedSelection) validTree(fp Fingerprint) bool {
	if !fp.IsDir {
		return s.Tree == ""
	}
	if fp.Tree == "" || s.Tree != fp.Tree {
		return false
	}
	m := measure(s.Path, minDeadline(s.deadline, 15*time.Second), nil)
	return m.Complete && m.Unsafe == "" && m.Print.matches(fp)
}

func (s *feedSelection) current(env *Env) bool {
	if time.Now().After(s.deadline) || env.isProtected(s.Path) || !plainPath(s.Path, false) {
		return false
	}
	parent, err := fingerprint(filepath.Dir(s.Path))
	if err != nil || !parent.IsDir {
		return false
	}
	fp, err := fingerprint(s.Path)
	return err == nil && s.parent(parent.Device, parent.Inode) && s.matches(fp)
}

func serve(env *Env, menu *Menu, chosen []Candidate, skips []Skip) (*EatResult, error) {
	return serveWithGrant(env, menu, chosen, skips, nil)
}

func serveWithGrant(env *Env, menu *Menu, chosen []Candidate, skips []Skip, grant *autoGrant) (*EatResult, error) {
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
	originals := map[string]Candidate{}
	if menu != nil {
		for _, c := range menu.Candidates {
			if c.Kind == KindDuplicate {
				originals[c.ID] = c
			}
		}
	}
	now := env.Now()
	batch := newID()
	res := &EatResult{Eaten: []Entry{}, Skipped: append([]Skip{}, skips...)}
	for _, c := range chosen {
		if menu != nil && used[c.ID] {
			res.Skipped = append(res.Skipped, Skip{ID: c.ID, Title: c.Title, Why: "这一项已经吃过了"})
			continue
		}
		if original, ok := originals[c.ID]; ok {
			if why := env.retainedDuplicateRisk(original, c); why != "" {
				for _, p := range c.Paths {
					res.Skipped = append(res.Skipped, Skip{ID: c.ID, Title: c.Title, Path: p, Why: why})
				}
				continue
			}
		}
		e, skipped, err := eatOne(env, ledger, c, now, batch, grant)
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

func eatOne(env *Env, l *Ledger, c Candidate, now time.Time, batch string, grant *autoGrant) (*Entry, []Skip, error) {
	var skips []Skip
	skip := func(p, why string) { skips = append(skips, Skip{ID: c.ID, Title: c.Title, Path: p, Why: why}) }
	if !c.Exact || len(c.Paths) == 0 || len(c.Paths) != len(c.Prints) {
		skip("", "未能完整盘点")
		return nil, skips, nil
	}
	if grant != nil {
		snack := !grant.immediate() && c.Tier == TierSnack && c.Kind == KindCache && env.autoCache(c.Paths[0])
		relief := grant.immediate() && c.Tier == TierMeal && c.Kind == kindDiskCache
		if grant.sorting != nil {
			snack, relief = false, grant.sorting.entry == nil && c.Tier == TierMaybe && c.Kind == grant.sorting.kind && grant.sorting.path == c.Paths[0]
		}
		if len(c.Paths) != 1 || !(snack || relief) || !grant.current(env.Config) {
			skip(c.Paths[0], "不在本次自动清理授权范围内")
			return nil, skips, nil
		}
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
	e := Entry{Dish: c.dish, ID: newID(), BatchID: batch, CandidateID: c.ID, Title: c.Title, Reason: c.Reason, Tier: c.Tier, Kind: c.Kind,
		EatenAt: now, DigestAt: digest, State: StateInStomach, Pending: "eat", DigestPaused: true, KeepPath: c.KeepPath, KeepPrint: c.KeepPrint, ContentHash: c.ContentHash}
	dir := filepath.Join(env.stomachDir(), e.ID)
	for i, p := range c.Paths {
		m, why := env.checkStillFood(p, c.Prints[i], c, now)
		if why != "" {
			skip(p, why)
			continue
		}
		if grant != nil && grant.sorting == nil && !env.verifiedCache(p, p, m, time.Now().Add(12*time.Second)) {
			skip(p, "缺少可重建的缓存证据，留在原位")
			continue
		}
		dest := filepath.Join(dir, fmt.Sprintf("%03d-%s", i, filepath.Base(p)))
		e.Bites = append(e.Bites, Bite{Orig: p, Stored: dest, Bytes: m.Bytes, Print: m.Print})
		e.Bytes += m.Bytes
	}
	if len(e.Bites) == 0 || (c.Kind == KindDuplicate || c.Kind == kindWorkDish) && len(e.Bites) != len(c.Paths) {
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
		if c.Kind == kindWorkDish && (c.dish == nil || grant != nil || env.dishGuard == nil || !env.dishGuard(b.Orig, b.Print)) {
			skip(b.Orig, errDish.Error())
			break
		}
		if c.Kind == KindDuplicate {
			if why := env.duplicateRisk(c, b.Orig); why != "" {
				skip(b.Orig, why)
				continue
			}
		}
		root, ok := env.stageRoot(b.Orig)
		if !ok {
			skip(b.Orig, "位置受保护或不再支持暂存")
			if c.Kind == kindWorkDish {
				break
			}
			continue
		}
		if grant != nil && !grant.permits(env, l, &b) {
			skip(b.Orig, "授权、空间或保护设置已变化，未移动")
			continue
		}
		if err := env.step.before(); err != nil {
			skip(b.Orig, err.Error())
			continue
		}
		if c.feed != nil {
			fresh := *env
			if !c.feed.validTree(b.Print) || fresh.refreshProtection() != nil || !c.feed.current(&fresh) {
				skip(b.Orig, errFeedChanged.Error())
				continue
			}
		}
		if (c.Kind == KindInstaller || c.Kind == KindOldMedia) && env.pendingDrop(b.Orig) {
			skip(b.Orig, "发现续传标记或无法核对下载状态，已保留原位")
			continue
		}
		err := moveExclusive(root, b.Orig, env.stomachDir(), b.Stored, b.Print, c.feed)
		if err != nil {
			// A failed directory sync can occur after a successful rename.
			// Keep the durable intent for reconciliation in that case.
			if _, statErr := os.Lstat(b.Stored); !errors.Is(statErr, os.ErrNotExist) {
				return nil, skips, err
			}
			skip(b.Orig, "挪不动: "+err.Error())
			if c.Kind == kindWorkDish {
				break
			}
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
	if grant != nil && grant.sorting != nil && len(moved) == 1 {
		e.DigestAt = now.Add(sortHold)
		e.SortMarker = sortMarker(grant.id, &e)
	}
	if grant != nil && !grant.immediate() && env.stagedCache(&e) && grant.permits(env, l, &e.Bites[0]) {
		e.SnackMarker = snackMarker(grant.id, &e)
		e.DigestPaused = false
	}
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
	if c.Kind == kindWorkDish {
		if env.dishGuard == nil || !env.stageablePath(p) || p != fp.Path || fp.Tree == "" || protectedBy(env.userAvoid, p, true) || !plainPath(p, false) {
			return Measure{}, errDish.Error()
		}
		m := measure(p, time.Now().Add(12*time.Second), nil)
		if !soundDish(m) || !m.Print.matches(fp) {
			return Measure{}, errDish.Error()
		}
		return m, ""
	}
	if c.Kind == kindFrames {
		return env.checkFrameMove(p, fp, c)
	}
	if !env.stageablePath(p) || env.isProtected(p) || !plainPath(p, false) || p != fp.Path || fp.Tree == "" {
		return Measure{}, "位置已变化或受保护"
	}
	if choice := env.choices.Paths[p]; choice.LastID == c.ID {
		return Measure{}, "已经选择保留"
	}
	deadline := time.Now().Add(15 * time.Second)
	if c.feed != nil {
		deadline = minTime(deadline, c.feed.deadline)
	}
	m := env.measurePath(p, deadline, nil)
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
	if c.Kind == "fed" && strings.HasPrefix(c.ID, "b.") {
		return m, env.checkBlenderStage(c.ID, m)
	}
	if c.Kind == kindDiskFile {
		return m, env.checkDiskFile(c, m)
	}
	if c.Kind == KindLogs {
		if c.Tier != TierMaybe || !env.oldLog(p, m, now) {
			return m, "只可单独暂存核实过的旧日志，请重新扫描"
		}
		return m, env.activityRisk(p, false, 72*time.Hour)
	}
	if c.Kind == kindDiskCache {
		if releaseExpired(c.ID, env.Now()) {
			return m, "盘点结果已过期，请重新盘点"
		}
		return m, env.cacheRisk(p, m, now, time.Now().Add(15*time.Second))
	}
	if c.Kind == KindDuplicate {
		if !env.duplicateLocation(fp) || reservedMember(env.choices.restored, fp) || m.Links || m.HasUserState || len(m.Repos) != 0 {
			return m, "位置已变化或曾经恢复，请重新扫描"
		}
		return m, env.activityRisk(p, m.Print.IsDir, activeWindow)
	}
	if why := env.repoRisk(m); why != "" {
		return m, why
	}
	if c.Kind == kindPartial || c.Kind == kindBuildCache {
		if c.Tier != TierMaybe {
			return m, "需要单独核对"
		}
		return m, env.remnantRisk(c.Kind, p, m, now)
	}
	return m, env.recheckCache(p, m, c, now)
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
	history, _ := env.readArchives()
	for _, e := range l.Entries {
		if e.State == StateInStomach {
			e.ManualBlocked = e.missingRemovalProof()
			e.SortActive = env.sorted(&e)
			e.Held = env.Config.held(e.ID)
			e.ArchiveKind = env.archiveKind(e)
			e.ArchiveActive = e.ArchiveKind != "" && env.Config.approvedArchive(e.ID)
			e.ArchiveEarliest = nil
			if e.ArchiveActive && history.Last != nil {
				for _, g := range history.Last.Groups {
					if g.EntryKey == pathID(e.ID) && !g.Protected {
						e.ArchiveEarliest = tptr(g.Earliest)
					}
				}
			}
			out = append(out, e)
		}
	}
	return out, nil
}
