package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGoalFrameEvidenceDoesNotAuthorize(t *testing.T) {
	f, g := goalSetup(t)
	if err := g.e.goalGuard(); err != nil {
		t.Fatal(err)
	}
	if !g.handles() {
		t.Fatal("missing handle coverage")
	}
	var report DiskReport
	for i, dir := range []string{frameDir, animationWork + "/scene/preview/frames"} {
		var bytes int64
		for j := 0; j < 12; j++ {
			content := byte(1 + j)
			if i == 1 && j > 0 {
				content += 20
			}
			path := f.file(fmt.Sprintf("%s/f_%05d.png", dir, j), 4096, content)
			bytes += goalStat(t, path).Blocks * 512
		}
		report.Items = append(report.Items, DiskItem{Group: "sequence", Path: f.p(dir), Exact: true, Bytes: bytes, Reason: "附近有成片", Frames: &FrameSet{Count: 12, Videos: []FrameVideo{{Path: "local", Ticket: "not-a-share-key"}}}})
	}
	facts := g.frameEvidence(&report)
	var extra int64
	for _, row := range report.Items {
		fact := facts[row.Path]
		if fact == nil || !fact.Complete || fact.Count != 12 || fact.Matching != 1 || fact.Nearby != 1 {
			t.Fatalf("frame proof %+v", fact)
		}
		extra += fact.Extra
	}
	if extra != 4096 {
		t.Fatal("counted overlap twice", extra)
	}
	g.plan.frames = facts
	g.plan.explain(&report, goalPrivate)
	if len(g.plan.Overview) != 1 || g.plan.Saving != 0 || g.plan.OverviewSavings != 0 || len(g.plan.Choices) > 0 || g.plan.Overview[0].Files[0].Frames == nil {
		t.Fatal("frame evidence made actionable")
	}
	// An inconsistent inventory, a changed frame, a protected root or an
	// exhausted read budget cannot make a claim about a complete set.
	row := report.Items[0]
	path := filepath.Join(row.Path, "f_00000.png")
	f.env.Config.Protect = []string{path}
	if err := g.e.goalGuard(); err != nil {
		t.Fatal(err)
	}
	if g.frameEvidence(&report)[row.Path].Complete {
		t.Fatal("excluded frame read")
	}
	g.e.userAvoid = nil
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(path+".old", path); err != nil {
		t.Fatal(err)
	}
	if g.frameEvidence(&report)[row.Path].Complete {
		t.Fatal("link followed")
	}
	g.deadline = time.Now().Add(-time.Second)
	if g.frameEvidence(&report)[report.Items[1].Path].Complete {
		t.Fatal("expired")
	}
}

func TestGoalProtectFrameTreesAndReportOnlyArchive(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"outputs/demo.png", goalMinSize+99)
	f.file(goalProject+"work/scene/frames/f_00001.png", goalMinSize+99)
	f.file(goalProject+"work/scene/preview_frames_4k/f_00001.png", goalMinSize+99)
	goalExpect(t, g, 0)
	dir := goalProject + "work/scene/frames"
	f.frames(dir)
	f.file(goalProject+"work/scene/.git/config", 4096)
	p := f.p(dir)
	report := &DiskReport{Items: []DiskItem{{Path: p, Group: "sequence", Exact: true, Frames: &FrameSet{Count: 13}}}}
	proof := g.frameEvidence(report)[p]
	if proof == nil || proof.Complete || !strings.Contains(proof.Note, "版本库") {
		t.Fatalf("expected repository protection: %+v", proof)
	}
	a, b := f.p(goalProject+"work/scene/a.h264"), f.p(goalProject+"work/scene/b.zip")
	plan := GoalPlan{zipMatches: map[string]string{a: b}}
	plan.explain(&DiskReport{Items: []DiskItem{{Path: a, Origin: "创作工作区", Exact: true, Bytes: 1234}}}, goalPrivate)
	if plan.OverviewBytes != 1234 || plan.OverviewSavings != 0 || plan.Saving != 0 || len(plan.Choices) != 0 || plan.Overview[0].Files[0].Counterpart != b {
		t.Fatal("invalid archive accounting")
	}
	x := assistSavings(&plan)
	if x.Bytes != 0 || x.Matched != 0 {
		t.Fatal("archived file is not a cleanup suggestion")
	}
}

func TestGoalDirectoryCategoriesStayDistinct(t *testing.T) {
	p := GoalPlan{Choices: []ShareChoice{{Path: "single", Bytes: 100}}}
	report := &DiskReport{Items: []DiskItem{
		{Origin: "Codex 交付目录", Path: "folder", FileCount: 7, Category: "图片与设计", Bytes: 70, Usage: "按目录汇总"},
		{Origin: "Codex 交付目录", Path: "folder", FileCount: 5, Category: "视频", Bytes: 15, Usage: "按目录汇总"},
		{Origin: "创作工作区", Path: "single", Bytes: 100, Exact: true},
	}}
	for i := 0; i < 2; i++ {
		p.explain(report, goalPrivate)
		if len(p.Overview) != 2 || p.OverviewBytes != 185 || p.OverviewSavings != 100 || p.Saving != 100 {
			t.Fatal("wrong subtotals", p)
		}
		b := p.Overview[1]
		if len(b.Files) != 2 || !strings.Contains(b.Files[0].Usage, "图片与设计 · 7 份") || !strings.Contains(b.Files[1].Usage, "视频 · 5 份") {
			t.Fatal("lost category", b)
		}
	}
}
