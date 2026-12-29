package forage

import (
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeSys struct {
	onlyHere map[string]string // dir -> reason
}

func (s fakeSys) GitState(dir string) (bool, bool, string) {
	if _, err := os.Lstat(filepath.Join(dir, ".git")); err != nil {
		return false, false, ""
	}
	if why, ok := s.onlyHere[dir]; ok {
		return true, true, why
	}
	return true, false, ""
}
func (fakeSys) Open(string, bool) (bool, bool)    { return false, true }
func (fakeSys) LastUsed(string) (time.Time, bool) { return time.Time{}, false }

func init() {
	// Small files are enough in tests.
	lim.snack, lim.appCache, lim.logs, lim.tool = 10<<10, 20<<10, 5<<10, 30<<10
	lim.media, lim.mediaChild, lim.deps, lim.dir, lim.installer = 30<<10, 10<<10, 5<<10, 1<<10, 1<<10
}

type fixture struct {
	t    *testing.T
	home string
	env  *Env
	sys  fakeSys
}

func newFixture(t *testing.T) *fixture {
	home := t.TempDir()
	home, _ = filepath.EvalSymlinks(home)
	fx := &fixture{t: t, home: home, sys: fakeSys{onlyHere: map[string]string{}}}
	fx.env = &Env{Home: home, DataDir: filepath.Join(home, ".dustkeeper-pet"), Now: time.Now, Config: defaultConfig(), Sys: fx.sys}
	return fx
}

func (fx *fixture) p(rel string) string { return filepath.Join(fx.home, filepath.FromSlash(rel)) }

// file writes size bytes of non-zero data (so blocks are really allocated).
func (fx *fixture) file(rel string, size int, content ...byte) string {
	p := fx.p(rel)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		fx.t.Fatal(err)
	}
	b := make([]byte, size)
	fill := byte('x')
	if len(content) > 0 {
		fill = content[0]
	}
	for i := range b {
		b[i] = fill
	}
	if err := os.WriteFile(p, b, 0o644); err != nil {
		fx.t.Fatal(err)
	}
	return p
}

// age sets every mtime under rel to days ago.
func (fx *fixture) age(rel string, days int) {
	t := time.Now().Add(-time.Duration(days) * 24 * time.Hour)
	root := fx.p(rel)
	var dirs []string
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			dirs = append(dirs, p)
			return nil
		}
		_ = os.Chtimes(p, t, t)
		return nil
	})
	for i := len(dirs) - 1; i >= 0; i-- {
		_ = os.Chtimes(dirs[i], t, t)
	}
}

func (fx *fixture) scan() *Menu {
	m, err := Scan(fx.env, 10*time.Second)
	if err != nil {
		fx.t.Fatal(err)
	}
	return m
}

func findByPath(m *Menu, p string) *Candidate {
	for i := range m.Candidates {
		for _, q := range m.Candidates[i].Paths {
			if q == p {
				return &m.Candidates[i]
			}
		}
	}
	return nil
}

func (fx *fixture) want(m *Menu, rel string, tier Tier, kind string) *Candidate {
	fx.t.Helper()
	c := findByPath(m, fx.p(rel))
	if c == nil {
		fx.t.Fatalf("%s should be food (%s/%s) but was not found", rel, tier, kind)
	}
	if c.Tier != tier || c.Kind != kind {
		fx.t.Fatalf("%s: got %s/%s, want %s/%s (%s)", rel, c.Tier, c.Kind, tier, kind, c.Reason)
	}
	return c
}

func (fx *fixture) never(m *Menu, rel string) {
	fx.t.Helper()
	p := fx.p(rel)
	for _, c := range m.Candidates {
		for _, q := range c.Paths {
			if q == p || strings.HasPrefix(q, p+string(filepath.Separator)) || strings.HasPrefix(p, q+string(filepath.Separator)) {
				fx.t.Fatalf("%s must not be food, but %q (%s) claims %s", rel, c.Title, c.Kind, q)
			}
		}
	}
}

