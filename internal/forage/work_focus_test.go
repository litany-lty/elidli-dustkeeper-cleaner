package forage

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strings"
	"testing"
)

const focusNow int64 = 1_800_000_000

func focusReport(rows ...TaskArea) *TaskReview {
	return &TaskReview{ReadOnly: true, ScannedAt: focusNow, IndexAt: focusNow - 120, ActivityKnown: true, Packages: true, TracksChecked: true, Rows: rows}
}

func focusProject() TaskArea {
	at := focusNow - 12*trialDay
	return TaskArea{Folder: "画室/work/水彩", State: "unknown", Files: 30, Exclusive: 100 << 20, Written: at - 1, Changed: at, Access: at, Sources: 50 << 20, Media: 20 << 20, Masters: 16 << 20, Trials: 4 << 20,
		Study: &WorkStudy{Policy: "edit", Guard: "未核实交付，只提供建议", Reason: "含母版、净版或高规格版本", Editable: 50 << 20, Masters: 16 << 20, Trials: 4 << 20, Stills: 30 << 20}}
}

func focusDelivered() TaskArea {
	a := focusProject()
	a.Batch, a.Results, a.Delivery, a.LatestTurn = 1, 1, a.Written, a.Written
	a.State, a.ReviewFirst, a.Related, a.Touched = "verify", true, true, true
	a.Output, a.Example = "result.pdf", "画室/outputs/result.pdf"
	a.Study.Guard = "没有可单独复核的试片"
	a.Study.AllExamples = []string{a.Example}
	return a
}

func focusArchive() TaskArea {
	a := focusDelivered()
	a.Results = 2
	a.Study.ProjectOutput = true
	a.Study.Guard = "尚未核到唯一的独立成果"
	a.Study.AllExamples = append(a.Study.AllExamples, "画室/outputs/delivery.zip")
	a.Study.Package = &WorkCoverage{Compared: a.Files, Matched: 8, Bytes: 23 << 20}
	return a
}

func focusStreams() TaskArea {
	a := focusProject()
	a.Study.Stills, a.Study.Tracks, a.Media = 0, 30<<20, 50<<20
	a.Study.MediaProof = &MediaCoverage{Total: 4, Full: 2, FullBytes: 15 << 20, Fragments: 1, FragmentBytes: 9 << 20}
	return a
}

func TestWorkFocusLocalSubsetAndPrivacy(t *testing.T) {
	a := focusProject()
	a.Origin = "never-copy-origin"
	b := focusArchive()
	b.Folder = "画室/work/彩铅"
	r := focusReport(a, b)
	before, _ := json.Marshal(r)
	got := workFocuses(r)
	after, _ := json.Marshal(r)
	if !bytes.Equal(before, after) {
		t.Fatal("modified the inventory")
	}
	if len(got) != 2 || got[0].Folder != b.Folder || got[0].Bytes != 23<<20 || got[1].Folder != a.Folder || got[1].Bytes != 4<<20 || got[1].Days != 12 {
		t.Fatalf("wrong order or accounting %+v", got)
	}
	if !strings.Contains(got[1].Reason, "未核实交付") || !strings.Contains(got[1].Cost, "引用") ||
		!strings.Contains(got[0].Reason, "8 份") || !strings.Contains(got[0].Cost, "未匹配") {
		t.Fatalf("missing evidence or tradeoff %+v", got)
	}
	data, _ := json.Marshal(got)
	for _, s := range []string{"result.pdf", "delivery.zip", "never-copy-origin", "ref", "ticket", "modes", "selector", "可释放", "可清理", "可删除", "整组删除"} {
		if bytes.Contains(data, []byte(s)) {
			t.Errorf("unexpected detail %q", s)
		}
	}
	var fields []map[string]any
	if json.Unmarshal(data, &fields) != nil || len(fields[0]) != 6 {
		t.Fatal("unexpected fields")
	}
	for _, name := range []string{"folder", "label", "reason", "cost", "bytes", "days"} {
		if _, ok := fields[0][name]; !ok {
			t.Errorf("missing %s", name)
		}
	}
}

