package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const archiveGrantID = "721198D2-A891-4665-ABBA-CA1C7B181656"
const archiveJar = "8.7/generated-gradle-jars/gradle-api-8.7.jar"
const gradleHome = ".gradle/caches"

func grantArchives(e *Env) {
	e.Config.AutoArchives = true
	e.Config.AutoArchivesConsent = archiveGrantID
}
func approveFixtureArchives(e *Env) {
	grantArchives(e)
	l, err := loadLedger(e)
	if err != nil {
		panic(err)
	}
	e.Config.ArchiveApprovals = map[string]string{}
	for _, v := range l.Entries {
		e.Config.ArchiveApprovals[v.ID] = e.Config.archiveConsent() + "/42fa525d-cb75-477d-8eb6-af12a8c289b1"
	}
}

func archiveAdvance(f *fixture, d time.Duration) {
	now := f.env.Now().Add(d)
	f.env.Now = func() time.Time { return now }
}
func archiveAfter(f *fixture, days int) *ArchiveResult {
	f.t.Helper()
	archiveAdvance(f, time.Duration(days)*archiveDay)
	r, err := MaintainArchives(f.env, time.Second*8)
	if err != nil {
		f.t.Fatal("maintenance", err, r)
	}
	return r
}
func archiveStage(f *fixture, dir string, legacy bool) Entry {
	f.t.Helper()
	id := newID()
	stored := filepath.Join(f.env.stomachDir(), id, "000-"+filepath.Base(dir))
	if err := os.MkdirAll(filepath.Dir(stored), 0700); err != nil {
		f.t.Fatal(err)
	}
	if err := os.Rename(f.p(dir), stored); err != nil {
		f.t.Fatal(err)
	}
	m := measure(stored, time.Now().Add(5*time.Second), nil)
	m.Print.Path = f.p(dir)
	if legacy {
		m.Print = Fingerprint{}
	}
	b := Bite{Orig: f.p(dir), Stored: stored, Print: m.Print, Bytes: m.Bytes}
	v := Entry{ID: id, Tier: TierMaybe, Kind: KindCache, State: StateInStomach, DigestPaused: true, Bytes: m.Bytes, EatenAt: f.env.Now().Add(-time.Hour), Bites: []Bite{b}}
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{v}}); err != nil {
		f.t.Fatal(err)
	}
	return v
}
func archiveGradle(t *testing.T) (*fixture, Entry) {
	t.Helper()
	f := idleFixture(t)
	compilerFixtureFile(f, gradleHome+"/"+archiveJar, "PK\x03\x04", 48<<10)
	f.file(gradleHome+"/retained.bin", 16384)
	v := archiveStage(f, gradleHome, false)
	compilerFixtureFile(f, gradleHome+"/"+archiveJar, "PK\x03\x04", 48<<10)
	return f, v
}
func archiveFixtureProof(f *fixture) *archiveProof {
	e := *f.env
	if err := e.loadProtection(); err != nil {
		f.t.Fatal(err)
	}
	l, err := loadLedger(&e)
	if err != nil {
		f.t.Fatal(err)
	}
	e.choices.rememberRestores(l)
	return e.proveArchive(l.Entries[0], e.reviewOpen(context.Background()), time.Now().Add(4*time.Second))
}
func TestArchiveNoAuthorityFromPreviewOrOldSwitches(t *testing.T) {
	f, v := archiveGradle(t)
	grantRenewable(f.env)
	grantRelief(f.env)
	grantSnacks(f.env)
	if archiveAfter(f, 0) != nil || exists(f.env.archivePath()) {
		t.Fatal("other policies activated archives")
	}
	plan, err := PlanCare(f.env, time.Second*6)
	if err != nil || len(plan.Report.Stored) != 1 || plan.Report.Stored[0].Archive == nil || exists(f.env.archivePath()) {
		t.Fatal("preview", err)
	}
	for _, c := range plan.Choices {
		if overlaps(c.Path, v.Bites[0].Stored) {
			t.Fatal(c)
		}
	}
	f.env.Config.AutoArchives = true
	if archiveAfter(f, 0) != nil {
		t.Fatal("missing token")
	}
	f.env.Config.AutoArchivesConsent = strings.ToLower(testRenewalToken)
	if archiveAfter(f, 0) != nil || f.env.Config.renewableConsent() != "" {
		t.Fatal("collision")
	}
	approveFixtureArchives(f.env)
	if _, err := ObserveArchives(f.env, time.Second, false); err == nil {
		t.Fatal("watch path must not run with permission")
	}
	if exists(f.env.archivePath()) {
		t.Fatal("unexpected observations")
	}
}
func TestArchiveWatchExpiresAndCannotSpendTime(t *testing.T) {
	f, v := archiveGradle(t)
	path := filepath.Join(v.Bites[0].Stored, archiveJar)
	prior, err := os.ReadFile(f.env.ledgerPath())
	if err != nil {
		t.Fatal(err)
	}
	r, err := ObserveArchives(f.env, 5*time.Second, false)
	if err != nil || r == nil || r.Watching != 1 || r.Until == nil || r.Until.Sub(f.env.Now()) != 30*archiveDay || r.Count != 0 {
		t.Fatal("initial", r, err)
	}
	raw, err := os.ReadFile(f.env.archivePath())
	st, _ := os.Stat(f.env.archivePath())
	if err != nil || st.Mode().Perm() != 0600 || strings.Contains(string(raw), f.home) || strings.Contains(string(raw), archiveJar) || strings.Contains(string(raw), v.ID) {
		t.Fatal("private record", err)
	}
	for i := 1; i <= 29; i++ {
		r = archiveAfter(f, 1)
		if r == nil || r.Count != 0 || r.Watching != 1 || !exists(path) {
			t.Fatal(i, r)
		}
	}
	if r = archiveAfter(f, 1); r != nil || !exists(path) || GetStatus(f.env).Archives != nil {
		t.Fatal("expired", r)
	}
	now, err := os.ReadFile(f.env.ledgerPath())
	if err != nil || !bytes.Equal(now, prior) {
		t.Fatal("watch edited ledger")
	}
	if _, err := ObserveArchives(f.env, 5*time.Second, false); err != nil {
		t.Fatal(err)
	}
	if _, err := ObserveArchives(f.env, 5*time.Second, true); err != nil || archiveAfter(f, 1) != nil {
		t.Fatal("stop", err)
	}
	if _, err := ObserveArchives(f.env, 5*time.Second, false); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		archiveAfter(f, 3)
	}
	approveFixtureArchives(f.env)
	if r = archiveAfter(f, 1); r.Watching != 1 || r.Count != 0 || r.Groups[0].Checks != 1 || r.Until != nil {
		t.Fatal("inherited watch", r)
	}
	if !exists(path) {
		t.Fatal("premature removal")
	}
}
func TestArchiveOnlyRegeneratedSubset(t *testing.T) {
	f, v := archiveGradle(t)
	approveFixtureArchives(f.env)
	path := filepath.Join(v.Bites[0].Stored, archiveJar)
	r := archiveAfter(f, 0)
	if r == nil || r.Watching != 1 || r.Groups[0].Checks != 1 || r.ObservedBytes >= v.Bytes {
		t.Fatal("start", r)
	}
	n := r.ObservedBytes
	if archiveAfter(f, 0) != nil {
		t.Fatal("immediate recount")
	}
	archiveAdvance(f, 12*time.Hour)
	if r = archiveAfter(f, 0); r.Groups[0].Checks != 1 {
		t.Fatal("double counted")
	}
	archiveAdvance(f, 12*time.Hour)
	if r = archiveAfter(f, 3); r.Count != 0 || r.Groups[0].Checks != 2 || !exists(path) {
		t.Fatal("early", r)
	}
	if r = archiveAfter(f, 3); r.Count != 1 || r.Deleted != n || exists(path) || r.Watching != 0 {
		t.Fatal("due", r)
	}
	if !exists(f.p(gradleHome+"/"+archiveJar)) || !exists(filepath.Join(v.Bites[0].Stored, "retained.bin")) || !exists(filepath.Dir(path)) {
		t.Fatal("sibling or reference affected")
	}
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	fresh := l.Entries[0]
	if fresh.Bytes != v.Bytes-n || !fresh.DigestPaused || fresh.Pending != "" || fresh.Note == "" || fresh.State != StateInStomach || archiveFixtureProof(f) != nil {
		t.Fatalf("bad residual %d %q", fresh.Bytes, fresh.Note)
	}
	if r = archiveAfter(f, 4); r.Count != 0 || r.Watching != 0 {
		t.Fatal("repeat", r)
	}
}
func TestArchiveContinuity(t *testing.T) {
	for _, why := range []string{"rotate", "revoke", "gap", "clock", "open", "unknown", "used", "protect", "skip", "replaced", "write", "keeper", "link", "stale", "corrupt", "pending", "restore", "mixed"} {
		t.Run(why, func(t *testing.T) {
			f, v := archiveGradle(t)
			approveFixtureArchives(f.env)
			root := v.Bites[0].Stored
			path := filepath.Join(root, archiveJar)
			if r := archiveAfter(f, 0); r == nil || r.Watching != 1 {
				t.Fatal(r)
			}
			archiveAfter(f, 3)
			archiveAfter(f, 3)
			var err error
			switch why {
			case "rotate":
				f.env.Config.AutoArchivesConsent = "271198D2-A891-4665-ABBA-CA1C7B181656"
			case "revoke":
				f.env.Config.AutoArchives = false
			case "gap":
				archiveAdvance(f, 5*archiveDay)
			case "clock":
				archiveAdvance(f, -3*archiveDay)
			case "open":
				f.env.Sys = renewProbe{fakeSys: f.sys, known: true, busy: true}
			case "unknown":
				f.env.Sys = renewProbe{fakeSys: f.sys}
			case "used":
				f.env.Sys = renewProbe{fakeSys: f.sys, known: true, used: f.env.Now()}
			case "protect":
				f.env.Config.Protect = []string{gradleHome}
			case "skip":
				err = writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{v.Bites[0].Orig: {Count: 1}}})
			case "replaced":
				err = os.Rename(path, path+".older")
				if err == nil {
					err = os.WriteFile(path, bytes.Repeat([]byte{'x'}, 48<<10), 0600)
				}
			case "write":
				err = os.WriteFile(path, bytes.Repeat([]byte{'x'}, 48<<10), 0600)
			case "keeper":
				f.file(gradleHome+"/"+archiveJar, 48<<10, 'p')
			case "link":
				err = os.Link(path, filepath.Join(root, "extra"))
			case "stale":
				compilerFixtureFile(f, gradleHome+"/"+archiveJar, "PK\x03\x04", 48<<10)
			case "corrupt":
				err = os.WriteFile(f.env.archivePath(), []byte("{"), 0600)
			case "pending":
				v.Pending = "archive"
				err = saveLedger(f.env, &Ledger{Entries: []Entry{v}})
			case "restore":
				v.Bites[0].RestoredTo = v.Bites[0].Orig
				err = saveLedger(f.env, &Ledger{Entries: []Entry{v}})
			case "mixed":
				err = os.WriteFile(filepath.Join(root, "art.blend"), []byte("BLENDER"), 0600)
			}
			if err != nil {
				t.Fatal(err)
			}
			archiveAdvance(f, archiveDay)
			r, err := MaintainArchives(f.env, 6*time.Second)
			if (why == "pending" || why == "corrupt") != (err != nil) {
				t.Fatal("expected fail closed", err)
			}
			if r != nil && (r.Count != 0 || r.Deleted != 0) || !exists(path) {
				t.Fatal("removed", why, r)
			}
			if why == "skip" && (r == nil || r.ProtectedBytes <= 0) {
				t.Fatal("forgot skip", r)
			}
			if why == "rotate" && (r == nil || r.Watching != 0) {
				t.Fatal("new opt-in inherited group", r)
			}
			if why == "gap" || why == "used" || why == "clock" || why == "stale" {
				if r == nil || r.Watching != 1 || r.Groups[0].Checks != 1 {
					t.Fatal("no reset", r)
				}
			}
		})
	}
}
func TestArchiveCrashNeverReplays(t *testing.T) {
	f, v := archiveGradle(t)
	approveFixtureArchives(f.env)
	v.Pending = "archive"
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{v}}); err != nil {
		t.Fatal(err)
	}
	l, err := reconcile(f.env)
	if err != nil || l.Entries[0].Pending != "" || !l.Entries[0].DigestPaused || l.Entries[0].Note == "" || archiveFixtureProof(f) != nil || !exists(filepath.Join(v.Bites[0].Stored, archiveJar)) {
		t.Fatal("intent replay", err)
	}
}
func archiveBrowser(t *testing.T, skip bool) *fixture {
	f := idleFixture(t)
	const root = "Library/Caches/Chromium"
	const prefix = root + "/Default/Cache/Cache_Data/"
	for _, name := range []string{"index", "0123456789abcdef_0", "abcdef0123456789_1"} {
		b := make([]byte, 8192)
		binary.LittleEndian.PutUint64(b, 0xfcfb6d1ba7725c30)
		binary.LittleEndian.PutUint32(b[8:], 5)
		binary.LittleEndian.PutUint32(b[12:], 8)
		copy(b[24:], "abcdefgh")
		compilerFixtureFile(f, prefix+name, string(b), 0)
	}
	f.file(prefix+"index-dir/the-real-index", 4096)
	v := archiveStage(f, root, false)
	if skip {
		if err := writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{v.Bites[0].Orig: {Count: 1}}}); err != nil {
			t.Fatal(err)
		}
	}
	return f
}
func TestArchiveBrowserSkipAndIndex(t *testing.T) {
	for _, skip := range []bool{true, false} {
		f := archiveBrowser(t, skip)
		approveFixtureArchives(f.env)
		l, _ := loadLedger(f.env)
		prefix := filepath.Join(l.Entries[0].Bites[0].Stored, "Default/Cache/Cache_Data") + "/"
		if r := archiveAfter(f, 0); r.Watching != 1 || skip != (r.ProtectedBytes > 0) {
			t.Fatal(skip, r)
		}
		archiveAfter(f, 3)
		r := archiveAfter(f, 4)
		if exists(prefix+"0123456789abcdef_0") != skip || exists(prefix+"abcdef0123456789_1") != skip || !exists(prefix+"index") || !exists(prefix+"index-dir/the-real-index") || (r.Count == 0) != skip {
			t.Fatal(skip, r)
		}
	}
}
func archiveGo(t *testing.T, corrupt bool) (*fixture, string) {
	f := idleFixture(t)
	const dir = "Library/Caches/go-build"
	validGoFixture(t, f, dir, corrupt)
	v := archiveStage(f, dir, true)
	return f, v.Bites[0].Stored
}
func validGoFixture(t *testing.T, f *fixture, dir string, corrupt bool) {
	for i := 0; i < 256; i++ {
		if err := os.MkdirAll(f.p(fmt.Sprintf("%s/%02x", dir, i)), 0755); err != nil {
			t.Fatal(err)
		}
	}
	compilerFixtureFile(f, dir+"/README", "This directory holds cached build artifacts from the Go build system.\n", 0)
	compilerFixtureFile(f, dir+"/trim.txt", "1700000000", 0)
	for i, n := range []int{0, 96 << 10} {
		a := strings.Repeat(fmt.Sprintf("%02x", i), 32)
		b := fmt.Sprintf("%x", sha256.Sum256(bytes.Repeat([]byte{'x'}, n)))
		compilerFixtureFile(f, dir+"/"+a[:2]+"/"+a+"-a", fmt.Sprintf("v1 %s %s %20d %20d\n", a, b, n, time.Now().UnixNano()), 0)
		fill := byte('x')
		if corrupt {
			fill = 'y'
		}
		f.file(dir+"/"+b[:2]+"/"+b+"-d", n, fill)
	}
}
func TestArchiveGoReconstructOnlyVerifiedOutputs(t *testing.T) {
	for _, bad := range []bool{true, false} {
		f, stored := archiveGo(t, bad)
		approveFixtureArchives(f.env)
		r := archiveAfter(f, 0)
		if bad {
			if r.Watching != 0 || archiveFixtureProof(f) != nil {
				t.Fatal("false positive", r)
			}
			continue
		}
		if r.Watching != 1 {
			t.Fatal("legacy proof", r)
		}
		n := r.ObservedBytes
		for _, d := range []int{4, 4, 4, 1} {
			if r = archiveAfter(f, d); r.Count != 0 || r.Watching != 1 {
				t.Fatal("premature", r)
			}
		}
		if r = archiveAfter(f, 1); r.Count != 1 || r.Deleted != n || !exists(filepath.Join(stored, "README")) || !exists(filepath.Join(stored, "trim.txt")) {
			t.Fatal("scope", r)
		}
		l, err := loadLedger(f.env)
		if err != nil || l.Entries[0].Bytes != 8192 || !l.Entries[0].DigestPaused {
			t.Fatal("residual", err)
		}
		if _, skips, err := Spit(f.env, l.Entries[0].ID); err != nil || len(skips) != 0 || !exists(f.p("Library/Caches/go-build/README")) {
			t.Fatal("restore", err, skips)
		}
	}
}
