package forage

import (
	"golang.org/x/sys/unix"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestOrdinaryWorkspaceReviewDoesNotGrantRenderPermission(t *testing.T) {
	const root = "Documents/Studio/work/material/"
	f := captureSample(t, root)
	captureReport(t, f, 0) // no outputs sibling
	f.file("Documents/Studio/outputs/demo.mov", 1<<20)
	r := captureReport(t, f, 1)
	if len(r.Usage.Rows) != 1 || r.Usage.Rows[0].Folder != "Studio/work/material" || len(r.Renders.Groups) != 0 || !strings.HasPrefix(r.Captures.Groups[0].Folder, "Studio/work/material/") || renderLocation("Studio/work/material", filepath.Join(f.home, root, "sea"), f.p("Documents")) {
		t.Fatal("review accidentally broadened an action or was not surfaced")
	}
	f.file("Documents/Studio/.git/config", 4)
	r = captureReport(t, f, 0)
	if len(r.Usage.Rows) != 0 {
		t.Fatal("repository escaped guard")
	}
}
func TestRecentReadPreventsQuietArchive(t *testing.T) {
	f, _ := goalSetup(t)
	at := time.Now().Add(20 * 24 * time.Hour)
	f.env.Now = func() time.Time { return at }
	p := f.file(goalProject+"work/day-old/source.mp4", 2<<20)
	old := goalStat(t, p)
	if e := unix.UtimesNano(p, []unix.Timespec{unix.NsecToTimespec(at.Add(-24 * time.Hour).UnixNano()), old.Mtim}); e != nil {
		t.Fatal(e)
	}
	r, e := MeasureGoalUsage(f.env, time.Minute)
	if e != nil || len(r.Rows) != 1 || r.Rows[0].Quiet || r.Rows[0].Days > 1 {
		t.Fatalf("recently used file treated as quiet: %+v %v", r, e)
	}
}
func TestTransientGrowthMix(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Unix()
	w := volumeWalk{e: f.env, now: now, out: &VolumeMap{Capacity: 1 << 40, ActivityKnown: true}, seen: map[uint64]bool{}, buckets: map[volumeKey]*volumeBucket{}}
	a := w.bucket(volumeKey{"home", "Documents/Studio", "project"})
	for n, x := range []struct {
		name string
		age  int64
	}{{"first.qcow2", 1}, {"old.apk", 3600}, {"other.jpg", 86400}, {"future.bin", -1}, {"bad.aar", 20}, {"new.so", 20}, {"clone.mp4", 20}} {
		v := volumeEntry{name: x.name, certain: n != 4, uid: uint32(unix.Getuid()), alloc: 4096, private: 4096, birth: now - x.age, mod: now, access: now, change: now}
		if n == 6 {
			v.private = 0
		}
		w.add(v, a, a.path)
	}
	w.rows()
	r := w.out.Rows[0]
	if r.NewHour != 8192 || r.NewDay != 12288 || len(r.HourMix) != 2 || len(r.DayMix) != 3 || r.HourMix["disk"] != 4096 || r.HourMix["compiled"] != 4096 || r.DayMix["installer"] != 4096 {
		t.Fatalf("%+v", r)
	}
}

func TestGoalLateReadOnlyActivityReason(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"work/test/item.png", goalMinSize)
	f.file(goalProject+"outputs/item.png", goalMinSize)
	p := f.file(goalProject+"work/test/notes.txt", 4)
	goalExpect(t, g, 1)
	m := g.match()[0]
	if why, known := g.taskHoldReason(m.f, m.keep); why != "" || !known {
		t.Fatal(why, known)
	}
	old := goalStat(t, p)
	if err := unix.UtimesNano(p, []unix.Timespec{unix.NsecToTimespec(f.env.Now().Add(-time.Hour).UnixNano()), old.Mtim}); err != nil {
		t.Fatal(err)
	}
	if why, known := g.taskHoldReason(m.f, m.keep); why != busyTree || !known {
		t.Fatal("read not detected", why)
	}
	g.e.Sys = scopeBusySys{f.sys, goalWorkArea(m.f)}
	if why, known := g.taskHoldReason(m.f, m.keep); why != busyOpen || !known {
		t.Fatal("activity not distinguished", why)
	}
}

func TestOldFileReadExcludesFreshWritesAndUnknownDates(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Unix()
	w := volumeWalk{e: f.env, now: now, out: &VolumeMap{Capacity: 1 << 40, ActivityKnown: true}, seen: map[uint64]bool{}, buckets: map[volumeKey]*volumeBucket{}}
	a := w.bucket(volumeKey{"home", "Documents/Studio", "project"})
	old := now - 7*86400
	for i := 0; i < 9; i++ {
		v := volumeEntry{name: "read.npy", certain: true, uid: uint32(unix.Getuid()), alloc: 4096, private: 4096, birth: old, mod: old, access: old + 1, change: old}
		switch i {
		case 1:
			v.mod++
		case 2:
			v.change++
		case 3:
			v.access = old
		case 4:
			v.change = 0
		case 5:
			v.birth = now
		case 6:
			v.access = now + 1
		case 7:
			v.private = 0
		case 8:
			v.certain = false
		}
		w.add(v, a, a.path)
	}
	if a.RecentlyRead != 4096 || a.Week != 4096 || a.NewDay != 4096 {
		t.Fatalf("overlap in recently read: %+v", a)
	}
}