// buildHome recreates, in miniature, what was found on the real disk.
func buildHome(fx *fixture) {
	// Snacks
	fx.file("Library/Caches/JetBrains/IdeaIC/index.bin", 40<<10)
	fx.age("Library/Caches/JetBrains", 2)
	fx.file("Library/Caches/qoder-updater/pending/Qoder.zip", 40<<10)
	fx.age("Library/Caches/qoder-updater", 5)
	fx.file("Library/Caches/com.apple.Safari/Cache.db", 80<<10) // system cache: never
	fx.age("Library/Caches/com.apple.Safari", 30)
	busy := fx.file("Library/Caches/com.busy.app/blob", 80<<10)
	if err := os.Chtimes(busy, fx.env.Now(), fx.env.Now()); err != nil {
		fx.t.Fatal(err)
	}
	fx.file(".npm/_cacache/content-v2/sha512/aa/bb/"+strings.Repeat("c", 124), 40<<10)
	fx.age(".npm", 3)
	fx.file("Library/Logs/OldApp/a.log", 20<<10)
	fx.age("Library/Logs/OldApp", 40)

	// Installers and crash dumps
	fx.file("Downloads/ChatGPT.dmg", 50<<10)
	fx.age("Downloads/ChatGPT.dmg", 13)
	fx.file("Downloads/Qoder Installer.app/Contents/MacOS/x", 20<<10)
	fx.age("Downloads/Qoder Installer.app", 20)
	fx.file("Downloads/setup.exe", 20<<10)
	fx.file("Downloads/tool/照片审核处理工具.exe", 20<<10)     // the program itself, inside a folder
	fx.file("Downloads/deep-research-report.md", 3000) // probably downloaded on purpose
	fx.file("java_error_in_idea.hprof", 30<<10)
	fx.age("java_error_in_idea.hprof", 10)

	// Duplicate downloads: three identical, one different
	for _, n := range []string{"zhaopianshenhe", "zhaopianshenhe (1)", "zhaopianshenhe (2) 3"} {
		fx.file("Downloads/"+n+"/a.jpg", 9<<10, 'a')
		fx.file("Downloads/"+n+"/b.jpg", 7<<10, 'b')
	}
	fx.file("Downloads/zhaopianshenhe (2)/a.jpg", 9<<10, 'z')
	fx.age("Downloads", 30)

	// AI reports in the home root, plus one fresh one
	fx.file("openclaw_fixes_report.md", 3000)
	fx.file("openclaw_optimization_100_rounds.md", 3000)
	fx.file("test.html", 500)
	fx.age("openclaw_fixes_report.md", 20)
	fx.age("openclaw_optimization_100_rounds.md", 20)
	fx.age("test.html", 20)
	fx.file("today_report.md", 100) // too fresh

	// Old versions next to newer ones
	fx.file("Downloads/pdf/pdf_converter.py", 2000)
	fx.file("Downloads/pdf/pdf_converter_v2.py", 2000)
	fx.file("Downloads/pdf/pdf_converter_v4.py", 2000)
	fx.file("Downloads/pdf/notes.md", 2000)
	fx.age("Downloads/pdf", 30)

	// Dated, temp and hash-suffixed folders
	fx.file(".dustkeeper-closeout-20261109/evidence.txt", 4<<10)
	fx.age(".dustkeeper-closeout-20261109", 25)
	fx.file("tmp-dd8d6288d945dc58/x.bin", 4<<10)
	fx.age("tmp-dd8d6288d945dc58", 20)
	fx.file(".local/share/wanfa-fresh-reader-a400850/src/main.go", 8<<10)
	fx.age(".local/share/wanfa-fresh-reader-a400850", 30)
	// A dated folder that is a git repo with unpushed work: must stay.
	fx.file("release-20261001/.git/HEAD", 100)
	fx.file("release-20261001/main.go", 4<<10)
	fx.age("release-20261001", 40)
	fx.sys.onlyHere[fx.p("release-20261001")] = "有 2 个没推送的提交"

	// Stale project with node_modules, and an active one
	fx.file("IdeaProjects/old-site/package.json", 100)
	fx.file("IdeaProjects/old-site/package-lock.json", 100)
	fx.file("IdeaProjects/old-site/node_modules/react/index.js", 20<<10)
	fx.age("IdeaProjects/old-site", 90)
	fx.file("IdeaProjects/live-site/package.json", 100)
	fx.file("IdeaProjects/live-site/package-lock.json", 100)
	fx.file("IdeaProjects/live-site/node_modules/react/index.js", 20<<10)
	fx.age("IdeaProjects/live-site/node_modules", 90)
	fx.file("IdeaProjects/live-site/src/app.js", 100) // edited today

	// Idle tool folder vs an active one
	fx.file(".minimax/bunny/model.bin", 40<<10)
	fx.age(".minimax", 60)
	fx.file(".workbuddy/sessions/s.json", 40<<10) // used today

	// Old video cache
	fx.file("Movies/bilibili/1031891827/video.m4s", 40<<10)
	fx.age("Movies/bilibili", 70)

	// Things that must never be food
	fx.file(".ssh/id_ed25519", 400)
	fx.age(".ssh", 400)
	fx.file("Documents/tmp-old/x.txt", 4<<10)
	fx.age("Documents", 400)
	fx.file("Downloads/IMG_20260101_1200.jpg", 4<<10)
	fx.age("Downloads/IMG_20260101_1200.jpg", 300)
	fx.file(".config/tool-20250101/config.json", 4<<10)
	fx.age(".config", 300)
}

