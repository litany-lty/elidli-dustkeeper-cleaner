package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"path/filepath"
	"time"
)

// Distinct opt-in. The older renewal, snack, archive and pressure grants
// never reach this worker. Persist only hashed file witnesses and clocks.
// A cache being written cannot disqualify stable records in a different app.
const (
	webWatchTime    = 7 * archiveDay
	webMaxGap       = 4 * archiveDay
	webPeriod       = 12 * time.Hour
	webMaxAutoBatch = 1024
)

type WebResult struct {
	Checked       time.Time `json:"checked"`
	Watching      int       `json:"watching"`
	ObservedBytes int64     `json:"observed_bytes"`
	Deleted       int64     `json:"deleted_bytes"`
	Count         int       `json:"deleted_count"`
	Skipped       int       `json:"skipped"`
	Limited       bool      `json:"limited"`
}

type webVisit struct {
	First  int64 `json:"first"`
	Last   int64 `json:"last"`
	Checks int   `json:"checks"`
}
type webHistory = trackingHistory[WebResult, webVisit]

func (r WebResult) observations() (time.Time, int) {
	if r.ObservedBytes < 0 || r.Deleted < 0 {
		return time.Time{}, 0
	}
	return r.Checked, r.Watching
}

func (e *Env) webHistoryPath() string {
	if e.profileScripts {
		return filepath.Join(e.DataDir, "profile-scripts-watch.json")
	}
	return filepath.Join(e.DataDir, "web-watch.json")
}

// Changing a protection restarts observation even when a user protects
// and unprotects a path between two scheduled checks.
func (e *Env) freshWebHistory() webHistory {
	f, _ := fingerprint(e.preferencesPath())
	scope := e.watchConsent()
	if e.profileScripts {
		scope = "split-script-v1/" + scope
	}
	grant := fmt.Sprintf("%q/%d/%d/%q/%q", scope, f.Inode, f.ChangeNS, e.Config.Protect, e.Config.ProjectRoots)
	return webHistory{Scope: fmt.Sprintf("%x", sha256.Sum256([]byte("web-1/"+grant))), Seen: map[string]webVisit{}}
}
func (e *Env) readWebHistory() (webHistory, error) {
	return e.freshWebHistory().resume(e.webHistoryPath(), e.Now(), webMaxGap, webGlobalLimit, true,
		errors.New("应用网页缓存观察记录无效，已暂停本项清理"), func(v webVisit, checked time.Time) bool { return v.within(1, checked, 100000) })
}

// Only the normal heartbeat can call this with a current grant. A read-only
// survey never starts observation and never advances this countdown.
func MaintainWeb(env *Env, budget time.Duration) (*WebResult, error) {
	e := *env
	e.profileScripts = false
	return maintainWebScope(&e, budget)
}
func maintainWebScope(env *Env, budget time.Duration) (*WebResult, error) {
	e := *env
	grant := e.watchConsent()
	if grant == "" || budget <= 0 {
		return nil, nil
	}
	if _, real := e.Sys.(realSystem); real && e.compilerBase() == "" {
		return nil, nil
	}
	policy := maintenancePolicy{webPeriod, func() bool { return e.watchConsent() == grant && !e.webObservationHolds() }, errCareChanged}
	return maintain(&e, budget, policy, e.readWebHistory, func(p *historyPass[WebResult, webVisit]) (*WebResult, error) {
		h, next := p.old, &p.next
		now, deadline, l := p.now, p.deadline, p.ledger
		valid := e.changeGuard([]string{e.configPath(), e.ledgerPath(), e.preferencesPath(), e.webHistoryPath(), e.webObservationPath()}, deadline, func() bool { return e.watchConsent() == grant })
		check := func() error {
			if valid() != nil || !p.before.reviewUnchanged(l) {
				return errCareChanged
			}
			return nil
		}

		r := &next.Last
		r.Checked = now
		sets, survey := e.scanWeb(now, deadline)
		r.Limited = survey.Limited
		r.Skipped = survey.Busy
		left := webMaxAutoBatch
		if _, real := e.Sys.(realSystem); real {
			// A per-file positive holder witness costs a system-wide probe.
			// Keep the heartbeat quiet. Unselected, still eligible entries retain
			// their clocks, but never a stored instruction to delete a path.
			left = webProbeLimit(time.Until(deadline))
		}
		var scriptRemaining int64 = 128 << 20
		for _, set := range sets {
			if valid() != nil {
				return r, errCareChanged
			}
			due := map[string]bool{}
			for _, x := range set.items {
				if now.Sub(x.used) < webAutoIdle {
					continue
				}
				prior, seen := h.Seen[x.stamp]
				visit := prior.advance(now, seen && time.Unix(0, prior.First).Sub(x.used) >= webAutoIdle)
				ok := visit.Checks >= 3 && now.UnixNano()-visit.First >= int64(webWatchTime)
				if ok && left > 0 && (!e.profileScripts || x.file.bytes <= scriptRemaining) {
					if e.profileScripts {
						scriptRemaining -= x.file.bytes
					}
					due[x.stamp] = true
					left--
					continue
				}
				if ok {
					r.Limited = true
				}
				next.Seen[x.stamp] = visit
				r.ObservedBytes += x.file.bytes
			}
			if len(due) == 0 {
				continue
			}
			// Rebuild the exact subset just before preflight. Neither persisted keys
			// nor entries in another directory can supply a name.
			expected := set.selected(due, now)
			if err := check(); err != nil {
				return r, err
			}
			fresh, err := e.inspectWeb(set.loc, now, deadline)
			if err != nil {
				r.Skipped++
				continue
			}
			current := fresh.selected(due, now)
			if current.id != expected.id || len(current.items) != len(due) {
				r.Skipped++
				continue
			}
			n, issue := e.finishWeb(current, deadline, grant, l, check)
			r.Deleted += n
			// finishWeb is strictly ordered. Only the prefix that was
			// successfully unlinked is counted when a later witness changes.
			accounted := n
			for _, item := range current.items {
				if accounted < item.file.bytes {
					break
				}
				accounted -= item.file.bytes
				r.Count++
			}
			if issue != nil || n != current.bytes {
				r.Skipped++
				if e.profileScripts {
					r.Limited = true
					break
				}
			}
		}
		r.Watching = len(next.Seen)
		if err := check(); err != nil {
			return r, err
		}
		return r, writeJSON(e.webHistoryPath(), next)
	})
}

func webProbeLimit(remaining time.Duration) int {
	if remaining <= 3*time.Second {
		return 0
	}
	return min(16, int((remaining-3*time.Second)/time.Second))
}
