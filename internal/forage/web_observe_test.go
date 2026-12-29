package forage

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func startWebObservation(t *testing.T, x *webTestEnv) *WebObservation {
	t.Helper()
	r, err := ObserveWeb(x.env, 5*time.Second, false)
	if err != nil || r == nil {
		t.Fatal("start", r, err)
	}
	return r
}

func webObserveAfter(t *testing.T, x *webTestEnv, elapsed time.Duration) *WebObservation {
	t.Helper()
	archiveAdvance(x.fixture, elapsed)
	r, err := MaintainWebObservation(x.env, 5*time.Second)
	if err != nil {
		t.Fatal("heartbeat", err)
	}
	return r
}

func TestWebObservePrivateAndReadOnly(t *testing.T) {
	x := makeWebTest(t)
	e := x.env
	if e.WebObservationStatus() != nil || webObserveAfter(t, x, 0) != nil || e.webObservationHolds() || exists(e.DataDir) {
		t.Fatal("read or heartbeat started observation")
	}
	// An unrelated, even unreadable, automatic record cannot be consumed.
	webWrite(t, e.webHistoryPath(), []byte("do not touch"))
	before := map[string]Fingerprint{}
	for _, path := range []string{x.old, x.medium, x.index, e.webHistoryPath()} {
		fp, err := fingerprint(path)
		if err != nil {
			t.Fatal(err)
		}
		before[path] = fp
	}
	first := startWebObservation(t, x)
	if first.Watching != 1 || first.ObservedBytes <= 0 || first.Stable != 0 || !first.Started.Equal(e.Now()) ||
		!first.Until.Equal(e.Now().Add(30*archiveDay)) || !e.webObservationHolds() {
		t.Fatal("initial cohort", first)
	}
	path := e.webObservationPath()
	raw, err := os.ReadFile(path)
	st, statErr := os.Stat(path)
	if err != nil || statErr != nil || st.Mode().Perm() != 0600 {
		t.Fatal(err, statErr)
	}
	for _, secret := range []string{x.home, filepath.Base(x.app), filepath.Base(x.old), "invalid.example", "https", "deleted", webTestToken} {
		if bytes.Contains(raw, []byte(secret)) {
			t.Fatal("non-private observation", secret)
		}
	}
	// Rebuild the environment as on a fresh invocation.
	x.env = &Env{Home: e.Home, DataDir: e.DataDir, Config: defaultConfig(), Sys: x.sys, Now: e.Now}
	if r := x.env.WebObservationStatus(); r == nil || !r.Checked.Equal(first.Checked) || r.Watching != 1 {
		t.Fatal("restart", r)
	}
	if webObserveAfter(t, x, webPeriod-time.Nanosecond) != nil {
		t.Fatal("early heartbeat")
	}
	if r := startWebObservation(t, x); !r.Checked.Equal(first.Checked) || !r.Until.Equal(first.Until) {
		t.Fatal("renewed", r)
	}
	again, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(raw, again) {
		t.Fatal("status or replay edited clock")
	}
	if r := webObserveAfter(t, x, time.Nanosecond); r == nil || r.Stable != 0 {
		t.Fatal("12h", r)
	}
	h, err := x.env.readWebObservation()
	if err != nil || len(h.Files) != 1 {
		t.Fatal(err)
	}
	for _, f := range h.Files {
		if f.Checks != 1 || f.Last != first.Started.UnixNano() {
			t.Fatal("counted sub-day visit", f)
		}
	}
	for _, elapsed := range []time.Duration{4 * archiveDay, 2 * archiveDay} {
		if r := webObserveAfter(t, x, elapsed); r == nil || r.Stable != 0 {
			t.Fatal("early", r)
		}
	}
	r := webObserveAfter(t, x, webPeriod)
	if r == nil || r.Stable != 1 || r.StableBytes != first.ObservedBytes || !r.Until.Equal(first.Until) {
		t.Fatal("day 7", r)
	}
	for day := 8; day < 30; day++ {
		r = webObserveAfter(t, x, archiveDay)
		// Other files pass the idle gate after start. They must never join.
		if r == nil || r.Watching != 1 || r.Stable != 1 || !r.Until.Equal(first.Until) {
			t.Fatal(day, r)
		}
	}
	if webObserveAfter(t, x, archiveDay) != nil || x.env.WebObservationStatus() != nil || x.env.webObservationHolds() {
		t.Fatal("expired")
	}
	if m, err := x.env.webObservationMembers(); err != nil || m != nil {
		t.Fatal("expired members", m, err)
	}
	for path, fp := range before {
		if !unchangedLocal(fp) {
			t.Fatal("modified", filepath.Base(path))
		}
	}
	x.checkKept()
}

