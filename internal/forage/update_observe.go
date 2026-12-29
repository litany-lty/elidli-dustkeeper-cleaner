package forage

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const updateAge = 14 * archiveDay
const updateMinChecks = 5
const updateLimit = 16

type updateBuild struct {
	old, installed appRelease
	archive        Fingerprint
	updater        bool
}

// UpdateObservation never carries a path, candidate or permission. A group
// size includes the surrounding cache and is not an estimate of freed space.
type UpdateObservation struct {
	Started  time.Time     `json:"started"`
	Checked  time.Time     `json:"checked"`
	Until    time.Time     `json:"until"`
	Finished bool          `json:"finished"`
	Groups   []UpdateGroup `json:"groups"`
}
type UpdateGroup struct {
	PreviousChecks int    `json:"previous_checks,omitempty"`
	PreviousPhase  string `json:"previous_phase,omitempty"`
	PauseReason    string `json:"pause_reason,omitempty"`
	Product        string `json:"product"`
	Old            string `json:"old"`
	Installed      string `json:"installed"`
	Successor      string `json:"successor"`
	Bytes          int64  `json:"bytes"`
	Checks         int    `json:"checks"`
	Days           int    `json:"days"`
	Kind           string `json:"kind"`
	Note           string `json:"note"`
}
type updateClock struct {
	Protected bool   `json:"protected"`
	ID        string `json:"id"`
	Anchor    string `json:"anchor"`
	Proof     string `json:"proof"`
	Product   string `json:"product"`
	Old       string `json:"old"`
	Installed string `json:"installed"`
	Successor string `json:"successor"`
	Bytes     int64  `json:"bytes"`
	Phase     string `json:"phase"`
	Checks    int    `json:"checks"`
	First     int64  `json:"first"`
	Last      int64  `json:"last"`
}
type updateHistory struct {
	Scope   string        `json:"scope"`
	Started time.Time     `json:"started"`
	Checked time.Time     `json:"checked"`
	Items   []updateClock `json:"items"`
}

func (e *Env) updateObservationPath() string { return filepath.Join(e.DataDir, "update-observe.json") }
func updateHash(parts ...any) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("%#v", parts))))
}

var errUpdateHistory = errors.New("旧更新观察记录无法验证，请先停止观察再重新开始")

