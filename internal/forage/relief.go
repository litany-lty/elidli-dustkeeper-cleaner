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
	grant := &autoGrant{id: env.Config.reliefConsent(), low: low}
	if !grant.current(env.Config) || !low() {
		return r, nil
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if !grant.current(env.Config) || !low() {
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
	_, r.ReleaseResult, err = grant.releaseCaches(env, ledger, time.Time{}, deadline, nil)
	if err != nil {
		return r, err
	}
	r.Incomplete = time.Now().After(deadline)
	if after, err := freeSpace(env.Home); err == nil && statErr == nil {
		delta := after - before
		r.FreeChange = &delta
	}
	return r, nil
}

// Both urgent relief and scheduled renewal operate only on a fresh,
// verified cache. A renewal additionally needs its own mature observation.
// The consumer never receives an old stomach entry as a deletion target.
func (g *autoGrant) releaseCaches(e *Env, l *Ledger, at, deadline time.Time, mature func(renewableProof, int64) bool) (*Ledger, ReleaseResult, error) {
	result := ReleaseResult{Skipped: []ReleaseSkip{}}
	if g == nil || g.sorting != nil || !g.immediate() || g.renew && g.low != nil || g.renew != (mature != nil) {
		return l, result, errCareChanged
	}
	for _, t := range e.diskTargets(deadline) {
		if !e.Config.directCache(t.format) {
			continue
		}
		if time.Now().After(deadline) || !g.refresh(e, l) {
			break
		}
		m := e.measurePath(t.path, deadline, nil)
		if !g.renew {
			at = e.Now()
		}
		if e.cacheRisk(t.path, m, at, deadline) != "" {
			continue
		}
		reason := "空间不足，自动清理已核对的可再生缓存"
		if g.renew {
			if !mature(e.renewalHome(t, m, deadline), m.Bytes) || !g.guard.fits(t.path, m.Bytes, e.Config) {
				continue
			}
			reason = "连续核实的闲置可再生缓存"
		}
		if !g.refresh(e, l) || time.Now().After(deadline) {
			break
		}
		c := cacheCandidate(t, m, releaseID(at, m), reason)
		res, err := releaseChosen(e, []Candidate{c}, &ReleaseResult{}, g)
		if err != nil {
			return l, result, err
		}
		if guard := g.guard; guard != nil {
			if guard.partial > 0 && res.DeletedCount == 0 {
				res.DeletedBytes = guard.partial
			}
			guard.account(res.DeletedBytes)
			if len(res.Skipped) > 0 && guard.receipt.Reason == "" {
				guard.receipt.Reason = "changed"
			}
		}
		result.DeletedBytes += res.DeletedBytes
		result.DeletedCount += res.DeletedCount
		result.Skipped = append(result.Skipped, res.Skipped...)
		l, err = loadLedger(e)
		if err != nil || !careReady(l) {
			return l, result, errors.New("上次操作尚未完成，已停止")
		}
	}
	return l, result, nil
}