func TestWorkFocusProofBoundaries(t *testing.T) {
	a := focusStreams()
	got := workFocuses(focusReport(a))
	if len(got) != 1 || got[0].Bytes != 15<<20 || !strings.Contains(got[0].Reason, "2 条") || !strings.Contains(got[0].Cost, "还原") {
		t.Fatalf("included a fragment or lost an uncertainty %+v", got)
	}
	b := focusProject()
	b.Study.OutputEvidence = "同名产出"
	b.Study.Package = &WorkCoverage{Compared: b.Files, Matched: 3, Bytes: 6 << 20}
	if got := workFocuses(focusReport(b)); len(got) != 1 || got[0].Bytes != 6<<20 || !strings.Contains(got[0].Reason, "未核实交付") {
		t.Fatalf("local archive confused with handoff %+v", got)
	}
	c := focusDelivered()
	c.Study.Trials, c.Trials, c.Media = 0, 0, 16<<20
	c.Study.Groups, c.Study.Checks = 2, 4<<20
	if got := workFocuses(focusReport(c)); len(got) != 1 || got[0].Bytes != 4<<20 || !strings.Contains(got[0].Reason, "2 组") {
		t.Fatalf("missed grouped checks %+v", got)
	}
	c.Study.Groups, c.Study.Checks = 0, 0
	c.Study.Builds, c.Derived = 4<<20, 4<<20
	if got := workFocuses(focusReport(c)); len(got) != 1 || got[0].Bytes != 4<<20 || !strings.Contains(got[0].Cost, "日志") {
		t.Fatalf("missed private build/log allocation %+v", got)
	}
	c.Study.Builds, c.Derived, c.Study.Sequences, c.Frames = 0, 0, 4<<20, 4<<20
	c.Study.RelatedMovies, c.Study.MovieBytes = 1, 8<<20
	c.Study.SamePicture = [][]string{{"first.mp4", "second.mp4"}}
	if len(workFocuses(focusReport(c))) != 0 {
		t.Fatal("raw frames, time/size or picture matches are insufficient")
	}
}

func TestWorkFocusHolds(t *testing.T) {
	if len(workFocuses(nil)) != 0 {
		t.Fatal("nil inventory")
	}
	for name, wrong := range map[string]func(*TaskReview){
		"live":         func(r *TaskReview) { r.ReadOnly = false },
		"activity":     func(r *TaskReview) { r.ActivityKnown = false },
		"limited":      func(r *TaskReview) { r.Limited = true },
		"origins":      func(r *TaskReview) { r.OriginLimited = true },
		"stale":        func(r *TaskReview) { r.Stale = true },
		"old-index":    func(r *TaskReview) { r.IndexAt = r.ScannedAt - 7*trialDay - 1 },
		"future-index": func(r *TaskReview) { r.IndexAt = r.ScannedAt + 1 },
		"no-index":     func(r *TaskReview) { r.IndexAt = 0 },
	} {
		r := focusReport(focusProject())
		wrong(r)
		if len(workFocuses(r)) != 0 {
			t.Errorf("accepted %s", name)
		}
	}
	for name, wrong := range map[string]func(*TaskArea){
		"active":          func(a *TaskArea) { a.Open = true },
		"pause":           func(a *TaskArea) { a.Paused = true },
		"sibling":         func(a *TaskArea) { a.SiblingActive = true },
		"partial":         func(a *TaskArea) { a.Partial = true },
		"interrupted":     func(a *TaskArea) { a.Stopped = true },
		"linked":          func(a *TaskArea) { a.Cited = true },
		"continuation":    func(a *TaskArea) { a.Continued = true },
		"changed":         func(a *TaskArea) { a.Updated = true },
		"ambiguous":       func(a *TaskArea) { a.Ambiguous = true },
		"incomplete":      func(a *TaskArea) { a.Incomplete = true },
		"layout":          func(a *TaskArea) { a.Layout = "workspace" },
		"web":             func(a *TaskArea) { a.Web = true },
		"busy":            func(a *TaskArea) { a.State = "busy" },
		"missing":         func(a *TaskArea) { a.Access = 0 },
		"future":          func(a *TaskArea) { a.Written = focusNow + 1 },
		"recent":          func(a *TaskArea) { a.Access = focusNow - 7*trialDay + 1 },
		"no-study":        func(a *TaskArea) { a.Study = nil },
		"protected":       func(a *TaskArea) { a.Study.Guard = "保留" },
		"anchors":         func(a *TaskArea) { a.Study.Anchors = 1 },
		"shared":          func(a *TaskArea) { a.Study.LinkedOutput = true },
		"processed":       func(a *TaskArea) { a.Study.Finished = 1 },
		"processed-bytes": func(a *TaskArea) { a.Study.HandledBytes = 1 },
		"capture":         func(a *TaskArea) { a.Study.CaptureReview = true },
		"existing":        func(a *TaskArea) { a.Study.Ref = "ticket" },
		"mode":            func(a *TaskArea) { a.Study.Modes = []string{"edit"} },
		"policy":          func(a *TaskArea) { a.Study.Policy = "retire" },
		"count":           func(a *TaskArea) { a.Files = 2 },
		"mismatch":        func(a *TaskArea) { a.Exclusive++ },
		"negative":        func(a *TaskArea) { a.Study.Other = -1; a.Study.Stills++ },
		"overflow":        func(a *TaskArea) { a.Study.Other = math.MaxInt64 },
	} {
		for _, a := range []TaskArea{focusProject(), focusArchive(), focusStreams()} {
			wrong(&a)
			if len(workFocuses(focusReport(a))) != 0 {
				t.Errorf("accepted %s", name)
			}
		}
	}
	for _, name := range []string{"../work/test", "/Users/画室/work/test", "画室/work/foo/../test", "画室/.local/work/test", "画室/work/保留", "画室/work/test\u202e", "画室/work/master", "画室/outputs/test", "画室/work/secret-key", "~/Library/work/test"} {
		a := focusProject()
		a.Folder = name
		if len(workFocuses(focusReport(a))) != 0 {
			t.Errorf("accepted unsafe name %q", name)
		}
	}
}

