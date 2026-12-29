package forage

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The first probe is the survey. At the second probe the full preflight is
// over, but nothing has been removed. No real processes are inspected.
type webPolicyProbe struct {
	fakeSys
	app   string
	calls int
	final func() (bool, bool)
}

func (p *webPolicyProbe) Open(path string, recursive bool) (bool, bool) {
	if path == p.app && recursive {
		p.calls++
		if p.calls == 2 {
			return p.final()
		}
	}
	return false, true
}

func TestWebPolicyFinalProbe(t *testing.T) {
	for _, mode := range []string{"busy", "unknown", "grant", "protection", "index", "checkout", "anchor"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			x.grant()
			x.env.fromDisk = true
			if err := writeJSON(x.env.configPath(), x.env.Config); err != nil {
				t.Fatal(err)
			}
			x.step(0)
			x.step(3)
			p := &webPolicyProbe{fakeSys: x.sys, app: x.app}
			p.final = func() (bool, bool) {
				switch mode {
				case "busy":
					return true, true
				case "unknown":
					return false, false
				case "grant":
					if err := writeJSON(x.env.configPath(), defaultConfig()); err != nil {
						t.Fatal(err)
					}
				case "protection":
					if err := writeJSON(x.env.preferencesPath(), preferences{Paths: map[string]choice{x.app: {Always: true}}}); err != nil {
						t.Fatal(err)
					}
				case "index":
					webWrite(t, x.index, []byte("changed during probe"))
				case "checkout":
					webWrite(t, x.app+"/.git/config", []byte("new checkout"))
				case "anchor":
					if err := os.Rename(x.app+"/GPUCache", x.app+"/offline"); err != nil {
						t.Fatal(err)
					}
				}
				return false, true
			}
			x.env.Sys = p
			archiveAdvance(x.fixture, 4*archiveDay)
			r, err := MaintainWeb(x.env, 5*time.Second)
			if p.calls < 2 || !exists(x.old) || !exists(x.medium) || r != nil && r.Deleted != 0 {
				t.Fatalf("loss of eligibility at final probe, calls=%d result=%+v err=%v", p.calls, r, err)
			}
			x.checkKept()
		})
	}
}

func TestWebPolicyAmbiguousCompanion(t *testing.T) {
	for _, mode := range []string{"symlink", "directory", "case"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			base := strings.TrimSuffix(x.old, "_0")
			switch mode {
			case "symlink":
				if err := os.Symlink(x.app+"/Cookies", base+"_1"); err != nil {
					t.Fatal(err)
				}
			case "directory":
				if err := os.Mkdir(base+"_s", 0700); err != nil {
					t.Fatal(err)
				}
			case "case":
				webWrite(t, filepath.Join(x.dir, strings.ToUpper(filepath.Base(base))+"_1"), []byte("second stream"))
			}
			x.grant()
			r := x.step(0)
			if r.Watching != 0 {
				t.Fatalf("ambiguous _0 admitted despite companion, result=%+v", r)
			}
		})
	}
}

func TestWebPolicyPartialChange(t *testing.T) {
	x := makeWebTest(t)
	// Both the index and the file dates now pass the automatic age gate.
	raw, err := os.ReadFile(x.index)
	if err != nil {
		t.Fatal(err)
	}
	binary.LittleEndian.PutUint64(raw[48+24*2:], indexFixtureStamp(x.env.Now().Add(-40*archiveDay)))
	indexFixtureSeal(raw)
	webWrite(t, x.index, raw)
	x.grant()
	if r := x.step(0); r.Watching != 2 {
		t.Fatal(r)
	}
	x.step(3)
	replacement := []byte("recent write after preflight")
	p := &webPolicyProbe{fakeSys: x.sys, app: x.app, final: func() (bool, bool) { webWrite(t, x.medium, replacement); return false, true }}
	x.env.Sys = p
	r := x.step(4)
	b, err := os.ReadFile(x.medium)
	if p.calls < 2 || err != nil || !bytes.Equal(b, replacement) || r.Skipped < 1 {
		t.Fatalf("changed file lost or issue not reported: %+v %v", r, err)
	}
	x.checkKept()
	if exists(x.old) {
		if r.Deleted != 0 || r.Count != 0 {
			t.Fatal("inconsistent no-op", r)
		}
	} else if r.Deleted <= 0 || r.Count != 1 {
		t.Fatalf("one unchanged file removed, result=%+v", r)
	}
}

func webPolicySetAge(t *testing.T, x *webTestEnv, age time.Duration) {
	t.Helper()
	raw, err := os.ReadFile(x.index)
	if err != nil {
		t.Fatal(err)
	}
	binary.LittleEndian.PutUint64(raw[48:], indexFixtureStamp(x.env.Now().Add(-age)))
	indexFixtureSeal(raw)
	webWrite(t, x.index, raw)
}

