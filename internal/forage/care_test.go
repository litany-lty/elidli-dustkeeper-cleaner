package forage

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func careFixture(t *testing.T) (*fixture, *CarePlan, []string) {
	t.Helper()
	f := idleFixture(t)
	f.file(chromeFile, 64<<10)
	f.file("Library/Caches/Google/Chrome/Profile 3/GPUCache/data_0", 24<<10)
	f.file("Library/Caches/Google/Chrome/Profile 1/GPUCache/progress.blend", 60<<10)
	plan, err := PlanCare(f.env, 5*time.Second)
	if err != nil || len(plan.Choices) != 2 || plan.Free < 0 || exists(f.env.DataDir) {
		t.Fatal(err, plan)
	}
	if plan.Choices[0].Path != f.p(chromeDir) || plan.Choices[0].Kind != "home_cache" || !plan.Expires.Equal(f.env.Now().Add(releaseLifetime)) {
		t.Fatal(plan)
	}
	return f, plan, []string{plan.Choices[0].ID, plan.Choices[1].ID}
}

func TestCareTargetAndScope(t *testing.T) {
	for _, mode := range []string{"already", "achieved", "insufficient", "lost reading", "before commit", "dropped"} {
		t.Run(mode, func(t *testing.T) {
			f, p, ids := careFixture(t)
			unrelated := stageForReview(t, f, f.file("Desktop/剪辑.mov", 55555))
			calls := 0
			read := func(home string) (int64, error) {
				calls++
				if home != f.home {
					t.Fatal("wrong volume")
				}
				if mode == "lost reading" && calls > 1 {
					return 0, errors.New("disk missing")
				}
				// Staging on the same volume never frees space. The
				// simulated volume recovers only after the bite is gone.
				digested := false
				if mode == "achieved" && !exists(p.Choices[0].Path) {
					l, err := loadLedger(f.env)
					if err != nil {
						t.Fatal(err)
					}
					for _, e := range l.Entries {
						for _, b := range e.Bites {
							if b.Orig == p.Choices[0].Path && b.Gone {
								digested = true
							}
						}
					}
				}
				if mode == "already" || digested || mode == "before commit" && calls >= 3 {
					return 120, nil
				}
				if mode == "dropped" && calls > 1 {
					return 50, nil
				}
				return 100, nil
			}
			r, err := applyCare(f.env, ids, 120, 4*time.Second, read)
			if err != nil || r.Target != 120 || !exists(unrelated.Bites[0].Stored) || !exists(f.p("Library/Caches/Google/Chrome/Profile 1/GPUCache/progress.blend")) {
				t.Fatal(r, err)
			}
			switch mode {
			case "already", "before commit":
				if r.Count != 0 || r.Stopped != 2 || r.Deleted != 0 {
					t.Fatal(r)
				}
			case "achieved":
				if r.Count != 1 || r.Stopped != 1 || r.Deleted != p.Choices[0].Bytes || r.Before != 100 || *r.After != 120 {
					t.Fatal(r)
				}
			case "insufficient", "dropped":
				if r.Count != 2 || r.Stopped != 0 || r.Deleted != p.Choices[0].Bytes+p.Choices[1].Bytes || *r.After > 100 {
					t.Fatal(r)
				}
			case "lost reading":
				if r.Count != 0 || r.After != nil || len(r.Skipped) != 2 {
					t.Fatal(r)
				}
			}
			for i, x := range p.Choices {
				if exists(x.Path) != (i >= r.Count) {
					t.Fatal(i, r)
				}
			}
		})
	}
}

