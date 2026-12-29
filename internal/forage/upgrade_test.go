package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestFullContentAndRetainedCopy(t *testing.T) {
	f := newFixture(t)
	f.file("Downloads/Album/movie.bin", 5<<20, 'x')
	f.file("Downloads/Album (1)/movie.bin", 5<<20, 'y')
	f.age("Downloads", 3)
	for _, c := range f.scan().Candidates {
		if c.Kind == KindDuplicate {
			t.Fatal("same-size large files were treated as duplicates")
		}
	}
	f.file("Downloads/Album (1)/movie.bin", 5<<20, 'x')
	f.age("Downloads", 3)
	c := f.want(f.scan(), "Downloads/Album (1)", TierMeal, KindDuplicate)
	if c.KeepPath != f.p("Downloads/Album") {
		t.Fatal(c)
	}
	f.file("Downloads/Album/movie.bin", 5<<20, 'z')
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 1 || !exists(c.Paths[0]) {
		t.Fatal(err, r)
	}
	orig := f.file("Downloads/scan.dmg", 8192)
	dup := f.file("Downloads/scan (1).dmg", 8192)
	f.age("Downloads", 4)
	m := f.scan()
	c = f.want(m, "Downloads/scan (1).dmg", TierMeal, KindDuplicate)
	f.never(m, "Downloads/scan.dmg")
	if err := os.Remove(orig); err != nil {
		t.Fatal(err)
	}
	r, err = Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 1 || !exists(dup) {
		t.Fatal(err, r)
	}
}

func TestStaleSelectionAndMutation(t *testing.T) {
	f := newFixture(t)
	file := "Downloads/Tool.dmg"
	p := f.file(file, 5<<10, 'x')
	f.age(file, 5)
	first := f.want(f.scan(), file, TierMeal, KindInstaller)
	second := f.want(f.scan(), file, TierMeal, KindInstaller)
	if first.ID == second.ID {
		t.Fatal("identical rescans must invalidate prior approvals")
	}
	f.file(file, 20<<10, 'y')
	f.age(file, 6)
	next := f.want(f.scan(), file, TierMeal, KindInstaller)
	r, err := Eat(f.env, []string{first.ID}, false)
	if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 1 || !exists(p) {
		t.Fatal(err, r)
	}
	f.file(file, 20<<10, 'z')
	old := next.Prints[0].ModTime
	if err := os.Chtimes(p, old, old); err != nil {
		t.Fatal(err)
	}
	r, err = Eat(f.env, []string{next.ID}, false)
	if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 1 || !exists(p) {
		t.Fatal(err, r)
	}
	menu := f.scan()
	menu.Candidates[0].Paths[0] = f.p("Desktop/other")
	if err := writeJSON(f.env.menuPath(), menu); err != nil {
		t.Fatal(err)
	}
	if _, err := Eat(f.env, []string{menu.Candidates[0].ID}, false); err == nil {
		t.Fatal("accepted altered menu")
	}
}

type activitySys struct {
	fakeSys
	busy, known bool
}

const pipPayload = "/http-v2/a/b/c/d/e/abcdef0123456789abcdef0123456789abcdef0123456789abcdef01"

func (s *activitySys) Open(string, bool) (bool, bool) { return s.busy, s.known }

