package forage

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const materialSite = "/lib/python3.12/site-packages/"
const materialNative = materialSite + "example/nested/fast.cpython-312-darwin.so"

func materialFixture(t *testing.T, name string) (*fixture, string, string) {
	t.Helper()
	f := newFixture(t)
	old := ".dustkeeper-pet/stomach/test/000-" + name
	live := "Projects/demo/" + name
	for _, root := range []string{old, live} {
		f.file(root+"/pyvenv.cfg", 90)
		f.file(root+materialNative, 304123)
	}
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	return f, old, live
}

func materialBite(t *testing.T, f *fixture, old, live string) Bite {
	t.Helper()
	m := measure(f.p(old), time.Now().Add(time.Second), nil)
	if !m.Complete || m.Bytes <= 0 {
		t.Fatalf("fixture invalid: %+v", m)
	}
	m.Print.Path = f.p(live)
	return Bite{Orig: f.p(live), Stored: f.p(old), Print: m.Print, Bytes: m.Bytes}
}

func TestMaterialPartial(t *testing.T) {
	for _, name := range []string{"venv", ".venv"} {
		t.Run(name, func(t *testing.T) {
			f, old, live := materialFixture(t, name)
			const extra = materialSite + "example/.dylibs/libtest.2.dylib"
			for _, root := range []string{old, live} {
				f.file(root+extra, 32611)
				f.file(root+materialSite+"example/code.py", 51033)
				f.file(root+materialSite+"example/partial.so", 42090)
				f.file(root+materialSite+"example/tiny.so", 200)
				f.file(root+materialSite+"settings/also.so", 50000)
				f.file(root+materialSite+"checkout/other.so", 60000)
				f.file(root+materialSite+"example/lib.so", 345611)
				f.file(root+"/lib/python3.12/other/module.so", 60000)
				f.file(root+"/lib/python3.X/site-packages/stray.so", 60000)
			}
			f.file(live+materialSite+"checkout/.git/HEAD", 42)
			f.file(live+materialSite+"example/partial.so.aria2", 123)
			f.file(old+materialSite+"example/only-here.so", 302101)
			f.file(live+materialSite+"example/renamed.so", 302101)
			path := f.p(live + materialSite + "example/lib.so")
			rw, err := os.OpenFile(path, os.O_WRONLY, 0)
			if err != nil {
				t.Fatal(err)
			}
			if _, err = rw.WriteAt([]byte("z"), 345610); err != nil {
				t.Fatal(err)
			}
			if err = rw.Close(); err != nil {
				t.Fatal(err)
			}
			want := int64(0)
			for _, rel := range []string{materialNative, extra} {
				i, err := os.Lstat(f.p(old + rel))
				if err != nil {
					t.Fatal(err)
				}
				want += diskBytes(i)
			}
			b := materialBite(t, f, old, live)
			end := time.Now().Add(2 * time.Second)
			v := measure(b.Orig, end, nil)
			got, note := f.env.materialEvidence(b, end)
			if got != want || !strings.Contains(note, "2 个同路径动态库") || !strings.Contains(note, displaySize(b.Bytes-want)) ||
				!strings.Contains(note, "保留整组") || strings.Contains(note, "example") {
				t.Fatalf("got %d, want %d: %s", got, want, note)
			}
			if !b.Print.matches(measure(b.Stored, end, nil).Print) || !v.Print.matches(measure(b.Orig, end, nil).Print) {
				t.Fatal("material check changed the environment")
			}
			// No historical tree signature is needed for a present-day comparison.
			b.Print = Fingerprint{}
			if n, _ := f.env.materialEvidence(b, end); n != want {
				t.Fatal(n)
			}
		})
	}
}