func TestCareRejectsStaleOrForeignSelection(t *testing.T) {
	for _, mode := range []string{"empty", "path", "raw release", "forged", "duplicate", "mixed", "future", "expired", "changed", "excluded", "busy", "unknown", "pending", "wrong kind", "partial probe"} {
		t.Run(mode, func(t *testing.T) {
			f, p, ids := careFixture(t)
			sel := ids[:1]
			budget := 3 * time.Second
			switch mode {
			case "empty":
				sel = nil
			case "path":
				sel = []string{p.Choices[0].Path}
			case "raw release":
				sel = []string{sel[0][2:]}
			case "forged":
				sel = []string{sel[0][:len(sel[0])-2] + "zz"}
			case "wrong kind":
				sel = []string{"g" + sel[0][1:]}
			case "duplicate":
				sel = []string{sel[0], sel[0]}
			case "mixed":
				sel = append(sel, "h."+releaseID(f.env.Now().Add(-time.Minute), Measure{}))
			case "future":
				f.env.Now = time.Now
			case "expired":
				now := f.env.Now().Add(16 * time.Minute)
				f.env.Now = func() time.Time { return now }
			case "changed":
				f.file(chromeDir+"/session.db", 84)
			case "excluded":
				f.env.Config.Protect = []string{chromeFile}
			case "busy":
				f.env.Sys = &activitySys{busy: true, known: true}
			case "unknown":
				f.env.Sys = &activitySys{}
			case "pending":
				stageForReview(t, f, f.file("Desktop/note.csv", 1234))
				l, _ := loadLedger(f.env)
				l.Entries[0].Pending = "digest"
				if err := saveLedger(f.env, l); err != nil {
					t.Fatal(err)
				}
				if _, err := PlanCare(f.env, budget); err == nil {
					t.Fatal("pending transaction ignored")
				}
			case "partial probe":
				budget = time.Nanosecond
			}
			r, err := ApplyCare(f.env, sel, 0, budget)
			if err == nil && (r.Count != 0 || r.Deleted != 0 || len(r.Skipped) == 0) || !exists(f.p(chromeFile)) || !exists(p.Choices[1].Path) {
				t.Fatal(r, err)
			}
			if mode == "pending" {
				l, _ := loadLedger(f.env)
				if l.Entries[0].Pending != "digest" {
					t.Fatal("unrelated recovery")
				}
			}
		})
	}
}

func TestCareOnlyRebuiltOriginalGPU(t *testing.T) {
	for _, mode := range []string{"eligible", "changed during capacity probe", "original replaced", "stored changed", "other busy", "protected", "reference nested change"} {
		t.Run(mode, func(t *testing.T) {
			f := newFixture(t)
			const folder = "unit-cache/org.blenderfoundation.blender"
			const root = folder + "/com.apple.gpuarchiver"
			f.env.blenderCacheOverride = f.p(folder)
			generate := func(suffix string) {
				for _, name := range []string{"air64_v42/default-1cca11.metallib", "reflection/reflection-c4cafe.airr", "descriptor/descriptor-165f02.airp", "PersistentState"} {
					f.file(root+"/gpuarchiver-"+suffix+"/"+name, 512)
				}
			}
			generate("189afe")
			f.age(root, 7)
			gpu := stageForReview(t, f, f.p(root))
			movie := stageForReview(t, f, f.file("Desktop/电影.mov", 51200))
			keep := f.file("Projects/Atlas/releases/matching.mov", 51200)
			generate("abc331")
			p, err := PlanCare(f.env, 4*time.Second)
			if err != nil || len(p.Choices) != 1 || p.Choices[0].Path != gpu.Bites[0].Stored || p.Choices[0].Kind != "rebuilt_cache" || p.Report.PriorityBytes <= p.Choices[0].Bytes {
				t.Fatal(err, p)
			}
			switch mode {
			case "original replaced":
				if err := os.Rename(f.p(root), f.p(root+".other")); err != nil {
					t.Fatal(err)
				}
				generate("aabbcc")
			case "stored changed":
				if err := os.WriteFile(filepath.Join(gpu.Bites[0].Stored, "data.blend"), []byte("private"), 0600); err != nil {
					t.Fatal(err)
				}
			case "reference nested change":
				f.file(root+"/gpuarchiver-abc331/air64_v42/default-1cca11.metallib", 640)
			case "other busy":
				f.env.Sys = &activitySys{busy: true, known: true}
			case "protected":
				f.env.Config.Protect = []string{gpu.Bites[0].Stored}
			}
			reads := 0
			r, err := applyCare(f.env, []string{p.Choices[0].ID}, 0, 4*time.Second, func(string) (int64, error) {
				reads++
				if mode == "changed during capacity probe" && reads == 4 {
					if err := os.Rename(f.p(root), f.p(root+".retained")); err != nil {
						t.Fatal(err)
					}
					generate("c21abc")
				}
				return 123, nil
			})
			if err != nil || (r.Count == 1) != (mode == "eligible") || exists(gpu.Bites[0].Stored) == (mode == "eligible") || !exists(f.p(root)) || !exists(keep) || !exists(movie.Bites[0].Stored) {
				t.Fatal(r, err)
			}
			l, _ := loadLedger(f.env)
			if !l.Entries[1].DigestPaused {
				t.Fatal("unpaused unrelated group")
			}
		})
	}
}