func TestAutoRequiresCompleteAndKnownIdle(t *testing.T) {
	f := idleFixture(t)
	grantSnacks(f.env)
	cache := consentCache
	validGoFixture(t, f, cache, false)
	dir := f.p(cache + "/01")
	f.age(cache, 3)
	f.file("Library/Caches/unknown/archive", 64<<10)
	f.age("Library/Caches/unknown", 4)
	sys := &activitySys{fakeSys: f.sys}
	f.env.Sys = sys
	m := f.scan()
	f.never(m, cache)
	f.never(m, "Library/Caches/unknown")
	sys.known = true
	f.want(f.scan(), "Library/Caches/unknown", TierMaybe, KindCache)
	f.want(f.scan(), cache, TierSnack, KindCache)
	sys.busy = true
	r, err := Eat(f.env, nil, true)
	if err != nil || len(r.Eaten) > 0 || len(r.Skipped) != 1 {
		t.Fatal(err, r)
	}
	sys.busy = false
	if err := os.Chmod(dir, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(dir, 0700)
	r, err = Eat(f.env, nil, true)
	if err != nil || len(r.Eaten) > 0 || len(r.Skipped) != 1 {
		t.Fatal(err, r)
	}
	f.never(f.scan(), cache)
	m, err = Scan(f.env, time.Nanosecond)
	if err != nil || len(m.Candidates) != 0 {
		t.Fatal(m, err)
	}
}

func TestNestedAndAncestorReposAndDependencyActivity(t *testing.T) {
	f := newFixture(t)
	local := "Desktop/sandbox/onlyLocal"
	f.file(local+"/.git/HEAD", 512)
	source := f.file(local+"/src/code.ts", 2048)
	f.age("Desktop/sandbox", 50)
	f.sys.onlyHere[f.p(local)] = "有未推送的提交"
	f.never(f.scan(), "Desktop/sandbox")
	r, err := Feed(f.env, []string{f.p("Desktop/sandbox"), source})
	if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 2 {
		t.Fatal(err, r)
	}
	delete(f.sys.onlyHere, f.p(local))
	c := f.want(f.scan(), "Desktop/sandbox", TierMaybe, KindTempDir)
	f.sys.onlyHere[f.p(local)] = "有未提交的改动"
	r, err = Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 0 || !exists(source) {
		t.Fatal(err, r)
	}
	proj := "projects/site"
	modules := proj + "/node_modules"
	f.file(proj+"/package.json", 100)
	f.file(modules+"/react/index.js", 20<<10)
	f.age(proj, 45)
	f.never(f.scan(), modules)
	f.file(proj+"/package-lock.json", 100)
	f.age(proj, 45)
	f.file(modules+"/foo", 400)
	f.never(f.scan(), modules)
	f.age(proj, 45)
	c = f.want(f.scan(), modules, TierMeal, KindDeps)
	f.file(proj+"/src/changed.js", 100)
	r, err = Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 0 || !exists(f.p(modules)) {
		t.Fatal(err, r)
	}
}

func TestProtectAliasesAndLedgerBoundary(t *testing.T) {
	f := newFixture(t)
	protected := f.file("Desktop/Vault/account.dmg", 8<<10)
	f.age("Desktop", 10)
	alias := f.p("Desktop/Shortcut")
	if err := os.Symlink(filepath.Dir(protected), alias); err != nil {
		t.Fatal(err)
	}
	f.env.Config.Protect = []string{"Desktop/Shortcut"}
	f.never(f.scan(), "Desktop/Vault")
	f.env.Config.Protect = []string{"desktop/vault"}
	f.never(f.scan(), "Desktop/Vault")
	f.env.Config.Protect = nil
	if r, err := Feed(f.env, []string{filepath.Join(alias, "account.dmg")}); err != nil || len(r.Eaten) != 0 {
		t.Fatal(err, r)
	}
	src := f.file("Desktop/toss.txt", 123)
	r, err := Feed(f.env, []string{src})
	if err != nil || len(r.Eaten) != 1 {
		t.Fatal(err, r)
	}
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	l.Entries[0].Bites[0].Stored = f.env.stomachDir() + "/../../Desktop/Vault/account.dmg"
	if err = saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	d, err := Digest(f.env, []string{r.Eaten[0].ID})
	if err != nil || len(d.Digested) != 0 || len(d.Errors) != 1 || !exists(protected) {
		t.Fatal(err, d)
	}
}

func TestJournalWriteFailureAndRecovery(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	source := f.file("Desktop/plan.txt", 5000)
	block := fmt.Sprintf("%s.tmp%d", f.env.ledgerPath(), os.Getpid())
	if err := os.MkdirAll(block, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := Feed(f.env, []string{source}); err == nil || !exists(source) {
		t.Fatal("source moved without durable intent", err)
	}
	if err := os.Remove(block); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(f.env.stomachDir(), "pending")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	other := f.file("Desktop/second.txt", 3000)
	bites := []Bite{}
	for i, p := range []string{source, other} {
		m := measure(p, time.Time{}, nil)
		bites = append(bites, Bite{Orig: p, Stored: filepath.Join(dir, fmt.Sprintf("%03d-%s", i, filepath.Base(p))), Print: m.Print, Bytes: m.Bytes})
	}
	entry := Entry{ID: "pending", State: StateInStomach, Pending: "eat", Bites: bites, DigestAt: time.Now().Add(-time.Hour)}
	l := &Ledger{Entries: []Entry{entry}}
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(source, bites[0].Stored); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		entries, err := InStomach(f.env)
		if err != nil || len(entries) != 1 || len(entries[0].Bites) != 1 || !entries[0].DigestPaused || !exists(other) {
			t.Fatal(entries, err)
		}
	}
	if d, err := Digest(f.env, nil); err != nil || len(d.Digested) > 0 {
		t.Fatal(d, err)
	}
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	e := &l.Entries[0]
	e.Pending = "spit"
	e.Bites[0].PendingTo = source
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(bites[0].Stored, source); err != nil {
		t.Fatal(err)
	}
	if entries, err := InStomach(f.env); err != nil || len(entries) != 0 || !exists(source) {
		t.Fatal(entries, err)
	}
	l, err = loadLedger(f.env)
	if err != nil || l.Entries[0].Bites[0].RestoredTo != source || l.Entries[0].State != StateSpat {
		t.Fatal(err, l)
	}
}

func TestRestoreConflictBatchAndDigestAccounting(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	src := f.file("Desktop/plan.txt", 5000, 'a')
	other := f.file("Desktop/note.txt", 700, 'z')
	r, err := Feed(f.env, []string{src, other})
	if err != nil || len(r.Eaten) != 2 || r.BatchID == "" || r.Eaten[1].BatchID != r.BatchID {
		t.Fatal(r, err)
	}
	f.file("Desktop/plan.txt", 1000, 'b')
	res, err := Restore(f.env, "", r.BatchID, false)
	if err != nil || len(res.Skipped) != 1 || len(res.RestoredPaths) != 1 || !exists(other) {
		t.Fatal(err, res)
	}
	f.env.Now = func() time.Time { return r.Eaten[0].DigestAt.Add(time.Minute) }
	d, err := Digest(f.env, nil)
	if err != nil || len(d.Digested) != 0 || !exists(r.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, d)
	}
	res, err = Restore(f.env, r.Eaten[0].ID, "", true)
	if err != nil || len(res.RestoredPaths) != 1 || res.RestoredPaths[0] == src {
		t.Fatal(err, res)
	}
	if data, err := os.ReadFile(res.RestoredPaths[0]); err != nil || len(data) != 5000 || data[0] != 'a' {
		t.Fatal(err, len(data))
	}
	if data, err := os.ReadFile(src); err != nil || len(data) != 1000 || data[0] != 'b' {
		t.Fatal(err, len(data))
	}
}

