package forage

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGoalReconsidersWholeTaskBeforeApproval(t *testing.T) {
	for _, side := range []string{"left", "right"} {
		t.Run(side, func(t *testing.T) {
			f, g := goalSetup(t)
			a := f.file(goalProject+"work/left/sub/scene.png", goalMinSize)
			b := f.file(goalProject+"work/right/sub/scene.png", goalMinSize)
			unrelated := f.file(goalProject+"work/"+side+"-old/edit.txt", 23)
			date := f.env.Now().Add(-time.Hour)
			if err := os.Chtimes(unrelated, date, date); err != nil {
				t.Fatal(err)
			}
			ticket := goalExpect(t, g, 1)[0].ID
			sa, sb := goalStat(t, a), goalStat(t, b)
			edit := f.file(goalProject+"work/"+side+"/other/small.manifest", 42)
			if err := os.Chtimes(edit, date, date); err != nil {
				t.Fatal(err)
			}
			r, err := ShareGoal(context.Background(), f.env, []string{ticket}, 1<<60, time.Minute)
			if err != nil || r.Shared != 0 || len(r.Done) != 0 || len(r.Skipped) != 1 || !strings.Contains(r.Skipped[0].Why, "更新") ||
				!goalSame(sa, goalStat(t, a)) || !goalSame(sb, goalStat(t, b)) {
				t.Fatal("task activity missed", r, err)
			}
			goalExpect(t, g, 0)
			checkWatch(t, g, "updated", 1, goalMinSize)
			// Rechecking after the quiet interval only offers a fresh choice.
			future := f.env.Now().Add(4 * 24 * time.Hour)
			f.env.Now = func() time.Time { return future }
			g.cutoff = future.Add(-goalMinAge).UnixNano()
			if goalExpect(t, g, 1)[0].ID == ticket || len(g.plan.Observations) != 0 {
				t.Fatal("old observation/approval survived")
			}
			if _, _, err := parseGoalIDs([]string{ticket}, future); err == nil {
				t.Fatal("old approval still valid")
			}
		})
	}
}

func checkWatch(t *testing.T, g *goalScan, why string, count int, size int64) {
	t.Helper()
	rows := g.plan.Observations
	if len(rows) != 1 || rows[0].Count != count || rows[0].Bytes != size || rows[0].Code != why || rows[0].Reason == "" {
		t.Fatal("bad observation", rows)
	}
	data, err := json.Marshal(rows)
	if err != nil || strings.Contains(string(data), "/") || strings.Contains(string(data), "G1.") {
		t.Fatal("evidence leaked")
	}
	if len(g.plan.Choices) != 0 || assistSavings(g.plan).Bytes != 0 {
		t.Fatal("held bytes offered")
	}
}

func TestGoalWatchKeepsDoubtfulMatchesReadOnly(t *testing.T) {
	for _, p := range []struct{ file, keeper, reason string }{
		{"scene/frame-000001.JPG", "outputs/img.JPG", "sequence"},
		{"scene/pic.png", "outputs/preview_007.png", "sequence"},
		{"mix/only.wav", "work/mix/other.wav", "raw"},
		{"audio/only.f32le", "outputs/other.f32le", "raw"},
		{"titles/audio.rgba", "outputs/other.rgba", "raw"},
		{"preview/code.js", "outputs/code.js", "script"},
		{"preview/foo.html", "work/preview/bar.html", "script"},
		{"session/clip.mp4", "work/other/clip.mp4", "media"},
		{"session/edit.png", "outputs/copy.png", "project"},
		{"demo/outputs/file.jpg", "outputs/cover.jpg", "delivery"},
	} {
		t.Run(p.file, func(t *testing.T) {
			f, g := goalSetup(t)
			a := f.file(goalProject+"work/"+p.file, goalMinSize)
			b := f.file(goalProject+p.keeper, goalMinSize)
			if p.reason == "project" {
				f.file(goalProject+"work/session/timeline.fcpxml", 18)
			}
			sa, sb := goalStat(t, a), goalStat(t, b)
			goalExpect(t, g, 0)
			checkWatch(t, g, p.reason, 1, goalMinSize)
			candidates := g.match()
			if len(candidates) != 1 {
				t.Fatal("not compared")
			}
			g.plan.explain(&DiskReport{Items: []DiskItem{{Origin: "工作区", Exact: true, Path: candidates[0].f.path, Bytes: goalMinSize}}}, goalPrivate)
			if g.plan.Saving != 0 || g.plan.OverviewSavings != 0 || len(g.plan.Overview) != 1 || g.plan.Overview[0].Kind != "相同副本，暂时保留" {
				t.Fatal("wrong overview")
			}
			// Reconstruct a structurally valid previous-build selector. It still
			// cannot cross the execution boundary.
			ticket := candidates[0].ticket(f.env.Now().Unix())
			r, err := ShareGoal(context.Background(), f.env, []string{ticket}, 1<<60, time.Minute)
			if err != nil || r.Shared != 0 || len(r.Done) != 0 || len(r.Skipped) != 1 || r.Skipped[0].Why != watchReason[p.reason] ||
				!goalSame(sa, goalStat(t, a)) || !goalSame(sb, goalStat(t, b)) {
				t.Fatal("replay changed held match", r, err)
			}
		})
	}
}

func TestGoalReadSignalIndependentOfModification(t *testing.T) {
	for _, role := range []string{"keep", "copy"} {
		f, g := goalSetup(t)
		a := f.file(goalProject+"work/scene/clip.png", goalMinSize)
		b := f.file(goalProject+"outputs/scene/clip.png", goalMinSize)
		goalExpect(t, g, 1)
		p := a
		if role == "keep" {
			p = b
		}
		m := goalStat(t, p)
		at := f.env.Now().Add(-23 * time.Hour)
		if err := os.Chtimes(p, at, time.Unix(0, m.Mtim.Nano())); err != nil {
			t.Fatal(err)
		}
		goalExpect(t, g, 0)
		checkWatch(t, g, "read", 1, goalMinSize)
		stale := g.files[0]
		stale.stat.Atim.Sec = 0
		stale.stat.Atim.Nsec = 0
		if g.waitReason(stale, g.files[1]) != "unknown" {
			t.Fatal("missing time is not proof of idle")
		}
	}
}
func TestGoalGeneratedPreviewsAndRealDeliveriesRemainPossible(t *testing.T) {
	for _, file := range []string{"preview/offline.html", "unpacked/data.js", "mix/finished.wav", "trail/view.mp4", "images/cover.jpg"} {
		t.Run(file, func(t *testing.T) {
			f, g := goalSetup(t)
			prefix := "outputs/"
			if strings.HasSuffix(file, "html") || strings.HasSuffix(file, "js") {
				prefix = "work/preview/out/"
			}
			a := f.file(goalProject+"work/"+file, goalMinSize)
			b := f.file(goalProject+prefix+filepath.Base(file), goalMinSize)
			if strings.HasPrefix(prefix, "work/") {
				for _, path := range []string{a, b} {
					h, err := os.OpenFile(path, os.O_WRONLY, 0)
					if err != nil {
						t.Fatal(err)
					}
					header := "document.currentScript.accept("
					if strings.HasSuffix(path, ".html") {
						header = "  <!DOCTYPE html>"
					}
					if _, err = h.WriteAt([]byte(header), 0); err != nil {
						t.Fatal(err)
					}
					if err = h.Close(); err != nil {
						t.Fatal(err)
					}
				}
			}
			goalExpect(t, g, 1)
			if len(g.plan.Observations) > 0 {
				t.Fatal("safe positive held")
			}
		})
	}
}
