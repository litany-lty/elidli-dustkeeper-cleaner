package forage

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"dustkeeper/internal/fsops"
)

// A pending entry is a durable intent. Each bite records both names and the
// object's identity before the first rename. Never guess from a name alone.
func reconcile(env *Env) (*Ledger, error) {
	l, err := loadLedger(env)
	if err != nil {
		return nil, err
	}
	changed := false
	kept := l.Entries[:0]
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.Pending != "" {
			if err := e.recover(env); err != nil {
				return nil, err
			}
			changed = true
			if len(e.Bites) == 0 {
				continue
			}
		}
		kept = append(kept, *e)
	}
	l.Entries = kept
	if changed {
		if err := saveLedger(env, l); err != nil {
			return nil, err
		}
	}
	return l, nil
}

func (e *Entry) recover(env *Env) error {
	if e.Pending == twinPending {
		return e.recoverTwin(env)
	}
	if e.Pending == "archive" {
		return e.finishArchive(env, false)
	}
	if e.Pending != "eat" && e.Pending != "spit" && e.Pending != "digest" {
		return errors.New("无法识别尚未完成的操作")
	}
	e.SortMarker = ""
	e.DigestPaused = true
	e.Note = "上次操作中断，已核对并暂停自动消化"
	kept := e.Bites[:0]
	for _, b := range e.Bites {
		if !b.Gone {
			if !env.validBite(e.ID, b) {
				return errors.New("无法安全核对胃里的路径")
			}
			fp, err := fingerprint(b.Stored)
			if errors.Is(err, os.ErrNotExist) {
				switch e.Pending {
				case "eat":
					if plainPath(b.Orig, false) && b.at(b.Orig) {
						continue
					} // never moved
				case "spit":
					if filepath.Dir(b.PendingTo) == filepath.Dir(b.Orig) && plainPath(b.PendingTo, false) {
						if b.at(b.PendingTo) || env.restoredTwinAfterRemount(e, b) {
							b.Gone = true
							b.RestoredTo = b.PendingTo
						} else if b.TwinRestoreNS != 0 {
							return errTwinLedger
						}
					} else if b.TwinRestoreNS != 0 && b.PendingTo != "" {
						return errTwinLedger
					}
				case "digest":
					b.Gone = true
				}
			} else if err != nil {
				return err
			} else if !b.Print.sameObject(fp) {
				e.Note = "文件身份发生变化，已暂停自动消化"
			}
			b.PendingTo = ""
		}
		kept = append(kept, b)
	}
	e.Bites = kept
	if e.Pending == "digest" {
		e.finish(StateDigested)
	} else {
		e.finish(StateSpat)
	}
	if len(e.Bites) == 0 || e.State != StateInStomach {
		_ = os.Remove(filepath.Join(env.stomachDir(), e.ID))
	}
	e.Pending = ""
	return nil
}

func (b Bite) at(p string) bool {
	fp, err := fingerprint(p)
	return err == nil && b.Print.sameObject(fp)
}

// Only an immediate child of this entry's own directory can be restored
// or digested. Older ledgers lack fingerprints, but their layout is the same.
func (env *Env) validBite(id string, b Bite) bool {
	if id == "" || id == "." || id == ".." || filepath.Base(id) != id || !env.stageablePath(b.Orig) || overlaps(env.DataDir, b.Orig) {
		return false
	}
	dir := filepath.Join(env.stomachDir(), id)
	if filepath.Clean(b.Stored) != b.Stored || filepath.Dir(b.Stored) != dir || !plainPath(b.Stored, true) {
		return false
	}
	prefix, name, ok := strings.Cut(filepath.Base(b.Stored), "-")
	return ok && len(prefix) >= 3 && strings.Trim(prefix, "0123456789") == "" && name == filepath.Base(b.Orig)
}

var errStoredReplaced = errors.New("胃里的文件已被替换")

func (env *Env) checkStored(id string, b *Bite) error {
	if !env.validBite(id, *b) {
		return errors.New("胃里的路径不安全")
	}
	fp, err := fingerprint(b.Stored)
	if err != nil {
		return err
	}
	if b.Print.Inode == 0 {
		b.Print = fp
	} // an existing pre-upgrade entry
	if !b.Print.sameObject(fp) {
		return errStoredReplaced
	}
	return nil
}

func (e *Entry) finish(finalState string) {
	e.Pending = ""
	var count int
	var bytes int64
	for _, b := range e.Bites {
		if !b.Gone {
			count++
			bytes += b.Bytes
		}
	}
	if count == 0 {
		e.State = finalState
		e.DigestPaused = false
		e.Note = ""
	} else {
		e.State = StateInStomach
		e.Bytes = bytes
	}
}

// Check all ancestor components through pinned directory descriptors.
// The kernel also enforces exclusive destination creation at rename time.
func parentDir(base, p string) (*fsops.Dir, error) {
	root, err := fsops.OpenRoot(base)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	rel, err := filepath.Rel(base, filepath.Dir(p))
	if err != nil {
		return nil, err
	}
	if rel == "." {
		rel = ""
	}
	return root.OpenDir([]byte(rel))
}

