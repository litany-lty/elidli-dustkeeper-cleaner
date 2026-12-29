package forage

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"dustkeeper/internal/assess"
)

// A separate opt-in. The first observation can never delete anything.
// Existing stomach entries and manual IDs are deliberately outside this API.
const (
	renewalIdle     = 7 * 24 * time.Hour
	renewalObserve  = 24 * time.Hour
	renewalInterval = 6 * time.Hour
)

type RenewalResult struct {
	Checked       time.Time `json:"checked"`
	Watching      int       `json:"watching"`
	ObservedBytes int64     `json:"observed_bytes"`
	Count         int       `json:"deleted_count"`
	Deleted       int64     `json:"deleted_bytes"`
	Skipped       int       `json:"skipped"`
	Limited       bool      `json:"limited"`
	FreeChange    *int64    `json:"free_change,omitempty"`
}

type renewalHistory = trackingHistory[RenewalResult, time.Time]

func (r RenewalResult) observations() (time.Time, int) { return r.Checked, r.Watching }

type RenewalForecast struct {
	Days     int       `json:"days"`
	Watching bool      `json:"watching"`
	Earliest time.Time `json:"earliest"`
}

func renewalScope(token string) string {
	// Keep paths, file names, and the opt-in UUID out of the observation file.
	return fmt.Sprintf("%x", sha256.Sum256([]byte("renewable-v1/"+token)))
}

func (e *Env) renewalPath() string { return filepath.Join(e.DataDir, "renewal.json") }

func (e *Env) readRenewal() (renewalHistory, error) {
	empty := renewalHistory{Scope: renewalScope(e.Config.renewableConsent()), Seen: map[string]time.Time{}}
	return empty.resume(e.renewalPath(), e.Now(), renewalIdle, 1024, false, errors.New("观察记录异常，保留所有闲置缓存"), validWatchTime)
}

type renewableProof struct {
	key    string
	latest time.Time
}

func proofOf(kind, identity string, last time.Time) renewableProof {
	if last.IsZero() || identity == "" {
		return renewableProof{}
	}
	k := sha256.Sum256([]byte(fmt.Sprintf("stable-v1/%s/%s/%d", kind, identity, last.UnixNano())))
	return renewableProof{fmt.Sprintf("%x", k), last}
}

func (p renewableProof) forecast(w renewalHistory, now time.Time) *RenewalForecast {
	if p.key == "" || p.latest.IsZero() || p.latest.After(now) {
		return nil
	}
	first, found := w.Seen[p.key]
	if !found || first.Before(p.latest) || first.After(now) {
		first = now
		found = false
	}
	next := first.Add(renewalObserve)
	if idle := p.latest.Add(renewalIdle); idle.After(next) {
		next = idle
	}
	return &RenewalForecast{Days: daysSince(now, p.latest), Watching: found, Earliest: next}
}

// Download archives (including npm and pip) can be the last usable offline
// artifact. Only the older, separately authorised policies cover those.
func renewalFormat(f cacheFormat) bool {
	switch f {
	case goBuild, pythonBytecode, cyclesKernels:
		return true
	}
	return false
}

// The recovery window explicitly chosen for daily Go caches wins over
// overlapping instant policies, even if the disk is under pressure.
func (c Config) directCache(f cacheFormat) bool {
	return renewalFormat(f) && (f != goBuild || c.snackConsent() == "")
}