func TestPartialRestoreOnlyCountsRemainingBytes(t *testing.T) {
	f := newFixture(t)
	f.file("Desktop/test.html", 8000)
	f.file("Desktop/test.txt", 16000)
	f.age("Desktop", 30)
	c := f.want(f.scan(), "Desktop/test.html", TierMaybe, KindAIReport)
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 || len(r.Eaten[0].Bites) != 2 {
		t.Fatal(r, err)
	}
	f.file("Desktop/test.html", 100)
	e, skips, err := Spit(f.env, r.Eaten[0].ID)
	if err != nil || len(skips) != 1 || !e.DigestPaused || e.Bytes != r.Eaten[0].Bites[0].Bytes {
		t.Fatal(e, skips, err)
	}
	d, err := Digest(f.env, []string{e.ID})
	if err != nil || len(d.Digested) != 1 || d.Bytes != e.Bytes || !exists(f.p("Desktop/test.txt")) {
		t.Fatal(err, d)
	}
}

func TestRestoredAndIgnoredPreferences(t *testing.T) {
	f := idleFixture(t)
	grantSnacks(f.env)
	cache := consentCache
	validGoFixture(t, f, cache, false)
	f.age(cache, 3)
	f.scan()
	r, err := Eat(f.env, nil, true)
	if err != nil || len(r.Eaten) != 1 {
		t.Fatal(err, r)
	}
	if _, _, err := Spit(f.env, r.Eaten[0].ID); err != nil {
		t.Fatal(err)
	}
	f.never(f.scan(), cache)
	compilerFixtureFile(f, cache+"/trim.txt", "1830000000", 0)
	f.age(cache, 4)
	f.want(f.scan(), cache, TierMaybe, KindCache)
	p := "Downloads/tool.dmg"
	f.file(p, 8192)
	f.age(p, 10)
	for range 2 {
		c := f.want(f.scan(), p, TierMeal, KindInstaller)
		if _, err := Ignore(f.env, []string{c.ID}, false); err != nil {
			t.Fatal(err)
		}
	}
	c := f.want(f.scan(), p, TierMaybe, KindInstaller)
	if _, err := Ignore(f.env, []string{c.ID}, true); err != nil {
		t.Fatal(err)
	}
	f.never(f.scan(), p)
	if err := Unprotect(f.env, f.p(p)); err != nil {
		t.Fatal(err)
	}
	f.want(f.scan(), p, TierMeal, KindInstaller)
}