func TestMaterialRejectsUnsafeAndChanged(t *testing.T) {
	for _, mode := range []string{"expired", "outside", "alias", "dir-alias", "hardlink", "extra-link", "partial", "package", "unreadable", "cfg-alias", "wrong-python", "protected-live", "protected-old", "stale", "gone", "pending", "accounting", "no-ref", "other-kind"} {
		t.Run(mode, func(t *testing.T) {
			f, old, live := materialFixture(t, "venv")
			b := materialBite(t, f, old, live)
			a, c := f.p(old+materialNative), f.p(live+materialNative)
			end := time.Now().Add(time.Second)
			check := func(err error) {
				t.Helper()
				if err != nil {
					t.Fatal(err)
				}
			}
			switch mode {
			case "expired":
				end = time.Now().Add(-time.Second)
			case "outside":
				b.Stored = f.p(live)
			case "alias":
				check(os.Rename(c, c+".other"))
				check(os.Symlink(c+".other", c))
			case "dir-alias":
				p := filepath.Dir(c)
				check(os.Rename(p, p+".other"))
				check(os.Symlink(p+".other", p))
			case "hardlink":
				check(os.Rename(c, c+".other"))
				check(os.Link(a, c))
			case "extra-link":
				check(os.Link(c, c+".other"))
			case "partial":
				f.file(old+materialNative+".aria2", 500)
			case "package":
				f.file(old+materialSite+"example/pyproject.toml", 50)
			case "unreadable":
				check(os.Chmod(c, 0))
			case "cfg-alias":
				p := f.p(live + "/pyvenv.cfg")
				check(os.Rename(p, p+".other"))
				check(os.Symlink(p+".other", p))
			case "wrong-python":
				check(os.Rename(f.p(live+"/lib/python3.12"), f.p(live+"/lib/python3.11")))
			case "protected-live":
				f.env.Config.Protect = []string{c}
			case "protected-old":
				f.env.Config.Protect = []string{a}
			case "stale":
				b.Print.Inode++
			case "gone":
				b.Gone = true
			case "pending":
				b.PendingTo = b.Orig
			case "accounting":
				b.Bytes = 1
			case "no-ref":
				check(os.Rename(c, c+".other"))
			case "other-kind":
				b.Orig = f.p("Projects/demo/target")
			}
			check(f.env.loadProtection())
			if n, why := f.env.materialEvidence(b, end); n != 0 || why != "" {
				t.Fatalf("unexpected match %d: %s", n, why)
			}
		})
	}
}

func TestMaterialBoundsKeepValidSubset(t *testing.T) {
	f, old, live := materialFixture(t, ".venv")
	for _, root := range []string{old, live} {
		// Sparse oversized pair sorts first. Neither stream fits the budget.
		large := f.file(root+materialSite+"a/oversize.dylib", 4096)
		if err := os.Truncate(large, (256<<20)+1); err != nil {
			t.Fatal(err)
		}
		f.file(root+materialSite+"a/b/c/d/e/f/g/h/i/outside.so", 40123)
		f.file(root+materialSite+"z/.hidden/copy.so", 50123)
		f.file(root+materialSite+"z/checkout/same.so", 30123)
	}
	f.file(live+materialSite+"z/checkout/.GIT/HEAD", 12)
	b := materialBite(t, f, old, live)
	i, err := os.Lstat(f.p(old + materialNative))
	if err != nil {
		t.Fatal(err)
	}
	got, note := f.env.materialEvidence(b, time.Now().Add(time.Second))
	if got != diskBytes(i) || !strings.Contains(note, "1 个同路径动态库") {
		t.Fatalf("bounded selection: %d, %s", got, note)
	}
}

func TestMaterialNameBoundaries(t *testing.T) {
	for _, name := range []string{"libfontconfig.1.dylib", "libssh.4.10.dylib"} {
		if !materialComponent(name, 5, false) {
			t.Fatal("ordinary library skipped", name)
		}
	}
	for _, name := range []string{"lib.ssh.dylib", "lib.config.dylib", "lib-private.dylib", "libssh.key.dylib", "lib-password.dylib", "config.so"} {
		if materialComponent(name, 5, false) {
			t.Fatal("unexpected library", name)
		}
	}
}
