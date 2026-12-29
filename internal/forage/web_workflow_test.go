package forage

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const webTestToken = "0849CE6A-68BC-4841-AF4A-75762F099F3C"

type webTestEnv struct {
	*fixture
	app, dir, old, recent, medium, other, unknown, index string
}

func webWrite(t *testing.T, path string, b []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, b, 0600); err != nil {
		t.Fatal(err)
	}
}
func makeWebTest(t *testing.T) *webTestEnv {
	f := newFixture(t)
	archiveAdvance(f, 45*archiveDay)
	app := f.p(webArea + "/雾湖 Sample")
	dir := filepath.Join(app, "Cache/Cache_Data")
	webWrite(t, app+"/GPUCache/index", []byte("untouched"))
	webWrite(t, app+"/Service Worker/CacheStorage/my.data", []byte("offline"))
	webWrite(t, app+"/Cookies", []byte("account"))
	webWrite(t, app+"/IndexedDB/store", []byte("personal"))
	marker := make([]byte, 24)
	le := binary.LittleEndian
	le.PutUint64(marker, webInitial)
	le.PutUint32(marker[8:], 9)
	webWrite(t, dir+"/index", marker)
	idx := indexFixtureIndex(4)
	le.PutUint64(idx[len(idx)-8:], indexFixtureStamp(f.env.Now().Add(-time.Hour)))
	var paths []string
	var total uint64
	for i, key := range []string{"1/0/https://invalid.example/old", "https://invalid.example/recent", "http://invalid.example/medium", "file:///a/local/project"} {
		b, k := indexFixturePayload(key)
		// Extend stream 1 without touching the authenticated metadata or key.
		split := 24 + len(key)
		if i == 0 || i == 3 {
			b = append(append(bytes.Clone(b[:split]), bytes.Repeat([]byte{0x86}, 1200*1024)...), b[split:]...)
		}
		path := filepath.Join(dir, fmt.Sprintf("%016x_0", k))
		paths = append(paths, path)
		webWrite(t, path, b)
		record := idx[40+24*i:]
		le.PutUint64(record, k)
		le.PutUint64(record[8:], indexFixtureStamp(f.env.Now().Add(-time.Duration([]int{40, 1, 16, 40}[i])*archiveDay)))
		v := (uint64(len(b)) + 255) &^ 255
		le.PutUint64(record[16:], v)
		total += v
	}
	le.PutUint64(idx[28:], total)
	indexFixtureSeal(idx)
	index := dir + "/index-dir/the-real-index"
	webWrite(t, index, idx)
	unknown := dir + "/91ffee11cc2200ab_0"
	webWrite(t, unknown, []byte("unindexed"))
	webWrite(t, dir+"/not-a-cache.blend", []byte("project"))
	return &webTestEnv{f, app, dir, paths[0], paths[1], paths[2], paths[3], unknown, index}
}
func (x *webTestEnv) checkKept() {
	x.t.Helper()
	for _, p := range []string{x.app + "/Cookies", x.app + "/IndexedDB/store", x.app + "/Service Worker/CacheStorage/my.data", x.dir + "/index", x.dir + "/not-a-cache.blend", x.index, x.unknown, x.other, x.recent} {
		if !exists(p) {
			x.t.Fatal("unexpected change", filepath.Base(p))
		}
	}
}
func (x *webTestEnv) choice() CareChoice {
	x.t.Helper()
	p, err := PlanCare(x.env, 6*time.Second)
	if err != nil || len(p.Choices) != 1 || p.Choices[0].Kind != "web_cache" || p.Web.Files != 2 || p.Web.Apps != 1 || p.Web.Bytes != p.Choices[0].Bytes || p.Web.Recent < 1 || p.Web.Unverified < 1 {
		x.t.Fatal("web plan", err, p)
	}
	if p.Web.EligibleAuto == 0 || p.Web.EligibleAuto >= p.Web.Bytes || p.Choices[0].Forecast != nil {
		x.t.Fatal(p.Web)
	}
	b, _ := json.Marshal(p)
	if bytes.Contains(b, []byte("invalid.example")) || bytes.Contains(b, []byte(filepath.Base(x.old))) {
		x.t.Fatal("leaked cache key")
	}
	return p.Choices[0]
}
func (x *webTestEnv) grant() { x.env.Config.AutoWeb = true; x.env.Config.AutoWebConsent = webTestToken }
func (x *webTestEnv) step(days int) *WebResult {
	x.t.Helper()
	archiveAdvance(x.fixture, time.Duration(days)*archiveDay)
	r, err := MaintainWeb(x.env, 8*time.Second)
	if err != nil {
		x.t.Fatal("periodic", err, r)
	}
	return r
}
func TestWebFlowSelective(t *testing.T) {
	x := makeWebTest(t)
	choice := x.choice()
	if exists(x.env.DataDir) || choice.Path != x.dir || !strings.HasPrefix(choice.ID, "w.") {
		t.Fatal("preview wrote state or bad ID", choice)
	}
	if _, err := ApplyCare(x.env, []string{x.old}, 0, 5*time.Second); err == nil {
		t.Fatal("accepted path")
	}
	if _, err := ApplyCare(x.env, []string{choice.ID, choice.ID}, 0, 5*time.Second); err == nil {
		t.Fatal("duplicate choice")
	}
	r, err := ApplyCare(x.env, []string{choice.ID}, 0, 5*time.Second)
	if err != nil || r.Deleted != choice.Bytes || r.Count != 1 || exists(x.old) || exists(x.medium) {
		t.Fatal("selective manual", err, r)
	}
	x.checkKept()
	r, err = ApplyCare(x.env, []string{choice.ID}, 0, 5*time.Second)
	if err != nil || r.Deleted != 0 || len(r.Skipped) != 1 {
		t.Fatal("stale replay", err, r)
	}
	x.checkKept()
}
func TestWebFlowFailsClosed(t *testing.T) {
	for _, mode := range []string{"busy", "unknown", "age", "replaced", "changedIndex", "appProtected", "userChild", "project", "repo", "companion", "link", "hardlink", "changedPath", "skip", "restore", "olderAtime", "target", "revoked"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			c := x.choice()
			var err error
			target := int64(0)
			switch mode {
			case "busy":
				x.env.Sys = renewProbe{fakeSys: x.sys, known: true, busy: true}
			case "unknown":
				x.env.Sys = renewProbe{fakeSys: x.sys}
			case "age":
				archiveAdvance(x.fixture, 16*time.Minute)
			case "replaced":
				b, _ := os.ReadFile(x.old)
				err = os.Rename(x.old, x.old+".stale")
				if err == nil {
					webWrite(t, x.old, b)
				}
			case "changedIndex":
				v, _ := os.ReadFile(x.index)
				binary.LittleEndian.PutUint64(v[48:], indexFixtureStamp(x.env.Now()))
				indexFixtureSeal(v)
				webWrite(t, x.index, v)
			case "appProtected":
				x.env.Config.Protect = []string{x.app}
			case "userChild":
				x.env.Config.Protect = []string{x.medium}
			case "project":
				x.env.Config.ProjectRoots = []string{x.app}
			case "repo":
				webWrite(t, x.app+"/.git/config", []byte("repo"))
			case "companion":
				webWrite(t, strings.TrimSuffix(x.old, "_0")+"_1", []byte("stream"))
			case "link":
				err = os.Rename(x.old, x.old+".source")
				if err == nil {
					err = os.Symlink(x.old+".source", x.old)
				}
			case "hardlink":
				err = os.Link(x.old, x.app+"/shared")
			case "changedPath":
				err = os.Rename(x.dir, x.dir+".source")
				if err == nil {
					err = os.Symlink(x.dir+".source", x.dir)
				}
			case "skip":
				err = writeJSON(x.env.preferencesPath(), preferences{Paths: map[string]choice{x.dir: {Count: 1}}})
			case "restore":
				err = saveLedger(x.env, &Ledger{Entries: []Entry{{ID: "restored", State: StateSpat, Bites: []Bite{{Orig: x.old, RestoredTo: x.old, Gone: true}}}}})
			case "olderAtime":
				err = os.Chtimes(x.old, x.env.Now().Add(-60*archiveDay), x.env.Now().Add(-time.Hour))
			case "target":
				target = 1
			case "revoked":
				x.env.Config.Protect = []string{"Library/Application Support"}
			}
			if err != nil {
				t.Fatal(err)
			}
			r, err := ApplyCare(x.env, []string{c.ID}, target, 4*time.Second)
			if mode == "age" && err == nil {
				t.Fatal("stale ID")
			}
			if err == nil && r.Deleted != 0 || !exists(x.old) || !exists(x.medium) {
				t.Fatal(mode, r, err)
			}
			x.checkKept()
		})
	}
}
func TestWebFlowAutomatic(t *testing.T) {
	x := makeWebTest(t)
	grantRenewable(x.env)
	grantArchives(x.env)
	grantRelief(x.env)
	grantSnacks(x.env)
	if x.step(0) != nil || exists(x.env.webHistoryPath()) {
		t.Fatal("inherited policy")
	}
	x.env.Config.AutoWeb = true
	x.env.Config.AutoWebConsent = strings.ToLower(testRenewalToken)
	if x.step(0) != nil || x.env.Config.renewableConsent() != "" {
		t.Fatal("colliding token")
	}
	x.grant()
	if a := x.step(0); a.Watching != 1 || a.Deleted != 0 {
		t.Fatal(a)
	}
	raw, err := os.ReadFile(x.env.webHistoryPath())
	info, _ := os.Stat(x.env.webHistoryPath())
	if err != nil || info.Mode().Perm() != 0600 || strings.Contains(string(raw), x.home) || strings.Contains(string(raw), webTestToken) || strings.Contains(string(raw), "example") {
		t.Fatal("history privacy")
	}
	if x.step(0) != nil {
		t.Fatal("fast replay")
	}
	x.choice()
	now, _ := os.ReadFile(x.env.webHistoryPath())
	if !bytes.Equal(now, raw) {
		t.Fatal("preview advanced watch")
	}
	if r := x.step(3); r.Count != 0 {
		t.Fatal(r)
	}
	if r := x.step(3); r.Count != 0 {
		t.Fatal(r)
	}
	if r := x.step(1); r.Count != 1 || r.Deleted <= 0 || exists(x.old) || !exists(x.medium) {
		t.Fatal("automatic scope", r)
	}
	x.checkKept()
}
func TestWebFlowClock(t *testing.T) {
	for _, mode := range []string{"rotate", "revoke", "gap", "rewind", "changed", "busy", "corrupt", "protected", "disputed"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			x.grant()
			x.step(0)
			x.step(3)
			x.step(3)
			switch mode {
			case "rotate":
				x.env.Config.AutoWebConsent = testRenewalToken
			case "revoke":
				x.env.Config.AutoWeb = false
			case "gap":
				archiveAdvance(x.fixture, 6*archiveDay)
			case "rewind":
				archiveAdvance(x.fixture, -3*archiveDay)
			case "changed":
				b, _ := os.ReadFile(x.old)
				webWrite(t, x.old, b)
			case "busy":
				x.env.Sys = renewProbe{fakeSys: x.sys, busy: true, known: true}
			case "corrupt":
				webWrite(t, x.env.webHistoryPath(), []byte("{}"))
			case "protected":
				x.env.Config.Protect = []string{x.old}
			case "disputed":
				if err := saveLedger(x.env, &Ledger{Entries: []Entry{{ID: "pending", Pending: "archive", Bites: []Bite{{Orig: x.app}}}}}); err != nil {
					t.Fatal(err)
				}
			}
			archiveAdvance(x.fixture, archiveDay)
			r, err := MaintainWeb(x.env, 5*time.Second)
			if (mode == "corrupt" || mode == "disputed") != (err != nil) || r != nil && r.Deleted != 0 || !exists(x.old) {
				t.Fatal(mode, err, r)
			}
			x.checkKept()
		})
	}
}