func TestLegacyEntryAndOrphanAudit(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	stored := f.file(".dustkeeper-pet/stomach/legacy/000-note.txt", 100)
	original := f.p("Desktop/note.txt")
	old := Entry{ID: "legacy", Title: "note.txt", State: StateInStomach, DigestAt: time.Now().Add(-time.Hour), Bites: []Bite{{Orig: original, Stored: stored, Bytes: 100}}}
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{old}}); err != nil {
		t.Fatal(err)
	}
	unlisted := f.file(".dustkeeper-pet/stomach/unlisted/000-other.txt", 100)
	issues, err := Audit(f.env)
	if err != nil || len(issues) != 1 || issues[0].Path != unlisted {
		t.Fatal(issues, err)
	}
	if s := GetStatus(f.env); s.Stomach.NextDigestAt != nil || s.Stomach.Paused != 1 {
		t.Fatal(s.Stomach)
	}
	if d, err := Digest(f.env, nil); err != nil || len(d.Digested) > 0 || !exists(stored) {
		t.Fatal(d, err)
	}
	e, skips, err := Spit(f.env, "legacy")
	if err != nil || len(skips) > 0 || e.State != StateSpat || e.BatchID != "" || !exists(original) || !exists(unlisted) {
		t.Fatal(e, skips, err)
	}
}

func TestOlderMenuCannotBeReplayed(t *testing.T) {
	f := newFixture(t)
	p := f.file("Downloads/A.dmg", 10240)
	f.age("Downloads", 10)
	m := f.scan()
	f.scan()
	if err := writeJSON(f.env.menuPath(), m); err != nil {
		t.Fatal(err)
	}
	if _, err := Eat(f.env, []string{m.Candidates[0].ID}, false); err == nil || !exists(p) {
		t.Fatal("older snapshot replayed", err)
	}
}

func TestSpaceInventoryComparesLikeForLike(t *testing.T) {
	f := newFixture(t)
	f.file("Library/Caches/pip/archive", 128<<10)
	f.file("projects/site/package.json", 64)
	f.file("projects/site/package-lock.json", 64)
	f.file("projects/site/node_modules/pkg/code.js", 128<<10)
	f.file("Desktop/Movie.mp4", 128<<10)
	first := f.scan().Space
	if len(first.Items) != 3 || first.PreviousAt != nil {
		t.Fatal(first)
	}
	found := map[string]bool{}
	for _, item := range first.Items {
		found[item.Group] = true
	}
	if !found["app"] || !found["category"] || !found["project"] {
		t.Fatal(first)
	}
	f.file("Library/Caches/pip/archive", 256<<10)
	second := f.scan().Space
	if second.PreviousAt == nil || !second.PreviousAt.Equal(first.ScannedAt) || second.Items[0].DeltaBytes != 128<<10 || second.TotalBytes-first.TotalBytes != 128<<10 {
		t.Fatal(second)
	}
	p := f.p("Library/Caches/pip")
	inv := &finder{env: f.env, mcache: map[string]Measure{p: {Bytes: 2 * gb, Complete: true}}}
	report := inv.space(second.ScannedAt.Add(time.Hour), second)
	if len(report.Items) != 1 || !report.Items[0].Anomaly {
		t.Fatal(report.Items)
	}
	inv.mcache[p] = Measure{Bytes: 2 * gb, Complete: false}
	report = inv.space(second.ScannedAt.Add(time.Hour), second)
	if report.Items[0].Anomaly || report.Items[0].DeltaBytes != 0 || report.Items[0].Exact {
		t.Fatal(report.Items)
	}
}

