package forage

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGoalBusyPauseSurvivesAQuietScan(t *testing.T) {
	f, g := goalSetup(t)
	a := f.file(goalProject+"work/test/secret-title.png", goalMinSize)
	b := f.file(goalProject+"outputs/reference.png", goalMinSize)
	options := goalExpect(t, g, 1)
	beforeA, beforeB := goalStat(t, a), goalStat(t, b)
	f.env.Sys = scopeBusySys{f.sys, filepath.Dir(a)}
	receipt, err := ShareGoal(context.Background(), f.env, []string{options[0].ID}, 1<<60, time.Minute)
	if err != nil || len(receipt.Skipped) != 1 || receipt.Shared != 0 || receipt.Reason != "" {
		t.Fatal(err, receipt)
	}
	f.env.Sys = f.sys
	path := f.env.pausePath()
	raw, err := os.ReadFile(path)
	if err != nil || bytes.Contains(raw, []byte("secret")) || bytes.Contains(raw, []byte("/")) || bytes.Contains(raw, []byte("G1.")) {
		t.Fatal("expected private activity record", err)
	}
	if info := goalStat(t, path); info.Mode&0777 != 0600 {
		t.Fatal("activity file should be private")
	}
	probe := func() {
		plan, err := PlanGoal(f.env, time.Minute)
		if err != nil || plan.Blocked != "" || len(plan.Choices) != 0 || len(plan.Observations) != 1 || plan.Observations[0].Code != "activity" || plan.Saving != 0 {
			t.Fatal("new scan forgot hold", plan, err)
		}
	}
	probe()
	r, err := ShareGoal(context.Background(), f.env, []string{options[0].ID}, 1<<60, time.Minute)
	if err != nil || r.Shared != 0 || len(r.Skipped) != 1 || !strings.Contains(r.Skipped[0].Why, "24 小时") {
		t.Fatal("old selector bypassed protection", err, r)
	}
	if !goalSame(beforeA, goalStat(t, a)) || !goalSame(beforeB, goalStat(t, b)) {
		t.Fatal("touched protected file")
	}
	// A rename must not detach the protection while the two full files remain.
	if err = os.Rename(a, a+"-new.png"); err != nil {
		t.Fatal(err)
	}
	now := f.env.Now().Add(24*time.Hour - time.Second)
	f.env.Now = func() time.Time { return now }
	probe()
	now = now.Add(time.Second)
	p, err := PlanGoal(f.env, time.Minute)
	if err != nil || p.Blocked != "" || len(p.Choices) != 1 || p.Choices[0].ID == options[0].ID {
		t.Fatal("fresh suggestion after quiet interval", err, p)
	}
	if after, err := os.ReadFile(path); err != nil || !bytes.Equal(raw, after) {
		t.Fatal("read-only inspection modified hold")
	}
}
func TestGoalPauseInvalidFailsClosed(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"work/sample/item.png", goalMinSize)
	f.file(goalProject+"outputs/reference.png", goalMinSize)
	id := goalExpect(t, g, 1)[0].ID
	path := f.env.pausePath()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{`{}`, `null`, `{"file":1}`, `{"` + strings.Repeat("f", 64) + `":9999999999}`, `{"a":1,"a":2}`} {
		if err := os.WriteFile(path, []byte(bad), 0600); err != nil {
			t.Fatal(err)
		}
		p, err := PlanGoal(f.env, time.Minute)
		if err != nil || p.Blocked == "" || len(p.Choices) > 0 || p.Saving != 0 {
			t.Fatal("malformed hold exposed options", p, err)
		}
		r, err := ShareGoal(context.Background(), f.env, []string{id}, 1<<60, time.Minute)
		if err != nil || r.Reason == "" || r.Shared != 0 {
			t.Fatal("malformed hold failed open", r, err)
		}
		if data, err := os.ReadFile(path); err != nil || string(data) != bad {
			t.Fatal("unexpected mutation", err)
		}
	}
}
func TestGoalPauseNewActivityCannotOverrideLiveEvidence(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"work/sample/item.png", goalMinSize)
	f.file(goalProject+"outputs/reference.png", goalMinSize)
	goalExpect(t, g, 1)
	if err := g.readPauses(); err != nil {
		t.Fatal(err)
	}
	for _, file := range g.files {
		g.pauseCopy(file)
		if err := g.savePauses(); err != nil {
			t.Fatal(err)
		}
		if err := g.readPauses(); err != nil {
			t.Fatal(err)
		}
	}
	if len(g.pauses) != 2 {
		t.Fatal("lost a veto")
	}
	future := f.env.Now().Add(-time.Hour)
	f.env.Now = func() time.Time { return future }
	if g.readPauses() == nil {
		t.Fatal("clock reversal must not lift hold")
	}
}
