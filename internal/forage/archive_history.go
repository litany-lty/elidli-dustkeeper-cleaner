package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"time"
)

const (
	archiveInterval = 12 * time.Hour
	archiveDay      = 24 * time.Hour
	archiveGap      = 4 * archiveDay
	archiveWatch    = "observe-only"
)

type ArchiveGroup struct {
	EntryKey  string    `json:"entry_key,omitempty"`
	Kind      string    `json:"kind"`
	Checks    int       `json:"checks"`
	Earliest  time.Time `json:"earliest"`
	Protected bool      `json:"protected"`
	Bytes     int64     `json:"bytes"`
}
type ArchiveResult struct {
	Groups         []ArchiveGroup `json:"groups,omitempty"`
	Checked        time.Time      `json:"checked"`
	Until          *time.Time     `json:"until,omitempty"`
	Watching       int            `json:"watching"`
	ObservedBytes  int64          `json:"observed_bytes"`
	ProtectedBytes int64          `json:"protected_bytes"`
	Skipped        int            `json:"skipped"`
	Deleted        int64          `json:"deleted_bytes"`
	Count          int            `json:"deleted_count"`
	Limited        bool           `json:"limited"`
}

type archiveClock struct {
	First   time.Time `json:"first"`
	Counted time.Time `json:"counted"`
	Checks  int       `json:"checks"`
}
type archiveHistory struct {
	Scope string                  `json:"scope"`
	Last  *ArchiveResult          `json:"last,omitempty"`
	Seen  map[string]archiveClock `json:"seen"`
}

func (e *Env) archivePath() string { return filepath.Join(e.DataDir, "archives.json") }
func archiveScope(grant string) string {
	if grant == "" {
		return archiveWatch
	}
	return fmt.Sprintf("%x", sha256.Sum256([]byte("archive-v2/"+grant)))
}
func freshArchives(grant string) archiveHistory {
	return archiveHistory{Scope: archiveScope(grant), Seen: map[string]archiveClock{}}
}

func (e *Env) readArchives() (archiveHistory, error) {
	empty := freshArchives(e.Config.archiveConsent())
	invalid := errors.New("旧缓存观察记录无效，已停止本项清理")
	h, found, err := readObservation[archiveHistory](e.archivePath(), 1<<20, 0077, invalid, nil)
	if !found {
		return empty, err
	}
	if h.Scope == "" || h.Seen == nil || len(h.Seen) > 256 {
		return empty, invalid
	}
	if h.Scope != empty.Scope {
		return empty, nil
	}
	if h.Last == nil || h.Last.Checked.IsZero() || h.Last.Watching != len(h.Seen) || h.Last.ObservedBytes < 0 || h.Last.ProtectedBytes < 0 || h.Last.ProtectedBytes > h.Last.ObservedBytes {
		return empty, invalid
	}
	now := e.Now()
	if h.Scope == archiveWatch {
		if h.Last.Until == nil || !now.Before(*h.Last.Until) || h.Last.Until.Sub(h.Last.Checked) > 30*archiveDay {
			return empty, nil
		}
	} else if h.Last.Until != nil {
		return empty, invalid
	}
	for k, t := range h.Seen {
		span, steps := t.Counted.Sub(t.First), time.Duration(t.Checks-1)
		if steps == 0 && span != 0 || steps > 0 && span/(archiveGap+archiveDay) >= steps || h.Last.Checked.Sub(t.Counted) >= archiveDay {
			return empty, invalid
		}
		_, err := hex.DecodeString(k)
		if err != nil || len(k) != 64 || t.Checks < 1 || t.Checks > 100000 || t.First.IsZero() || t.Counted.After(h.Last.Checked) || t.Counted.Sub(t.First)/archiveDay < time.Duration(t.Checks-1) {
			return empty, invalid
		}
	}
	if now.Before(h.Last.Checked) || now.Sub(h.Last.Checked) > archiveGap {
		h.Seen = map[string]archiveClock{}
		if h.Scope != archiveWatch || now.Before(h.Last.Checked) {
			return empty, nil
		}
		h.Last = &ArchiveResult{Until: h.Last.Until}
	}
	return h, nil
}

func (h archiveHistory) describe(p *archiveProof, now time.Time) *ArchiveAdvice {
	x := p.advice()
	if h.Scope != archiveWatch && p.approved {
		x.Mode = "auto"
	} else if h.Last != nil && h.Last.Until != nil {
		x.Mode = "observe"
	}
	if p.protected {
		x.Mode = "protected"
	}
	c, ok := h.Seen[p.stamp]
	if !ok || c.First.Before(p.latest) || c.Counted.After(now) {
		return x
	}
	x.Checks = c.Checks
	x.First = tptr(c.First)
	x.Earliest = tptr(c.First.Add(time.Duration(x.Days) * archiveDay))
	return x
}

// Only distinct, day-spaced visits advance the clock. A scan for the
// interactive plan cannot create observations or call this transition.
func (h archiveHistory) visit(p *archiveProof, now time.Time) (archiveClock, bool) {
	c, ok := h.Seen[p.stamp]
	if !ok || c.First.Before(p.latest) || c.Counted.After(now) {
		return archiveClock{First: now, Counted: now, Checks: 1}, false
	}
	if now.Sub(c.Counted) >= archiveDay {
		c.Checks++
		c.Counted = now
	}
	return c, h.Scope != archiveWatch && !p.protected && c.Checks >= 3 && now.Sub(c.First) >= time.Duration(p.advice().Days)*archiveDay
}

