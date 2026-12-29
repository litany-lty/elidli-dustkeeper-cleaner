package forage

import (
	"os"
	"testing"
	"time"
)

func TestPressureThresholdAndOptIn(t *testing.T) {
	for _, s := range []struct {
		free, total int64
		want        bool
	}{
		{0, 0, false}, {-1, gb, false}, {8 * gb, 7 * gb, false},
		{50 * gb, 1000 * gb, false}, {50*gb - 1, 1000 * gb, true},
		{10 * gb, 100 * gb, false}, {10*gb - 1, 100 * gb, true}, {0, 100 * gb, true},
	} {
		if lowSpace(s.free, s.total) != s.want {
			t.Fatal(s)
		}
	}
	f := idleFixture(t)
	file := f.file(chromeFile, 32<<10)
	r, err := relieve(f.env, time.Second, func() bool { return true })
	if err != nil || r.Ran || !exists(file) || exists(f.env.DataDir) {
		t.Fatal(r, err)
	}
	grantRelief(f.env)
	r, err = relieve(f.env, time.Second, func() bool { return false })
	if err != nil || r.Ran || !exists(file) || exists(f.env.DataDir) {
		t.Fatal(r, err)
	}
}

func TestReliefDeletesOnlyVerifiedCaches(t *testing.T) {
	f := idleFixture(t)
	grantRelief(f.env)
	f.python39(renewalSample)
	cache := f.p(renewalSample)
	validGoFixture(t, f, consentCache, false)
	pip := f.file(".cache/pip"+pipPayload, 32<<10)
	keep := []string{
		f.file("Library/Caches/pip/notes.txt", 24<<10),
		f.file("Library/Caches/JetBrains/LocalHistory/record", 24<<10),
		f.file(".npm/_npx/node_modules/js/index.js", 24<<10),
		f.file(".cache/cycles/kernels/Apple_M5/valid.metallib", 24<<10),
		f.file("Downloads/Test.dmg", 24<<10),
		f.file("Documents/ChatGPT/movie/work/frame.png", 24<<10),
		f.file(".m2/repository/pkg/only.jar", 24<<10),
		f.file("Library/Caches/Google/Chrome/Profile 2/GPUCache/data_1", 24<<10),
		pip, f.file(chromeFile, 64<<10),
	}
	f.env.Config.Protect = []string{".cache/cycles/kernels"}
	if err := os.Link(keep[7], f.p("shared")); err != nil {
		t.Fatal(err)
	}
	low := func() bool { return true }
	r, err := relieve(f.env, 5*time.Second, low)
	if err != nil || !r.Ran || r.DeletedCount != 2 || r.DeletedBytes < 96<<10 || exists(cache) || exists(f.p(consentCache)) || r.FreeChange == nil {
		t.Fatal(r, err)
	}
	for _, p := range keep {
		if !exists(p) {
			t.Fatal("unexpected deletion", p)
		}
	}
	r, err = relieve(f.env, 5*time.Second, low)
	if err != nil || r.DeletedCount != 0 || len(r.Skipped) > 0 {
		t.Fatal("retry", r, err)
	}
}

func TestReliefRechecksPressureBeforeRemoval(t *testing.T) {
	f := idleFixture(t)
	grantRelief(f.env)
	f.python39(renewalSample)
	p := f.p(renewalSample)
	// Simulate other software freeing the volume after the reversible move.
	r, err := relieve(f.env, 5*time.Second, func() bool { return exists(p) })
	if err != nil || r.DeletedCount != 0 || len(r.Skipped) != 1 {
		t.Fatal(err, r)
	}
	staged, err := InStomach(f.env)
	if err != nil || len(staged) != 1 || !staged[0].DigestPaused || !exists(staged[0].Bites[0].Stored) {
		t.Fatal(staged, err)
	}
	// Renewed pressure must not resume a previous attempt, even with
	// the same opt-in. Only a different live cache can be released.
	validGoFixture(t, f, consentCache, false)
	fresh := f.p(consentCache)
	r, err = relieve(f.env, 5*time.Second, func() bool { return true })
	if err != nil || r.DeletedCount != 1 || exists(fresh) || !exists(staged[0].Bites[0].Stored) {
		t.Fatal(err, r)
	}
	if _, _, err := Spit(f.env, staged[0].ID); err != nil || !exists(p) {
		t.Fatal(err)
	}
	r, err = relieve(f.env, 5*time.Second, func() bool { return true })
	if err != nil || r.DeletedCount != 0 || !exists(p) {
		t.Fatal(r, err)
	}
}

func TestReliefHonorsActivityAgeAndLock(t *testing.T) {
	f := newFixture(t)
	grantRelief(f.env)
	f.python39(renewalSample)
	p := f.p(renewalSample)
	low := func() bool { return true }
	check := func() {
		t.Helper()
		r, err := relieve(f.env, 5*time.Second, low)
		if err != nil || r.DeletedCount > 0 || !exists(p) {
			t.Fatal(r, err)
		}
	}
	check()
	f.env.Now = func() time.Time { return time.Now().Add(5 * 24 * time.Hour) }
	sys := &activitySys{fakeSys: f.sys, busy: true, known: true}
	f.env.Sys = sys
	check()
	sys.known = false
	sys.busy = false
	check()
	unlock, err := f.env.lock()
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if _, err := relieve(f.env, time.Second, low); err == nil || !exists(p) {
		t.Fatal("lock ignored", err)
	}
}

func TestReliefNeverExpiresUnconfirmedEntries(t *testing.T) {
	f := idleFixture(t)
	grantRelief(f.env)
	grantSnacks(f.env)
	validGoFixture(t, f, consentCache, false)
	path := f.file("Downloads/proof.mov", 32<<10)
	fed, err := Feed(f.env, []string{path})
	if err != nil || len(fed.Eaten) != 1 || !fed.Eaten[0].DigestPaused {
		t.Fatal(err, fed)
	}
	f.scan()
	snacks, err := Eat(f.env, nil, true)
	if err != nil || len(snacks.Eaten) != 1 || snacks.Eaten[0].DigestPaused {
		t.Fatal(err, snacks)
	}
	// Emulate a non-cache entry scheduled by a previous version.
	ledger, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	ledger.Entries[0].DigestPaused = false
	ledger.Entries[0].DigestAt = f.env.Now().Add(-time.Hour)
	if err := saveLedger(f.env, ledger); err != nil {
		t.Fatal(err)
	}
	r, err := relieve(f.env, 5*time.Second, func() bool { return true })
	if err != nil || r.DeletedCount != 0 || !exists(snacks.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, r)
	}
	d, err := Digest(f.env, nil)
	if err != nil || len(d.Digested) != 0 || !exists(fed.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, d)
	}
	if status := GetStatus(f.env).Stomach; status.Paused != 1 || status.NextDigestAt == nil || !status.NextDigestAt.Equal(snacks.Eaten[0].DigestAt) {
		t.Fatal(status)
	}
	// Even after the recovery window only the normal timer can expire it.
	f.env.Now = func() time.Time { return snacks.Eaten[0].DigestAt.Add(time.Minute) }
	r, err = relieve(f.env, 5*time.Second, func() bool { return true })
	if err != nil || r.DeletedCount != 0 || !exists(snacks.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, r)
	}
	d, err = Digest(f.env, nil)
	if err != nil || len(d.Digested) != 1 || d.Digested[0].ID != snacks.Eaten[0].ID || !exists(fed.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, d)
	}
	d, err = Digest(f.env, []string{fed.Eaten[0].ID})
	if err != nil || len(d.Digested) != 1 || exists(fed.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, d)
	}
}