func TestWebFlowAppProtection(t *testing.T) {
	x := makeWebTest(t)
	choice := x.choice()
	x.grant()
	x.step(0)
	x.step(4)
	if _, err := ProtectWebApp(x.env, x.dir); err == nil {
		t.Fatal("accepted raw path")
	}
	if app, err := ProtectWebApp(x.env, choice.ID); err == nil || app != "" {
		t.Fatal("stale id")
	}
	fresh := x.choice()
	if app, err := ProtectWebApp(x.env, fresh.ID); err != nil || app != x.app {
		t.Fatal("protect", err)
	}
	paths, err := Protected(x.env)
	if err != nil || len(paths) != 1 || paths[0] != x.app {
		t.Fatal(paths, err)
	}
	if plan, err := PlanCare(x.env, 5*time.Second); err != nil || len(plan.Choices) != 0 {
		t.Fatal("protected remained eligible")
	}
	if err := Unprotect(x.env, x.app); err != nil {
		t.Fatal(err)
	}
	if r := x.step(3); r.Deleted != 0 || r.Watching != 1 || !exists(x.old) {
		t.Fatal("unprotect must restart", r)
	}
}

func TestWebFlowConsentOnDisk(t *testing.T) {
	x := makeWebTest(t)
	x.grant()
	x.env.fromDisk = true
	if err := writeJSON(x.env.configPath(), x.env.Config); err != nil {
		t.Fatal(err)
	}
	x.step(0)
	x.step(3)
	r := x.step(4)
	if r.Count != 1 || exists(x.old) || !exists(x.medium) || r.Deleted == 0 {
		t.Fatal(r)
	}
	x.checkKept()
}
