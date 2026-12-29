package forage

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// WebObservation is an inventory of the original cohort only. Stable counts
// verified, unchanged files, never permission to act on those files.
type WebObservation struct {
	Started       time.Time `json:"started"`
	Checked       time.Time `json:"checked"`
	Until         time.Time `json:"until"`
	Watching      int       `json:"watching"`
	ObservedBytes int64     `json:"observed_bytes"`
	Stable        int       `json:"stable"`
	StableBytes   int64     `json:"stable_bytes"`
	Missing       int       `json:"missing"`
	MissingBytes  int64     `json:"missing_bytes"`
	Busy          int       `json:"busy"`
	Limited       bool      `json:"limited"`
	PauseReason   string    `json:"pause_reason,omitempty"`
}

// A zero clock keeps membership when a file cannot be verified. It never
// preserves elapsed time: returning files start at check one.
type webObservedFile struct {
	Bytes  int64 `json:"bytes"`
	First  int64 `json:"first"`
	Last   int64 `json:"last"`
	Checks int   `json:"checks"`
}

type webObservationHistory struct {
	Scope string                     `json:"scope"`
	Last  *WebObservation            `json:"last,omitempty"`
	Files map[string]webObservedFile `json:"files"`
}

func (e *Env) webObservationPath() string { return filepath.Join(e.DataDir, "web-observe.json") }

// Legacy stamps are accepted only while their exact settings snapshot still matches.
func (e *Env) webObservationScope() string {
	cfg, _ := fingerprint(e.configPath())
	pref, _ := fingerprint(e.preferencesPath())
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("observe-web-v1/%q/%d/%d/%d/%d/%q/%q",
		e.Home, cfg.Inode, cfg.ChangeNS, pref.Inode, pref.ChangeNS, e.Config.Protect, e.Config.ProjectRoots))))
}

// Only used for read-only observation. Never reused by any deletion grant.
// Other cleanup switches may rewrite config.json without changing this scope.
// changeGuard still checks the entire file during each individual inspection.
func (e *Env) observationScope(web bool) string {
	pref, _ := fingerprint(e.preferencesPath())
	parts := []any{"observe-v2", web, e.Home, pref.Inode, pref.ChangeNS, e.Config.Protect, e.Config.ProjectRoots}
	if web {
		var raw struct {
			Web   *bool  `json:"auto_web"`
			Epoch string `json:"web_observation_epoch"`
		}
		if _, err := os.Lstat(e.configPath()); err == nil {
			const capBytes = 1 << 20
			data, _, ok := reviewBytes(e.configPath(), capBytes, nil)
			if !ok || json.Unmarshal(data, &raw) != nil {
				return e.webObservationScope()
			}
		} else if !os.IsNotExist(err) {
			return e.webObservationScope()
		}
		parts = append(parts, raw.Web != nil, raw.Epoch, e.Config.webConsent())
	}
	return updateHash(parts...)
}

func (e *Env) matchesObservation(recorded, current string) bool {
	return recorded == current || recorded == e.webObservationScope()
}

func (h webObservationHistory) summary() WebObservation {
	r := h.Last
	out := WebObservation{Started: r.Started, Checked: r.Checked, Until: r.Until, Busy: r.Busy, Limited: r.Limited}
	for _, f := range h.Files {
		if f.Checks == 0 {
			out.Missing++
			out.MissingBytes += f.Bytes
			continue
		}
		out.Watching++
		out.ObservedBytes += f.Bytes
		if f.Checks >= 3 && r.Checked.UnixNano()-f.First >= int64(webWatchTime) {
			out.Stable++
			out.StableBytes += f.Bytes
		}
	}
	return out
}

func webObservationTime(t time.Time) bool {
	return t.UnixNano() > 0 && time.Unix(0, t.UnixNano()).Equal(t)
}

func webObservationDigest(value string) bool {
	return len(value) == sha256.Size*2 && strings.Trim(value, "0123456789abcdef") == ""
}

func (h webObservationHistory) valid() bool {
	if h.Files == nil || len(h.Files) > webGlobalLimit {
		return false
	}
	r := h.Last
	if h.Scope == "off" {
		return r == nil && len(h.Files) == 0
	}
	if !webObservationDigest(h.Scope) || len(h.Files) == 0 || r == nil ||
		!webObservationTime(r.Started) || !webObservationTime(r.Until) || r.Until.Sub(r.Started) != observationWindow ||
		r.Checked.Before(r.Started) || !r.Checked.Before(r.Until) || r.Busy < 0 || r.Busy > 4096 {
		return false
	}
	for k, f := range h.Files {
		if !webObservationDigest(k) || f.Bytes <= 0 || f.Bytes > 1<<30 || f.Bytes%512 != 0 {
			return false
		}
		if f.First == 0 && f.Last == 0 && f.Checks == 0 {
			continue
		}
		if !(webVisit{f.First, f.Last, f.Checks}).within(r.Started.UnixNano(), r.Checked, 30) {
			return false
		}
	}
	return h.summary() == *r
}