func (h updateHistory) valid() bool {
	if h.Scope == "off" {
		return h.Started.IsZero() && h.Checked.IsZero() && len(h.Items) == 0
	}
	if !webObservationDigest(h.Scope) || !webObservationTime(h.Started) || !webObservationTime(h.Checked) || h.Checked.Before(h.Started) || h.Checked.Sub(h.Started) >= observationWindow || len(h.Items) == 0 || len(h.Items) > updateLimit {
		return false
	}
	seen := map[string]bool{}
	for _, c := range h.Items {
		if seen[c.ID] || !webObservationDigest(c.ID) || !webObservationDigest(c.Anchor) || !plainComponent(c.Product) || !versionDigits.MatchString(c.Old) || c.Bytes <= 0 || c.Bytes > 64<<30 {
			return false
		}
		seen[c.ID] = true
		if c.Phase == "unverified" {
			if c.Checks != 0 || c.First != 0 || c.Last != 0 || c.Proof != "" || c.Installed != "" || c.Successor != "" {
				return false
			}
			continue
		}
		if c.Phase != "pending" && c.Phase != "replacement" && c.Phase != "offline" || !webObservationDigest(c.Proof) || compareRelease(c.Installed, c.Old) <= 0 {
			return false
		}
		if c.Phase == "pending" && compareRelease(c.Successor, c.Installed) <= 0 || c.Phase == "replacement" && c.Successor != c.Installed || c.Phase == "offline" && c.Successor != "" {
			return false
		}
		if !(webVisit{c.First, c.Last, c.Checks}).within(h.Started.UnixNano(), h.Checked, 30) {
			return false
		}
	}
	return true
}
func (e *Env) readUpdates() (updateHistory, error) {
	h, _, err := readObservation(e.updateObservationPath(), 128<<10, 0077, errUpdateHistory, updateHistory.valid)
	return h, err
}
func (c updateClock) paused() updateClock {
	return updateClock{Protected: c.Protected, ID: c.ID, Anchor: c.Anchor, Product: c.Product, Old: c.Old, Bytes: c.Bytes, Phase: "unverified"}
}
func (h updateHistory) describe(now time.Time, scope string) *UpdateObservation {
	if len(h.Items) == 0 {
		return nil
	}
	r := &UpdateObservation{Started: h.Started, Checked: h.Checked, Until: h.Started.Add(observationWindow)}
	r.Finished = !now.Before(r.Until)
	end := now
	if r.Finished {
		end = r.Until
	}
	for _, c := range h.Items {
		previous := c
		reason := ""
		if end.Sub(h.Checked) > webMaxGap {
			reason = "gap"
		} else if scope != h.Scope {
			reason = "settings"
		}
		if reason != "" {
			c = c.paused()
		}
		g := UpdateGroup{Product: c.Product, Old: c.Old, Installed: c.Installed, Successor: c.Successor, Bytes: c.Bytes, Checks: c.Checks}
		if c.Checks > 0 {
			g.Days = int(time.Duration(c.Last-c.First) / archiveDay)
		}
		switch {
		case c.Phase == "unverified":
			g.Kind, g.Note = "protected", "本轮未能核实版本、文件或占用情况，先保留。"
			if reason != "" {
				g.PreviousChecks, g.PreviousPhase, g.PauseReason = previous.Checks, previous.Phase, reason
				if reason == "gap" {
					g.Note = "复核间隔超过 4 天，连续观察需要重新计算。"
				} else {
					g.Note = "观察条件已变，旧记录保留，等待重新核对。"
				}
				switch previous.Phase {
				case "pending":
					g.Note += "上次还有待完成的升级，保留回退资料。"
				case "replacement":
					g.Note += "上次找到与已装新版一致的安装包，需再次确认。"
				case "offline":
					g.Note += "上次未找到新版离线包，保留回退资料。"
				}
			}
		case c.Phase == "pending":
			g.Kind, g.Note = "pending", "已装 "+c.Installed+"，另有 "+c.Successor+" 待更新。迁移结束前保留回退资料。"
		case c.Checks < updateMinChecks || time.Duration(c.Last-c.First) < updateAge:
			g.Kind, g.Note = "watch", "已装 "+c.Installed+"。尚未满足连续 14 天、至少 5 次独立核验，继续保留。"
			if c.Phase == "replacement" {
				g.Note = "已装 " + c.Installed + "，原处还有同构建的更新包。仍需核实新版是否持续保留。"
			}
			if r.Finished {
				g.Kind, g.Note = "protected", "观察结束时连续证据不足，保留。"
			}
		case c.Phase == "replacement":
			g.Kind, g.Note = "lower_need", "新版持续在位，另有与已装版本和构建号一致的更新包。旧包仅对回退可能有用，保留必要性较低。整组仍保留。"
		default:
			g.Kind, g.Note = "fallback", "新版持续在位，未确认其他离线安装包。保留旧包用于回退。"
		}
		if c.Protected {
			g.Note += "整组有保护标记，结论只针对旧包，其他内容继续保护。"
		}
		r.Groups = append(r.Groups, g)
	}
	return r
}
func (e *Env) UpdateObservationStatus() (*UpdateObservation, bool) {
	h, err := e.readUpdates()
	if err != nil {
		return nil, true
	}
	if len(h.Items) == 0 {
		return nil, false
	}
	now := e.Now()
	if !webObservationTime(now) || now.Before(h.Checked) {
		return nil, true
	}
	scope := e.observationScope(false)
	if e.matchesObservation(h.Scope, scope) {
		scope = h.Scope
	}
	return h.describe(now, scope), false
}

// Rebuild evidence from the actual ledger every time. Neither the history
// nor an updater's own path fields are ever used to open a file.
func (e *Env) updateSample(v Entry, r StoredAdvice, prev updateClock, deadline time.Time) (updateClock, bool) {
	u := r.observedBuild
	if u == nil || !r.inspected || r.Changed || r.Kind != "keep" || u.old.exe != u.installed.exe ||
		(v.Note != "" && v.Note != "旧版记录缺少文件指纹，已暂停自动消化") || !plainComponent(strings.TrimSuffix(u.old.name, ".app")) {
		return prev, false
	}
	b := v.Bites[0]
	if !plainPath(b.Orig, true) || e.inCheckout(b.Orig) || e.isProtected(b.Orig) || e.excludedStored(b.Stored) {
		return prev, false
	}
	hidden, demote := e.choices.decision(b.Print, TierSnack)
	if hidden {
		return prev, false
	}
	a := r.updateEvidence
	if a == nil || a.Kind != "superseded" {
		// After migration the live marker directory may have gone away.
		// Only follow a package already identified in the original cohort.
		if prev.ID == "" || u.updater {
			return prev, false
		}
		if _, _, ok := migrationState(b.Stored, u.old, deadline); !ok {
			return prev, false
		}
		for _, name := range []string{"install-in-progress.json", "pending-update.json", "downloads", "extracted"} {
			if _, err := os.Lstat(filepath.Join(b.Orig, name)); !os.IsNotExist(err) {
				return prev, false
			}
		}
	}
	m := measure(b.Stored, deadline, nil)
	// Inventory compares metadata only. An unsafe sibling or a past skip
	// keeps the group protected and never becomes a cleanup candidate.
	if !m.Complete || len(m.Repos) > 0 || m.Bytes != b.Bytes || m.Print.Tree == "" || !unchangedLocal(u.archive) {
		return prev, false
	}
	anchor := updateHash(v.ID, b.Orig, b.Stored, b.Bytes, m.Print, u.old, u.archive)
	c := updateClock{Protected: demote || m.Unsafe != "" || prev.Protected, ID: updateHash(v.ID), Anchor: anchor, Product: strings.TrimSuffix(u.old.name, ".app"), Old: u.old.version, Installed: u.installed.version, Bytes: v.Bytes, Phase: "offline"}
	if prev.ID != "" && (prev.Anchor != anchor || prev.ID != c.ID || prev.Bytes != c.Bytes) {
		return prev, false
	}
	dir := "pending"
	if !u.updater {
		dir = "downloads"
	}
	var next appRelease
	var file Fingerprint
	path := filepath.Join(b.Orig, dir)
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		if err != nil || !plainPath(b.Orig, false) || !locallyAvailable(b.Orig) {
			return prev, false
		}
		name, pkg, ok := uniqueUpdate(path, deadline)
		if !ok || pkg.id != u.old.id || pkg.name != u.old.name || pkg.exe != u.old.exe {
			return prev, false
		}
		file, err = fingerprint(name)
		if err != nil {
			return prev, false
		}
		if u.updater {
			if !updaterDigest(name, deadline) {
				return prev, false
			}
			if _, ok := sameLocalFile(name, filepath.Join(b.Orig, "update.zip"), deadline); !ok {
				return prev, false
			}
		} else if _, _, ok := migrationState(b.Orig, pkg, deadline); !ok {
			return prev, false
		}
		switch {
		case compareRelease(pkg.version, u.installed.version) > 0:
			c.Phase = "pending"
		case pkg == u.installed && pkg.build != "":
			c.Phase = "replacement"
		default:
			return prev, false
		}
		next = pkg
		c.Successor = pkg.version
		if !unchangedLocal(file) {
			return prev, false
		}
	} else if u.updater {
		if _, err := os.Lstat(filepath.Join(b.Orig, "update.zip")); !os.IsNotExist(err) {
			return prev, false
		}
	}
	if local, ok := e.findInstalledVersion(u.old, deadline); !ok || local != u.installed || !unchangedLocal(u.archive) {
		return prev, false
	}
	c.Proof = updateHash(c.Anchor, c.Phase, u.installed, next, file)
	return c, true
}

