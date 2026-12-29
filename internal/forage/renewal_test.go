package forage

import (
	"dustkeeper/internal/assess"

	"encoding/binary"
	"os"
	"strings"
	"testing"
	"time"
)

const renewalSample = "Library/Caches/com.apple.python/Users/test/runner.cpython-39.pyc"
const testRenewalToken = "B71198D2-A891-4665-ABBA-CA1C7B181656"

func grantRenewable(e *Env) {
	e.Config.AutoRenewable = true
	e.Config.AutoRenewableConsent = testRenewalToken
}

func renewAfter(t *testing.T, f *fixture, h int) *RenewalResult {
	t.Helper()
	now := f.env.Now().Add(time.Duration(h) * time.Hour)
	f.env.Now = func() time.Time { return now }
	r, err := MaintainRenewable(f.env, 8*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestRenewalConsentAndTime(t *testing.T) {
	f := idleFixture(t)
	f.python39(renewalSample)
	grantSnacks(f.env)
	grantRelief(f.env)
	f.env.Config.AutoRenewable = true
	if r := renewAfter(t, f, 0); r != nil || exists(f.env.DataDir) {
		t.Fatal(r)
	}
	f.env.Config.AutoRenewableConsent = strings.ToUpper(f.env.Config.AutoReliefConsent)
	if r := renewAfter(t, f, 0); r != nil || exists(f.env.DataDir) || f.env.Config.reliefConsent() != "" {
		t.Fatal("shared token", r)
	}
	grantRenewable(f.env)
	p, err := PlanCare(f.env, 5*time.Second)
	if err != nil || len(p.Choices) != 1 || p.Choices[0].Forecast == nil || p.Choices[0].Forecast.Watching || exists(f.env.DataDir) {
		t.Fatal("read only", p, err)
	}
	first := renewAfter(t, f, 0)
	if first == nil || first.Watching != 1 || first.Deleted != 0 || first.ObservedBytes < 20<<10 {
		t.Fatal(first)
	}
	raw, err := os.ReadFile(f.env.renewalPath())
	info, _ := os.Stat(f.env.renewalPath())
	if err != nil || strings.Contains(string(raw), f.home) || strings.Contains(strings.ToLower(string(raw)), strings.ToLower(testRenewalToken)) || info.Mode().Perm() != 0600 {
		t.Fatal("sensitive history", err)
	}
	if r := renewAfter(t, f, 5); r != nil {
		t.Fatal("too early", r)
	}
	if r := renewAfter(t, f, 20); r == nil || r.Watching != 1 || r.Deleted != 0 {
		t.Fatal("not idle for a week yet", r)
	}
	p, err = PlanCare(f.env, 5*time.Second)
	if err != nil || len(p.Choices) != 1 || p.Choices[0].Forecast == nil || !p.Choices[0].Forecast.Watching || !p.Choices[0].Forecast.Earliest.After(f.env.Now()) {
		t.Fatal("did not see observation", p, err)
	}
	if r := renewAfter(t, f, 24); r == nil || r.Count != 1 || r.Deleted != first.ObservedBytes || r.Watching != 0 || exists(f.p(renewalSample)) {
		t.Fatal("idle cache", r)
	}
}

type renewProbe struct {
	fakeSys
	busy, known bool
	used        time.Time
}

func (s renewProbe) Open(string, bool) (bool, bool)    { return s.busy, s.known }
func (s renewProbe) LastUsed(string) (time.Time, bool) { return s.used, !s.used.IsZero() }

func TestRenewalFailsClosed(t *testing.T) {
	for _, scenario := range []string{"busy", "unknown", "protected", "replaced", "used", "mixed", "link", "clock", "expired", "rotate", "revoke", "broken", "tooSoon"} {
		t.Run(scenario, func(t *testing.T) {
			f := idleFixture(t)
			f.python39(renewalSample)
			grantRenewable(f.env)
			if r := renewAfter(t, f, 96); r == nil || r.Watching != 1 || r.Deleted != 0 {
				t.Fatal(r)
			}
			next := 26
			switch scenario {
			case "busy":
				f.env.Sys = renewProbe{fakeSys: f.sys, busy: true, known: true}
			case "unknown":
				f.env.Sys = renewProbe{fakeSys: f.sys}
			case "protected":
				f.env.Config.Protect = []string{"Library/Caches/com.apple.python"}
			case "replaced":
				f.python39(renewalSample)
			case "used":
				f.env.Sys = renewProbe{fakeSys: f.sys, known: true, used: f.env.Now()}
			case "mixed":
				f.file("Library/Caches/com.apple.python/notes.md", 1234)
			case "link":
				if err := os.Link(f.p(renewalSample), f.p("alias")); err != nil {
					t.Fatal(err)
				}
			case "clock":
				next = -1
			case "expired":
				next = 172
			case "tooSoon":
				next = 23
			case "rotate":
				f.env.Config.AutoRenewableConsent = "dcd0e38a-ad06-45d0-b11b-42450eb78891"
			case "revoke":
				f.env.Config.AutoRenewable = false
			case "broken":
				if err := os.WriteFile(f.env.renewalPath(), []byte("{"), 0600); err != nil {
					t.Fatal(err)
				}
				if _, err := MaintainRenewable(f.env, time.Second); err == nil || !exists(f.p(renewalSample)) {
					t.Fatal("invalid history accepted")
				}
				return
			}
			r := renewAfter(t, f, next)
			if (r != nil && r.Deleted > 0) || !exists(f.p(renewalSample)) {
				t.Fatal("unexpected deletion", r)
			}
			if scenario == "rotate" || scenario == "replaced" || scenario == "clock" || scenario == "expired" || scenario == "tooSoon" {
				if r == nil || r.Watching != 1 {
					t.Fatal("observation should restart or wait", r)
				}
			}
		})
	}
}

func TestRenewalScope(t *testing.T) {
	f := idleFixture(t)
	entry := stageForReview(t, f, f.file("Desktop/original.mov", 40000))
	grantRenewable(f.env)
	f.python39(renewalSample)
	f.file(chromeFile, 25000)
	f.file("Downloads/unused.zip", 60000)
	for _, dir := range []string{"work", "private"} {
		clangCompilerFixture(f, "temp/"+dir+"/swift-cache", 32<<20)
	}
	keep := f.file("temp/work/src/example.swift", 2300)
	model := f.file("temp/work/weights/example.onnx", 1200)
	sensitive := f.file("temp/private/personal.sql", 128)
	r := renewAfter(t, f, 96)
	if r == nil || r.Watching != 2 || r.Count != 0 {
		t.Fatal("observe only two", r)
	}
	r = renewAfter(t, f, 25)
	if r == nil || r.Count != 2 || r.Deleted < 32<<20 {
		t.Fatal("only verified generated cache", r)
	}
	for _, file := range []string{keep, model, sensitive, entry.Bites[0].Stored, f.p("temp/work/swift-cache"), f.p(chromeFile), f.p("Downloads/unused.zip")} {
		if !exists(file) {
			t.Fatal("lost", file)
		}
	}
	if list, _ := os.ReadDir(f.p("temp/private/swift-cache")); len(list) == 0 {
		t.Fatal("mixed workspace touched")
	}
}

func TestRenewalStopsOnConfigChange(t *testing.T) {
	f := idleFixture(t)
	grantRenewable(f.env)
	if err := os.MkdirAll(f.env.DataDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := writeJSON(f.env.configPath(), f.env.Config); err != nil {
		t.Fatal(err)
	}
	f.env.fromDisk = true
	g := &autoGrant{id: f.env.Config.renewableConsent(), renew: true}
	if !g.refresh(f.env, &Ledger{}) {
		t.Fatal("grant")
	}
	check := f.env.watchGuard(g, f.p("temp/work"), time.Now().Add(time.Minute))
	if err := check(); err != nil {
		t.Fatal(err)
	}
	revoked := f.env.Config
	revoked.AutoRenewable = false
	if err := writeJSON(f.env.configPath(), revoked); err != nil {
		t.Fatal(err)
	}
	if check() == nil || g.refresh(f.env, &Ledger{}) {
		t.Fatal("revoke during work")
	}
}

func TestRenewalRequiresCompiledLibraries(t *testing.T) {
	f := idleFixture(t)
	grantRenewable(f.env)
	const root = ".cache/cycles/kernels"
	const rel = root + "/Apple_Test/kernel.metallib"
	file := f.file(rel, 24<<10)
	if r := renewAfter(t, f, 72); r == nil || r.Watching != 0 || !exists(file) {
		t.Fatal("file name was accepted", r)
	}
	h := make([]byte, 24<<10)
	copy(h, "MTLB")
	binary.LittleEndian.PutUint64(h[16:24], uint64(len(h)))
	if err := os.WriteFile(file, h, 0600); err != nil {
		t.Fatal(err)
	}
	if r := renewAfter(t, f, 25); r == nil || r.Watching != 1 || r.Deleted > 0 {
		t.Fatal(r)
	}
	f.file(root+"/Apple_Test/keep.metallib", 24<<10)
	if r := renewAfter(t, f, 25); r == nil || r.Watching != 0 || !exists(file) {
		t.Fatal("mixed format", r)
	}
}

func TestRenewalSmallWorkspaceBoundaries(t *testing.T) {
	f := idleFixture(t)
	grantRenewable(f.env)
	clangCompilerFixture(f, "temp/project/swift-cache", 32<<20)
	keep := f.file("temp/project/data/model.onnx", 1234)
	clangCompilerFixture(f, "temp/project/v2/swift-cache", 32<<20)
	clangCompilerFixture(f, "temp/bad/swift-cache", 32<<20)
	payload := f.file("temp/bad/swift-cache/work.onnx", 1234)
	clangCompilerFixture(f, "temp/other/demo.mlpackage/swift-cache", 32<<20)
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	report := DiskReport{}
	report.reviewTemporary(f.env, f.p("temp"), time.Now().Add(6*time.Second), 200*mb, assess.OpenObservation{Coverage: "visible_processes_only"})
	if len(report.Items) != 1 || report.Items[0].Path != f.p("temp/project") || len(report.Items[0].Evidence) != 2 {
		t.Fatal(report.Items)
	}
	p, err := PlanCare(f.env, 6*time.Second)
	if err != nil || len(p.Choices) != 2 || p.Choices[0].Forecast == nil || p.Choices[1].Forecast == nil {
		t.Fatal(p, err)
	}
	if r := renewAfter(t, f, 96); r == nil || r.Count != 0 || r.Watching != 2 {
		t.Fatal(r)
	}
	if r := renewAfter(t, f, 25); r == nil || r.Count != 2 || r.Skipped != 0 {
		t.Fatal(r)
	}
	if !exists(keep) || !exists(payload) {
		t.Fatal("lost independent files")
	}
}
