package forage

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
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
	start := time.Now()
	f := &finder{env: env, now: env.Now(), budget: perPathBudget, mcache: map[string]Measure{}}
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
		ScannedAt:  env.Now(),
		Home:       env.Home,
		DurationMs: time.Since(start).Milliseconds(),
		Candidates: resolveOverlaps(f.found),
		Notes:      dedupeStrings(f.notes),
	}
	if err := writeJSON(env.menuPath(), menu); err != nil {
		return nil, err
	}
	st, _ := loadState(env)
	st.LastScanAt = menu.ScannedAt
	if len(menu.Candidates) == 0 {
		st.LastEmptyScanAt = menu.ScannedAt
	}
	_ = saveState(env, st)
	return menu, nil
}

// resolveOverlaps keeps the most certain candidate when two of them claim the
// same files: snacks before meals before maybes, then the bigger one.
func resolveOverlaps(in []Candidate) []Candidate {
	sort.SliceStable(in, func(i, j int) bool {
		if in[i].Tier.rank() != in[j].Tier.rank() {
			return in[i].Tier.rank() < in[j].Tier.rank()
		}
		return in[i].Bytes > in[j].Bytes
	})
	var out []Candidate
	var taken []string
	overlaps := func(p string) bool {
		for _, q := range taken {
			if p == q || strings.HasPrefix(p, q+string(filepath.Separator)) || strings.HasPrefix(q, p+string(filepath.Separator)) {
				return true
			}
		}
		return false
	}
	seen := map[string]bool{}
	for _, c := range in {
		if seen[c.ID] {
			continue
		}
		clash := false
		for _, p := range c.Paths {
			if overlaps(p) {
				clash = true
				break
			}
		}
		if clash {
			continue
		}
		seen[c.ID] = true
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

// LoadMenu reads the last scan.
func LoadMenu(env *Env) (*Menu, error) {
	var m Menu
	if err := readJSON(env.menuPath(), &m); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, errors.New("还没有找过食物，先运行 scan")
		}
		return nil, err
	}
	return &m, nil
}

// ---------------------------------------------------------------- files

func writeJSON(path string, v any) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.tmp%d", path, os.Getpid())
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func readJSON(path string, v any) error {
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
	fh, err := os.OpenFile(env.logPath(), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer fh.Close()
	_, _ = fh.Write(append(b, '\n'))
}

// lock makes sure only one forage command changes things at a time. A lock
// older than an hour is from a process that died and is taken over.
func (e *Env) lock() (func(), error) {
	if err := os.MkdirAll(e.DataDir, 0o700); err != nil {
		return nil, err
	}
	for i := 0; i < 2; i++ {
		fh, err := os.OpenFile(e.lockPath(), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err == nil {
			fmt.Fprintf(fh, "%d\n", os.Getpid())
			fh.Close()
			return func() { os.Remove(e.lockPath()) }, nil
		}
		if fi, serr := os.Stat(e.lockPath()); serr == nil && time.Since(fi.ModTime()) > time.Hour {
			os.Remove(e.lockPath())
			continue
		}
		return nil, errors.New("鲸鱼娘正在忙（另一个命令还没结束），稍后再试")
	}
	return nil, errors.New("拿不到锁")
}
