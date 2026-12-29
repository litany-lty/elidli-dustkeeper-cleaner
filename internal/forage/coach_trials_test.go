package forage

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

const coachTrialNow int64 = 1_800_000_000

func coachTrialReport(rows ...TaskArea) *TaskReview {
	return &TaskReview{ReadOnly: true, ScannedAt: coachTrialNow, IndexAt: coachTrialNow - 120, ActivityKnown: true, Rows: rows}
}

func coachTrialExample() TaskArea {
	at := coachTrialNow - 21*trialDay
	return TaskArea{
		Folder: "纸船/work/试渲", Output: "preview.mp4", Example: "纸船/outputs/preview.mp4",
		Written: at - 1, Changed: at - 1, Access: at - 1, LatestTurn: at, Delivery: at,
		State: "quiet", ReviewFirst: true, Related: true, Batch: 1, Results: 1, Exclusive: 8 << 20, Files: 6,
		Study: &WorkStudy{Policy: "retire", Trials: 8 << 20, Ref: "do-not-expose", Modes: []string{"retire"},
			AllExamples: []string{"纸船/outputs/preview.mp4"}},
	}
}

func coachTrialFrames(project string) TaskArea {
	at := coachTrialNow - 10*trialDay
	return TaskArea{
		Folder: project + "/work/turn-review-08", Files: 12, Exclusive: 32 << 20, Frames: 32 << 20,
		Written: at, Changed: at, Access: at, State: "unknown",
		Study: &WorkStudy{Policy: "edit", Guard: "未核实交付，只提供建议", Reason: "缺少可核对的任务交付", Sequences: 32 << 20},
	}
}

func TestCoachTrialEvidenceAndPrivacy(t *testing.T) {
	a := coachTrialExample()
	b := coachTrialFrames("画板")
	r := coachTrialReport(b, a)
	before, _ := json.Marshal(r)
	got := coachTrials(r)
	after, _ := json.Marshal(r)
	if !bytes.Equal(before, after) {
		t.Fatal("modified the inventory")
	}
	if len(got) != 2 || got[0].Label != "疑似一次性试验" || got[0].Bytes != a.Exclusive || got[0].Folder != a.Folder ||
		got[1].Label != "疑似测试帧" || got[1].Files != b.Files || !strings.Contains(got[1].Reason, "10 天") ||
		!strings.Contains(got[1].Cost, "原帧") {
		t.Fatalf("unexpected trial hints: %+v", got)
	}
	data, _ := json.Marshal(got)
	for _, leak := range []string{"preview.mp4", "do-not-expose", "retire", "ref", "ticket", "selector", "可释放", "可回收", "可删除"} {
		if strings.Contains(string(data), leak) {
			t.Fatalf("unexpected output: %s", leak)
		}
	}
}

func TestCoachTrialProtectsIncompleteAndLiveWork(t *testing.T) {
	a := coachTrialExample()
	if coachTrials(nil) != nil {
		t.Fatal("nil inventory")
	}
	for _, change := range []func(*TaskReview){
		func(r *TaskReview) { r.ActivityKnown = false }, func(r *TaskReview) { r.ReadOnly = false },
		func(r *TaskReview) { r.Stale = true }, func(r *TaskReview) { r.Limited = true },
		func(r *TaskReview) { r.OriginLimited = true }, func(r *TaskReview) { r.IndexAt -= 8 * trialDay },
	} {
		r := coachTrialReport(a)
		change(r)
		if len(coachTrials(r)) != 0 {
			t.Error("accepted limited inventory")
		}
	}
	for name, change := range map[string]func(*TaskArea){
		"busy":       func(a *TaskArea) { a.Open = true },
		"paused":     func(a *TaskArea) { a.Paused = true },
		"stopped":    func(a *TaskArea) { a.Stopped = true },
		"recent":     func(a *TaskArea) { a.Access = coachTrialNow - 7*trialDay + 1 },
		"future":     func(a *TaskArea) { a.Changed = coachTrialNow + 1 },
		"missing":    func(a *TaskArea) { a.Access = 0 },
		"partial":    func(a *TaskArea) { a.Partial = true },
		"incomplete": func(a *TaskArea) { a.Incomplete = true },
		"mixed":      func(a *TaskArea) { a.Ambiguous = true },
		"active":     func(a *TaskArea) { a.SiblingActive = true },
		"updated":    func(a *TaskArea) { a.Updated = true },
		"resumed":    func(a *TaskArea) { a.Continued = true },
		"read":       func(a *TaskArea) { a.Touched = true },
		"cited":      func(a *TaskArea) { a.Cited = true },
		"web":        func(a *TaskArea) { a.Web = true },
		"original":   func(a *TaskArea) { a.Sources = 1 },
		"master":     func(a *TaskArea) { a.Study.Masters = 1 },
		"protected":  func(a *TaskArea) { a.Study.Anchors = 1 },
		"project":    func(a *TaskArea) { a.Study.Editable = 1 },
		"linked":     func(a *TaskArea) { a.Study.LinkedOutput = true },
		"bundle":     func(a *TaskArea) { a.Study.ProjectOutput = true },
		"unverified": func(a *TaskArea) { a.Study.Guard = "保留" },
		"handled":    func(a *TaskArea) { a.Study.Finished = 1 },
		"noStudy":    func(a *TaskArea) { a.Study = nil },
	} {
		for _, a := range []TaskArea{coachTrialExample(), coachTrialFrames("剪影")} {
			change(&a)
			if len(coachTrials(coachTrialReport(a))) != 0 {
				t.Errorf("accepted %s", name)
			}
		}
	}
}

