package forage

import (
	"errors"
	"syscall"
	"time"
)

// The menu bar samples frequently. The engine always checks the home
// volume again, without accepting a free-space value or path from the UI.
func lowSpace(free, total int64) bool {
	return total > 0 && free >= 0 && free <= total && (free < total/20 || free < 10*gb)
}

type ReliefResult struct {
	ReleaseResult
	Ran        bool `json:"ran"`
	Incomplete bool `json:"incomplete"`
}

func Relieve(env *Env, budget time.Duration) (*ReliefResult, error) {
	return relieve(env, budget, func() bool {
		var fs syscall.Statfs_t
		if syscall.Statfs(env.Home, &fs) != nil {
			return false
		}
		return lowSpace(int64(fs.Bavail)*int64(fs.Bsize), int64(fs.Blocks)*int64(fs.Bsize))
	})
}

func relieve(env *Env, budget time.Duration, low func() bool) (*ReliefResult, error) {
	if budget <= 0 {
		return nil, errors.New("自动清理需要有效的盘点时间")
	}
	r := &ReliefResult{ReleaseResult: ReleaseResult{Skipped: []ReleaseSkip{}}}
	if !env.Config.AutoRelief || !low() {
		return r, nil
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if !env.Config.AutoRelief || !low() {
		return r, nil
	}
	ledger, err := reconcile(env)
	if err != nil {
		return nil, err
	}
	env.choices.rememberRestores(ledger)
	before, statErr := freeSpace(env.Home)
	r.Ran = true
	deadline := time.Now().Add(budget)
	// The config can be edited outside the app. A newly protected path or
	// a disabled policy must take effect even during a long scan.
	allowed := func() bool {
		if !low() {
			return false
		}
		if env.fromDisk {
			if err := env.loadConfig(); err != nil || !env.Config.AutoRelief {
				return false
			}
			if err := env.loadProtection(); err != nil {
				return false
			}
			env.choices.rememberRestores(ledger)
		}
		return true
	}

	// A snack may already be staged by the regular timer. An empty ID
	// list would mean "all due", so name exactly one verified entry.
	for i := range ledger.Entries {
		e := &ledger.Entries[i]
		if e.State != StateInStomach || e.DigestPaused || !env.stagedCache(e) {
			continue
		}
		if time.Now().After(deadline) || !allowed() {
			break
		}
		d, err := digestLocked(env, []string{e.ID}, allowed)
		if err != nil {
			return r, err
		}
		r.DeletedBytes += d.Bytes
		r.DeletedCount += len(d.Digested)
		for _, issue := range d.Errors {
			r.Skipped = append(r.Skipped, ReleaseSkip{ID: issue.ID, Why: issue.Why})
		}
	}
	// Review-only targets, project dependencies, media and render
	// sequences never enter the automatic selection.
	for _, t := range env.diskTargets(deadline) {
		if t.format == "" {
			continue
		}
		if time.Now().After(deadline) || !allowed() {
			break
		}
		m := env.measurePath(t.path, deadline, nil)
		now := env.Now()
		if env.cacheRisk(t.path, m, now, deadline) != "" {
			continue
		}
		if !allowed() {
			break
		}
		c := cacheCandidate(t, m, releaseID(now, m), "空间不足，自动清理已核对的可再生缓存")
		result, err := releaseChosen(env, []Candidate{c}, &ReleaseResult{}, allowed)
		if err != nil {
			return r, err
		}
		r.DeletedBytes += result.DeletedBytes
		r.DeletedCount += result.DeletedCount
		r.Skipped = append(r.Skipped, result.Skipped...)
	}
	r.Incomplete = time.Now().After(deadline)
	if after, err := freeSpace(env.Home); err == nil && statErr == nil {
		delta := after - before
		r.FreeChange = &delta
	}
	return r, nil
}