func TestWorkFocusRejectsUnprovenClaims(t *testing.T) {
	for _, edit := range []func(*TaskReview, *TaskArea){
		func(r *TaskReview, a *TaskArea) { r.Packages = false },
		func(_ *TaskReview, a *TaskArea) { a.Study.Package.Skipped = true },
		func(_ *TaskReview, a *TaskArea) { a.Study.Package.Compared-- },
		func(_ *TaskReview, a *TaskArea) { a.Study.Package.Matched = a.Files + 1 },
		func(_ *TaskReview, a *TaskArea) { a.Study.Package.Matched = 0 },
		func(_ *TaskReview, a *TaskArea) { a.Study.Package.Bytes = a.Exclusive },
		func(_ *TaskReview, a *TaskArea) { a.Study.Package.Complete = true },
		func(_ *TaskReview, a *TaskArea) { a.Study.AllExamples[1] = a.Example },
		func(_ *TaskReview, a *TaskArea) { a.Study.AllExamples[1] = "画室/outputs/art.blend" },
		func(_ *TaskReview, a *TaskArea) { a.Study.AllExamples[1] = "画室/outputs/../work/other.zip" },
		func(_ *TaskReview, a *TaskArea) { a.ReviewFirst = false },
		func(_ *TaskReview, a *TaskArea) { a.Output = "other.pdf" },
		func(_ *TaskReview, a *TaskArea) { a.LatestTurn++ },
	} {
		r := focusReport(focusArchive())
		edit(r, &r.Rows[0])
		if len(workFocuses(r)) != 0 {
			t.Error("accepted incomplete package or receipt")
		}
	}
	for _, edit := range []func(*TaskReview, *MediaCoverage){
		func(r *TaskReview, m *MediaCoverage) { r.TracksChecked = false },
		func(_ *TaskReview, m *MediaCoverage) { m.Limited = true },
		func(_ *TaskReview, m *MediaCoverage) { m.Full = 0; m.FullBytes = 0 },
		func(_ *TaskReview, m *MediaCoverage) { m.Full = m.Total },
		func(_ *TaskReview, m *MediaCoverage) { m.FragmentBytes = 20 << 20 },
		func(_ *TaskReview, m *MediaCoverage) { m.Fragments = -1 },
		func(_ *TaskReview, m *MediaCoverage) { m.FullBytes = math.MaxInt64 },
	} {
		r := focusReport(focusStreams())
		edit(r, r.Rows[0].Study.MediaProof)
		if len(workFocuses(r)) != 0 {
			t.Error("accepted fragments, missing evidence or invalid coverage")
		}
	}
}

