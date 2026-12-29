package forage

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"dustkeeper/internal/assess"
)

func reviewTempFixture(f *fixture, obs assess.OpenObservation) []ReviewEvidence {
	f.t.Helper()
	r := DiskReport{}
	r.reviewTemporary(f.env, f.p("temp"), time.Now().Add(5*time.Second), 1, obs)
	var result []ReviewEvidence
	for _, item := range r.Items {
		if !item.ReviewOnly || item.Actionable || item.Group != "temporary" || item.ID != "" {
			f.t.Fatal("temporary review gained a mutation route")
		}
		var caches []string
		for _, ev := range item.Evidence {
			if ev.Reason == "" || ev.Bytes <= 0 || !contains(item.Path, ev.Path) {
				f.t.Fatal("incomplete evidence")
			}
			if ev.Kind == "swift_modules" {
				caches = append(caches, ev.Path)
			}
		}
		if len(item.ReviewPaths) != len(caches) {
			f.t.Fatal("legacy paths should contain Swift caches only")
		}
		for i, path := range caches {
			if item.ReviewPaths[i] != path {
				f.t.Fatal("legacy path mismatch")
			}
		}
		result = append(result, item.Evidence...)
	}
	return result
}

func TestSwiftEvidenceLayoutVariants(t *testing.T) {
	f := newFixture(t)
	f.env.Now = func() time.Time { return time.Now().Add(96 * time.Hour) }
	obs := assess.OpenObservation{Coverage: "visible_processes_only"}
	cache := "temp/work/build/tools/tmp/ModuleCache.noindex"
	bucket := cache + "/J3M2AB4K88/"
	for _, name := range []string{"A-123ABC.pcm", "B-123ABC.pcm", "C-123ABC.pcm", "modules.idx"} {
		marker := "CPCH"
		if name == "modules.idx" {
			marker = "BCGI"
		}
		compilerFixtureFile(f, bucket+name, marker, 4096)
	}
	compilerFixtureFile(f, cache+"/Foundation-12345678.swiftmodule", "\xe2\x9c\xa8\x0e", int(32*mb))
	f.file("temp/work/sibling/.git/config", 4096)
	items := reviewTempFixture(f, obs)
	actual := measure(f.p(cache), time.Now().Add(time.Second), nil)
	if len(items) != 1 || items[0].Kind != "swift_modules" || items[0].Bytes != actual.Bytes ||
		items[0].Path != f.p(cache) || items[0].Reference != "" {
		t.Fatal("expected evidence for just the independent cache")
	}
	for _, name := range []string{"swift-cache", "SwiftModuleCache", "swift-module-cache", "ModuleCache", "swift_module_cache.noindex"} {
		if !swiftCacheName.MatchString(name) {
			t.Error(name)
		}
	}
	partial := assess.OpenObservation{Coverage: "partial_visible_processes"}
	busy := assess.OpenObservation{Coverage: obs.Coverage, Paths: map[string]bool{f.p(bucket + "modules.idx"): true}}
	if reviewTempFixture(f, partial) != nil || reviewTempFixture(f, busy) != nil {
		t.Fatal("partial or active observation")
	}
	// A valid-looking bucket name alone must not excuse an empty directory.
	if err := os.Mkdir(f.p(cache+"/XYZAAAAA123"), 0755); err != nil {
		t.Fatal(err)
	}
	if reviewTempFixture(f, obs) != nil {
		t.Fatal("cache with empty bucket")
	}
}

func TestTemporaryAPKRenamedCopies(t *testing.T) {
	for _, sub := range []string{"", "手机安装包", "Android/版本/导出"} {
		t.Run(sub, func(t *testing.T) {
			f := newFixture(t)
			dir := filepath.Join("Downloads", sub)
			base := f.file("temp/set/base.APK", 4097, 'a')
			split := f.file("temp/set/split_config.arm64_v8a.apk", 4097, 'b')
			keepBase := f.file(filepath.Join(dir, "主包.apk"), 4097, 'a')
			keepSplit := f.file(filepath.Join(dir, "arm (1).apk"), 4097, 'b')
			obs := assess.OpenObservation{Coverage: "visible_processes_only"}
			if reviewTempFixture(f, obs) != nil {
				t.Fatal("fresh files")
			}
			f.env.Now = func() time.Time { return time.Now().Add(48 * time.Hour) }
			items := reviewTempFixture(f, obs)
			expected := map[string]string{base: keepBase, split: keepSplit}
			if len(items) != len(expected) {
				t.Fatal("missing renamed copies", len(items))
			}
			for _, ev := range items {
				fi, err := os.Stat(ev.Path)
				if err != nil || ev.Kind != "apk_copy" || expected[ev.Path] != ev.Reference || ev.Bytes != diskBytes(fi) {
					t.Fatal("wrong APK evidence")
				}
				delete(expected, ev.Path)
			}
			f.file(filepath.Join(dir, "arm (1).apk"), 4097, 'a')
			if reviewTempFixture(f, obs) != nil {
				t.Fatal("identical size but missing content")
			}
		})
	}
}

type apkBusyReference struct {
	fakeSys
	path string
}

func (s apkBusyReference) Open(path string, dir bool) (bool, bool) {
	return path == s.path, true
}

func TestTemporaryAPKUnsafeSets(t *testing.T) {
	for _, scenario := range []string{"repo", "link", "hardlink", "incomplete", "busy", "busy-reference", "single-copy", "separate-folders", "protect", "mixed", "sidecar", "recent-directory"} {
		t.Run(scenario, func(t *testing.T) {
			f := newFixture(t)
			f.env.Now = func() time.Time { return time.Now().Add(48 * time.Hour) }
			f.file("temp/set/base.apk", 1024)
			src := f.file("temp/set/feature.apk", 1024)
			f.file("Downloads/data/items/base.apk", 1024)
			other := f.file("Downloads/other.apk", 1024)
			ref := f.p("Downloads/data/items/feature.apk")
			obs := assess.OpenObservation{Coverage: "visible_processes_only"}
			switch scenario {
			case "link":
				if err := os.Symlink(other, ref); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(other, ref); err != nil {
					t.Fatal(err)
				}
			case "single-copy":
			case "separate-folders":
				f.file("Downloads/second/feature.apk", 1024)
			default:
				f.file("Downloads/data/items/feature.apk", 1024)
				switch scenario {
				case "repo":
					f.file("Downloads/data/.git/config", 8)
				case "sidecar":
					f.file("Downloads/data/items/feature.apk.aria2", 8)
				case "incomplete":
					obs.Coverage = "unknown"
				case "busy":
					obs.Paths = map[string]bool{src: true}
				case "busy-reference":
					f.env.Sys = apkBusyReference{f.sys, ref}
				case "protect":
					f.env.Config.Protect = []string{ref}
					if err := f.env.loadProtection(); err != nil {
						t.Fatal(err)
					}
				case "mixed":
					f.file("temp/set/notes.txt", 32)
				case "recent-directory":
					at := f.env.Now()
					if err := os.Chtimes(f.p("temp/set"), at, at); err != nil {
						t.Fatal(err)
					}
				}
			}
			if reviewTempFixture(f, obs) != nil {
				t.Fatal("unsafe set produced evidence")
			}
		})
	}
}