func TestDuplicateSavedWhenKeeperVanishesBeforeExpiry(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	orig := f.file("Downloads/invoice.pdf", 8<<10)
	f.file("Downloads/invoice (1).pdf", 8<<10)
	f.age("Downloads", 20)
	m := f.scan()
	c := f.want(m, "Downloads/invoice (1).pdf", TierMeal, KindDuplicate)
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 {
		t.Fatal(err, r)
	}
	if err := os.Remove(orig); err != nil {
		t.Fatal(err)
	}
	f.env.Now = func() time.Time { return r.Eaten[0].DigestAt.Add(time.Minute) }
	d, err := Digest(f.env, nil)
	if err != nil || len(d.Digested) != 0 || len(d.Errors) != 0 || !exists(r.Eaten[0].Bites[0].Stored) {
		t.Fatal("unconfirmed duplicate should stay paused", err, d)
	}
	d, err = Digest(f.env, []string{r.Eaten[0].ID})
	if err != nil || len(d.Digested) != 0 || len(d.Errors) != 1 || !exists(r.Eaten[0].Bites[0].Stored) {
		t.Fatal(err, d)
	}
}

func TestReadOnlyCacheStateAndLock(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	f.file("Library/Caches/JetBrains/LocalHistory/changes", 64<<10)
	f.age("Library/Caches/JetBrains", 10)
	f.never(f.scan(), "Library/Caches/JetBrains")
	unlock, err := f.env.lock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Eat(f.env, nil, true); err == nil {
		t.Error("acquired lock twice")
	}
	unlock()
	if _, err := Eat(f.env, nil, true); err != nil {
		t.Fatal(err)
	}
}

func TestLegacyManualDigestAndHomeAlias(t *testing.T) {
	f := newFixture(t)
	stored := f.file(".dustkeeper-pet/stomach/old/000-head.txt", 8000)
	e := Entry{ID: "old", State: StateInStomach, Bytes: 8000, Bites: []Bite{{Orig: f.p("Desktop/head.txt"), Stored: stored, Bytes: 8000}}}
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{e}}); err != nil {
		t.Fatal(err)
	}
	list, err := InStomach(f.env)
	if err != nil || len(list) != 1 || !list[0].DigestPaused {
		t.Fatal(err, list)
	}
	d, err := Digest(f.env, []string{"old"})
	// A legacy record without a staged identity cannot authorize removal,
	// even when explicitly selected. Preserve the user's way back instead.
	if err != nil || len(d.Digested) != 0 || len(d.Errors) != 1 || d.Errors[0].Why != restoreOnlyReason || d.Bytes != 0 || !exists(stored) {
		t.Fatal(err, d)
	}
	before, err := os.ReadFile(stored)
	if err != nil {
		t.Fatal(err)
	}
	if _, skips, err := Spit(f.env, "old"); err != nil || len(skips) != 0 || exists(stored) {
		t.Fatal("legacy restore", err, skips)
	}
	after, err := os.ReadFile(e.Bites[0].Orig)
	if err != nil || len(before) != 8000 || string(before) != string(after) {
		t.Fatal("legacy restore lost data", err)
	}

	alias := filepath.Join(t.TempDir(), "alias")
	if err := os.Symlink(f.home, alias); err != nil {
		t.Fatal(err)
	}
	env, err := NewEnv(alias)
	if err != nil {
		t.Fatal(err)
	}
	env.DataDir = filepath.Join(alias, ".dustkeeper-pet")
	f.file("Desktop/real.txt", 100)
	if err := os.Symlink(f.p("Desktop"), f.p("shortcut")); err != nil {
		t.Fatal(err)
	}
	r, err := Feed(env, []string{filepath.Join(alias, "shortcut", "real.txt"), filepath.Join(alias, "Desktop", "real.txt")})
	if err != nil || len(r.Eaten) != 1 || len(r.Skipped) != 1 || r.Eaten[0].Bites[0].Orig != f.p("Desktop/real.txt") {
		t.Fatal(err, r)
	}
}