func moveExclusive(srcRoot, src, dstRoot, dst string, fp Fingerprint, feed *feedSelection) error {
	from, err := parentDir(srcRoot, src)
	if err != nil {
		return err
	}
	defer from.Close()
	to, err := parentDir(dstRoot, dst)
	if err != nil {
		return err
	}
	defer to.Close()
	if feed != nil {
		parent, _, err := from.Stat()
		if err != nil || feed.Path != src || !feed.parent(parent.Device, parent.Inode) || !feed.matches(fp) {
			return errFeedChanged
		}
	}
	if err := checkMoveSource(from, src, fp); err != nil {
		return err
	}
	if err := fsops.RenameNoReplace(from, filepath.Base(src), to, filepath.Base(dst)); err != nil {
		return err
	}
	if err := fsops.DurableDir(to); err != nil {
		return fmt.Errorf("同步目标目录: %w", err)
	}
	return fsops.DurableDir(from)
}

func checkMoveSource(from *fsops.Dir, src string, fp Fingerprint) error {
	id, token, blocked, err := from.StatEntryWithBlocked(filepath.Base(src))
	if err != nil {
		return err
	}
	if blocked || id.Inode != fp.Inode || id.Device != fp.Device || (id.Kind != "regular" && id.Kind != "directory") ||
		(id.Kind == "directory") != fp.IsDir || token.Size != fp.Size || token.MTimeNS != fp.ModTime.UnixNano() || token.CTimeNS != fp.ChangeNS {
		return errors.New("文件已变化或无法安全移动")
	}
	return nil
}

// Remove only the named child of a validated entry directory. If necessary,
// make read-only cache folders writable inside the same confined root.
func removeStored(p string, expected Fingerprint) error {
	root, err := os.OpenRoot(filepath.Dir(p))
	if err != nil {
		return err
	}
	defer root.Close()
	name := filepath.Base(p)
	info, err := root.Lstat(name)
	if err != nil {
		return err
	}
	current := filePrint(p, info)
	if !expected.sameObject(current) || expected.Tree != "" && (expected.ChangeNS != current.ChangeNS ||
		expected.Size != current.Size || !expected.ModTime.Equal(current.ModTime)) {
		return errors.New("删除前发现暂存文件发生变化")
	}
	if !expected.IsDir {
		return root.Remove(name)
	}
	if err := root.RemoveAll(name); err == nil {
		return nil
	}
	_ = fs.WalkDir(root.FS(), name, func(path string, d fs.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			_ = root.Chmod(path, 0700)
		}
		return nil
	})
	return root.RemoveAll(name)
}

// Audit checks a snapshot without replaying pending moves, creating a
// lock file or rewriting an older ledger. In-flight entries stay disputed.
func Audit(env *Env) ([]Skip, error) {
	l, err := loadLedger(env)
	if err != nil {
		return nil, err
	}
	return auditInventory(env, l)
}

func auditInventory(env *Env, l *Ledger) ([]Skip, error) {
	issues, _, err := reviewInventory(env, l)
	return issues, err
}

// reviewInventory is read-only, including with respect to its ledger argument.
// Count paths independently; one changed sibling must not clear another.
func reviewInventory(env *Env, l *Ledger) ([]Skip, int, error) {
	if !plainPath(env.stomachDir(), true) {
		return nil, 0, errors.New("暂存目录经过符号链接")
	}
	issues := []Skip{}
	deviceChanges := 0
	expected := map[string]bool{}
	for _, e := range l.Entries {
		if e.State != StateInStomach {
			continue
		}
		for _, b := range e.Bites {
			if b.Gone {
				continue
			}
			expected[b.Stored] = true
			if e.Pending != "" || b.PendingTo != "" {
				issues = append(issues, Skip{ID: e.ID, Title: e.Title, Path: b.Stored, Why: "操作尚未完成，已保留待核对"})
				continue
			}
			if err := env.checkStored(e.ID, &b); err != nil {
				if errors.Is(err, errStoredReplaced) {
					if _, ok := env.verifiedDeviceChange(e.ID, b); ok {
						deviceChanges++
						continue
					}
					if current, statErr := fingerprint(b.Stored); statErr == nil && current.Device != b.Print.Device && current.Inode == b.Print.Inode {
						err = errors.New("设备号有变化，暂未通过完整核对。原样保留，未确认文件被替换。")
					}
				}
				issues = append(issues, Skip{ID: e.ID, Title: e.Title, Path: b.Stored, Why: err.Error()})
			}
		}
	}
	dirs, err := os.ReadDir(env.stomachDir())
	if errors.Is(err, os.ErrNotExist) {
		return issues, deviceChanges, nil
	}
	if err != nil {
		return nil, 0, err
	}
	for _, dir := range dirs {
		if !dir.IsDir() {
			continue
		}
		parent := filepath.Join(env.stomachDir(), dir.Name())
		files, err := os.ReadDir(parent)
		if err != nil {
			return nil, 0, err
		}
		for _, file := range files {
			p := filepath.Join(parent, file.Name())
			if !expected[p] {
				issues = append(issues, Skip{Path: p, Why: "缺少对应的账本记录，已原样保留"})
			}
		}
	}
	return issues, deviceChanges, nil
}
