package forage

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

type RestoreResult struct {
	Entries       []Entry  `json:"entries"`
	Skipped       []Skip   `json:"skipped"`
	RestoredPaths []string `json:"restored_paths"`
}

func Spit(env *Env, id string) (*Entry, []Skip, error) {
	r, err := Restore(env, id, "", false)
	if err != nil {
		return nil, nil, err
	}
	return &r.Entries[0], r.Skipped, nil
}

// Restore protects every requested entry before attempting any rename.
// A conflict or an interrupted batch must never restart automatic expiry.
func Restore(env *Env, id, batch string, rename bool) (*RestoreResult, error) {
	if (id == "") == (batch == "") {
		return nil, errors.New("请指定一项或一整顿")
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	l, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	var chosen []*Entry
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.State != StateInStomach || (id != "" && e.ID != id) || (batch != "" && e.BatchID != batch) {
			continue
		}
		e.SortMarker = ""
		e.DigestPaused = true
		e.Pending = "spit"
		chosen = append(chosen, e)
	}
	if len(chosen) == 0 {
		return nil, errors.New("胃里没有可恢复的这一项")
	}
	r := &RestoreResult{Skipped: []Skip{}, RestoredPaths: []string{}}
	reserved := map[string]bool{}
	for _, e := range chosen {
		for i := range e.Bites {
			b := &e.Bites[i]
			if b.Gone {
				continue
			}
			// Only a successful preflight may supply a target for this attempt.
			b.PendingTo = ""
			target, err := env.restoreTarget(e.ID, b, rename, reserved)
			if err != nil {
				r.Skipped = append(r.Skipped, Skip{ID: e.ID, Title: e.Title, Path: b.Orig, Why: err.Error()})
				continue
			}
			b.PendingTo = target
			reserved[pathKey(target)] = true
		}
	}
	if err := saveLedger(env, l); err != nil {
		return nil, err
	}
	for _, e := range chosen {
		for i := range e.Bites {
			b := &e.Bites[i]
			if b.Gone || b.PendingTo == "" {
				continue
			}
			err := env.restoreBite(e.ID, *b)
			if err != nil {
				if _, statErr := os.Lstat(b.Stored); statErr != nil {
					return nil, err
				}
				r.Skipped = append(r.Skipped, Skip{ID: e.ID, Title: e.Title, Path: b.Orig, Why: err.Error()})
			} else {
				b.RestoredTo = b.PendingTo
				b.Gone = true
				r.RestoredPaths = append(r.RestoredPaths, b.RestoredTo)
			}
			b.PendingTo = ""
		}
		e.Note = "有文件尚未恢复，已暂停自动消化"
		e.finish(StateSpat)
		if e.State == StateSpat {
			_ = os.Remove(filepath.Join(env.stomachDir(), e.ID))
		}
		r.Entries = append(r.Entries, *e)
		appendLog(env, "spit", map[string]any{"entry": e.ID, "title": e.Title, "state": e.State})
	}
	return r, saveLedger(env, l)
}

func (env *Env) restoreTarget(id string, b *Bite, rename bool, reserved map[string]bool) (string, error) {
	if b.TwinRestoreNS != 0 {
		if _, ok := env.verifiedTwinRestore(id, *b); !ok {
			return "", errTwinLedger
		}
	} else if err := env.checkStored(id, b); err != nil {
		if !errors.Is(err, errStoredReplaced) {
			return "", err
		}
		if _, ok := env.verifiedDeviceChange(id, *b); !ok {
			return "", err
		}
	}
	parent := filepath.Dir(b.Orig)
	if !plainPath(parent, true) {
		return "", errors.New("原来的目录经过链接，无法安全恢复")
	}
	ext := filepath.Ext(b.Orig)
	if b.Print.IsDir || filepath.Base(b.Orig) == ext {
		ext = ""
	}
	for i := 0; i < 10000; i++ {
		p := b.Orig
		if i > 0 {
			suffix := "（已恢复）"
			if i > 1 {
				suffix = fmt.Sprintf("（已恢复 %d）", i)
			}
			p = strings.TrimSuffix(b.Orig, ext) + suffix + ext
		}
		_, err := os.Lstat(p)
		if errors.Is(err, os.ErrNotExist) && !reserved[pathKey(p)] {
			return p, nil
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return "", err
		}
		if !rename {
			return "", errors.New("原位置已有同名文件，已暂停自动消化")
		}
	}
	return "", errors.New("无法找到可用的名称")
}

func (env *Env) restoreBite(id string, b Bite) error {
	rootDir, ok := env.stageRoot(b.Orig)
	if !ok || filepath.Dir(b.PendingTo) != filepath.Dir(b.Orig) {
		return errors.New("原来的位置已变化，无法恢复")
	}
	root, err := os.OpenRoot(rootDir)
	if err != nil {
		return err
	}
	defer root.Close()
	dir, err := filepath.Rel(rootDir, filepath.Dir(b.PendingTo))
	if err != nil {
		return err
	}
	if err := root.MkdirAll(dir, 0755); err != nil {
		return err
	}
	fp, err := fingerprint(b.Stored)
	if err != nil {
		return err
	}
	if b.TwinRestoreNS != 0 {
		current, ok := env.verifiedTwinRestore(id, b)
		if !ok || !fp.sameObject(current) {
			return errTwinLedger
		}
		fp = current
	} else if !fp.sameObject(b.Print) {
		// A preflight review expires before the intent is saved. Repeat the
		// entire check immediately before the no-replace rename.
		current, ok := env.verifiedDeviceChange(id, b)
		if !ok || !fp.sameObject(current) {
			return errors.New("暂存文件已变化")
		}
		fp = current
	}
	return moveExclusive(env.stomachDir(), b.Stored, rootDir, b.PendingTo, fp, nil)
}