func TestScanFindsTheRightFood(t *testing.T) {
	fx := idleFixture(t)
	buildHome(fx)
	m := fx.scan()

	fx.never(m, "Library/Caches/JetBrains")
	fx.never(m, "Library/Caches/qoder-updater")
	fx.want(m, ".npm/_cacache", TierMaybe, KindCache)
	fx.want(m, "Library/Logs/OldApp/a.log", TierMaybe, KindLogs)
	fx.want(m, "Downloads/ChatGPT.dmg", TierMeal, KindInstaller)
	fx.want(m, "Downloads/Qoder Installer.app", TierMeal, KindInstaller)
	fx.want(m, "java_error_in_idea.hprof", TierMeal, KindCrashDump)
	fx.want(m, "Downloads/setup.exe", TierMeal, KindInstaller)
	fx.never(m, "Downloads/tool")
	if c := fx.want(m, "Downloads/deep-research-report.md", TierMaybe, KindAIReport); c.Selected {
		t.Fatal("downloaded reports must not be pre-selected")
	}

	dup := fx.want(m, "Downloads/zhaopianshenhe (1)", TierMeal, KindDuplicate)
	if len(dup.Paths) != 2 || findByPath(m, fx.p("Downloads/zhaopianshenhe (2) 3")) != dup {
		t.Fatalf("duplicates: %v", dup.Paths)
	}
	fx.never(m, "Downloads/zhaopianshenhe")     // the one kept
	fx.never(m, "Downloads/zhaopianshenhe (2)") // different content

	rep := fx.want(m, "openclaw_fixes_report.md", TierMaybe, KindAIReport)
	if findByPath(m, fx.p("test.html")) != rep || findByPath(m, fx.p("openclaw_optimization_100_rounds.md")) != rep {
		t.Fatalf("reports should be one group: %v", rep.Paths)
	}
	fx.never(m, "today_report.md")

	fx.want(m, "Downloads/pdf/pdf_converter.py", TierMaybe, KindOldVersion)
	fx.want(m, "Downloads/pdf/pdf_converter_v2.py", TierMaybe, KindOldVersion)
	fx.never(m, "Downloads/pdf/pdf_converter_v4.py")
	fx.never(m, "Downloads/pdf/notes.md")

	fx.want(m, ".dustkeeper-closeout-20261109", TierMaybe, KindDatedDir)
	fx.want(m, "tmp-dd8d6288d945dc58", TierMaybe, KindTempDir)
	fx.want(m, ".local/share/wanfa-fresh-reader-a400850", TierMaybe, KindCheckout)
	fx.never(m, "release-20261001")

	fx.want(m, "IdeaProjects/old-site/node_modules", TierMeal, KindDeps)
	fx.never(m, "IdeaProjects/live-site")
	fx.never(m, "IdeaProjects/old-site/package.json")

	if c := fx.want(m, ".minimax", TierMaybe, KindIdleTool); c.Selected {
		t.Fatal("maybe items must not be pre-selected")
	}
	fx.never(m, ".workbuddy")
	fx.want(m, "Movies/bilibili", TierMaybe, KindOldMedia)

	fx.never(m, ".ssh")
	fx.never(m, "Documents")
	fx.never(m, "Downloads/IMG_20260101_1200.jpg")
	fx.never(m, ".config")
	fx.never(m, "Library/Caches/com.apple.Safari")
	fx.never(m, "Library/Caches/com.busy.app")
	fx.never(m, ".dustkeeper-pet")
}