var updateObserver = observationTool[UpdateObservation, updateHistory]{
	path: (*Env).updateObservationPath, invalid: errUpdateHistory, off: updateHistory{Scope: "off"},
	stopped: func(now time.Time) *UpdateObservation {
		return &UpdateObservation{Started: now, Checked: now, Until: now, Finished: true, Groups: []UpdateGroup{}}
	},
	read: (*Env).readUpdates, sample: updateHistory.sample,
}

func ObserveUpdates(env *Env, budget time.Duration, stop bool) (*UpdateObservation, error) {
	if stop {
		return updateObserver.run(env, budget, observeStop)
	}
	return updateObserver.run(env, budget, observeOnce)
}
func MaintainUpdateObservation(env *Env, budget time.Duration) error {
	_, err := updateObserver.run(env, budget, observeHeartbeat)
	return err
}
func PreviewUpdates(env *Env, budget time.Duration) (*UpdateObservation, error) {
	return updateObserver.run(env, budget, observePreview)
}
func (h updateHistory) window(now time.Time) (string, time.Time, time.Time, *UpdateObservation) {
	return h.Scope, h.Started, h.Checked, h.describe(now, h.Scope)
}

func (h updateHistory) sample(p *observationPass) (updateHistory, error) {
	e, deadline := p.Env, p.deadline
	next := updateHistory{Scope: p.scope, Checked: p.now, Started: p.started}
	prior := map[string]int{}
	if p.active {
		for i, c := range h.Items {
			prior[c.ID] = i
			next.Items = append(next.Items, c.paused())
		}
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	obs := e.reviewOpen(ctx)
	for _, v := range p.ledger.Entries {
		if v.State != StateInStomach || !v.DigestPaused || v.Pending != "" || v.Kind != KindCache && v.Kind != kindDiskCache || len(v.Bites) != 1 || v.Bites[0].Gone || filepath.Dir(v.Bites[0].Orig) != e.rel("Library/Caches") {
			continue
		}
		i, known := prior[updateHash(v.ID)]
		if p.active && !known {
			continue
		}
		var old updateClock
		if known {
			old = h.Items[i]
		}
		r := e.reviewOne(v, obs, exportIndex{}, deadline)
		c, ok := e.updateSample(v, r, old, deadline)
		if !ok {
			continue
		}
		if !p.active && len(next.Items) >= updateLimit {
			return next, errors.New("旧更新组过多，请缩小范围后再观察")
		}
		clock := (webVisit{old.First, old.Last, old.Checks}).advance(p.now, p.continuous && known && old.Proof == c.Proof)
		c.Checks, c.First, c.Last = clock.Checks, clock.First, clock.Last
		if known {
			next.Items[i] = c
		} else {
			next.Items = append(next.Items, c)
		}
	}

	if len(next.Items) == 0 {
		return next, errors.New("暂未核实可观察的旧更新包，已保留全部暂存")
	}
	return next, nil
}
