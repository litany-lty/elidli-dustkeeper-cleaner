package forage

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

type DigestResult struct {
	Digested   []Entry `json:"digested"`
	Bytes      int64   `json:"bytes"`
	Errors     []Skip  `json:"errors"`
	FreeChange *int64  `json:"free_change,omitempty"`
}

// Clones, open handles and other concurrent writes can make this much
// smaller than the file sizes. Report the observed net change separately.
func freeSpace(home string) (int64, error) {
	var stat syscall.Statfs_t
	if err := syscall.Statfs(home, &stat); err != nil {
		return 0, err
	}
	return int64(stat.Bavail) * int64(stat.Bsize), nil
}

// A tier label alone cannot authorize unattended deletion, especially
// for entries staged by earlier versions with different cache rules.
func (env *Env) stagedCache(e *Entry) bool {
	if e.Tier != TierSnack || e.Kind != KindCache || len(e.Bites) != 1 {
		return false
	}
	b := &e.Bites[0]
	return !b.Gone && b.RestoredTo == "" && b.Print.IsDir && b.Print.Inode != 0 &&
		b.Print.Tree != "" && b.Print.Path == b.Orig && env.autoCache(b.Orig)
}

// Digest never automatically discards a disputed, changed or unaccounted
// object. A manual request applies to the specified entries only.
func Digest(env *Env, ids []string) (*DigestResult, error) {
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	return digestLocked(env, ids, nil)
}

func digestLocked(env *Env, ids []string, allowed func() bool) (*DigestResult, error) {
	l, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	env.choices.rememberRestores(l)
	want := map[string]bool{}
	for _, id := range ids {
		want[id] = true
	}
	auto := len(ids) == 0
	res := &DigestResult{Digested: []Entry{}, Errors: []Skip{}}
	var due []*Entry
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.State != StateInStomach {
			continue
		}
		if auto {
			if e.DigestPaused || !env.stagedCache(e) || e.DigestAt.IsZero() || env.Now().Before(e.DigestAt) {
				continue
			}
		} else if !want[e.ID] {
			continue
		}
		e.Pending = "digest"
		e.DigestPaused = true
		due = append(due, e)
	}
	if len(due) == 0 {
		return res, nil
	}
	before, statErr := freeSpace(env.Home)
	if err := saveLedger(env, l); err != nil {
		return nil, err
	}
	for _, e := range due {
		e.Note = "文件状态有变化，已暂停自动消化"
		for i := range e.Bites {
			b := &e.Bites[i]
			if b.Gone {
				continue
			}
			if err := env.digestBite(e, b, auto, allowed); err != nil {
				res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Path: b.Stored, Why: err.Error()})
				continue
			}
			b.Gone = true
			res.Bytes += b.Bytes
		}
		e.finish(StateDigested)
		if e.State == StateDigested {
			_ = os.Remove(filepath.Join(env.stomachDir(), e.ID))
			res.Digested = append(res.Digested, *e)
			appendLog(env, "digest", map[string]any{"entry": e.ID, "title": e.Title, "bytes": e.Bytes})
		}
	}
	if res.Bytes > 0 && statErr == nil {
		if after, err := freeSpace(env.Home); err == nil {
			delta := after - before
			res.FreeChange = &delta
		}
	}
	return res, saveLedger(env, l)
}

func (env *Env) digestBite(e *Entry, b *Bite, auto bool, allowed func() bool) error {
	if err := env.checkStored(e.ID, b); err != nil {
		return err
	}
	if e.Kind == kindFrames {
		if auto || b.Print.Tree == "" || b.Print.Path != b.Orig || !env.frameReferenceOK(b.Orig, e.KeepPath, e.ContentHash) {
			return errors.New("原路径已受保护或参考视频已变化，请先恢复渲染帧")
		}
	} else if env.isProtected(b.Orig) {
		return errors.New("原路径已受保护")
	}
	if auto || b.Print.Tree != "" || e.Kind == kindDiskCache {
		if e.Kind == KindDuplicate {
			if why := env.duplicateRisk(Candidate{KeepPath: e.KeepPath, ContentHash: e.ContentHash}, b.Stored); why != "" {
				return errors.New(why)
			}
		}
		if e.Tier == TierSnack || e.Kind == kindDiskCache || e.Kind == kindFrames {
			if why := env.activityRisk(b.Stored, b.Print.IsDir, activeWindow); why != "" {
				return errors.New(why)
			}
		}
		var format cacheFormat
		if e.Kind == kindDiskCache || env.stagedCache(e) {
			if hide, demote := env.choices.decision(b.Print, TierSnack); hide || demote || env.inCheckout(b.Orig) || !plainPath(b.Orig, true) {
				return errors.New("原位置已保留、恢复或与项目关联")
			}
			rel, err := filepath.Rel(env.Home, b.Orig)
			format = cacheFormatFor(rel)
			if err != nil || format == "" || b.Print.Tree == "" || b.Print.Path != b.Orig {
				return errors.New("无法确认暂存缓存的来源")
			}
		}
		// Recheck the tree after the activity probe. An open writer may
		// have continued updating a file after the move.
		m := measureTree(b.Stored, time.Now().Add(15*time.Second), nil, format, nil)
		if !m.Complete || m.Unsafe != "" || b.Print.Tree != "" && !b.Print.matches(m.Print) || !b.Print.ModTime.Equal(m.Print.ModTime) || b.Print.Size != m.Print.Size ||
			m.Newest.After(e.EatenAt) || m.Bytes != b.Bytes {
			return errors.New("暂存内容已变化或无法完整确认")
		}
		if format != "" && (m.Files == 0 || m.UnknownContent || m.Links || m.HasUserState || len(m.Repos) != 0) {
			return errors.New("暂存缓存需要重新核对")
		}
		if e.Kind == kindFrames && (m.Links || m.HasUserState || !env.frameReferenceOK(b.Orig, e.KeepPath, e.ContentHash)) {
			return errors.New("暂存帧或参考视频发生变化，已保留")
		}
	}
	if allowed != nil && (!allowed() || env.isProtected(b.Orig)) {
		return errors.New("可用空间或保护设置已变化")
	}
	return removeStored(b.Stored, b.Print)
}