func TestEatSpitAndDigest(t *testing.T) {
	fx := idleFixture(t)
	grantSnacks(fx.env)
	buildHome(fx)
	// A read-only cache folder has to be present at scan time. Injecting
	// new data after staging must block even an immediate manual digest.
	validGoFixture(t, fx, consentCache, false)
	if err := os.Chmod(fx.p(consentCache+"/ff"), 0555); err != nil {
		t.Fatal(err)
	}
	m := fx.scan()
	before := GetStatus(fx.env).Fullness

	r, err := Eat(fx.env, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Eaten) != m.Totals()[TierSnack].Count {
		t.Fatalf("ate %d snacks, menu had %d; skipped %+v", len(r.Eaten), m.Totals()[TierSnack].Count, r.Skipped)
	}
	for _, e := range r.Eaten {
		if e.Tier != TierSnack {
			t.Fatalf("--snacks ate a %s", e.Tier)
		}
	}
	if exists(fx.p(consentCache)) || !exists(fx.p(".npm/_cacache")) || !exists(fx.p("Library/Caches/JetBrains")) || !exists(fx.p("Library/Caches/qoder-updater")) {
		t.Fatal("automatic staging crossed the cache allowlist")
	}
	if exists(fx.p("Downloads/ChatGPT.dmg")) == false {
		t.Fatal("a meal was eaten without being chosen")
	}
	if after := GetStatus(fx.env).Fullness; after <= before {
		t.Fatalf("fullness did not go up: %d -> %d", before, after)
	}

	// Choose one meal.
	dmg := findByPath(m, fx.p("Downloads/ChatGPT.dmg"))
	r2, err := Eat(fx.env, []string{dmg.ID}, false)
	if err != nil || len(r2.Eaten) != 1 {
		t.Fatalf("eat meal: %v %+v", err, r2)
	}
	// Eating the same id again: it is no longer on the menu.
	r3, _ := Eat(fx.env, []string{dmg.ID}, false)
	if len(r3.Eaten) != 0 || len(r3.Skipped) != 1 {
		t.Fatalf("second eat: %+v", r3)
	}

	// Spit it back.
	if _, skips, err := Spit(fx.env, r2.Eaten[0].ID); err != nil || len(skips) > 0 {
		t.Fatalf("spit: %v %v", err, skips)
	}
	if !exists(fx.p("Downloads/ChatGPT.dmg")) {
		t.Fatal("spat file not back")
	}

	// Digest is only for what is due, unless named.
	d, err := Digest(fx.env, nil)
	if err != nil || len(d.Digested) != 0 {
		t.Fatalf("digested too early: %+v %v", d, err)
	}
	cache := r.Eaten[0]
	stored := cache.Bites[0].Stored
	d, err = Digest(fx.env, []string{cache.ID})
	if err != nil || len(d.Digested) != 1 || len(d.Errors) > 0 {
		t.Fatalf("digest now: %+v %v", d, err)
	}
	if exists(stored) {
		t.Fatal("digested item still on disk")
	}
	if _, _, err := Spit(fx.env, cache.ID); err == nil {
		t.Fatal("spitting a digested item should fail")
	}

	// Time passes: everything left is due.
	fx.env.Now = func() time.Time { return time.Now().Add(8 * 24 * time.Hour) }
	d, err = Digest(fx.env, nil)
	if err != nil || len(d.Digested) != len(r.Eaten)-1 {
		t.Fatalf("digest due: %d of %d, %v %+v", len(d.Digested), len(r.Eaten)-1, err, d.Errors)
	}
	if left, _ := InStomach(fx.env); len(left) != 0 {
		t.Fatalf("stomach not empty: %d", len(left))
	}
}