func TestWebObserveStopAndGrant(t *testing.T) {
	x := makeWebTest(t)
	startWebObservation(t, x)
	webObserveAfter(t, x, 4*archiveDay)
	webObserveAfter(t, x, 3*archiveDay)
	x.grant()
	if _, err := ObserveWeb(x.env, 5*time.Second, false); err == nil {
		t.Fatal("start with automatic grant")
	}
	if webObserveAfter(t, x, archiveDay) != nil || !x.env.webObservationHolds() {
		t.Fatal("grant bypassed hold")
	}
	if m, err := x.env.webObservationMembers(); err != nil || len(m) != 1 {
		t.Fatal("grant changed membership", err)
	}
	r, err := ObserveWeb(x.env, 0, true)
	if err != nil || r == nil || !r.Until.IsZero() || x.env.webObservationHolds() || x.env.WebObservationStatus() != nil {
		t.Fatal("stop", r, err)
	}
	x.env.Config = defaultConfig()
	if webObserveAfter(t, x, archiveDay) != nil || exists(x.env.webHistoryPath()) || !exists(x.old) || !exists(x.medium) {
		t.Fatal("unexpected mutation")
	}
	if r = startWebObservation(t, x); r.Stable != 0 || !r.Started.Equal(x.env.Now()) {
		t.Fatal("inherited elapsed time", r)
	}
	x.checkKept()
}

func TestWebObserveInterruptions(t *testing.T) {
	for _, mode := range []string{"busy", "changed", "gap", "protect", "restore", "config", "age"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			x.env.fromDisk = true
			first := startWebObservation(t, x)
			members, err := x.env.webObservationMembers()
			if err != nil || len(members) != 1 {
				t.Fatal("initial membership", members, err)
			}
			webObserveAfter(t, x, 3*archiveDay)
			wait := 4 * archiveDay
			switch mode {
			case "busy":
				x.env.Sys = renewProbe{fakeSys: x.sys, known: true, busy: true}
			case "changed":
				payload, err := os.ReadFile(x.old)
				if err != nil {
					t.Fatal(err)
				}
				webWrite(t, x.old, payload)
			case "gap":
				wait += time.Nanosecond
			case "protect":
				err = writeJSON(x.env.preferencesPath(), preferences{Paths: map[string]choice{x.app: {Always: true}}})
			case "restore":
				err = saveLedger(x.env, &Ledger{Entries: []Entry{{ID: "restored", State: StateSpat, Bites: []Bite{{Orig: x.old, RestoredTo: x.old, Gone: true}}}}})
			case "config":
				err = writeJSON(x.env.configPath(), defaultConfig())
			case "age":
				webPolicySetAge(t, x, 15*archiveDay)
			}
			if err != nil {
				t.Fatal(err)
			}
			r := webObserveAfter(t, x, wait)
			if r == nil || !r.Until.Equal(first.Until) || r.Stable != 0 || r.StableBytes != 0 || !exists(x.old) {
				t.Fatal(mode, r)
			}
			if mode == "gap" || mode == "config" {
				if r.Watching != 1 {
					t.Fatal("missing restart", r)
				}
			} else if r.Watching != 0 || r.Missing != 1 || r.MissingBytes != first.ObservedBytes {
				t.Fatal("kept invalid evidence", r)
			}
			current, err := x.env.webObservationMembers()
			if err != nil || len(current) != 1 {
				t.Fatal(err, current)
			}
			for stamp := range members {
				if !current[stamp] {
					t.Fatal("lost hold on interrupted member")
				}
			}
			if mode == "busy" {
				x.env.Sys = x.sys
				if r.Busy != 1 {
					t.Fatal(r)
				}
				if r = webObserveAfter(t, x, archiveDay); r.Watching != 1 || r.Stable != 0 {
					t.Fatal("resumed stale time", r)
				}
			}
			x.checkKept()
		})
	}
}