func (e *Env) renewalHome(t diskTarget, m Measure, deadline time.Time) renewableProof {
	if !e.Config.directCache(t.format) || m.otherOwner || !m.Complete || m.Files == 0 || m.Print.Tree == "" || m.Print.Path != t.path || m.Links || m.HasUserState || m.Unsafe != "" || m.UnknownContent || len(m.Repos) != 0 || time.Now().After(deadline) {
		return renewableProof{}
	}
	// cacheRisk already checked the fixed location, tree, age, visible
	// processes, exclusions and restore history. Require positive layout
	// evidence in addition to the expected file names.
	latest := m.lastChange()
	switch t.format {
	case goBuild:
		ev, recent := readCompilerLayout(e, filepath.Dir(t.path), t.path, true, deadline)
		if recent || ev.Bytes != m.Bytes {
			return renewableProof{}
		}
		if ev.recentAt.After(latest) {
			latest = ev.recentAt
		}
	case cyclesKernels:
		if !renewMetalLibraries(t.path, m.Files, deadline) {
			return renewableProof{}
		}

	}
	if _, native := e.Sys.(realSystem); native {
		ctx, cancel := context.WithDeadline(context.Background(), deadline)
		defer cancel()
		u := assess.ProbeLastUsed(ctx, t.path, nil)
		if u.Status == "observed" && u.At.After(latest) {
			latest = u.At
		}
	} else if u, ok := e.Sys.LastUsed(t.path); ok && u.After(latest) {
		latest = u
	}
	if time.Now().After(deadline) || e.Now().Sub(latest) < diskIdle {
		return renewableProof{}
	}
	return proofOf("home", releaseID(time.Unix(1, 0), m), latest)
}

// Automatic Cycles cleanup is stricter than the manual inventory. Only
// compiled Metal libraries with matching container lengths qualify. Keep
// opaque binary blobs and unknown target layouts for manual review.
func renewMetalLibraries(root string, expected int, deadline time.Time) bool {
	dirs, ok := apkEntries(root, 64)
	if !ok || expected <= 0 {
		return false
	}
	for _, d := range dirs {
		if !d.IsDir() || !strings.HasPrefix(d.Name(), "Apple_") || time.Now().After(deadline) {
			return false
		}
		dir := filepath.Join(root, d.Name())
		files, ok := apkEntries(dir, 4096)
		if !ok || len(files) == 0 {
			return false
		}
		for _, item := range files {
			if time.Now().After(deadline) || item.IsDir() || filepath.Ext(item.Name()) != ".metallib" {
				return false
			}
			file, fp, ok := localReviewFile(filepath.Join(dir, item.Name()), 1<<30)
			if !ok {
				return false
			}
			var header [24]byte
			_, err := io.ReadFull(file, header[:])
			file.Close()
			if err != nil || fp.Size < 88 || string(header[:4]) != "MTLB" || binary.LittleEndian.Uint64(header[16:24]) != uint64(fp.Size) || !unchangedLocal(fp) {
				return false
			}
			expected--
		}
	}
	return expected == 0
}

func (m *compilerManifest) proof() renewableProof { return proofOf("compiler", m.stable, m.recentAt) }

func (e *Env) watchGuard(g *autoGrant, root string, deadline time.Time) func() error {
	return e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.ledgerPath()}, deadline, func() bool { return g.current(e.Config) && !e.isProtected(root) })
}

func (e *Env) changeGuard(paths []string, deadline time.Time, permitted func() bool) func() error {
	// Before each unlink detect a replacement of config or protections, even
	// after a long preflight. Keep this check local to the current job.
	blocked := errors.New("授权、保护范围或文件状态有变化，已停止")
	var witnesses []Fingerprint
	if e.fromDisk {
		for _, p := range paths {
			fp, err := fingerprint(p)
			if os.IsNotExist(err) {
				fp = Fingerprint{Path: p}
			} else if err != nil || fp.IsDir {
				return func() error { return blocked }
			}
			witnesses = append(witnesses, fp)
		}
	}
	return func() error {
		if !permitted() || time.Now().After(deadline) {
			return blocked
		}
		for _, want := range witnesses {
			fp, err := fingerprint(want.Path)
			if os.IsNotExist(err) && want.Inode == 0 {
				continue
			}
			if err != nil || !fp.matches(want) {
				return blocked
			}
		}
		return nil
	}
}

// MaintainRenewable runs only from the ordinary periodic tick with a live
// opt-in. Recreate all locations and identities from the current machine.
// A history file supplies a time observation only, never a target.
func MaintainRenewable(env *Env, budget time.Duration) (*RenewalResult, error) {
	return maintainRenewable(env, budget, nil)
}

