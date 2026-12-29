package forage

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
)

type choice struct {
	Count  int    `json:"count"`
	LastID string `json:"last_id"`
	Always bool   `json:"always,omitempty"`
}

// An opt-out applies only to the very same version. The app stores no list
// of personal names here. This can only veto work, never authorize it.
func personalStamp(fp Fingerprint) string {
	v := sha256.Sum256([]byte(fmt.Sprintf("%d:%d:%d:%d", fp.Inode, fp.ModTime.UnixNano(), fp.ChangeNS, fp.Size)))
	return hex.EncodeToString(v[:])
}

type preferences struct {
	personal            map[string]bool
	personalUnavailable bool
	Paths               map[string]choice `json:"paths"`
	// Rebuilt from the ledger. A restore and its protection commit together.
	restored map[string]Fingerprint
	keepers  map[string]Fingerprint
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
	var ids []string
	if err := readJSON(filepath.Join(e.DataDir, "personal-holds-v1.json"), &ids); err != nil && !errors.Is(err, os.ErrNotExist) {
		pref.personalUnavailable = true
	} else if len(ids) > 0 {
		pref.personal = map[string]bool{}
		for _, id := range ids {
			if _, err := hex.DecodeString(id); err != nil || len(id) != 64 {
				pref.personalUnavailable = true
				break
			}
			pref.personal[id] = true
		}
	}
	return pref, nil
}

func (pref *preferences) rememberRestores(l *Ledger) {
	pref.restored = map[string]Fingerprint{}
	pref.keepers = map[string]Fingerprint{}
	for _, e := range l.Entries {
		// A later scan must not offer an earlier group's retained copy,
		// even via an overlapping rule such as old installers.
		if e.Kind == KindDuplicate && e.KeepPath != "" {
			if e.KeepPrint != nil {
				pref.keepers[e.KeepPath] = *e.KeepPrint
			} else if e.State == StateInStomach || e.State == StateSpat || e.State == StateDigested {
				pref.keepers[e.KeepPath] = Fingerprint{Path: e.KeepPath}
			}
		}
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
	if !fp.IsDir && fp.Inode != 0 && (pref.personalUnavailable || len(pref.personal) > 0 && pref.personal[personalStamp(fp)]) {
		return true, false
	}
	if reservedMember(pref.keepers, fp) {
		return true, false
	}
	for p, prior := range pref.restored {
		if preservedIdentity(p, prior, fp) && prior.Size == fp.Size && prior.ModTime.Equal(fp.ModTime) {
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

// Device numbers can change across reboots. This exception is a veto
// only: an equal inode at the protected path cannot become a new target.
// Never use preservedIdentity as positive proof for a move or removal.
func preservedIdentity(p string, prior, fp Fingerprint) bool {
	return prior.Inode != 0 && (prior.sameObject(fp) ||
		(prior.Inode == fp.Inode && prior.IsDir == fp.IsDir && pathKey(p) == pathKey(fp.Path)))
}

// A restored directory or a keeper also protects its contents and enclosing
// folders. Track identities across renames, but allow a distinct replacement.
func reservedMember(reserved map[string]Fingerprint, fp Fingerprint) bool {
	for p, prior := range reserved {
		if preservedIdentity(p, prior, fp) {
			return true
		}
		if overlaps(p, fp.Path) && (prior.Inode == 0 || pathKey(p) != pathKey(fp.Path)) {
			return true
		}
	}
	return false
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

// ProtectPath lets the user exclude a local file or tree before the first scan.
// It grants no permission to inspect, relocate or remove anything.
func ProtectPath(env *Env, p string) error {
	if !env.insideHome(p) || !filepath.IsAbs(p) || overlaps(p, env.DataDir) || !plainPath(p, false) {
		return errors.New("请选择个人主目录下的真实文件或文件夹，不能选择替身、链接或暂存目录")
	}
	unlock, err := env.lock()
	if err != nil {
		return err
	}
	defer unlock()
	fi, err := os.Lstat(p)
	if err != nil || !plainPath(p, false) || !(fi.IsDir() || fi.Mode().IsRegular()) {
		return errors.New("无法确认这个位置，保护设置没有更改")
	}
	c := env.choices.Paths[p]
	c.Always = true
	env.choices.Paths[p] = c
	return writeJSON(env.preferencesPath(), env.choices)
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
