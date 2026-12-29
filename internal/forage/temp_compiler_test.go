package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"dustkeeper/internal/assess"
)

func compilerFixtureFile(f *fixture, rel, prefix string, size int) {
	f.t.Helper()
	path := f.file(rel, max(size, len(prefix)))
	file, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		f.t.Fatal(err)
	}
	defer file.Close()
	if _, err = file.WriteString(prefix); err != nil {
		f.t.Fatal(err)
	}
}

func goCompilerFixture(f *fixture, dir string, size int) (string, string) {
	for i := 0; i < 256; i++ {
		if err := os.MkdirAll(f.p(fmt.Sprintf("%s/%02x", dir, i)), 0755); err != nil {
			f.t.Fatal(err)
		}
	}
	compilerFixtureFile(f, dir+"/README", "This directory holds cached build artifacts from the Go build system.\n", 0)
	compilerFixtureFile(f, dir+"/trim.txt", "1700000000", 0)
	var action, output string
	for i, n := range []int{0, size} {
		a, b := strings.Repeat(fmt.Sprintf("%02x", i), 32), strings.Repeat(fmt.Sprintf("%02x", i+2), 32)
		action, output = dir+"/"+a[:2]+"/"+a+"-a", dir+"/"+b[:2]+"/"+b+"-d"
		compilerFixtureFile(f, action, fmt.Sprintf("v1 %s %s %20d %20d\n", a, b, n, time.Now().UnixNano()), 0)
		f.file(output, n)
	}
	return action, output
}

func clangCompilerFixture(f *fixture, dir string, size int) string {
	f.file(dir+"/modules.timestamp", 0)
	compilerFixtureFile(f, dir+"/Swift-FC345678.swiftmodule", "---\npath: test\ndependencies:\n", 0)
	bucket := dir + "/ABCD123456/"
	compilerFixtureFile(f, bucket+"modules.idx", "BCGI\x01", 128)
	compilerFixtureFile(f, bucket+"A-ABCDEF.pcm", "CPCH", 1024)
	compilerFixtureFile(f, bucket+"B-ABCDEF.pcm", "CPCH", 1024)
	pcm := dir + "/2B9ABCD123456/C-ABCDEF.pcm"
	compilerFixtureFile(f, pcm, "\xcf\xfa\xed\xfe__clangast\x00CPCH", size)
	return pcm
}

func TestCompilerTemporaryRecentAndIdle(t *testing.T) {
	f := newFixture(t)
	const workspace = "temp/work"
	const goDir = workspace + "/build/go-cache"
	const clangDir = workspace + "/clang-cache"
	_, blob := goCompilerFixture(f, goDir, int(32*mb))
	pcm := clangCompilerFixture(f, clangDir, int(32*mb))
	f.file(workspace+"/src/.git/config", 10)
	obs := assess.OpenObservation{Coverage: "visible_processes_only"}
	deadline := time.Now().Add(10 * time.Second)
	check := func() DiskItem {
		t.Helper()
		r := DiskReport{}
		r.reviewTemporary(f.env, f.p("temp"), deadline, 1, obs)
		if len(r.Items) != 1 {
			t.Fatal(r.Items)
		}
		row := r.Items[0]
		if row.Path != f.p(workspace) || row.Actionable || !row.ReviewOnly || row.ID != "" || len(row.ReviewPaths) != 0 {
			t.Fatal(row)
		}
		return row
	}
	f.age(workspace, 12)
	recent := check()
	if len(recent.Evidence) != 0 || !strings.Contains(recent.Reason, "Go 构建缓存") || !strings.Contains(recent.Reason, "Clang 编译缓存") || strings.Count(recent.Reason, "暂不纳入") != 2 || !strings.Contains(recent.Reason, "MB") {
		t.Fatal(recent)
	}
	now := time.Now().Add(96 * time.Hour)
	f.env.Now = func() time.Time { return now }
	cold := check()
	expected := map[string]string{f.p(goDir): "go_build", f.p(clangDir): "clang_modules"}
	for _, ev := range cold.Evidence {
		n := measure(ev.Path, deadline, nil).Bytes
		if expected[ev.Path] != ev.Kind || ev.Bytes != n || ev.Reason == "" || ev.Reference != "" {
			t.Fatal(ev, n)
		}
		delete(expected, ev.Path)
	}
	if len(expected) != 0 {
		t.Fatal(cold)
	}
	last := now.Add(-diskIdle + time.Second)
	if err := os.Chtimes(f.p(pcm), last, last); err != nil {
		t.Fatal(err)
	}
	if mixed := check(); len(mixed.Evidence) != 1 || mixed.Evidence[0].Kind != "go_build" || !strings.Contains(mixed.Reason, "暂不纳入") {
		t.Fatal(mixed)
	}
	obs.Paths = map[string]bool{f.p(blob): true}
	if row := check(); len(row.Evidence) != 0 || !strings.Contains(row.Reason, "进程") {
		t.Fatal(row)
	}
	obs = assess.OpenObservation{Coverage: "partial_visible_processes"}
	if row := check(); len(row.Evidence) != 0 || !strings.Contains(row.Reason, "占用") {
		t.Fatal(row)
	}
}

