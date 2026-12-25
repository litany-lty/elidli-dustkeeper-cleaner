package forage

import (
	"errors"
	"os"
	"path/filepath"
	"sort"
)

type choice struct {
	Count  int    `json:"count"`
	LastID string `json:"last_id"`
	Always bool   `json:"always,omitempty"`
}

type preferences struct {
	Paths map[string]choice `json:"paths"`
	// Rebuilt from the ledger. A restore and its protection commit together.
	restored map[string]Fingerprint
}

func (e *Env) preferencesPath() string { return filepath.Join(e.DataDir, "preferences.json") }

func readPreferences(e *Env) (preferences, error) {
	var pref preferences
	if err := readJSON(e.preferencesPath(), &pref); err != nil && !errors.Is(err, os.ErrNotExist) {
		return pref, err
	}
	if pref.Paths == nil {
		pref.Paths = make(map[string]choice)
	}
	return pref, nil
}

func (pref *preferences) rememberRestores(l *Ledger) {
	pref.restored = map[string]Fingerprint{}
	for _, e := range l.Entries {
		for _, b := range e.Bites {
			if b.RestoredTo != "" {
				pref.restored[b.RestoredTo] = b.Print
			} else if e.State == StateSpat || e.State == StateInStomach && b.Gone && e.BatchID == "" {
				pref.restored[b.Orig] = b.Print // legacy history
			}
		}
	}
}

// Leave a restored object out of future menus. A replacement, parent or
// child at that location still requires an explicit decision.
func (pref preferences) decision(fp Fingerprint, tier Tier) (hide, demote bool) {
	for p, prior := range pref.restored {
		if prior.Inode != 0 && prior.sameObject(fp) && prior.Size == fp.Size && prior.ModTime.Equal(fp.ModTime) {
			return true, false
		}
		if prior.Inode == 0 && pathKey(p) == pathKey(fp.Path) {
			return true, false
		}
		if overlaps(p, fp.Path) {
			demote = true
		}
	}
	for p, c := range pref.Paths {
		if (c.Count >= 2 || tier == TierSnack && c.Count > 0) && overlaps(p, fp.Path) {
			demote = true
		}
	}
	return false, demote
}

// Ignore removes only the exact IDs shown to the user. Record the decision
// before rewriting the menu so a failed second write cannot undo it.
func Ignore(env *Env, ids []string, always bool) ([]string, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	m, err := LoadMenu(env)
	if err != nil {
		return nil, err
	}
	if !m.fresh(env) {
		return nil, errors.New("菜单已过期，重新找一次食物")
	}
	want := map[string]bool{}
	for _, id := range ids {
		want[id] = true
	}
	var ignored []string
	left := make([]Candidate, 0, len(m.Candidates))
	for _, c := range m.Candidates {
		if !want[c.ID] {
			left = append(left, c)
			continue
		}
		for _, p := range c.Paths {
			v := env.choices.Paths[p]
			if v.LastID != c.ID {
				v.Count++
			}
			v.LastID = c.ID
			v.Always = v.Always || always
			env.choices.Paths[p] = v
		}
		ignored = append(ignored, c.ID)
		delete(want, c.ID)
	}
	if len(want) > 0 || len(ignored) == 0 {
		return nil, errors.New("菜单已更新，请重新选择")
	}
	if err := writeJSON(env.preferencesPath(), env.choices); err != nil {
		return nil, err
	}
	m.Candidates = left
	return ignored, writeJSON(env.menuPath(), m)
}

func Protected(env *Env) ([]string, error) {
	pref, err := readPreferences(env)
	if err != nil {
		return nil, err
	}
	out := []string{}
	for p, c := range pref.Paths {
		if c.Always {
			out = append(out, p)
		}
	}
	sort.Strings(out)
	return out, nil
}

func Unprotect(env *Env, p string) error {
	unlock, err := env.lock()
	if err != nil {
		return err
	}
	defer unlock()
	if !env.choices.Paths[p].Always {
		return errors.New("找不到这项保留记录")
	}
	delete(env.choices.Paths, p)
	return writeJSON(env.preferencesPath(), env.choices)
}
