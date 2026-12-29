package forage

import (
	"os"
	"testing"
)

func TestOldLogsNeverTakeFolders(t *testing.T) {
	f := idleFixture(t)
	const folder = "Library/Logs/Editor"
	const old = folder + "/output.log.2026-01-04"
	f.file(old, 48<<10)
	for _, p := range []string{"today.log", "private.txt", "invalid.log.gz", "save.blend", "not.log.md", "project/.git/config", "project/app.log", "protected.log", "links.log"} {
		f.file(folder+"/"+p, 12<<10)
	}
	if err := os.Link(f.p(folder+"/links.log"), f.p("kept")); err != nil {
		t.Fatal(err)
	}
	f.age(folder, 40)
	f.file(folder+"/today.log", 12<<10)
	f.env.Config.Protect = []string{f.p(folder + "/protected.log")}
	m := f.scan()
	c := f.want(m, old, TierMaybe, KindLogs)
	if c.Selected || len(c.Paths) != 1 || c.Paths[0] != f.p(old) || findByPath(m, f.p(folder)) != nil {
		t.Fatal(c)
	}
	// A published group from before the upgrade must not stage a whole folder.
	p := f.p(folder)
	f.env.Config.Protect = nil
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	dir := f.env.measurePath(p, f.env.Now(), nil)
	if _, why := f.env.checkStillFood(p, dir.Print, *c, f.env.Now()); why == "" {
		t.Fatal("legacy log folder accepted")
	}
	if _, why := f.env.checkStillFood(c.Paths[0], c.Prints[0], *c, f.env.Now()); why != "" {
		t.Fatal(why)
	}
}

func TestOldLogsRejectBackdatedFiles(t *testing.T) {
	f := newFixture(t)
	p := "Library/Logs/History/report.log"
	f.file(p, 32<<10)
	f.age(p, 200)
	f.never(f.scan(), p)
}