func TestCompilerGoRequiresMatchingIndex(t *testing.T) {
	for _, scenario := range []string{"bad-readme", "bad-record", "size", "no-index", "misplaced", "source", "missing-bucket", "checkout", "sibling"} {
		t.Run(scenario, func(t *testing.T) {
			f := newFixture(t)
			const dir = "work/tool/GOCACHE"
			action, blob := goCompilerFixture(f, dir, 4096)
			root := f.p("work")
			var err error
			switch scenario {
			case "bad-readme":
				f.file(dir+"/README", 100)
			case "bad-record":
				f.file(action, 175)
			case "size":
				f.file(blob, 4095)
			case "no-index":
				err = os.Remove(f.p(action))
			case "misplaced":
				err = os.Rename(f.p(blob), f.p(dir+"/ff/"+filepath.Base(blob)))
			case "source":
				f.file(dir+"/copy.go", 32)
			case "missing-bucket":
				err = os.Remove(f.p(dir + "/ff"))
			case "checkout":
				f.file("work/tool/.git", 32)
			case "sibling":
				root = f.p("elsewhere")
			}
			if err != nil {
				t.Fatal(err)
			}
			if ev, _ := inspectCompiler(f.env, root, f.p(dir), time.Now().Add(time.Second)); ev.Bytes != 0 {
				t.Fatal(ev)
			}
		})
	}
}

type compilerLastUse struct {
	fakeSys
	at     time.Time
	during func()
}

func (s compilerLastUse) LastUsed(string) (time.Time, bool) {
	if s.during != nil {
		s.during()
	}
	return s.at, !s.at.IsZero()
}

func TestCompilerClangGuards(t *testing.T) {
	for _, scenario := range []string{"pcm", "index", "manifest", "extra", "backup", "protected", "prior-choice", "hardlink", "symlink", "expired", "concurrent", "last-used", "boundary"} {
		t.Run(scenario, func(t *testing.T) {
			f := newFixture(t)
			now := time.Now().Add(96 * time.Hour)
			f.env.Now = func() time.Time { return now }
			dir := "work/ClangModuleCache.noindex"
			if scenario == "backup" {
				dir = "work/backup/clang-cache"
			}
			pcm := clangCompilerFixture(f, dir, 4096)
			deadline := time.Now().Add(time.Second)
			var err error
			switch scenario {
			case "pcm":
				f.file(pcm, 4096)
			case "index":
				f.file(dir+"/ABCD123456/modules.idx", 64)
			case "manifest":
				f.file(dir+"/Swift-FC345678.swiftmodule", 32)
			case "extra":
				f.file(dir+"/notes", 100)
			case "protected":
				f.env.Config.Protect = []string{pcm}
				err = f.env.loadProtection()
			case "prior-choice":
				f.env.choices.Paths = map[string]choice{f.p(pcm): {Count: 1}}
			case "hardlink":
				err = os.Link(f.p(pcm), f.p("outside"))
			case "symlink":
				err = os.Symlink(f.p(pcm), f.p(dir+"/ABCD123456/X-ABCDEF.pcm"))
			case "expired":
				deadline = time.Now().Add(-time.Second)
			case "concurrent":
				f.env.Sys = compilerLastUse{during: func() { f.file(pcm, 4096, 'z') }}
			case "last-used":
				f.env.Sys = compilerLastUse{at: now.Add(-diskIdle + time.Second)}
			case "boundary":
				f.env.Sys = compilerLastUse{at: now.Add(-diskIdle)}
			}
			if err != nil {
				t.Fatal(err)
			}
			ev, recent := inspectCompiler(f.env, f.p("work"), f.p(dir), deadline)
			if scenario == "last-used" || scenario == "boundary" {
				if ev.Bytes == 0 || recent != (scenario == "last-used") {
					t.Fatal(ev, recent)
				}
			} else if ev.Bytes != 0 {
				t.Fatal(ev)
			}
		})
	}
}

func TestCompilerStoredLayoutBoundedByEntry(t *testing.T) {
	f := newFixture(t)
	f.env.Now = func() time.Time { return time.Now().Add(96 * time.Hour) }
	const dir = ".dustkeeper-pet/stomach/abc/000-go-build"
	goCompilerFixture(f, dir, 4096)
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	path := f.p(dir)
	entry := filepath.Dir(path)
	deadline := time.Now().Add(time.Second)
	if ev, _ := inspectCompiler(f.env, entry, path, deadline); ev.Bytes != 0 {
		t.Fatal("private path in temporary review")
	}
	if ev, recent := readCompilerLayout(f.env, entry, path, true, deadline); ev.Kind != "go_build" || ev.Bytes <= 0 || recent {
		t.Fatal(ev, recent)
	}
	sibling := entry + "-other"
	if err := os.Mkdir(sibling, 0755); err != nil {
		t.Fatal(err)
	}
	for _, root := range []string{path, sibling, entry + "/.."} {
		if ev, _ := readCompilerLayout(f.env, root, path, true, deadline); ev.Bytes != 0 {
			t.Fatal("invalid root", root)
		}
	}
}
