package forage

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"syscall"
	"time"
)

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
	var previous *Space
	if prior, err := LoadMenu(env); err == nil {
		previous = prior.Space
	}
	start := time.Now()
	f := &finder{env: env, now: env.Now(), budget: perPathBudget, mcache: map[string]Measure{}}
	if issues, err := auditInventory(env, ledger); err != nil {
		f.note("暂存文件核对失败：%s", err)
	} else if len(issues) > 0 {
		f.note("暂存文件与账本有 %d 项差异，可运行 audit 查看", len(issues))
	}
	rules := []func(){
		f.ruleSnacks, f.ruleInstallers, f.ruleCrashDumps, f.ruleDuplicates,
		f.ruleAIReports, f.ruleLeftoverDirs, f.ruleDeps, f.ruleIdleTools, f.ruleOldMedia,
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
		SnackDigestHours: env.Config.SnackDigestHours,
		MealDigestDays:   env.Config.MealDigestDays,
		ScannedAt:        env.Now(),
		Home:             env.Home,
		DurationMs:       time.Since(start).Milliseconds(),
		Candidates:       resolveOverlaps(f.found),
		Notes:            dedupeStrings(f.notes),
	}
	for i := range menu.Candidates {
		c := &menu.Candidates[i]
		c.ID = candidateID(menu.SnapshotID, *c)
	}
	menu.Space = f.space(menu.ScannedAt, previous)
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

// resolveOverlaps keeps the most certain candidate when two of them claim the
// same files: snacks before meals before maybes, then the bigger one.
func resolveOverlaps(in []Candidate) []Candidate {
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
	var taken []string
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
	if m.SnapshotID == "" || m.Home != env.Home || m.SnapshotID != state.LastSnapshotID || !m.ScannedAt.Equal(state.LastScanAt) {
		return nil, errors.New("需要重新找一次食物（scan）")
	}
	for _, c := range m.Candidates {
		if c.ID != candidateID(m.SnapshotID, c) || len(c.Paths) == 0 || len(c.Paths) != len(c.Prints) {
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

func appendLog(env *Env, event string, fields map[string]any) {
	if fields == nil {
		fields = map[string]any{}
	}
	fields["event"] = event
	fields["at"] = env.Now().Format(time.RFC3339)
	b, err := json.Marshal(fields)
	if err != nil {
		return
	}
	_ = os.MkdirAll(env.DataDir, 0o700)
	fh, err := os.OpenFile(env.logPath(), syscall.O_NOFOLLOW|os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer fh.Close()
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
	if e.fromDisk {
		if err := e.loadConfig(); err != nil {
			unlock()
			return nil, err
		}
	}
	if err := e.loadProtection(); err != nil {
		unlock()
		return nil, err
	}
	return unlock, nil
}