func TestCareCompilerRoot(t *testing.T) {
	for _, p := range []string{"/tmp/test/cache", "/private/tmp", "/private/tmp/cache", "/private/tmp2/b/cache", "/private/tmp/.hidden/c", "/private/tmp/w/../cache", "/private/tmp/w//x", "relative/path"} {
		if compilerUnder("/private/tmp", p) != "" {
			t.Fatal(p)
		}
	}
	if got := compilerUnder("/private/tmp", "/private/tmp/正常路径/a/b/swift-cache"); got != "/private/tmp/正常路径" {
		t.Fatal(got)
	}
	for _, kind := range []string{"apk_copy", "gradle_copy", "verified_copy", "installed_version", "rebuilt_cache", strings.Repeat("x", 10)} {
		if compilerTitle(kind) != "" {
			t.Fatal(kind)
		}
	}
}

func TestCareCompilerEndToEnd(t *testing.T) {
	f := idleFixture(t)
	cache := "temp/session/build/swift-cache"
	clangCompilerFixture(f, cache, 32<<20)
	keep := f.file("temp/session/sources/presentation.swift", 1234)
	apk := f.file("temp/session/result.apk", 2034)
	p, err := PlanCare(f.env, 8*time.Second)
	if err != nil || len(p.Choices) != 1 || p.Choices[0].Kind != "swift_modules" || p.Choices[0].Path != f.p(cache) || exists(f.env.DataDir) {
		t.Fatal(p, err)
	}
	ids := []string{p.Choices[0].ID}
	before := p.Choices[0].Bytes
	probes := 0
	r, err := applyCare(f.env, ids, 20, 10*time.Second, func(_ string) (int64, error) {
		probes++
		if probes >= 3 {
			return 21, nil
		}
		return 12, nil
	})
	if err != nil || r.Stopped != 1 || r.Deleted != 0 {
		t.Fatal(r, err)
	}
	r, err = ApplyCare(f.env, ids, 0, 10*time.Second)
	if err != nil || r.Count != 1 || r.Deleted != before || len(r.Skipped) != 0 {
		t.Fatal(r, err)
	}
	if !exists(keep) || !exists(apk) || !exists(f.p(cache)) {
		t.Fatal("unselected paths changed")
	}
	post, err := PlanCare(f.env, 8*time.Second)
	if err != nil || len(post.Choices) != 0 || post.Report.TemporaryBytes != 0 {
		t.Fatal(post, err)
	}
	r, err = ApplyCare(f.env, ids, 0, 10*time.Second)
	if err != nil || r.Deleted != 0 || len(r.Skipped) != 1 {
		t.Fatal("old choice reused", r, err)
	}
}

func TestPreviewImpactAndMixedCache(t *testing.T) {
	for f, want := range map[cacheFormat]string{npmDownloads: "offline", cargoDownloads: "offline", pipDownloads: "offline", goBuild: "compile", cyclesKernels: "compile", chromeHTTP: "network", chromeGPU: "local", "unknown": "manual"} {
		if got := careImpact(f); got != want {
			t.Fatalf("%s: %s", f, got)
		}
	}
	cache := diskTarget{title: "app", format: goBuild}
	const changed = "最近 3 天内有改动。"
	m := Measure{Complete: true, Bytes: 300, Files: 4, coldFiles: 2, coldBytes: 120}
	if h := describeHold(cache, m, changed); h.ColdFiles != 2 || h.ColdBytes != 120 || h.Bytes != 300 {
		t.Fatal(h)
	}
	if h := describeHold(cache, m, "受保护"); h.ColdBytes != 0 {
		t.Fatal(h)
	}
	for _, mutate := range []func(*Measure){func(m *Measure) { m.Links = true }, func(m *Measure) { m.Complete = false }, func(m *Measure) { m.HasUserState = true }, func(m *Measure) { m.otherOwner = true }, func(m *Measure) { m.UnknownContent = true }, func(m *Measure) { m.Unsafe = "secret" }} {
		n := m
		mutate(&n)
		if h := describeHold(cache, n, changed); h.ColdBytes != 0 {
			t.Fatal(h)
		}
	}
}