func TestWebPolicyClockBounds(t *testing.T) {
	x := makeWebTest(t)
	x.grant()
	// Chromium's time units are microseconds. Fix the same instant in the
	// simulated clock to exercise the exact equality as well as either side.
	start := x.env.Now().Truncate(time.Microsecond)
	x.env.Now = func() time.Time { return start }
	webPolicySetAge(t, x, webAutoIdle-time.Microsecond)
	if r := x.step(0); r.Watching != 0 || r.Deleted != 0 {
		t.Fatal("entered observation too early", r)
	}
	y := makeWebTest(t)
	y.env.Now = func() time.Time { return start }
	y.grant()
	webPolicySetAge(t, y, webAutoIdle)
	if r := y.step(0); r.Watching != 1 || r.Deleted != 0 {
		t.Fatal("missed exact idle boundary", r)
	}
	archiveAdvance(y.fixture, webPeriod-time.Nanosecond)
	if y.step(0) != nil {
		t.Fatal("accepted early heartbeat")
	}
	archiveAdvance(y.fixture, time.Nanosecond)
	if r := y.step(0); r == nil || r.Watching != 1 || r.Deleted != 0 {
		t.Fatal("missed heartbeat", r)
	}
	h, err := y.env.readWebHistory()
	if err != nil || len(h.Seen) != 1 {
		t.Fatal("invalid history", err)
	}
	for _, v := range h.Seen {
		if v.Checks != 1 || v.Last != start.UnixNano() {
			t.Fatal("sub-day heartbeat counted", v)
		}
	}
	if r := y.step(4); r.Deleted != 0 {
		t.Fatal("deleted before day 7", r)
	}
	if r := y.step(2); r.Deleted != 0 {
		t.Fatal("deleted after 6.5 days", r)
	}
	archiveAdvance(y.fixture, webPeriod)
	if r := y.step(0); r.Count != 1 || exists(y.old) || !exists(y.medium) {
		t.Fatal("missed 7 days", r)
	}
	y.checkKept()
}

func TestWebPolicyClockGap(t *testing.T) {
	x := makeWebTest(t)
	x.grant()
	x.step(0)
	x.step(3)
	archiveAdvance(x.fixture, webMaxGap+time.Nanosecond)
	r := x.step(0)
	if r.Count != 0 || r.Watching != 1 || !exists(x.old) {
		t.Fatal("did not reset after gap", r)
	}
	h, err := x.env.readWebHistory()
	if err != nil || len(h.Seen) != 1 {
		t.Fatal("invalid history", err)
	}
	for _, v := range h.Seen {
		if v.Checks != 1 || v.First != x.env.Now().UnixNano() || v.Last != v.First {
			t.Fatal("gap retained elapsed time", v)
		}
	}
}

// Neither an impossible first observation (not yet idle) nor an impossible
// check count across a long gap may shorten the seven-day observation.
func TestWebPolicyImpossibleHistory(t *testing.T) {
	for _, mode := range []string{"beforeIdle", "gap"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			x.grant()
			if mode == "beforeIdle" {
				webPolicySetAge(t, x, 31*archiveDay)
			}
			x.step(0)
			h, err := x.env.readWebHistory()
			if err != nil || len(h.Seen) != 1 {
				t.Fatal("invalid history", err)
			}
			for k, v := range h.Seen {
				v.First -= int64(6 * archiveDay)
				v.Checks = 3
				if mode == "gap" {
					v.Checks = 2
				}
				h.Seen[k] = v
			}
			if err = writeJSON(x.env.webHistoryPath(), h); err != nil {
				t.Fatal(err)
			}
			archiveAdvance(x.fixture, archiveDay)
			r, err := MaintainWeb(x.env, 5*time.Second)
			if !exists(x.old) || r != nil && r.Deleted != 0 {
				t.Fatalf("impossible history authorized early deletion, result=%+v err=%v", r, err)
			}
			x.checkKept()
		})
	}
}

type webPolicyOneBusy struct {
	fakeSys
	busyApp string
}

func (p webPolicyOneBusy) Open(path string, recursive bool) (bool, bool) {
	return path == p.busyApp && recursive, true
}

func TestWebPolicyBusyIsolation(t *testing.T) {
	x := makeWebTest(t)
	y := makeWebTest(t)
	blocked := filepath.Join(filepath.Dir(x.app), "Sample copy")
	if err := os.Rename(y.app, blocked); err != nil {
		t.Fatal(err)
	}
	blockedFile := filepath.Join(blocked, "Cache/Cache_Data", filepath.Base(y.old))
	x.grant()
	if r := x.step(0); r.Watching != 2 {
		t.Fatal("missing second app", r)
	}
	x.step(4)
	x.env.Sys = webPolicyOneBusy{fakeSys: x.sys, busyApp: blocked}
	r := x.step(3)
	if r.Count != 1 || r.Skipped != 1 || exists(x.old) || !exists(blockedFile) {
		t.Fatal("busy app not isolated", r)
	}
	x.checkKept()
	x.env.Sys = x.sys
	if r := x.step(1); r.Watching != 1 || r.Count != 0 || !exists(blockedFile) {
		t.Fatal("idle app reused interrupted watch", r)
	}
}