func TestCoachTrialNoNameOrAgeShortcut(t *testing.T) {
	for _, folder := range []string{
		"纸船/work/latest", "纸船/work/试渲-母版", "纸船/work/final-test", "纸船/work/原图测试",
		"纸船/outputs/test", "纸船/.git/work/test", "纸船/work/../work/test", "/System/work/test",
		"~/Library/work/test", "Other.app/work/test", "纸船/work/test\u202e", "纸船/work/secret-test",
	} {
		a := coachTrialFrames("纸船")
		a.Folder = folder
		if len(coachTrials(coachTrialReport(a))) != 0 {
			t.Errorf("admitted %q", folder)
		}
	}
	for _, change := range []func(*TaskArea){
		func(a *TaskArea) { a.Related = true }, func(a *TaskArea) { a.LatestTurn = a.Written },
		func(a *TaskArea) { a.Study.Reason = "含工程、数据或可编辑素材" },
		func(a *TaskArea) { a.Exclusive++ }, func(a *TaskArea) { a.Files = 2 },
		func(a *TaskArea) { a.Study.Sequences = 0; a.Study.Stills = a.Exclusive },
		func(a *TaskArea) { a.Study.OutputEvidence = "同名产出" },
	} {
		a := coachTrialFrames("工坊")
		change(&a)
		if len(coachTrials(coachTrialReport(a))) != 0 {
			t.Error("accepted unsupported test-frame inference")
		}
	}
}

func TestCoachTrialGroupAndOrder(t *testing.T) {
	a := coachTrialExample()
	for _, b := range []TaskArea{
		{Batch: a.Batch, Folder: "别处/work/一"},
		{Folder: a.Folder, Paused: true},
		{Folder: "纸船/work/二", Open: true},
		{Folder: "别处/work/三", Example: a.Example},
		{Folder: "别处/work/四", Study: &WorkStudy{AllExamples: []string{"其他", a.Example}}},
	} {
		if len(coachTrials(coachTrialReport(a, b))) != 0 {
			t.Fatal("split related work")
		}
	}
	var rows []TaskArea
	for j := 8; j > 0; j-- {
		rows = append(rows, coachTrialFrames(fmt.Sprintf("项目%d", j)))
	}
	b := coachTrialFrames("项目1")
	b.Folder = "项目1/work/测试"
	b.Exclusive *= 2
	b.Frames = b.Exclusive
	b.Study.Sequences = b.Exclusive
	got := coachTrials(coachTrialReport(append(rows, b)...))
	if len(got) != 5 || got[0].Folder != b.Folder || got[1].Folder != rows[6].Folder {
		t.Fatalf("unstable, duplicate or unbounded hints: %+v", got)
	}
}

func TestCoachTrialEvidenceKinds(t *testing.T) {
	a := coachTrialExample()
	a.Web, a.Output, a.Example = true, "index.html", "纸船/outputs/index.html"
	a.Sources, a.Files = 1<<20, 90
	a.Study = &WorkStudy{Policy: "edit", Groups: 3, CaptureReview: true, Checks: 2 << 20, Editable: 1 << 20}
	got := coachTrials(coachTrialReport(a))
	if len(got) != 1 || got[0].Bytes != a.Study.Checks || got[0].Label != "旧测试截图" || !strings.Contains(got[0].Cost, "保留工程") {
		t.Fatalf("failed to isolate old checks: %+v", got)
	}
	a.Cited = true
	if len(coachTrials(coachTrialReport(a))) != 0 {
		t.Error("directly cited work")
	}
	b := coachTrialFrames("工作台")
	b.Frames, b.Study.Sequences = 0, 0
	b.Derived, b.Study.Builds = b.Exclusive, b.Exclusive
	if hints := coachTrials(coachTrialReport(b)); len(hints) != 1 || hints[0].Label != "疑似测试记录" {
		t.Error("missing test build/log clue")
	}
	b.Derived, b.Study.Builds = 0, 0
	b.Study.Groups, b.Study.Checks = 2, b.Exclusive
	if hints := coachTrials(coachTrialReport(b)); len(hints) != 1 || hints[0].Label != "疑似试验小样" {
		t.Error("missing grouped checks")
	}
}

func TestCoachTrialReceiptAndCooldown(t *testing.T) {
	a := coachTrialFrames("画室")
	a.Frames, a.Study.Sequences = 0, 0
	a.Study.Trials = a.Exclusive
	a.Study.Policy = "final"
	a.Study.OutputEvidence = "同名产出"
	if len(coachTrials(coachTrialReport(a))) != 0 {
		t.Fatal("same-name output still requires a longer quiet period")
	}
	at := coachTrialNow - 14*trialDay
	a.Access, a.Written, a.Changed = at, at, at
	got := coachTrials(coachTrialReport(a))
	if len(got) != 1 || !strings.Contains(got[0].Reason, "尚未核实交付") {
		t.Fatalf("lost delivery uncertainty: %+v", got)
	}
	a.Study.Policy = "edit"
	if len(coachTrials(coachTrialReport(a))) != 0 {
		t.Fatal("same name alone is insufficient")
	}
	for _, change := range []func(*TaskArea){
		func(a *TaskArea) { a.Results = 2 },
		func(a *TaskArea) { a.LatestTurn = a.Delivery + 1 },
		func(a *TaskArea) { a.ReviewFirst = false },
		func(a *TaskArea) { a.Example = a.Folder + "/" + a.Output; a.Study.AllExamples = nil },
		func(a *TaskArea) { a.Example = "纸船/outputs/../work/preview.mp4"; a.Study.AllExamples = nil },
		func(a *TaskArea) { a.Study.AllExamples = []string{"不同的成果"} },
		func(a *TaskArea) { a.Study.Trials-- },
	} {
		r := coachTrialExample()
		change(&r)
		if len(coachTrials(coachTrialReport(r))) != 0 {
			t.Fatal("inconsistent receipt")
		}
	}
}