var errWebObservation = errors.New("网页缓存观察记录无效，请先停止观察再重新开始")

func (e *Env) readWebObservation() (webObservationHistory, error) {
	h, _, err := readObservation(e.webObservationPath(), 16<<20, 0077, errWebObservation, webObservationHistory.valid)
	return h, err
}

// Check the hold independently of automatic settings. A damaged record or
// a clock that went backward cannot make a protected file available.
func (e *Env) activeWebObservation() (webObservationHistory, error) {
	h, err := e.readWebObservation()
	if err != nil || h.Last == nil {
		return webObservationHistory{}, err
	}
	now := e.Now()
	if !webObservationTime(now) || now.Before(h.Last.Checked) {
		return webObservationHistory{}, errWebObservation
	}
	if !now.Before(h.Last.Until) {
		return webObservationHistory{}, nil
	}
	return h, nil
}

func (e *Env) webObservationHolds() bool {
	h, err := e.activeWebObservation()
	return err != nil || h.Last != nil
}

func (e *Env) webObservationMembers() (map[string]bool, error) {
	h, err := e.activeWebObservation()
	if err != nil || h.Last == nil {
		return nil, err
	}
	members := make(map[string]bool, len(h.Files))
	for key := range h.Files {
		members[key] = true
	}
	return members, nil
}

// WebObservationStatus never probes applications, creates a directory or
// advances a clock. Do not present a stale total while awaiting a fresh scan.
func (e *Env) WebObservationStatus() *WebObservation {
	env := *e
	if env.fromDisk && env.loadConfig() != nil {
		return nil
	}
	h, err := env.activeWebObservation()
	r, now := h.Last, env.Now()
	if err != nil || r == nil {
		return nil
	}
	reason := ""
	switch {
	case env.Config.webConsent() != "" || env.Config.profileConsent() != "":
		reason = "policy"
	case now.Sub(r.Checked) > webMaxGap:
		reason = "gap"
	case !env.matchesObservation(h.Scope, env.observationScope(true)):
		reason = "settings"
	}
	if reason != "" {
		return &WebObservation{Started: r.Started, Checked: r.Checked, Until: r.Until, Limited: true, PauseReason: reason,
			Missing: len(h.Files), MissingBytes: r.ObservedBytes + r.MissingBytes}
	}
	return r
}

var webObserver = observationTool[WebObservation, webObservationHistory]{
	path: (*Env).webObservationPath, invalid: errWebObservation, web: true,
	off:     webObservationHistory{Scope: "off", Files: map[string]webObservedFile{}},
	stopped: func(now time.Time) *WebObservation { return &WebObservation{Checked: now} },
	read:    (*Env).readWebObservation, sample: webObservationHistory.sample,
}

func ObserveWeb(env *Env, budget time.Duration, stop bool) (*WebObservation, error) {
	if stop {
		return webObserver.run(env, budget, observeStop)
	}
	return webObserver.run(env, budget, observeOnce)
}

func MaintainWebObservation(env *Env, budget time.Duration) (*WebObservation, error) {
	return webObserver.run(env, budget, observeHeartbeat)
}

func (h webObservationHistory) window(time.Time) (string, time.Time, time.Time, *WebObservation) {
	if h.Last == nil {
		return h.Scope, time.Time{}, time.Time{}, nil
	}
	return h.Scope, h.Last.Started, h.Last.Checked, h.Last
}

func (old webObservationHistory) sample(p *observationPass) (webObservationHistory, error) {
	r := &WebObservation{Started: p.started, Checked: p.now, Until: p.started.Add(observationWindow)}
	next := webObservationHistory{Scope: p.scope, Last: r, Files: map[string]webObservedFile{}}
	if p.active {
		for key, f := range old.Files {
			next.Files[key] = webObservedFile{Bytes: f.Bytes}
		}
	}
	sets, survey := p.scanWeb(p.now, p.deadline)
	r.Busy, r.Limited = survey.Busy, survey.Limited
	for _, s := range sets {
		for _, x := range s.items {
			if p.now.Sub(x.used) < webAutoIdle {
				continue
			}
			f, known := old.Files[x.stamp]
			if p.active && (!known || f.Bytes != x.file.bytes) {
				continue
			}
			clock := (webVisit{f.First, f.Last, f.Checks}).advance(p.now, p.continuous && time.Unix(0, f.First).Sub(x.used) >= webAutoIdle)
			next.Files[x.stamp] = webObservedFile{x.file.bytes, clock.First, clock.Last, clock.Checks}
		}
	}
	*r = next.summary()
	if !p.active && r.Watching == 0 {
		return next, errors.New("暂时没有可核验且已闲置满 30 天的网页或脚本缓存，未开始观察。请在相关应用退出后重试。")
	}
	return next, nil
}