// A goal pass is an additional, scoped consumer of mature observations.
// It never creates, refreshes or shortens the regular observation history.
func maintainRenewable(env *Env, budget time.Duration, guard *guardFence) (*RenewalResult, error) {
	grant := &autoGrant{id: env.Config.renewableConsent(), renew: true, guard: guard}
	if !grant.current(env.Config) || budget <= 0 {
		return nil, nil
	}
	e := *env
	if _, real := e.Sys.(realSystem); real && e.compilerBase() == "" {
		return nil, nil
	}
	policy := maintenancePolicy{renewalInterval, func() bool { return grant.current(e.Config) }, errors.New("暂存记录待核对，跳过自动清理")}
	if guard != nil {
		policy.interval = 0
	}
	return maintain(&e, budget, policy, e.readRenewal, func(p *historyPass[RenewalResult, time.Time]) (*RenewalResult, error) {
		history, next := p.old, &p.next
		now, deadline, l := p.now, p.deadline, p.ledger
		r := RenewalResult{Checked: now}
		if l == nil {
			return &r, nil
		}
		before, statErr := freeSpace(e.Home)
		if statErr != nil {
			return nil, statErr
		}
		// Re-observe from scratch on every pass. Omitted or changed targets lose
		// their previous clock. A renewed token cannot inherit prior observations.
		consider := func(p renewableProof, n int64) bool {
			forecast := p.forecast(history, now)
			if forecast == nil || n <= 0 || time.Now().After(deadline) {
				return false
			}
			if len(next.Seen) >= 1024 {
				r.Limited = true
				return false
			}
			if !forecast.Watching || now.Before(forecast.Earliest) {
				start := now
				if forecast.Watching {
					start = history.Seen[p.key]
				}
				if _, ok := next.Seen[p.key]; !ok {
					next.Seen[p.key] = start
					r.ObservedBytes += n
				}
				return false
			}
			return true
		}
		l, res, err := grant.releaseCaches(&e, l, now, deadline, consider)
		r.Count, r.Deleted, r.Skipped = res.DeletedCount, res.DeletedBytes, len(res.Skipped)
		if err != nil {
			return &r, err
		}
		tmp := DiskReport{compilerOnly: true}
		if time.Now().Before(deadline) && grant.refresh(&e, l) && e.compilerBase() != "" {
			tmp.inspectTemporary(&e, deadline)
		}
		for _, w := range tmp.Items {
			for _, hint := range w.Evidence {
				if compilerTitle(hint.Kind) == "" || e.compilerRoot(hint.Path) != w.Path || time.Now().After(deadline) || !grant.refresh(&e, l) {
					continue
				}
				m, err := e.reviewedCompiler(w.Path, hint, now, deadline)
				if err != nil || hint.Kind == "go_build" && !new(archiveProof).goOutputs(hint.Path, deadline) || !consider(m.proof(), hint.Bytes) || !guard.fits(hint.Path, hint.Bytes, e.Config) {
					continue
				}
				m.guardFile = e.watchGuard(grant, w.Path, deadline)
				n, issue := e.finishCompiler(m, now, deadline, func() error {
					if !grant.refresh(&e, l) || e.isProtected(w.Path) || e.isProtected(hint.Path) || !e.compilerIdle(w.Path, hint.Path, deadline) {
						return errCareChanged
					}
					if h, d := e.choices.decision(Fingerprint{Path: hint.Path}, TierSnack); h || d {
						return errCareChanged
					}
					return m.guardFile()
				})
				guard.account(n)
				if guard != nil && (issue != nil || n != hint.Bytes) && guard.receipt.Reason == "" {
					guard.receipt.Reason = "changed"
				}
				if n > 0 {
					r.Deleted += n
					appendLog(&e, "renew_compiler", map[string]any{"kind": hint.Kind, "bytes": n, "complete": issue == nil})
				}
				if issue != nil || n != hint.Bytes {
					r.Skipped++
				} else {
					r.Count++
				}
			}
		}
		if free, err := freeSpace(e.Home); err == nil {
			delta := free - before
			r.FreeChange = &delta
		}
		r.Watching = len(next.Seen)
		r.Limited = r.Limited || time.Now().After(deadline) || len(tmp.Notes) > 0
		if !grant.refresh(&e, l) {
			r.Limited = true
			return &r, nil
		}
		if guard != nil {
			return &r, nil
		}
		next.Last = r
		return &r, writeJSON(e.renewalPath(), next)
	})
}