func (e *Env) archiveCurrent(ledger *Ledger, grant string) bool {
	now := *e
	if now.fromDisk && now.loadConfig() != nil || now.Config.archiveConsent() != grant || now.loadProtection() != nil {
		return false
	}
	now.choices.rememberRestores(ledger)
	if !reflect.DeepEqual(e.choices, now.choices) || !reflect.DeepEqual(e.Config, now.Config) {
		return false
	}
	live, err := loadLedger(&now)
	if err != nil {
		return false
	}
	a, ea := json.Marshal(live)
	b, eb := json.Marshal(ledger)
	return ea == nil && eb == nil && bytes.Equal(a, b)
}

type archiveAction int

const (
	archivePeriodic archiveAction = iota
	archiveObserve
	archiveStop
)

// ObserveArchives can only create or stop a 30-day observation. It has no
// path, entry, permission or delete arguments. Switching to automatic mode
// always starts over with an independent opt-in and an empty clock.
func ObserveArchives(e *Env, budget time.Duration, stop bool) (*ArchiveResult, error) {
	a := archiveObserve
	if stop {
		a = archiveStop
	}
	return runArchives(e, budget, a)
}

func MaintainArchives(e *Env, budget time.Duration) (*ArchiveResult, error) {
	return runArchives(e, budget, archivePeriodic)
}

func runArchives(env *Env, budget time.Duration, action archiveAction) (*ArchiveResult, error) {
	e := *env
	if budget <= 0 {
		return nil, errArchiveChange
	}
	if _, real := e.Sys.(realSystem); real && e.compilerBase() == "" {
		if action == archivePeriodic {
			return nil, nil
		}
		return nil, errors.New("仅支持当前用户的默认暂存目录")
	}
	grant := e.Config.archiveConsent()
	if action != archivePeriodic && grant != "" {
		return nil, errors.New("请先关闭旧缓存自动清理")
	}
	if grant == "" && action == archivePeriodic {
		if _, err := os.Lstat(e.archivePath()); os.IsNotExist(err) {
			return nil, nil
		}
	}
	unlock, err := e.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if grant != e.Config.archiveConsent() {
		return nil, errArchiveChange
	}
	now := e.Now()
	if action == archiveStop {
		return &ArchiveResult{Checked: now}, stopObservation(e.archivePath(), archiveHistory{Scope: "off", Seen: map[string]archiveClock{}}, errArchiveChange)
	}
	old, err := e.readArchives()
	if err != nil {
		return nil, err
	}
	if action == archivePeriodic {
		if grant == "" && old.Last == nil {
			return nil, nil
		}
		if old.Last != nil && !old.Last.Checked.IsZero() && now.Sub(old.Last.Checked) < archiveInterval {
			return nil, nil
		}
	}
	r := &ArchiveResult{Checked: now}
	if grant == "" {
		if old.Last != nil && old.Last.Until != nil {
			r.Until = old.Last.Until
		} else {
			r.Until = tptr(now.Add(30 * archiveDay))
		}
	}
	l, _, err := e.reviewLedger(errArchiveChange)
	if err != nil {
		return nil, errArchiveChange
	}
	next := freshArchives(grant)
	deadline := time.Now().Add(budget)
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	open := e.reviewOpen(ctx)
	if open.Coverage != "visible_processes_only" {
		r.Limited = true
	}
	// Detect changes to the history or protections during a scan. The ledger
	// itself is checked separately, since selective trims update it.
	guard := e.changeGuard([]string{e.archivePath(), e.configPath(), e.preferencesPath()}, deadline, func() bool { return e.Config.archiveConsent() == grant })
	for i, v := range l.Entries {
		if time.Now().After(deadline) || len(next.Seen) >= 256 {
			r.Limited = true
			break
		}
		if e.archiveKind(v) == "" || grant != "" && !e.Config.approvedArchive(v.ID) {
			continue
		}
		p := e.proveArchive(v, open, deadline)
		if p == nil {
			r.Skipped++
			continue
		}
		clock, eligible := old.visit(p, now)
		if eligible && action == archivePeriodic && grant != "" {
			if guard() != nil || !e.archiveCurrent(l, grant) {
				return r, errArchiveChange
			}
			n, issue := e.trimArchive(l, i, p, grant, deadline)
			r.Deleted += n
			if issue != nil || n != p.bytes {
				r.Skipped++
				if !careReady(l) {
					return r, errArchiveChange
				}
			} else {
				r.Count++
			}
			continue
		}
		next.Seen[p.stamp] = clock
		r.Groups = append(r.Groups, ArchiveGroup{EntryKey: pathID(v.ID), Kind: p.kind, Checks: clock.Checks, Earliest: clock.First.Add(time.Duration(p.advice().Days) * archiveDay), Protected: p.protected, Bytes: p.bytes})
		r.ObservedBytes += p.bytes
		if p.protected {
			r.ProtectedBytes += p.bytes
		}
	}
	r.Watching = len(next.Seen)
	next.Last = r
	if guard() != nil || !e.archiveCurrent(l, grant) {
		return r, errArchiveChange
	}
	if err := writeJSON(e.archivePath(), next); err != nil {
		return r, err
	}
	return r, nil
}