func TestEatRefusesWhatChangedAfterTheScan(t *testing.T) {
	fx := newFixture(t)
	buildHome(fx)
	m := fx.scan()
	c := findByPath(m, fx.p(".dustkeeper-closeout-20261109"))
	// Someone writes into it after the scan.
	fx.file(".dustkeeper-closeout-20261109/new.txt", 10)
	r, err := Eat(fx.env, []string{c.ID}, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Eaten) != 0 || len(r.Skipped) == 0 {
		t.Fatalf("changed folder was eaten: %+v", r)
	}
	if !exists(fx.p(".dustkeeper-closeout-20261109/evidence.txt")) {
		t.Fatal("file gone")
	}
}

func TestEatRefusesAStaleMenu(t *testing.T) {
	fx := newFixture(t)
	grantSnacks(fx.env)
	buildHome(fx)
	fx.scan()
	fx.env.Now = func() time.Time { return time.Now().Add(25 * time.Hour) }
	if _, err := Eat(fx.env, nil, true); err == nil {
		t.Fatal("ate from a day-old menu")
	}
}

func TestSpitNeverOverwrites(t *testing.T) {
	fx := newFixture(t)
	buildHome(fx)
	m := fx.scan()
	c := findByPath(m, fx.p("java_error_in_idea.hprof"))
	r, err := Eat(fx.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 {
		t.Fatalf("%v %+v", err, r)
	}
	fx.file("java_error_in_idea.hprof", 5) // a new one appears
	_, skips, err := Spit(fx.env, r.Eaten[0].ID)
	if err != nil || len(skips) != 1 {
		t.Fatalf("spit over existing file: %v %v", err, skips)
	}
	if b, _ := os.ReadFile(fx.p("java_error_in_idea.hprof")); len(b) != 5 {
		t.Fatal("new file was overwritten")
	}
}

func TestUserProtectList(t *testing.T) {
	fx := newFixture(t)
	buildHome(fx)
	fx.env.Config.Protect = []string{"~/.minimax", "Downloads/ChatGPT.dmg"}
	m := fx.scan()
	fx.never(m, ".minimax")
	fx.never(m, "Downloads/ChatGPT.dmg")
}

func TestDupKey(t *testing.T) {
	cases := map[string]string{
		"zhaopianshenhe (2) 3": "zhaopianshenhe",
		"report copy 2.pdf":    "report.pdf",
		"报告 副本.docx":           "报告.docx",
		"photo (1).jpg":        "photo.jpg",
	}
	for in, want := range cases {
		_, base := dupKey(in, !strings.Contains(in, "."))
		if base != want {
			t.Errorf("%q -> %q, want %q", in, base, want)
		}
	}
}

func TestHunger(t *testing.T) {
	now := time.Now()
	st := State{Fullness: 100, UpdatedAt: now}
	if f := st.fullnessAt(now.Add(36 * time.Hour)); f < 45 || f > 55 {
		t.Fatalf("half way after 36h, got %.1f", f)
	}
	if f := st.fullnessAt(now.Add(100 * time.Hour)); f != 0 {
		t.Fatalf("empty after 100h, got %.1f", f)
	}
	if mood, _ := Mood(5); mood != "starving" {
		t.Fatal(mood)
	}
}

func TestFeed(t *testing.T) {
	fx := newFixture(t)
	buildHome(fx)
	fx.file("Desktop/old-notes.txt", 2000)
	r, err := Feed(fx.env, []string{
		fx.p("Desktop/old-notes.txt"), // ok
		fx.p("Downloads"),             // whole standard folder: no
		fx.p(".ssh/id_ed25519"),       // protected: no
		"/etc/hosts",                  // outside home: no
		fx.p(".dustkeeper-pet"),       // her own data: no
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Eaten) != 1 || len(r.Skipped) != 4 {
		t.Fatalf("eaten %d skipped %+v", len(r.Eaten), r.Skipped)
	}
	if exists(fx.p("Desktop/old-notes.txt")) || !exists(fx.p("Downloads")) || !exists(fx.p(".ssh/id_ed25519")) {
		t.Fatal("wrong things moved")
	}
	if _, _, err := Spit(fx.env, r.Eaten[0].ID); err != nil || !exists(fx.p("Desktop/old-notes.txt")) {
		t.Fatalf("spit fed item: %v", err)
	}
}

func TestLegacyFullnessSurvivesRemovedTreats(t *testing.T) {
	fx := idleFixture(t)
	now := fx.env.Now()
	updated := now.Add(-18 * time.Hour)
	meal := now.Add(-24 * time.Hour)
	if err := writeJSON(fx.env.statePath(), map[string]any{
		"fullness": 48.25, "updated_at": updated, "last_meal_at": meal,
		"total_eaten_bytes": 4096, "meals": 2,
		"last_treat_at": updated, "treat_day": now.Local().Format("2006-01-02"),
		"treats_today": 6, "treats": 42,
	}); err != nil {
		t.Fatal(err)
	}

	// The old value still decays from its original timestamp. Reading it
	// must not replay an old treat or reset the pet to the default fullness.
	s := GetStatus(fx.env)
	if s.Fullness != 23 || s.LastMealAt == nil || !s.LastMealAt.Equal(meal) || s.Meals != 2 || s.TotalEatenBytes != 4096 {
		t.Fatal(s)
	}
	status, err := json.Marshal(s)
	if err != nil {
		t.Fatal(err)
	}
	fx.scan()
	st, err := loadState(fx.env)
	if err != nil || st.Fullness != 48.25 || !st.UpdatedAt.Equal(updated) || !st.LastMealAt.Equal(meal) || st.Meals != 2 || st.TotalEatenBytes != 4096 {
		t.Fatal(st, err)
	}
	saved, err := os.ReadFile(fx.env.statePath())
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"last_treat_at", "treat_day", "treats_today", "treats"} {
		if strings.Contains(string(status), key) || strings.Contains(string(saved), key) {
			t.Fatalf("obsolete field %s still present", key)
		}
	}
}

func TestFullnessRequiresSuccessfulStaging(t *testing.T) {
	fx := idleFixture(t)
	if err := saveState(fx.env, State{UpdatedAt: fx.env.Now()}); err != nil {
		t.Fatal(err)
	}
	check := func(fullness, meals int, bytes int64) {
		t.Helper()
		s := GetStatus(fx.env)
		if s.Fullness != fullness || s.Meals != meals || s.TotalEatenBytes != bytes || (s.LastMealAt == nil) != (meals == 0) {
			t.Fatalf("unexpected meal credit: %+v", s)
		}
	}
	if _, err := Eat(fx.env, []string{"no-menu"}, false); err == nil {
		t.Fatal("accepted a missing menu")
	}
	fx.scan()
	check(0, 0, 0)

	const path = "Downloads/old.dmg"
	fx.file(path, 50<<10)
	fx.age(path, 30)
	item := fx.want(fx.scan(), path, TierMeal, KindInstaller)
	check(0, 0, 0)
	if r, err := Feed(fx.env, []string{fx.p("Downloads")}); err != nil || len(r.Skipped) != 1 {
		t.Fatal(r, err)
	}
	check(0, 0, 0)

	r, err := Eat(fx.env, []string{item.ID, "unknown"}, false)
	if err != nil || len(r.Eaten) != 1 || len(r.Skipped) != 1 || len(r.Eaten[0].Bites) != 1 ||
		!exists(r.Eaten[0].Bites[0].Stored) || exists(fx.p(path)) {
		t.Fatal(r, err)
	}
	check(12, 1, item.Bytes)
	if again, err := Eat(fx.env, []string{item.ID}, false); err != nil || len(again.Eaten) != 0 {
		t.Fatal(again, err)
	}
	if d, err := Digest(fx.env, []string{r.Eaten[0].ID}); err != nil || len(d.Digested) != 1 {
		t.Fatal(d, err)
	}
	check(12, 1, item.Bytes)

	// Immediate cleanup goes through staging too. The cache earns one meal.
	fx.file(chromeFile, 24<<10)
	cache := fx.disk()[fx.p(chromeDir)]
	check(12, 1, item.Bytes)
	if released, err := Release(fx.env, []string{cache.ID}); err != nil || released.DeletedCount != 1 || exists(cache.Path) {
		t.Fatal(released, err)
	}
	check(24, 2, item.Bytes+cache.Bytes)
}