func TestWorkFocusNoDuplicatesOrBusySiblings(t *testing.T) {
	a := focusArchive()
	for _, b := range []TaskArea{
		{Folder: a.Folder, Paused: true}, {Folder: "~/Documents/" + a.Folder, Paused: true},
		{Folder: "画室/work/另一次", Open: true}, {Folder: "画室/work/另一次", Updated: true},
		{Folder: "画室/work/另一次", Continued: true, Written: focusNow - 1},
		{Folder: "画室/work/另一次", Written: focusNow - 1},
		{Folder: "外部/work/项目", Batch: a.Batch}, {Folder: "外部/work/项目", Example: a.Example},
		{Folder: "外部/work/项目", Study: &WorkStudy{AllExamples: []string{a.Study.AllExamples[1]}}},
	} {
		if len(workFocuses(focusReport(a, b))) != 0 {
			t.Error("split active, repeated or shared work")
		}
	}
	r := focusReport(a)
	r.PossibleTrials = []CoachTrial{{Folder: a.Folder}}
	if len(workFocuses(r)) != 0 {
		t.Error("repeated existing hint")
	}
	b := focusProject()
	b.Folder = "画室/work/另一项"
	b.Continued = true
	if len(workFocuses(focusReport(a, b))) != 1 {
		t.Error("old sibling activity should not veto unrelated quiet work")
	}
	var rows []TaskArea
	for i := 0; i < 10; i++ {
		x := focusProject()
		x.Folder = fmt.Sprintf("工具%d/work/试作", i)
		x.Study.Trials += int64(i) << 20
		x.Study.Stills -= int64(i) << 20
		rows = append(rows, x)
	}
	got := workFocuses(focusReport(rows...))
	slices.Reverse(rows)
	if len(got) != 5 || got[0].Bytes != 13<<20 || !slices.Equal(got, workFocuses(focusReport(rows...))) {
		t.Fatal("unstable ranking, size or cutoff")
	}
}

func TestWorkFocusTrialKindsAndFrames(t *testing.T) {
	image := focusProject()
	image.Media, image.Trials, image.Masters, image.Study.Masters = 0, 0, 0, 0
	image.Frames, image.Study.Sequences = 16<<20, 16<<20
	image.Study.Reason = "含工程、数据或可编辑素材"
	movie := focusProject()
	movie.Media, movie.Masters, movie.Study.Masters, movie.Study.Stills = 4<<20, 0, 0, 46<<20
	movie.Study.Reason = image.Study.Reason
	for kind, a := range map[string]TaskArea{"预览图": image, "试片": movie} {
		got := workFocuses(focusReport(a))
		if len(got) != 1 || got[0].Bytes != 4<<20 || !strings.Contains(got[0].Label, kind) || !strings.Contains(got[0].Reason, "未核实交付") {
			t.Errorf("missing %s scope", kind)
		}
	}
	image.Frames += 4 << 20
	if len(workFocuses(focusReport(image))) != 0 {
		t.Error("preview name could refer to sequence frames")
	}
	movie.Study.Trials = 0
	movie.Study.Stills += 4 << 20
	if len(workFocuses(focusReport(movie))) != 0 {
		t.Error("second classification alone must not supply trial bytes")
	}
}

func TestWorkFocusMixedEvidence(t *testing.T) {
	a := focusStreams()
	a.Study.OutputEvidence = "同名产出"
	a.Study.Package = &WorkCoverage{Compared: a.Files, Matched: 4, Bytes: 24 << 20}
	got := workFocuses(focusReport(a))
	if len(got) != 1 || got[0].Bytes != 24<<20 {
		t.Fatal("overlapping proofs counted twice")
	}
	a.Study.Package.Bytes = 6 << 20
	if got := workFocuses(focusReport(a)); len(got) != 1 || got[0].Bytes != 15<<20 {
		t.Fatal("larger confirmed subset lost")
	}
	a.Study.MediaProof.Limited = true
	if len(workFocuses(focusReport(a))) != 0 {
		t.Fatal("partial scan with an independent match")
	}
}
