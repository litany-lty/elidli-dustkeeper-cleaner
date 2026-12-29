package forage

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	chromeDir  = "Library/Caches/Google/Chrome/Default/Cache"
	chromeFile = chromeDir + "/Cache_Data/0123456789abcdef_0"
)

func idleFixture(t *testing.T) *fixture {
	f := newFixture(t)
	// Age both mtime and ctime without depending on real user data or
	// trying to change system time.
	now := time.Now().Add(5 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	return f
}

func (f *fixture) python39(rel string) {
	f.t.Helper()
	file := f.file(rel, 24<<10)
	header := []byte{0x61, 13, 13, 10, 0, 0, 0, 0, 9, 9, 9, 9, 12, 0, 0, 0, 0xe3}
	fd, err := os.OpenFile(file, os.O_WRONLY, 0)
	if err != nil {
		f.t.Fatal(err)
	}
	defer fd.Close()
	if _, err := fd.Write(header); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) disk() map[string]DiskItem {
	f.t.Helper()
	r, err := Disk(f.env, 5*time.Second)
	if err != nil {
		f.t.Fatal(err)
	}
	if r.Notes == nil || r.Items == nil || r.TotalBytes <= 0 || r.ScannedAt.IsZero() {
		f.t.Fatal(r)
	}
	byPath := map[string]DiskItem{}
	seen := map[string]bool{}
	for _, item := range r.Items {
		if item.ID == "" || seen[item.ID] || item.Path == "" || byPath[item.Path].ID != "" {
			f.t.Fatal("invalid or duplicate item", item)
		}
		byPath[item.Path], seen[item.ID] = item, true
	}
	return byPath
}

func TestDiskCacheFormatsAndReadOnlyScope(t *testing.T) {
	f := idleFixture(t)
	f.python39("Library/Caches/com.apple.python/Users/test/runner.cpython-39.pyc")
	f.python39("Library/Caches/com.apple.python/Users/test/核验_第二轮.cpython-39.pyc")
	for root, payload := range map[string]string{
		chromeDir: "/Cache_Data/0123456789abcdef_0",
		"Library/Caches/Google/Chrome/Profile 3/Code Cache": "/js/0123456789abcdef_0",
		"Library/Caches/Google/Chrome/Profile 3/GPUCache":   "/data_0",
		"Library/Caches/go-build":                           "/ab/" + strings.Repeat("a", 64) + "-d",
		".cache/pip":                                        pipPayload + ".body",
		".npm/_cacache":                                     "/content-v2/sha512/ca/fe/" + strings.Repeat("1", 124),
		".cargo/registry/cache":                             "/index.crates.io-1234567890abcdef/libc-0.2.180.crate",
		"Library/Caches/Homebrew/downloads":                 "/" + strings.Repeat("a", 64) + "--go--1.2.arm64.bottle.tar.gz",
		".cache/cycles/kernels":                             "/Apple_M5/kernel.metallib",
	} {
		f.file(root+payload, 24<<10)
	}
	for _, path := range []string{
		"Library/Caches/JetBrains/IntelliJIdea2026.2/LocalHistory/changes",
		"Library/Caches/A.ShipIt/update.001/App.app/Contents/data",
		"Library/Caches/com.google.antigravity/pending/Antigravity.zip",
		"Library/Caches/Unknown/cache.dat", ".npm/_npx/01234/node_modules/lib/index.js",
		"Library/Developer/Xcode/DerivedData/Project/SourcePackages/source.swift",
	} {
		f.file(path, 24<<10)
	}
	f.file(".cache/codex-runtimes/tool", 24<<10)
	f.file("Library/Caches/com.apple.Safari/Cache.db", 24<<10)
	f.file("Library/Caches/pip"+pipPayload, 24<<10)
	f.env.Config.Protect = []string{"library/caches/PIP/http-v2"}
	items := f.disk()
	if exists(f.env.DataDir) || len(items) != 16 {
		t.Fatalf("unexpected writes or scope: %d entries, %+v", len(items), items)
	}
	active := 0
	for _, item := range items {
		if item.Actionable {
			active++
			if item.Group != "cache" || !item.Exact || item.Bytes < 24<<10 {
				t.Fatal(item)
			}
		} else if item.Group != "review" {
			t.Fatal(item)
		}
	}
	if items[f.p(consentCache)].Actionable || items[f.p(".cache/cycles/kernels")].Actionable {
		t.Fatal("file names alone authorized permanent deletion")
	}
	if active != 8 {
		t.Fatalf("unexpected actionable matches %d: %+v", active, items)
	}
	if res, err := Release(f.env, []string{items[f.p(".npm/_npx")].ID}); err != nil || res.DeletedCount != 0 || len(res.Skipped) != 1 || exists(f.env.DataDir) {
		t.Fatal(err, res)
	}
}

func TestReleaseRechecksRecognizedCacheLayoutsAfterMove(t *testing.T) {
	f := idleFixture(t)
	const (
		module = "Library/Caches/com.apple.python/Users/test/tool/requests_toolbelt/cookies/"
		kernel = ".cache/cycles/kernels/Apple_M5/film_convert_sample_count_half_rgba/PSO_GENERIC/"
	)
	for _, path := range []string{
		module + "forgetful.cpython-39.pyc", module + "__init__.cpython-39.pyc",
		"Library/Caches/com.apple.python/Users/test/lib/client_credentials.cpython-39.pyc",
		"Library/Caches/com.apple.python/Users/test/lib/_git_credential.cpython-39.pyc",
	} {
		f.python39(path)
	}
	for _, path := range []string{
		chromeDir + "/No_Vary_Search/journal.baj", chromeDir + "/No_Vary_Search/snapshot.baf",
		kernel + "0059E686E15E7680CF7B5C3C04952CFC.bin",
		".cache/cycles/kernels/Apple_M5/film/PSO_SPECIALIZED_SHADE/0059E686E15E7680CF7B5C3C04952CFC.bin",
	} {
		f.file(path, 24<<10)
	}
	items := f.disk()
	var ids []string
	for _, item := range items {
		if item.Path == f.p(".cache/cycles/kernels") && !item.Actionable {
			continue
		}
		if !item.Actionable {
			t.Fatal(item)
		}
		ids = append(ids, item.ID)
	}
	r, err := Release(f.env, ids)
	if err != nil || r.DeletedCount != 2 || len(r.Skipped) != 0 || !exists(f.p(kernel+"0059E686E15E7680CF7B5C3C04952CFC.bin")) {
		t.Fatal(err, r)
	}
	for _, rel := range []string{
		module + "bookmarks.cpython-39.pyc", module + "cookies.sqlite",
		"Library/Caches/com.apple.python/Users/test/cookies/forgetful.cpython-39.pyc",
		chromeDir + "/No_Vary_Search/export.baf", kernel + "design.bin",
	} {
		t.Run(filepath.Base(rel), func(t *testing.T) {
			f := idleFixture(t)
			if strings.HasSuffix(rel, ".pyc") {
				f.python39(rel)
			} else {
				f.file(rel, 24<<10)
			}
			for _, item := range f.disk() {
				if item.Actionable {
					t.Fatal(item)
				}
			}
		})
	}
}

func TestBytecodeFilenameAloneCannotOverrideProtection(t *testing.T) {
	const dir = "Library/Caches/com.apple.python"
	const name = "/lib/client_credentials.cpython-39.pyc"
	for _, offset := range []int64{0, 4, 16} {
		f := idleFixture(t)
		f.python39(dir + name)
		fd, err := os.OpenFile(f.p(dir+name), os.O_WRONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fd.WriteAt([]byte{255}, offset); err != nil {
			t.Fatal(err)
		}
		if err := fd.Close(); err != nil {
			t.Fatal(err)
		}
		if item := f.disk()[f.p(dir)]; item.Actionable || item.Group != "review" {
			t.Fatal(offset, item)
		}
	}
	f := idleFixture(t)
	f.python39("Desktop" + name)
	r, err := Feed(f.env, []string{f.p("Desktop" + name)})
	if err != nil || len(r.Eaten) != 0 || len(r.Skipped) != 1 {
		t.Fatal(err, r)
	}
}

func TestDiskSkipsRiskyContentsAndActivity(t *testing.T) {
	for _, test := range []struct {
		name string
		add  func(*fixture) error
	}{
		{"other data", func(f *fixture) error { f.file(chromeDir+"/book.pdf", 1); return nil }},
		{"nested checkout", func(f *fixture) error { f.file(chromeDir+"/.git/HEAD", 1); return nil }},
		{"parent checkout", func(f *fixture) error { f.file("Library/Caches/.git/HEAD", 1); return nil }},
		{"user state", func(f *fixture) error { return os.Mkdir(f.p(chromeDir+"/Sessions"), 0700) }},
		{"busy", func(f *fixture) error { f.env.Sys = &activitySys{busy: true, known: true}; return nil }},
		{"unknown usage", func(f *fixture) error { f.env.Sys = &activitySys{}; return nil }},
		{"symbolic link", func(f *fixture) error { return os.Symlink(f.p(chromeFile), f.p(chromeDir+"/index")) }},
		{"hard link", func(f *fixture) error { return os.Link(f.p(chromeFile), f.p(chromeDir+"/index")) }},
		{"recent change", func(f *fixture) error { f.age(chromeDir, 30); f.env.Now = time.Now; return nil }},
		{"future", func(f *fixture) error { f.age(chromeDir, -60); return nil }},
	} {
		t.Run(test.name, func(t *testing.T) {
			f := idleFixture(t)
			f.file(chromeFile, 24<<10)
			if err := test.add(f); err != nil {
				t.Fatal(err)
			}
			item, ok := f.disk()[f.p(chromeDir)]
			if !ok || item.Actionable || item.Group != "review" {
				t.Fatal(item)
			}
			if test.name == "hard link" {
				st, err := os.Stat(f.p(chromeFile))
				if err != nil || item.Bytes != diskBytes(st) {
					t.Fatal(err, item.Bytes)
				}
			}
		})
	}
}

func TestReleaseOnlySelectedAndNeverSweepOtherEntries(t *testing.T) {
	f := idleFixture(t)
	old := f.file("Desktop/old.txt", 50)
	eaten, err := Feed(f.env, []string{old})
	if err != nil || len(eaten.Eaten) != 1 {
		t.Fatal(err, eaten)
	}
	f.env.Now = func() time.Time { return eaten.Eaten[0].DigestAt.Add(time.Hour) }
	f.file(chromeFile, 24<<10)
	pip := f.file(".cache/pip"+pipPayload, 22<<10)
	f.scan()
	menu, err := os.ReadFile(f.env.menuPath())
	if err != nil {
		t.Fatal(err)
	}
	items := f.disk()
	cache, stomach := items[f.p(chromeDir)], items[f.env.stomachDir()]
	if !cache.Actionable || stomach.Actionable || stomach.Group != "stomach" {
		t.Fatal(items)
	}
	if _, err := Release(f.env, nil); err == nil {
		t.Fatal("empty release accepted")
	}
	r, err := Release(f.env, []string{cache.ID, cache.ID, stomach.ID, "unknown"})
	if err != nil || r.DeletedCount != 1 || r.DeletedBytes != cache.Bytes || len(r.Skipped) != 2 || exists(cache.Path) || !exists(pip) {
		t.Fatal(err, r)
	}
	r, err = Release(f.env, []string{cache.ID})
	if err != nil || r.DeletedCount != 0 || len(r.Skipped) != 1 {
		t.Fatal(err, r)
	}
	left, err := InStomach(f.env)
	if err != nil || len(left) != 1 || left[0].ID != eaten.Eaten[0].ID {
		t.Fatal(err, left)
	}
	after, err := os.ReadFile(f.env.menuPath())
	if err != nil || !bytes.Equal(menu, after) {
		t.Fatal("disk commands changed the regular menu")
	}
}

func TestReleaseRevalidatesTheSelection(t *testing.T) {
	for _, name := range []string{"old", "clock rollback", "rewritten", "busy", "protected", "renamed", "hardlinked", "restored"} {
		t.Run(name, func(t *testing.T) {
			f := idleFixture(t)
			file := f.file(chromeFile, 24<<10)
			id := f.disk()[f.p(chromeDir)].ID
			scanned := f.env.Now()
			switch name {
			case "old":
				f.env.Now = func() time.Time { return scanned.Add(releaseLifetime + time.Second) }
			case "clock rollback":
				f.env.Now = func() time.Time { return scanned.Add(-time.Second) }
			case "rewritten":
				fp, err := fingerprint(file)
				if err != nil {
					t.Fatal(err)
				}
				f.file(chromeFile, 24<<10, 'y')
				if err := os.Chtimes(file, fp.ModTime, fp.ModTime); err != nil {
					t.Fatal(err)
				}
			case "busy":
				f.env.Sys = &activitySys{busy: true, known: true}
			case "protected":
				f.env.Config.Protect = []string{chromeFile}
			case "renamed":
				if err := os.Rename(f.p(chromeDir), f.p(chromeDir+".old")); err != nil {
					t.Fatal(err)
				}
				f.file(chromeFile, 24<<10)
			case "hardlinked":
				if err := os.Link(file, f.p("second")); err != nil {
					t.Fatal(err)
				}
			case "restored":
				staged, err := Feed(f.env, []string{f.p(chromeDir)})
				if err != nil || len(staged.Eaten) != 1 {
					t.Fatal(err, staged)
				}
				if _, _, err := Spit(f.env, staged.Eaten[0].ID); err != nil {
					t.Fatal(err)
				}
				if f.disk()[f.p(chromeDir)].Actionable {
					t.Fatal("restored item offered")
				}
			}
			r, err := Release(f.env, []string{id})
			if err != nil || r.DeletedBytes != 0 || len(r.Skipped) != 1 || !exists(file) {
				t.Fatal(err, r)
			}
		})
	}
}

type busyAfterMove struct{ fakeSys }

func (busyAfterMove) Open(p string, dir bool) (bool, bool) {
	return strings.Contains(p, "/stomach/"), true
}

func TestReleaseBusyStagedFileRemainsRecoverable(t *testing.T) {
	f := idleFixture(t)
	f.env.Sys = busyAfterMove{}
	source := f.file(chromeFile, 30<<10)
	cache := f.disk()[f.p(chromeDir)]
	r, err := Release(f.env, []string{cache.ID})
	if err != nil || r.DeletedCount != 0 || len(r.Skipped) != 1 || r.Skipped[0].ID != cache.ID {
		t.Fatal(err, r)
	}
	left, err := InStomach(f.env)
	if err != nil || len(left) != 1 || !left[0].DigestPaused {
		t.Fatal(err, left)
	}
	if _, _, err := Spit(f.env, left[0].ID); err != nil || !exists(source) {
		t.Fatal(err)
	}
}

func TestManualDigestRejectsModifiedTree(t *testing.T) {
	f := newFixture(t)
	f.file("Desktop/folder/file", 100)
	eaten, err := Feed(f.env, []string{f.p("Desktop/folder")})
	if err != nil || len(eaten.Eaten) != 1 {
		t.Fatal(err, eaten)
	}
	entry := eaten.Eaten[0]
	added := filepath.Join(entry.Bites[0].Stored, "new")
	if err := os.WriteFile(added, []byte("injected"), 0600); err != nil {
		t.Fatal(err)
	}
	r, err := Digest(f.env, []string{entry.ID})
	if err != nil || r.Bytes != 0 || len(r.Errors) != 1 || !exists(added) {
		t.Fatal(err, r)
	}
}

func TestManualBrowserCodeCachesOnly(t *testing.T) {
	for _, b := range codeBrowserRoots {
		t.Run(b.name, func(t *testing.T) {
			f := idleFixture(t)
			root := b.path + "/Profile 2/Code Cache"
			f.file(root+"/js/0123456789abcdef_0", 24<<10)
			check := func(want bool) {
				t.Helper()
				row, ok := f.disk()[f.p(root)]
				if !ok || row.Actionable != want || f.env.autoCache(f.p(root)) || f.env.Config.directCache(chromeCode) {
					t.Fatalf("manual=%v row=%+v", want, row)
				}
			}
			check(false)
			f.file(root+"/js/index", 24)
			f.file(root+"/js/index-dir/the-real-index", 128)
			check(true)
			f.file(root+"/wasm/0123456789abcdef_1", 24<<10)
			check(false)
			f.file(root+"/wasm/index", 24)
			f.file(root+"/wasm/index-dir/the-real-index", 128)
			check(true)
			f.file(root+"/js/project.psd", 24<<10)
			check(false)
			for _, rel := range []string{b.path + "/Work/Code Cache", root + "/nested", b.path + "/Default/Cache", b.path + "/Profile 1/Cookies", b.path + "/Default/GPUCache", "Documents/" + root} {
				if cacheFormatFor(rel) != "" {
					t.Fatal(rel)
				}
			}
		})
	}
}
