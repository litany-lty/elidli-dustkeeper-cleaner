package forage

import (
	"os"
	"strings"
	"testing"
	"time"
)

const testEmbeddedReport = "<!doctype html><html><img src='data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+sKxYAAAAASUVORK5CYII='>"

func TestGoalRecheckTaskAfterPreparation(t *testing.T) {
	for _, name := range []string{"edit.fcpxml", "recent", "held"} {
		t.Run(name, func(t *testing.T) {
			f, g := goalSetup(t)
			a := f.file(goalProject+"work/test/item.png", goalMinSize)
			f.file(goalProject+"outputs/item.png", goalMinSize)
			goalExpect(t, g, 1)
			match := g.match()[0]
			refreshGoalSnapshot(t, match)
			if err := os.MkdirAll(g.e.DataDir, 0700); err != nil {
				t.Fatal(err)
			}
			prior := goalStat(t, a)
			n := 0
			result := g.commit(match, func() string {
				n++
				if n == 2 {
					if name == "held" {
						g.e.Sys = scopeBusySys{f.sys, goalWorkArea(match.f)}
					} else {
						path := f.file(goalProject+"work/test/sibling/"+name, 1)
						if name == "recent" {
							now := g.e.Now()
							if err := os.Chtimes(path, now, now); err != nil {
								t.Fatal(err)
							}
						}
					}
				}
				return ""
			})
			if !result.busy || result.pending || result.complete || n < 2 || goalStat(t, a).Ino != prior.Ino || goalInterrupted(g.e) {
				t.Fatal("late change not fenced", n, result)
			}
		})
	}
}
func TestGoalLateBusyKeeperNotReused(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"work/a/item.png", goalMinSize)
	f.file(goalProject+"work/b/item.png", goalMinSize)
	f.file(goalProject+"outputs/item.png", goalMinSize)
	goalExpect(t, g, 2)
	matches := g.match()
	g.pauses = make(goalPauses)
	g.holdPair(matches[0].f, matches[0].keep)
	if g.clear(matches[1].keep) || g.waitReason(matches[1].f, matches[1].keep) != "activity" {
		t.Fatal("shared keeper was reused")
	}
}

func TestGoalReportPairing(t *testing.T) {
	if !reportHTML([]byte(testEmbeddedReport)) || reportHTML([]byte(strings.Replace(testEmbeddedReport, "<img", "<!-- <img", 1)+" -->")) ||
		reportHTML([]byte("<!doctype html><html>data:image/png;base64,abcd")) {
		t.Fatal("HTML bounds")
	}
	f, g := goalSetup(t)
	now := time.Now().Add(9 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	g.cutoff = now.Add(-goalMinAge).UnixNano()
	data := make([]byte, goalMinSize)
	copy(data, testEmbeddedReport)
	writeReviewExample(t, f, "outputs/a/old.html", data)
	expected := writeReviewExample(t, f, "outputs/z/report.html", data)
	writeReviewExample(t, f, "work/test/成品/report.html", data)
	if choice := goalExpect(t, g, 1)[0]; choice.Keep != expected || !choice.ManualOnly {
		t.Fatal("wrong delivery")
	}
}

// Production application captures a fresh stat after planning (and any
// reads performed by the plan). These direct commit tests bypass gather.
func refreshGoalSnapshot(t *testing.T, m goalMatch) {
	for _, file := range []*goalFile{m.f, m.keep} {
		now := goalStat(t, file.path)
		if !goalSame(now, file.stat) || now.Ctim != file.stat.Ctim {
			t.Fatal("fixture changed during initial comparison")
		}
		file.stat.Atim = now.Atim
	}
}

func TestGoalSiblingAndCrossTaskReferences(t *testing.T) {
	for _, mode := range []string{"sibling", "parent", "other", "file", "relative", "keeper", "new"} {
		t.Run(mode, func(t *testing.T) {
			f, g := goalSetup(t)
			a := f.file(goalProject+"work/render/img/poster.png", 1<<20)
			b := f.file(goalProject+"outputs/poster.png", 1<<20)
			path := f.p(goalProject + "work/render/link")
			dest := "unrelated-asset"
			switch mode {
			case "other":
				f.file(goalProject+"work/other/info.txt", 1)
				path = f.p(goalProject + "work/other/link")
				dest = a
			case "parent":
				dest = f.p(goalProject + "work/render/img")
			case "file":
				dest = a
			case "relative":
				dest = "img/poster.png"
			case "keeper":
				dest = b
			}
			if mode != "new" {
				if err := os.Symlink(dest, path); err != nil {
					t.Fatal(err)
				}
			}
			if mode != "sibling" && mode != "new" {
				goalExpect(t, g, 0)
				if len(g.plan.Observations) != 1 || g.plan.Observations[0].Code != "reference" {
					t.Fatal(g.plan.Observations)
				}
				return
			}
			goalExpect(t, g, 1)
			m := g.match()[0]
			if mode == "new" {
				if err := os.Symlink(a, path); err != nil {
					t.Fatal(err)
				}
			}
			ok, known := g.taskQuiet(m.f, m.keep)
			if !known || ok != (mode == "sibling") {
				t.Fatal("sibling veto", ok, known)
			}
			if s, err := os.Readlink(path); err != nil || s == "" {
				t.Fatal("link changed")
			}
		})
	}
}

func TestGoalReportAliasIsReadOnlyWitness(t *testing.T) {
	f, g := goalSetup(t)
	now := time.Now().Add(9 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	g.cutoff = now.Add(-goalMinAge).UnixNano()
	data := make([]byte, goalMinSize)
	copy(data, testEmbeddedReport)
	safe := writeReviewExample(t, f, "outputs/study/page.html", data)
	candidate := writeReviewExample(t, f, "work/test/成品/page.html", data)
	before := goalStat(t, safe)
	if err := os.Symlink(f.p(goalProject+"outputs/study"), f.p(goalProject+"work/archive-alias")); err != nil {
		t.Fatal(err)
	}
	if item := goalExpect(t, g, 1)[0]; item.Path != candidate || item.Keep != safe {
		t.Fatal("wrong witness")
	}
	if err := os.Symlink(safe, f.p(goalProject+"work/direct-alias")); err != nil {
		t.Fatal(err)
	}
	goalExpect(t, g, 0)
	after := goalStat(t, safe)
	if !goalSame(before, after) || before.Ctim != after.Ctim {
		t.Fatal("modified delivery")
	}
}

func TestGoalReferencesInsideMetadataOnlySiblings(t *testing.T) {
	f, g := goalSetup(t)
	file := f.file(goalProject+"work/demo/preview/item.png", goalMinSize)
	f.file(goalProject+"outputs/item.png", goalMinSize)
	f.file(goalProject+"work/demo/vendor/example", 1)
	goalExpect(t, g, 1)
	if err := os.Symlink(file, f.p(goalProject+"work/demo/vendor/peer")); err != nil {
		t.Fatal(err)
	}
	goalExpect(t, g, 0)
	if len(g.plan.Observations) != 1 || g.plan.Observations[0].Code != "reference" {
		t.Fatal(g.plan.Observations)
	}
}
