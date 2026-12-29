package forage

import (
	"context"
	"path/filepath"
	"testing"
	"time"
)

// Model pre-walk and pre-commit handle snapshots without accessing real applications.
func TestGoalTaskActivityStaysForThisScan(t *testing.T) {
	project := "/sandbox/Documents/ChatGPT/demo"
	env := &Env{Sys: realSystem{}}
	g := goalScan{e: env, plan: &GoalPlan{}, blocked: map[string]bool{}}
	file := func(rel string) *goalFile { return &goalFile{project: project, path: filepath.Join(project, rel)} }
	target := file("work/March/result/foo.png")
	if !g.clear(target) {
		t.Fatal("empty complete snapshot blocked")
	}
	g.rememberOpen("/sandbox/Documents", project+"/work/march/temp/current.lock")
	g.rememberOpen("/sandbox/Documents", project+"/work/other")
	if g.clear(target) || g.clear(target) || len(g.plan.Scope) != 1 || g.plan.Scope[0].Count != 1 {
		t.Fatal("missed repeated activity", g.plan.Scope)
	}
	if g.clear(file("work/other/sub/v.mp4")) {
		t.Fatal("open cwd missed")
	}
	if !g.clear(file("work/March-old/sub/v.mp4")) || !g.clear(file("work/foo.png")) {
		t.Fatal("scope bleed")
	}
	g.rememberOpen("/sandbox/Documents", project+"/work/foo.png")
	if g.clear(file("work/foo.png")) || !g.clear(file("work/bar.png")) {
		t.Fatal("direct files are independent")
	}
	keeper := file("outputs/March/foo.png")
	keeper.output = true
	if !g.clear(keeper) {
		t.Fatal("delivery inherited another task's activity")
	}
	g.rememberOpen("/sandbox/Documents", keeper.path)
	if g.clear(keeper) {
		t.Fatal("open keeper ignored")
	}
	g.rememberOpen("/sandbox/Else", project+"/work/March-old/b.tmp")
	if !g.clear(file("work/March-old/sub/v.mp4")) {
		t.Fatal("outside probe root accepted")
	}
	// Stale paths are not obligations on another independently issued plan.
	next := goalScan{e: env, plan: &GoalPlan{}, blocked: map[string]bool{}}
	if !next.clear(target) {
		t.Fatal("inherited scan state")
	}
	g.rememberOpen("/sandbox/Documents", project+"/work/cafe\u0301/asset")
	if g.clear(file("work/CAFÉ/sub/other.png")) {
		t.Fatal("canonical equivalent path missed")
	}
}

func TestGoalWorkReopenedAtApproval(t *testing.T) {
	for _, onKeeper := range []bool{false, true} {
		f, s := goalSetup(t)
		keeper := f.file(goalProject+"work/retain/one.png", goalMinSize)
		candidate := f.file(goalProject+"work/sample/two.png", goalMinSize)
		choice := goalExpect(t, s, 1)[0]
		beforeA, beforeB := goalStat(t, candidate), goalStat(t, keeper)
		path := choice.Path
		if onKeeper {
			path = choice.Keep
		}
		f.env.Sys = scopeBusySys{f.sys, filepath.Dir(path)}
		r, err := ShareGoal(context.Background(), f.env, []string{choice.ID}, 1<<60, time.Minute)
		if err != nil || r.Pending || r.Shared != 0 || len(r.Done) != 0 || len(r.Skipped) != 1 || !goalSame(beforeA, goalStat(t, candidate)) || !goalSame(beforeB, goalStat(t, keeper)) {
			t.Fatal("reopened work touched", err, r)
		}
		goalExpect(t, s, 0)
		f.env.Sys = f.sys
		// Both snapshots are part of the same scan. A quiet reading cannot
		// restore a dropped task. A completely new inquiry can rediscover it.
		if !s.handles() {
			t.Fatal("quiet repeat")
		}
		for _, file := range s.files {
			if file.path == path && s.clear(file) {
				t.Fatal("resurrected selection")
			}
		}
		fresh := &goalScan{e: f.env, plan: &GoalPlan{}, dev: s.dev, cutoff: s.cutoff, deadline: time.Now().Add(time.Minute)}
		goalExpect(t, fresh, 1)
	}
}
