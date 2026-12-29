package forage

import (
	"encoding/json"
	"golang.org/x/sys/unix"
	"os"
	"strings"
	"testing"
	"time"
)

func TestGoalUsageBoundaries(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = func() time.Time { return time.Now().Add(35 * 24 * time.Hour) }
	const work = goalProject + "work/"
	p := f.file(work+"sample/frames/001.png", 2<<20)
	f.file(work+"sample/frames/002.png", 512<<10)
	f.file(work+"sample/notes.txt", 314)
	f.file(work+"private/secret.mov", 3<<20)
	f.file(work+"hidden/.private/data.mov", 3<<20)
	f.file(goalProject+"outputs/final.mp4", 3<<20)
	f.file("Documents/ChatGPT/project/work/two/demo.blend", 4<<20)
	f.file("Documents/Other/work/invisible.mov", 1<<20)
	f.file(work+"do not touch/kept.mov", 4<<20)
	f.env.Config.Protect = []string{work + "do not touch"}
	f.file(work+"repo/.git/config", 54)
	f.file(work+"repo/active.mov", 3<<20)
	if err := os.Symlink(f.p(work+"sample"), f.p(work+"linked")); err != nil {
		t.Fatal(err)
	}
	before := goalStat(t, p)
	r, err := MeasureGoalUsage(f.env, time.Minute)
	if err != nil || !r.ReadOnly || r.Limited || r.Visited == 0 || len(r.Rows) != 2 {
		t.Fatalf("%+v %v", r, err)
	}
	if r.Outputs != 3<<20 || r.Work != (6<<20)+(512<<10)+4096 || r.Exclusive != (6<<20)+(512<<10) {
		t.Fatalf("%+v", r)
	}
	if !r.Rows[0].Quiet || !r.Rows[1].Quiet || r.Rows[0].Days < 30 || r.Rows[0].Kind != "project" {
		t.Fatalf("unexpected rows: %+v", r.Rows)
	}
	raw, _ := json.Marshal(r)
	for _, s := range []string{f.home, "kept.mov", "secret.mov", "notes.txt", "invisible.mov", "final.mp4", "ticket", "active.mov", "data.mov", "G1.", "stage_id", "actionable", "\"id\""} {
		if strings.Contains(string(raw), s) {
			t.Fatalf("unexpected disclosure %s", s)
		}
	}
	if _, err := os.Stat(f.env.DataDir); !os.IsNotExist(err) {
		t.Fatal("created a store")
	}
	if after := goalStat(t, p); before.Ctim != after.Ctim || before.Mtim != after.Mtim || after.Ino != before.Ino {
		t.Fatal("mutated file")
	}
}
func TestGoalUsageNoDoubleCredit(t *testing.T) {
	f, _ := goalSetup(t)
	p := f.file(goalProject+"work/a/one.mp4", 2<<20)
	if err := unix.Clonefile(p, f.p(goalProject+"work/a/two.mp4"), 0); err != nil {
		t.Fatal(err)
	}
	q := f.file(goalProject+"work/b/tmp.mp4", 2<<20)
	if err := os.Link(q, f.p(goalProject+"work/b/second.mp4")); err != nil {
		t.Fatal(err)
	}
	r, err := MeasureGoalUsage(f.env, time.Minute)
	if err != nil || r.Exclusive != 0 || r.Work != 4<<20 || len(r.Rows) != 1 || r.Rows[0].Quiet {
		t.Fatalf("%+v %v", r, err)
	}
}
func TestGoalUsageStopsAndWithholds(t *testing.T) {
	f, _ := goalSetup(t)
	f.file(goalProject+"work/a/one.mp4", 1<<20)
	f.file(goalProject+"work/b/one.mp4", 2<<20)
	f.file(goalProject+"work/b/.env", 400)
	f.file(goalProject+"work/c/one.mp4", 1<<20)
	if _, err := MeasureGoalUsage(f.env, 0); err == nil {
		t.Fatal("must reject zero budget")
	}
	r, err := MeasureGoalUsage(f.env, time.Nanosecond)
	if err != nil || !r.Limited {
		t.Fatalf("short budget %+v %v", r, err)
	}
	r, err = MeasureGoalUsage(f.env, time.Minute)
	if err != nil || len(r.Rows) != 3 || r.Rows[0].Quiet || r.Rows[1].Quiet {
		t.Fatalf("new work %+v %v", r, err)
	}
	f.env.Now = func() time.Time { return time.Now().Add(40 * 24 * time.Hour) }
	f.env.Sys = usageBusy{f.sys, f.p(goalProject + "work/a")}
	r, err = MeasureGoalUsage(f.env, time.Minute)
	if err != nil || len(r.Rows) != 3 {
		t.Fatalf("busy work %+v %v", r, err)
	}
	for _, row := range r.Rows {
		if row.Quiet != strings.HasSuffix(row.Folder, "/c") {
			t.Fatalf("open or incomplete: %+v", row)
		}
	}
}

type usageBusy struct {
	fakeSys
	path string
}

func (s usageBusy) Open(p string, tree bool) (bool, bool) { return p == s.path, true }
