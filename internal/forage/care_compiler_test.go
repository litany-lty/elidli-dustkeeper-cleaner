package forage

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

func (fakeSys) compilerFixture() {}

type compilerHandles struct {
	fakeSys
	busy, unknown bool
	during        func()
}

func (s compilerHandles) Open(string, bool) (bool, bool) {
	if s.during != nil {
		s.during()
	}
	return s.busy, !s.unknown
}

func TestCareCompilerOnlyApprovedChild(t *testing.T) {
	for _, name := range []string{"go-cache", "clang-cache", "SwiftModuleCache.noindex"} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			root := f.p("temp/work")
			cache := "temp/work/build/" + name
			if name == "go-cache" {
				goCompilerFixture(f, cache, 32<<20)
			} else {
				clangCompilerFixture(f, cache, 32<<20)
			}
			keep := []string{"project/.git/config", "data.sqlite", "image.img", "update.pkg", "notes.txt"}
			for _, rel := range keep {
				f.file("temp/work/"+rel, 100)
			}
			now := time.Now().Add(96 * time.Hour)
			f.env.Now = func() time.Time { return now }
			deadline := time.Now().Add(20 * time.Second)
			ev, recent := inspectCompiler(f.env, root, f.p(cache), deadline)
			id, ok := f.env.compilerChoice(root, ev, now, deadline)
			if !ok || recent || !strings.HasPrefix(id, "c.") || releaseExpired(strings.TrimPrefix(id, "c."), now) {
				t.Fatal(ev, id)
			}
			if n, err := f.env.clearCompilerChoice(root, ev, now, deadline, id); err != nil || n != ev.Bytes {
				t.Fatalf("cleared %d/%d: %v", n, ev.Bytes, err)
			}
			m := measure(ev.Path, deadline, nil)
			if !m.Complete || m.Files != 0 || !m.Print.IsDir {
				t.Fatal(m)
			}
			for _, rel := range keep {
				data, err := os.ReadFile(filepath.Join(root, rel))
				if err != nil || string(data) != strings.Repeat("x", 100) {
					t.Fatal(rel, err)
				}
			}
			if n, err := f.env.clearCompilerChoice(root, ev, now, deadline, id); err == nil || n != 0 {
				t.Fatal("replayed", n, err)
			}
		})
	}
}

func TestCareCompilerPreflightRefusals(t *testing.T) {
	f := newFixture(t)
	const dir = "temp/work/build/clang-cache"
	root := f.p("temp/work")
	pcm := clangCompilerFixture(f, dir, 32<<20)
	now := time.Now().Add(96 * time.Hour)
	f.env.Now = func() time.Time { return now }
	deadline := time.Now().Add(20 * time.Second)
	ev, _ := inspectCompiler(f.env, root, f.p(dir), deadline)
	id, ok := f.env.compilerChoice(root, ev, now, deadline)
	if !ok {
		t.Fatal("missing test choice")
	}
	for _, scenario := range []string{"wrong-id", "other-root", "parent", "nested-workspace", "kind", "reference", "bytes", "deadline", "future", "expired", "recent", "busy", "unknown", "protected", "retained", "real-system", "real-environment"} {
		t.Run(scenario, func(t *testing.T) {
			e, hint, at, end, expected, workspace := *f.env, ev, now, deadline, id, root
			switch scenario {
			case "wrong-id":
				expected = id + "0"
			case "other-root":
				workspace = f.p("temp/another")
			case "parent":
				hint.Path = root
			case "nested-workspace":
				workspace = filepath.Dir(hint.Path)
			case "kind":
				hint.Kind = "swift_modules"
			case "reference":
				hint.Reference = hint.Path
			case "bytes":
				hint.Bytes++
			case "deadline":
				end = time.Now().Add(-time.Second)
			case "future":
				at = now.Add(time.Second)
			case "expired":
				at = now.Add(-releaseLifetime - time.Second)
			case "recent":
				e.Now = time.Now
				at = time.Now()
			case "busy":
				e.Sys = compilerHandles{busy: true}
			case "unknown":
				e.Sys = compilerHandles{unknown: true}
			case "protected":
				e.Config.Protect = []string{pcm}
				if err := e.loadProtection(); err != nil {
					t.Fatal(err)
				}
			case "retained":
				e.choices.Paths = map[string]choice{f.p(pcm): {Count: 1}}
			case "real-system":
				e.Sys = realSystem{}
			case "real-environment":
				e.fromDisk = true
			}
			if scenario != "wrong-id" {
				if _, ok := e.compilerChoice(workspace, hint, at, end); ok {
					t.Fatal("issued a choice")
				}
			}
			if n, err := e.clearCompilerChoice(workspace, hint, at, end, expected); err == nil || n != 0 {
				t.Fatal(n, err)
			}
			if m := measure(ev.Path, deadline, nil); !m.Complete || m.Bytes != ev.Bytes {
				t.Fatal("partial removal", m)
			}
		})
	}
}