// Information about a matching idle policy is not consent or a proof.
// A fake staged policy takes precedence over the irreversible shortcut.
func TestCareIdleHintNeverAuthorizes(t *testing.T) {
	for _, kind := range []string{"new", "alreadyOn", "ordinary", "daily", "protected", "mixed", "deletedPolicy"} {
		t.Run(kind, func(t *testing.T) {
			f := idleFixture(t)
			root := "Library/Caches/go-build"
			name := root + "/aa/" + strings.Repeat("a", 64) + "-d"
			if kind == "ordinary" {
				name = chromeFile
			}
			payload := f.file(name, 33<<20)
			switch kind {
			case "daily":
				grantSnacks(f.env)
			case "alreadyOn":
				grantRenewable(f.env)
			case "deletedPolicy":
				grantRenewable(f.env)
				f.env.Config.AutoRenewableConsent = ""
			case "protected":
				f.env.Config.Protect = []string{root}
			case "mixed":
				f.file(root+"/draft.txt", 1024)
			}
			now := time.Now().Add(1 * time.Hour)
			f.env.Now = func() time.Time { return now }
			plan, err := PlanCare(f.env, 6*time.Second)
			if err != nil || len(plan.Choices) != 0 || !exists(payload) || exists(f.env.DataDir) {
				t.Fatal(err, plan)
			}
			shouldHint := kind == "new" || kind == "alreadyOn" || kind == "deletedPolicy"
			hint := false
			for _, h := range plan.Deferred {
				if h.Rule != "" {
					if h.Rule != "renewable" || h.RetryAfter <= now.Unix() || h.RetryAfter > now.Add(diskIdle).Unix() {
						t.Fatal(h)
					}
					hint = true
				}
			}
			if hint != shouldHint {
				t.Fatal("incorrect idle policy hint", kind, plan.Deferred)
			}
			if kind != "alreadyOn" && f.env.Config.renewableConsent() != "" {
				t.Fatal("inspection must not grant an idle policy")
			}
			if r := renewAfter(t, f, 24); (r != nil) != (kind == "alreadyOn") || (r != nil && r.Deleted != 0) || !exists(payload) {
				t.Fatal("hint became an action", r)
			}
		})
	}
}

func TestManualCodeCacheChangeDoesNotBlockOtherProfiles(t *testing.T) {
	f := idleFixture(t)
	root := "Library/Caches/Microsoft Edge/"
	dir := func(profile string) string { return root + profile + "/Code Cache/js/" }
	for _, profile := range []string{"Default", "Profile 1"} {
		f.file(dir(profile)+"index", 24)
		f.file(dir(profile)+"index-dir/the-real-index", 128)
		f.file(dir(profile)+"0123456789abcdef_0", 24<<10)
	}
	offline := f.file(root+"Profile 1/Cache/Cache_Data/0123456789abcdef_0", 64<<10)
	p, err := PlanCare(f.env, 5*time.Second)
	if err != nil || len(p.Choices) != 2 {
		t.Fatal(err, p)
	}
	extra := f.file(dir("Default")+"plan.psd", 16<<10)
	r, err := applyCare(f.env, []string{p.Choices[0].ID, p.Choices[1].ID}, 0, 5*time.Second, func(string) (int64, error) { return 100, nil })
	if err != nil || r.Count != 1 || len(r.Skipped) != 1 || !exists(extra) || !exists(offline) ||
		!exists(f.p(dir("Default")+"index")) || exists(f.p(dir("Profile 1")+"index")) {
		t.Fatal(err, r)
	}
}
