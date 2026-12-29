package forage

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func brewFixture(t *testing.T, f *fixture, archive string) string {
	t.Helper()
	rel := brewFolder + "/" + strings.Repeat("a", 64) + "--" + archive
	p := f.file(rel, 64<<10)
	file, err := os.OpenFile(p, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.Write([]byte{0x1f, 0x8b, 8, 0}); err != nil {
		t.Fatal(err)
	}
	if err = file.Close(); err != nil {
		t.Fatal(err)
	}
	return rel
}

func TestMixedHomebrewStoreNeverMovesAsAUnit(t *testing.T) {
	f := idleFixture(t)
	grantSnacks(f.env)
	good := brewFixture(t, f, "tool-2.0.arm64.bottle.1.tar.gz")
	active := brewFixture(t, f, "tool-3.0.arm64.bottle.tar.gz")
	pending := brewFixture(t, f, "tool-4.0.arm64.bottle.tar.gz.incomplete")
	unknown := brewFolder + "/" + strings.Repeat("b", 64) + "--fake.bottle.tar.gz"
	f.file(unknown, 128<<10)
	protected := brewFixture(t, f, "private-1.0.bottle.tar.gz")
	f.env.Config.Protect = []string{protected}
	busy := &activitySys{fakeSys: f.sys, known: true}
	f.env.Sys = busy
	if err := os.Chtimes(f.p(active), f.env.Now(), f.env.Now()); err != nil {
		t.Fatal(err)
	}
	menu := f.scan()
	c := f.want(menu, good, TierMaybe, kindToolCache)
	if c.Selected || len(menu.Candidates) != 1 || len(c.Paths) != 1 || c.Paths[0] != f.p(good) {
		t.Fatal(menu.Candidates)
	}
	for _, p := range []string{active, pending, unknown, protected} {
		f.never(menu, p)
	}
	if r, err := Eat(f.env, nil, true); err != nil || len(r.Eaten) > 0 {
		t.Fatal(r, err)
	}
	busy.busy = true
	if r, err := Eat(f.env, []string{c.ID}, false); err != nil || len(r.Skipped) != 1 || !exists(f.p(good)) {
		t.Fatal(r, err)
	}
	busy.busy = false
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 || !r.Eaten[0].DigestPaused || !exists(f.p(pending)) {
		t.Fatal(r, err)
	}
	if _, skipped, err := Spit(f.env, r.Eaten[0].ID); err != nil || len(skipped) != 0 || !exists(f.p(good)) {
		t.Fatal(skipped, err)
	}
	f.never(f.scan(), good)
}

func TestManualNpxNeedsIsolatedInstallation(t *testing.T) {
	for _, kind := range []string{"ready", "modified", "external", "hardlinked", "secret", "busy", "recent", "symlink-parent", "new-file"} {
		t.Run(kind, func(t *testing.T) {
			f := newFixture(t)
			now := time.Now().Add(20 * 24 * time.Hour)
			f.env.Now = func() time.Time { return now }
			p := npxFolder + "/23ab45cd67ef89ab"
			f.file(p+"/package.json", 128)
			f.file(p+"/package-lock.json", 128)
			tool := f.file(p+"/node_modules/demo/bin.js", 64<<10)
			wrapper := f.p(p + "/node_modules/.bin/demo")
			if err := os.MkdirAll(filepath.Dir(wrapper), 0700); err != nil {
				t.Fatal(err)
			}
			target := "../demo/bin.js"
			switch kind {
			case "modified":
				f.file(p+"/my-work.md", 42)
			case "external":
				target = f.file("Desktop/script.js", 42)
			case "hardlinked":
				if err := os.Link(tool, f.p("backup")); err != nil {
					t.Fatal(err)
				}
			case "secret":
				f.file(p+"/node_modules/demo/.env", 10)
			case "busy":
				f.env.Sys = &activitySys{fakeSys: f.sys, known: true, busy: true}
			case "recent":
				f.env.Now = time.Now
				f.age(p, 120)
			case "symlink-parent":
				if err := os.Symlink(f.p(p+"/node_modules/demo"), f.p(p+"/node_modules/out")); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.Symlink(target, wrapper); err != nil {
				t.Fatal(err)
			}
			menu := f.scan()
			if kind != "ready" && kind != "new-file" {
				f.never(menu, p)
				return
			}
			c := f.want(menu, p, TierMaybe, kindToolCache)
			if c.Selected {
				t.Fatal("preselected")
			}
			if kind == "new-file" {
				f.file(p+"/scratch", 1)
			}
			r, err := Eat(f.env, []string{c.ID}, false)
			if err != nil {
				t.Fatal(err)
			}
			if kind == "new-file" {
				if len(r.Skipped) != 1 || !exists(tool) {
					t.Fatal(r)
				}
				return
			}
			if len(r.Eaten) != 1 || !r.Eaten[0].DigestPaused {
				t.Fatal(r)
			}
			if _, skips, err := Spit(f.env, r.Eaten[0].ID); err != nil || len(skips) != 0 || !exists(wrapper) {
				t.Fatal(err, skips)
			}
		})
	}
}

func TestReviewOnlyCacheAndIdlePolicy(t *testing.T) {
	f := idleFixture(t)
	keep := []string{"Library/Caches/example-updater/pending/update.zip", "Library/Caches/example.ShipIt/update.7/Tool.app/data",
		"Library/Caches/test.BundleMigration/backups/archive", "Library/pnpm/store/v11/bin",
		"Library/Caches/unrecognized/sessions.json", "Library/Caches/offline/local.safetensors",
		"Library/Caches/JetBrains/LocalHistory/chunk", ".m2/repository/org/local.jar", ".gradle/caches/modules-2/files.jar"}
	for _, path := range keep {
		f.file(path, 64<<10)
	}
	const root = ".npm/_cacache"
	f.file(root+"/content-v2/sha512/ab/cd/"+strings.Repeat("0", 124), 128<<10)
	f.age(root, 120)
	now := time.Now().Add(2 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	menu := f.scan()
	if len(menu.Candidates) != 0 {
		t.Fatal(menu.Candidates)
	}
	disk := f.disk()
	for _, p := range []string{root, "Library/Caches/example-updater", "Library/Caches/example.ShipIt", "Library/Caches/test.BundleMigration", "Library/pnpm/store", ".m2/repository", ".gradle/caches"} {
		item := disk[f.p(p)]
		if !item.ReviewOnly || item.Actionable {
			t.Fatal(p, item)
		}
	}
	now = now.Add(48 * time.Hour)
	c := f.want(f.scan(), root, TierMaybe, KindCache)
	if disk := f.disk(); !disk[f.p(root)].Actionable {
		t.Fatal(disk)
	}
	now = now.Add(-30 * time.Hour)
	if _, why := f.env.checkStillFood(f.p(root), c.Prints[0], *c, now); why == "" {
		t.Fatal("stale approval bypasses 72-hour check")
	}
}

func TestPreviewLeavesNoPublishedSelectionOrReconciliation(t *testing.T) {
	f := idleFixture(t)
	path := brewFixture(t, f, "demo-1.bottle.tar.gz")
	p, err := Preview(f.env, time.Second)
	if err != nil || exists(f.env.DataDir) || p.SnapshotID != "" {
		t.Fatal(err, p)
	}
	c := f.want(p, path, TierMaybe, kindToolCache)
	saved := f.scan()
	before, err := os.ReadFile(f.env.menuPath())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Preview(f.env, time.Second); err != nil {
		t.Fatal(err)
	}
	after, err := os.ReadFile(f.env.menuPath())
	if err != nil || string(before) != string(after) {
		t.Fatal("changed menu", err)
	}
	if r, err := Eat(f.env, []string{c.ID}, false); err != nil || len(r.Eaten) != 0 || !exists(f.p(path)) {
		t.Fatal(err, r)
	}
	saved.PolicyVersion = 0
	if err := writeJSON(f.env.menuPath(), saved); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadMenu(f.env); err == nil {
		t.Fatal("old menu survived policy change")
	}
}

func TestTemporaryFoldersOnlyVisibleForReview(t *testing.T) {
	f := newFixture(t)
	base := f.p("temp")
	outside := f.file("data.bin", 1024)
	f.file("temp/work/preview", 4096)
	if err := os.Symlink(outside, f.p("temp/work/link")); err != nil {
		t.Fatal(err)
	}
	r := &DiskReport{}
	r.temporaryFolders(f.env, base, time.Now().Add(time.Second), 1)
	if len(r.Items) != 1 || !r.Items[0].ReviewOnly || r.Items[0].Actionable || !exists(outside) {
		t.Fatal(r)
	}
}

func TestWeakNameSignalsNeverClaimSoleBackup(t *testing.T) {
	f := newFixture(t)
	f.file("Desktop/保留稿.md.bak", 1280)
	f.file("Desktop/old.md", 1280)
	f.file("Desktop/old.md.bak", 1280)
	f.file("Desktop/sandbox/plan.txt", 1280)
	f.age("Desktop", 60)
	menu := f.scan()
	f.never(menu, "Desktop/保留稿.md.bak")
	if c := f.want(menu, "Desktop/old.md.bak", TierMaybe, KindOldVersion); c.Selected {
		t.Fatal("backup selected by name")
	}
	if c := f.want(menu, "Desktop/sandbox", TierMaybe, KindTempDir); c.Selected {
		t.Fatal("dated folder selected by name")
	}
}