func TestCareCompilerRejectsChangedTrees(t *testing.T) {
	for _, scenario := range []string{"rewrite", "swap-workspace", "extra-file", "hard-link", "symlink", "new-project", "during-probe", "read-only"} {
		t.Run(scenario, func(t *testing.T) {
			f := newFixture(t)
			const dir = "temp/work/clang-cache"
			root := f.p("temp/work")
			pcm := clangCompilerFixture(f, dir, 32<<20)
			now := time.Now().Add(96 * time.Hour)
			f.env.Now = func() time.Time { return now }
			deadline := time.Now().Add(20 * time.Second)
			ev, _ := inspectCompiler(f.env, root, f.p(dir), deadline)
			id, ok := f.env.compilerChoice(root, ev, now, deadline)
			if !ok {
				t.Fatal("missing test choice")
			}
			var err error
			switch scenario {
			case "rewrite":
				compilerFixtureFile(f, dir+"/ABCD123456/B-ABCDEF.pcm", "CPCHdifferent", 1024)
			case "swap-workspace":
				if err = os.Rename(root, root+"-old"); err != nil {
					t.Fatal(err)
				}
				if err = os.Mkdir(root, 0755); err != nil {
					t.Fatal(err)
				}
				err = os.Rename(f.p("temp/work-old/clang-cache"), ev.Path)
			case "extra-file":
				f.file(dir+"/notes.txt", 10)
			case "hard-link":
				err = os.Link(f.p(pcm), f.p("outside"))
			case "symlink":
				err = os.Symlink(f.p(pcm), f.p(dir+"/ABCD123456/Z-ABCDEF.pcm"))
			case "read-only":
				bucket := f.p(dir + "/ABCD123456")
				err = os.Chmod(bucket, 0500)
				defer os.Chmod(bucket, 0755)
				if _, ok := f.env.compilerChoice(root, ev, now, deadline); ok {
					t.Fatal("read-only bucket")
				}
			case "new-project":
				f.file("temp/work/go.mod", 13)
			case "during-probe":
				f.env.Sys = compilerHandles{during: func() { f.file(dir+"/notes.txt", 100) }}
			}
			if err != nil {
				t.Fatal(err)
			}
			if n, err := f.env.clearCompilerChoice(root, ev, now, deadline, id); err == nil || n != 0 {
				t.Fatal(n, err)
			}
			if m := measure(ev.Path, deadline, nil); !m.Complete || m.Bytes < ev.Bytes || m.Files < 6 {
				t.Fatal("partial removal", m)
			}
			if scenario == "during-probe" {
				if _, err := os.Stat(f.p(dir + "/notes.txt")); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestCareCompilerSmallOrProject(t *testing.T) {
	f := newFixture(t)
	root := f.p("temp/work")
	const dir = "temp/work/build/clang-cache"
	clangCompilerFixture(f, dir, 4096)
	now := time.Now().Add(96 * time.Hour)
	f.env.Now = func() time.Time { return now }
	deadline := time.Now().Add(10 * time.Second)
	ev, _ := inspectCompiler(f.env, root, f.p(dir), deadline)
	if ev.Bytes <= 0 || ev.Bytes >= 32*mb {
		t.Fatal(ev)
	}
	if _, ok := f.env.compilerChoice(root, ev, now, deadline); ok {
		t.Fatal("small cache")
	}
	clangCompilerFixture(f, dir, 32<<20)
	f.file("temp/work/build/Package.swift", 20)
	ev, _ = inspectCompiler(f.env, root, f.p(dir), deadline)
	if ev.Bytes < 32*mb {
		t.Fatal(ev)
	}
	if _, ok := f.env.compilerChoice(root, ev, now, deadline); ok {
		t.Fatal("project cache")
	}
}

// Exercise replacement after the complete preflight, independently of the
// selection digest. A new occupant must not be renamed or unlinked.
func TestCareCompilerPostcheckChange(t *testing.T) {
	f := newFixture(t)
	root := f.p("temp/work")
	const dir = "temp/work/clang-cache"
	clangCompilerFixture(f, dir, 32<<20)
	now := time.Now().Add(96 * time.Hour)
	f.env.Now = func() time.Time { return now }
	deadline := time.Now().Add(20 * time.Second)
	ev, _ := inspectCompiler(f.env, root, f.p(dir), deadline)
	m, err := f.env.reviewedCompiler(root, ev, now, deadline)
	if err != nil {
		t.Fatal(err)
	}
	base, err := fsops.OpenRoot(m.base)
	if err != nil {
		t.Fatal(err)
	}
	defer base.Close()
	// The root files would be processed last. A locked one must prevent
	// deleting any earlier bucket, even when the open-file probe is stale.
	last, err := os.Open(filepath.Join(ev.Path, "modules.timestamp"))
	if err != nil {
		t.Fatal(err)
	}
	defer last.Close()
	if err := unix.Flock(int(last.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if n, err := f.env.clearCompilerChoice(root, ev, now, deadline, m.id); err == nil || n != 0 {
		t.Fatal("partial deletion", n, err)
	}
	if got := measure(ev.Path, deadline, nil); !got.Complete || got.Bytes != ev.Bytes {
		t.Fatal(got)
	}
	if err := last.Close(); err != nil {
		t.Fatal(err)
	}
	bucket := m.dirs[1]
	file := bucket.files[0]
	d, err := base.OpenDir([]byte(bucket.name))
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	path := filepath.Join(m.base, bucket.name, file.name)
	old, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer old.Close()
	if err := unix.Flock(int(old.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if err := file.clear(d, deadline); err == nil {
		t.Fatal("locked file")
	}
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("keep"), 0644); err != nil {
		t.Fatal(err)
	}
	if err := file.clear(d, deadline); err == nil {
		t.Fatal("replacement")
	}
	if n, err := m.clearDirectory(base, bucket, deadline); err == nil || n != 0 {
		t.Fatal(n, err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "keep" {
		t.Fatal("new file changed", err)
	}
	if _, err := os.Stat(path + ".old"); err != nil {
		t.Fatal("old file changed", err)
	}
}