func TestWebObserveBadEvidence(t *testing.T) {
	for _, mode := range []string{"corrupt", "rewind", "duration", "total", "forgedClock", "permissions", "symlink", "hardlink"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			e := x.env
			path := e.webObservationPath()
			var err error
			if mode == "symlink" || mode == "hardlink" {
				if err = os.MkdirAll(e.DataDir, 0700); err != nil {
					t.Fatal(err)
				}
				if mode == "symlink" {
					err = os.Symlink(x.old, path)
				} else {
					err = os.Link(x.old, path)
				}
				if _, issue := ObserveWeb(e, time.Second, true); issue == nil {
					t.Fatal("stop replaced link")
				}
			} else {
				startWebObservation(t, x)
				h, issue := e.readWebObservation()
				if issue != nil {
					t.Fatal(issue)
				}
				switch mode {
				case "corrupt":
					webWrite(t, path, []byte(`{"scope":"off","scope":"off","files":{}}`))
				case "rewind":
					archiveAdvance(x.fixture, -archiveDay)
				case "duration":
					h.Last.Until = h.Last.Until.Add(time.Second)
					err = writeJSON(path, h)
				case "total":
					h.Last.StableBytes++
					err = writeJSON(path, h)
				case "forgedClock":
					for k, v := range h.Files {
						v.Checks = 4
						h.Files[k] = v
					}
					err = writeJSON(path, h)
				case "permissions":
					err = os.Chmod(path, 0644)
				}
			}
			if err != nil {
				t.Fatal(err)
			}
			if e.WebObservationStatus() != nil || !e.webObservationHolds() {
				t.Fatal("unsafe status")
			}
			if _, err := e.webObservationMembers(); err == nil {
				t.Fatal("accepted invalid cohort")
			}
			if _, err := MaintainWebObservation(e, time.Second); err == nil {
				t.Fatal("accepted invalid record")
			}
			if !exists(x.old) || !exists(x.medium) || exists(e.webHistoryPath()) {
				t.Fatal("unexpected mutation")
			}
			if !strings.HasSuffix(mode, "link") {
				if _, err := ObserveWeb(e, time.Second, true); err != nil || e.webObservationHolds() {
					t.Fatal("reset", err)
				}
			}
		})
	}
}

func TestWebObserveIdleBoundary(t *testing.T) {
	x := makeWebTest(t)
	start := x.env.Now().Truncate(time.Microsecond)
	x.env.Now = func() time.Time { return start }
	webPolicySetAge(t, x, webAutoIdle-time.Microsecond)
	if r, err := ObserveWeb(x.env, 5*time.Second, false); err == nil || r != nil || exists(x.env.webObservationPath()) {
		t.Fatal("empty observation when just under 30 days", r, err)
	}
	archiveAdvance(x.fixture, time.Microsecond)
	if r := startWebObservation(t, x); r.Watching != 1 {
		t.Fatal("exact 30 day boundary", r)
	}
}

type webObserveRace struct {
	fakeSys
	during func()
}

func (probe *webObserveRace) Open(string, bool) (bool, bool) {
	if probe.during != nil {
		probe.during()
		probe.during = nil
	}
	return false, true
}

func TestWebObserveScanRace(t *testing.T) {
	for _, mode := range []string{"grant", "preferences", "ledger", "stop", "rewind", "expiry"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			e := x.env
			e.fromDisk = true
			first := startWebObservation(t, x)
			path := e.webObservationPath()
			fp, err := fingerprint(path)
			if err != nil {
				t.Fatal(err)
			}
			now := first.Started.Add(archiveDay)
			e.Now = func() time.Time { return now }
			p := &webObserveRace{fakeSys: x.sys, during: func() {
				switch mode {
				case "grant":
					conf := defaultConfig()
					conf.AutoWeb, conf.AutoWebConsent = true, webTestToken
					err = writeJSON(e.configPath(), conf)
				case "preferences":
					err = writeJSON(e.preferencesPath(), preferences{Paths: map[string]choice{x.app: {Always: true}}})
				case "ledger":
					err = saveLedger(e, &Ledger{})
				case "stop":
					err = writeJSON(path, webObservationHistory{Scope: "off", Files: map[string]webObservedFile{}})
				case "rewind":
					now = first.Started
				case "expiry":
					now = first.Until
				}
				if err != nil {
					t.Fatal(err)
				}
			}}
			e.Sys = p
			if r, err := MaintainWebObservation(e, 5*time.Second); err == nil || r != nil || p.during != nil {
				t.Fatal("published stale survey", r, err)
			}
			if mode == "stop" {
				if e.webObservationHolds() {
					t.Fatal("overwrote stop")
				}
			} else if !unchangedLocal(fp) {
				t.Fatal("changed history despite concurrent change")
			}
			if !exists(x.old) || !exists(x.medium) || exists(e.webHistoryPath()) {
				t.Fatal("unexpected mutation")
			}
			x.checkKept()
		})
	}
}
