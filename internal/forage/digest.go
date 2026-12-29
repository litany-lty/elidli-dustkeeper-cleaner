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
	return !b.Gone && b.RestoredTo == "" && b.PendingTo == "" && b.Print.IsDir && b.Print.Inode != 0 &&
		b.Print.Tree != "" && b.Print.Path == b.Orig && env.autoCache(b.Orig)
}

// A restore may rescue a legacy item even when the old ledger lacks a
// fingerprint. Never learn the identity of a deletion target from its current
// occupant. Require the staged identity for every remaining member first.
func (b Bite) recordedForRemoval() bool {
	return b.TwinRestoreNS == 0 && b.Print.Inode != 0 && b.Print.Tree != "" && b.Print.Path == b.Orig && b.PendingTo == "" && b.RestoredTo == ""
}
func (e Entry) missingRemovalProof() bool {
	for _, b := range e.Bites {
		if !b.Gone && !b.recordedForRemoval() {
			return true
		}
	}
	return false
}

const restoreOnlyReason = "暂存时的记录不完整，已整组保留。可以先恢复原位，再重新检查。"

// Digest never automatically discards a disputed, changed or unaccounted
// object. A manual request applies to the specified entries only.
func Digest(env *Env, ids []string) (*DigestResult, error) {
	var grant *autoGrant
	if len(ids) == 0 {
		grant = env.Config.snacks()
		if !grant.current(env.Config) {
			return emptyDigest(), nil
		}
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	return digestLocked(env, ids, grant, nil)
}

func emptyDigest() *DigestResult {
	return &DigestResult{Digested: []Entry{}, Errors: []Skip{}}
}

// Relief processes one verified cache at a time. Confirm the fresh move
// survived the round trip through the ledger, including the exact object.
func freshReliefEntry(e *Entry, staged []Entry) bool {
	if len(staged) != 1 || len(staged[0].Bites) != 1 || len(e.Bites) != 1 || e.Kind != kindDiskCache ||
		e.Tier != TierMeal || e.SnackMarker != "" || !e.DigestPaused || e.Pending != "" {
		return false
	}
	want := staged[0]
	b, moved := e.Bites[0], want.Bites[0]
	return e.ID == want.ID && e.BatchID == want.BatchID && e.CandidateID == want.CandidateID &&
		e.EatenAt.Equal(want.EatenAt) && e.Bytes == want.Bytes &&
		!b.Gone && b.PendingTo == "" && b.RestoredTo == "" && b.Orig == moved.Orig &&
		b.Stored == moved.Stored && b.Bytes == moved.Bytes && b.Print.matches(moved.Print)
}

func digestLocked(env *Env, ids []string, grant *autoGrant, staged []Entry) (*DigestResult, error) {
	auto := len(ids) == 0
	res := emptyDigest()
	if auto && (grant == nil || grant.immediate() || !grant.current(env.Config)) {
		return res, nil
	}
	l, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	env.choices.rememberRestores(l)
	want := map[string]bool{}
	for _, id := range ids {
		want[id] = true
	}
	var due []*Entry
	dishFences := map[*Entry]func(int) bool{}
	for i := range l.Entries {
		e := &l.Entries[i]
		if e.State != StateInStomach {
			continue
		}
		if auto {
			if e.DigestPaused || !env.scheduledSnack(e) || env.Now().Before(e.DigestAt) {
				continue
			}
		} else if !want[e.ID] {
			continue
		} else if grant != nil && grant.sorting != nil {
			if !grant.current(env.Config) || grant.sorting.entry == nil || e.ID != grant.sorting.entry.ID || !grant.sorting.matches(e, grant.id, env.Now()) {
				continue
			}
		} else if grant != nil && (!grant.immediate() || !freshReliefEntry(e, staged)) {
			res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Why: "无法确认是此次刚暂存的缓存"})
			continue
		}
		if env.Config.held(e.ID) {
			res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Why: "已设为一直保留，可先恢复原位"})
			continue
		}
		if e.missingRemovalProof() {
			res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Why: restoreOnlyReason})
			continue
		}
		if e.Kind == kindWorkDish || e.Dish != nil {
			var valid func(int) bool
			if !auto && grant == nil && e.Kind == kindWorkDish && e.Pending == "" {
				valid = env.reviewDishRelease(e)
			}
			if valid == nil {
				res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Why: "作品、交付物或占用有变化。整组暂存已保留，请先核对。"})
				continue
			}
			dishFences[e] = valid
		}
		e.SortMarker = "" // failure or interruption always retires the old grant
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
		beforeEntry := res.Bytes
		e.Note = "文件状态有变化，已暂停自动消化"
		for i := range e.Bites {
			b := &e.Bites[i]
			if b.Gone {
				continue
			}
			if check := dishFences[e]; check != nil && !check(i) {
				res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Why: "作品状态变化，停止处理本组余项。"})
				break
			}
			if err := env.digestBite(e, b, grant, l); err != nil {
				if env.step != nil && env.step.removedFilesBytes > 0 {
					res.Bytes += env.step.removedFilesBytes
					env.step.removedFilesBytes = 0
				}
				res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Path: b.Stored, Why: err.Error()})
				if e.Kind == KindDuplicate {
					for _, rest := range e.Bites[i+1:] {
						if !rest.Gone {
							res.Errors = append(res.Errors, Skip{ID: e.ID, Title: e.Title, Path: rest.Stored, Why: "同组有变化，已停止并保留余项。"})
						}
					}
					break
				}
				if e.Kind == kindWorkDish {
					break
				}
				continue
			}
			b.Gone = true
			res.Bytes += b.Bytes
		}
		e.finish(StateDigested)
		if e.State == StateDigested {
			_ = os.Remove(filepath.Join(env.stomachDir(), e.ID))
			res.Digested = append(res.Digested, *e)
		}
		if removed := res.Bytes - beforeEntry; removed > 0 {
			appendLog(env, "digest", map[string]any{"entry": e.ID, "title": e.Title, "bytes": removed, "automatic": grant != nil, "complete": e.State == StateDigested})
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

func (env *Env) digestBite(e *Entry, b *Bite, grant *autoGrant, l *Ledger) error {
	auto := grant != nil
	var duplicateFence func() error
	if e.Kind == KindDuplicate {
		// Ordinary single-group digest must not bypass a missing reference
		// proof. Legacy records require the separate, fresh two-ended review.
		if e.KeepPrint == nil || e.KeepPrint.Inode == 0 || e.KeepPrint.Tree == "" || e.KeepPrint.ChangeNS <= 0 ||
			env.excludedStored(b.Stored) || e.Held || e.ManualBlocked {
			return errors.New("缺少保留件指纹或已有保护。请先核对重复下载，暂存件已保留。")
		}
		duplicateFence = env.changeGuard([]string{env.configPath(), env.preferencesPath(), env.ledgerPath()}, time.Now().Add(90*time.Second), func() bool {
			return !env.Config.held(e.ID) && !env.excludedStored(b.Stored) && !env.isProtected(b.Orig) && !env.isProtected(e.KeepPath)
		})
		if err := duplicateFence(); err != nil {
			return err
		}
	}
	if env.Config.held(e.ID) {
		return errors.New("已设为一直保留，可先恢复原位")
	}
	if !b.recordedForRemoval() {
		return errors.New(restoreOnlyReason)
	}
	if err := env.checkStored(e.ID, b); err != nil {
		return err
	}
	if e.Kind == kindWorkDish {
		if auto || !env.heldWorkDish(e, b) {
			return errors.New("作品保护或交付物有变化，保留暂存，请先核对")
		}
	} else if e.Kind == kindFrames {
		if auto || b.Print.Tree == "" || b.Print.Path != b.Orig || !env.frameReferenceOK(b.Orig, e.KeepPath, e.ContentHash) {
			return errors.New("原路径已受保护或参考视频已变化，请先恢复渲染帧")
		}
	} else if env.isProtected(b.Orig) {
		return errors.New("原路径已受保护")
	}
	{
		if e.Kind == KindDuplicate {
			if b.Print.Tree == "" || b.Print.Path != b.Orig || overlaps(e.KeepPath, b.Orig) {
				return errors.New("缺少可靠的副本指纹或保留位置")
			}
			if why := env.duplicateRisk(Candidate{KeepPath: e.KeepPath, KeepPrint: e.KeepPrint, ContentHash: e.ContentHash}, b.Stored); why != "" {
				return errors.New(why)
			}
		}
		if e.Tier == TierSnack || e.Kind == kindDiskCache || e.Kind == kindDiskFile || e.Kind == kindFrames ||
			e.Kind == kindPartial || e.Kind == kindToolCache || e.Kind == kindBuildCache || e.Kind == KindDuplicate {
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
		if !m.Complete || m.Unsafe != "" || !b.Print.matches(m.Print) || !b.Print.ModTime.Equal(m.Print.ModTime) || b.Print.Size != m.Print.Size ||
			m.Newest.After(e.EatenAt) || m.Bytes != b.Bytes {
			return errors.New("暂存内容已变化或无法完整确认")
		}
		if format != "" && (m.Files == 0 || m.UnknownContent || m.Links || m.HasUserState || len(m.Repos) != 0) {
			return errors.New("暂存缓存需要重新核对")
		}
		if env.step != nil {
			if !m.Print.IsDir || !m.Complete || m.otherOwner || m.Links || m.Unsafe != "" || m.HasUserState || len(m.Repos) != 0 {
				return errCareChanged
			}
			return env.removeVerifiedCache(b, m, nil, l)
		}
		if auto && grant.sorting == nil {
			return env.removeVerifiedCache(b, m, grant, l)
		}
		if e.Kind == kindWorkDish && (!soundDish(m) || !env.heldWorkDish(e, b)) {
			return errDish
		}
		if e.Kind == kindFrames && (m.Links || m.HasUserState || !env.frameReferenceOK(b.Orig, e.KeepPath, e.ContentHash)) {
			return errors.New("暂存帧或参考视频发生变化，已保留")
		}
	}
	if auto && !grant.permits(env, l, b) {
		return errors.New("授权、空间或保护设置已变化")
	}
	if env.step != nil {
		return errCareChanged
	}
	if duplicateFence != nil {
		if err := duplicateFence(); err != nil {
			return err
		}
		if why := env.duplicateRisk(Candidate{KeepPath: e.KeepPath, KeepPrint: e.KeepPrint, ContentHash: e.ContentHash}, b.Stored); why != "" {
			return errors.New(why)
		}
		if err := duplicateFence(); err != nil {
			return err
		}
		if err := env.checkStored(e.ID, b); err != nil {
			return err
		}
		fp, err := fingerprint(e.KeepPath)
		prior := e.KeepPrint
		if err != nil || !prior.sameObject(fp) || fp.ChangeNS != prior.ChangeNS || fp.Size != prior.Size || !fp.ModTime.Equal(prior.ModTime) {
			return errors.New("删除前发现保留件有变化，已停止处理本组")
		}
	}
	return removeStored(b.Stored, b.Print)
}
