package forage

import (
	"bytes"
	"os"
	"testing"
	"time"
)

func TestCatalogKeepsScopesSeparate(t *testing.T) {
	f := newFixture(t)
	f.env.Config.ProjectRoots = []string{"Downloads/shared"}
	f.env.Config.Protect = []string{"Downloads/held"}
	for n, size := range map[string]int{
		"Downloads/shared/tool.dmg": 46001, "Downloads/shared/keep.py": 109, "Downloads/shared/keep_v2.py": 239,
		"Downloads/shared/nested/third.pkg": 41001, "Downloads/shared/run.exe": 510, "Downloads/shared/tmp-local/work.bin": 8200,
		"Downloads/a.download/setup.pkg": 5000, "Downloads/held/setup.msi": 61000, "Desktop/install.msi": 45000,
		"Desktop/payment_report.md": 570, "Desktop/test.html": 601, "Desktop/tool.pkg": 33002, "Desktop/tool.pkg.aria2": 100,
		"Downloads/Editor.app/setup.pkg": 5555, "Downloads/repo/.git/HEAD": 241, "Downloads/repo/name.py": 91, "Downloads/repo/name_v3.py": 128,
		"Downloads/alias-target/extra/deep.dmg": 3100, "Downloads/big.mp4": 65000, "home-subdir/tool.pkg": 7000,
	} {
		f.file(n, size)
	}
	if err := os.Symlink(f.p("Downloads/alias-target/extra"), f.p("Desktop/alias")); err != nil {
		t.Fatal(err)
	}
	for _, root := range []string{"Downloads", "Desktop", "home-subdir"} {
		f.age(root, 90)
	}
	m := f.scan()
	f.want(m, "Downloads/shared/tool.dmg", TierMeal, KindInstaller)
	f.want(m, "Downloads/shared/keep.py", TierMaybe, KindOldVersion)
	f.want(m, "Downloads/shared/tmp-local", TierMaybe, KindTempDir)
	f.want(m, "Desktop/install.msi", TierMeal, KindInstaller)
	f.want(m, "Downloads/big.mp4", TierMaybe, KindOldMedia)
	group := f.want(m, "Desktop/payment_report.md", TierMaybe, KindAIReport)
	if len(group.Paths) != 2 || findByPath(m, f.p("Desktop/test.html")) != group {
		t.Fatal("mixed report grouping changed")
	}
	for _, rel := range []string{"Downloads/shared/keep_v2.py", "Downloads/shared/nested/third.pkg", "Downloads/shared/run.exe", "Downloads/a.download/setup.pkg", "Downloads/held/setup.msi", "Desktop/tool.pkg", "Downloads/Editor.app/setup.pkg", "Downloads/repo/name.py", "Desktop/alias", "home-subdir/tool.pkg"} {
		f.never(m, rel)
	}
}

// A menu never refreshes its own authorization after a file replacement.
func TestCatalogRejectsDriftAfterDiscovery(t *testing.T) {
	for _, mode := range []string{"missing", "replacement", "hold", "expired", "sidecar", "folder-sidecar", "media-sidecar"} {
		t.Run(mode, func(t *testing.T) {
			f := newFixture(t)
			rel := "Downloads/setup.dmg"
			if mode == "folder-sidecar" {
				rel = "Downloads/dir/setup.dmg"
			}
			if mode == "media-sidecar" {
				rel = "Desktop/media.mov"
			}
			path := f.file(rel, 40000)
			f.age(rel, 65)
			m := f.scan()
			kind, tier := KindInstaller, TierMeal
			if mode == "media-sidecar" {
				kind, tier = KindOldMedia, TierMaybe
			}
			c := f.want(m, rel, tier, kind)
			switch mode {
			case "missing":
				if err := os.Rename(path, path+".kept"); err != nil {
					t.Fatal(err)
				}
			case "replacement":
				if err := os.Rename(path, path+".kept"); err != nil {
					t.Fatal(err)
				}
				f.file(rel, 40000, 'z')
				old := c.Prints[0].ModTime
				if err := os.Chtimes(path, old, old); err != nil {
					t.Fatal(err)
				}
			case "hold":
				f.env.Config.Protect = []string{rel}
			case "expired":
				f.env.Now = func() time.Time { return m.ScannedAt.Add(MenuMaxAge + time.Second) }
			case "folder-sidecar":
				f.file("Downloads/dir.aria2", 94)
			case "sidecar", "media-sidecar":
				f.file(rel+".aria2", 94)
			}
			r, err := Eat(f.env, []string{c.ID}, false)
			if r != nil && len(r.Eaten) != 0 || err == nil && (r == nil || len(r.Skipped) == 0) {
				t.Fatalf("stale selection moved in %s", mode)
			}
			if mode == "missing" {
				path += ".kept"
			}
			data, err := os.ReadFile(path)
			if err != nil || len(data) != 40000 {
				t.Fatal("not retained", err)
			}
			if mode == "replacement" && !bytes.Equal(data, bytes.Repeat([]byte{'z'}, 40000)) {
				t.Fatal("replacement overwritten")
			}
		})
	}
}

func TestCatalogUnreadableOrIncomplete(t *testing.T) {
	f := newFixture(t)
	f.file("Downloads/private/installer.pkg", 4096)
	f.file("Downloads/complete.dmg", 12001)
	f.age("Downloads", 40)
	dir := f.p("Downloads/private")
	if err := os.Chmod(dir, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(dir, 0700)
	if os.Getuid() != 0 {
		m := f.scan()
		f.never(m, "Downloads/private/installer.pkg")
		f.want(m, "Downloads/complete.dmg", TierMeal, KindInstaller)
	}
	m, err := Preview(f.env, time.Nanosecond)
	if err != nil {
		t.Fatal(err)
	}
	for _, v := range m.Candidates {
		if !v.Exact {
			t.Fatal("incomplete candidate escaped")
		}
	}
	if _, err := Preview(f.env, 0); err == nil {
		t.Fatal("zero budget accepted")
	}
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
}

type catalogActivity struct {
	fakeSys
	active string
	visit  func()
}

func (a catalogActivity) LastUsed(path string) (time.Time, bool) {
	if path == a.active {
		a.visit()
		return time.Now(), true
	}
	return time.Time{}, false
}

func TestCatalogActiveWriter(t *testing.T) {
	f := newFixture(t)
	active := f.file("Downloads/working.mov", 62000)
	f.file("Downloads/setup.dmg", 11000)
	f.age("Downloads", 90)
	writer, err := os.OpenFile(active, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	observed := make(chan struct{}, 1)
	trigger, ack := make(chan struct{}), make(chan error)
	done := make(chan struct{})
	go func() {
		defer close(done)
		for range trigger {
			_, err := writer.Write([]byte("in progress"))
			ack <- err
		}
	}()
	defer func() {
		close(trigger)
		<-done
	}()
	f.env.Sys = catalogActivity{fakeSys: f.sys, active: active, visit: func() {
		trigger <- struct{}{}
		if err := <-ack; err != nil {
			t.Error(err)
		}
		select {
		case observed <- struct{}{}:
		default:
		}
	}}
	m := f.scan()
	if len(observed) == 0 {
		t.Fatal("activity probe not exercised")
	}
	f.never(m, "Downloads/working.mov")
	f.want(m, "Downloads/setup.dmg", TierMeal, KindInstaller)
	b, err := os.ReadFile(active)
	if err != nil || !bytes.HasSuffix(b, []byte("in progress")) {
		t.Fatal("writer output changed", err)
	}
}
