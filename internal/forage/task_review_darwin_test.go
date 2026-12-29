package forage

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const receiptProject = "Documents/Codex/2026-01-12/demo"
const sampleLog = ".codex/sessions/2026/01/12/rollout-2026-01-12T10-00-00-00000000-0000-0000-0000-000000000001.jsonl"
const sampleWork = receiptProject + "/work/shot"
const sampleOutput = receiptProject + "/outputs/final.mp4"

func makeReceipt(t *testing.T) (*fixture, *taskIndex) {
	t.Helper()
	f, _ := goalSetup(t)
	f.file(sampleWork+"/take/00000001.jpg", 1<<16)
	f.file(sampleWork+"/scene.blend", 1<<16)
	f.file(receiptProject+"/work/other/scratch.txt", 128)
	s := goalStat(t, f.file(sampleOutput, 8192))
	log := goalStat(t, f.file(sampleLog, 4096))
	at := f.env.Now().Unix()
	partial := false
	idx := &taskIndex{Version: 1, At: at, Salt: strings.Repeat("a", 32), Partial: &partial}
	event := taskTurn{Start: at - 6*86400, End: at - 60, State: "delivery", Partial: &partial, Work: []string{idx.token("area", sampleWork)}, Cited: []string{}, Outputs: []string{idx.fileToken(sampleOutput, &s)}}
	idx.Threads = []taskThread{{Key: idx.token("thread", "00000000-0000-0000-0000-000000000001"), Base: idx.token("base", receiptProject), Mark: idx.token("mark", taskStamp(&log)), State: "ended", Partial: &partial, Events: []taskTurn{event}}}
	return f, idx
}
func saveReceipt(t *testing.T, f *fixture, i *taskIndex) string {
	t.Helper()
	if err := os.MkdirAll(f.env.DataDir, 0700); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(f.env.DataDir, taskIndexName)
	b, err := json.Marshal(i)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(p, b, 0600); err != nil {
		t.Fatal(err)
	}
	return p
}
func readReceipt(t *testing.T, f *fixture) TaskArea {
	t.Helper()
	r, err := InspectTasks(context.Background(), f.env, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if !r.ReadOnly || r.Limited || !r.ActivityKnown {
		t.Fatal(r)
	}
	b, _ := json.Marshal(r)
	for _, s := range []string{"00000000-0000-", f.home, ".jsonl", "take/", "scene.blend", "task-links-v1", "\"id\"", "\"ids\"", "target_bytes", "action_id", "reclaim"} {
		if strings.Contains(string(b), s) {
			t.Fatal("leaked", s)
		}
	}
	var found TaskArea
	for _, a := range r.Rows {
		if a.Folder == strings.TrimPrefix(sampleWork, "Documents/") {
			found = a
		} else if a.Delivery != 0 || a.ReviewFirst {
			t.Fatal("wrong project or area", a)
		}
	}
	if found.Files != 2 {
		t.Fatal("unexpected files", found, r.Rows)
	}
	return found
}
func TestTaskReviewBindsOneAreaAndOnePhysicalDelivery(t *testing.T) {
	f, idx := makeReceipt(t)
	f.file("Documents/Codex/2026-01-13/demo/work/shot/00000001.jpg", 65536)
	f.file("Documents/Codex/2026-01-13/demo/outputs/final.mp4", 8192)
	if a := readReceipt(t, f); a.State != "unknown" || a.ReviewFirst {
		t.Fatal(a)
	}
	file := saveReceipt(t, f, idx)
	before := goalStat(t, file)
	source := goalStat(t, f.p(sampleOutput))
	a := readReceipt(t, f)
	if a.State != "quiet" || !a.ReviewFirst || a.Results != 1 || a.Output != "final.mp4" || a.Delivery != idx.Threads[0].Events[0].End || a.Exclusive < 8192 {
		t.Fatal(a)
	}
	if goalStat(t, file).Ctim != before.Ctim || goalStat(t, f.p(sampleOutput)).Ctim != source.Ctim {
		t.Fatal("mutation")
	}
	f.file(sampleOutput, 65536, 'a')
	if a = readReceipt(t, f); a.Delivery != 0 || a.Output != "" || a.ReviewFirst {
		t.Fatal("output replaced", a)
	}
}
func TestTaskReviewRejectsTimeOnlyOrWrongDelivery(t *testing.T) {
	f, idx := makeReceipt(t)
	event := &idx.Threads[0].Events[0]
	for _, v := range []string{"answer", "unfinished", "stopped"} {
		event.State = v
		saveReceipt(t, f, idx)
		if a := readReceipt(t, f); a.Delivery != 0 {
			t.Fatal("status", v, a)
		}
	}
	event.State = "delivery"
	start := event.Start
	event.Start = idx.At - 300
	saveReceipt(t, f, idx)
	if a := readReceipt(t, f); a.Delivery != 0 {
		t.Fatal("older input", a)
	}
	event.Start = start
	event.Work = []string{}
	saveReceipt(t, f, idx)
	if a := readReceipt(t, f); a.Delivery != 0 || a.Related {
		t.Fatal("coincidence", a)
	}
}
func TestTaskReviewRevokesRankOnFurtherActivity(t *testing.T) {
	f, idx := makeReceipt(t)
	th := &idx.Threads[0]
	for _, v := range []string{"busy", "stopped"} {
		th.State = v
		saveReceipt(t, f, idx)
		if a := readReceipt(t, f); a.ReviewFirst || a.Delivery == 0 || !(a.Open || a.Stopped) {
			t.Fatal(a)
		}
	}
	th.State = "ended"
	th.Events[0].Cited = th.Events[0].Work
	saveReceipt(t, f, idx)
	if a := readReceipt(t, f); !a.Cited || a.ReviewFirst || a.State != "linked" {
		t.Fatal(a)
	}
	th.Events[0].Cited = []string{}
	next := th.Events[0]
	next.End = idx.At
	next.State = "answer"
	th.Events = append(th.Events, next)
	saveReceipt(t, f, idx)
	if a := readReceipt(t, f); !a.Continued || a.ReviewFirst || a.State != "continued" {
		t.Fatal(a)
	}
	th.Events = th.Events[:1]
	saveReceipt(t, f, idx)
	f.file(sampleLog, 5555)
	if a := readReceipt(t, f); !a.Updated || a.ReviewFirst || a.State != "verify" {
		t.Fatal("resumed", a)
	}
}
func TestTaskReviewProtectionAndMalformedIndex(t *testing.T) {
	f, idx := makeReceipt(t)
	p := saveReceipt(t, f, idx)
	check := func() {
		if r, e := InspectTasks(context.Background(), f.env, time.Minute); e == nil || r != nil {
			t.Fatal("should fail closed", r, e)
		}
	}
	if err := os.Chmod(p, 0644); err != nil {
		t.Fatal(err)
	}
	check()
	if err := os.Chmod(p, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(`{"version":1,"version":1,"path":"/"}`), 0600); err != nil {
		t.Fatal(err)
	}
	check()
	idx.Threads[0].Events[0].Partial = nil
	saveReceipt(t, f, idx)
	check()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if v, err := InspectTasks(ctx, f.env, time.Second); v != nil || err == nil {
		t.Fatal("accepted canceled request")
	}
}
func TestTaskReviewAccessIsNotAWrite(t *testing.T) {
	f, idx := makeReceipt(t)
	saveReceipt(t, f, idx)
	p := f.p(sampleWork + "/scene.blend")
	if err := os.Chtimes(p, f.env.Now(), time.Now()); err != nil {
		t.Fatal(err)
	}
	if a := readReceipt(t, f); !a.Touched || a.Continued || !a.ReviewFirst || a.State == "quiet" {
		t.Fatal(a)
	}
	if err := os.Chtimes(p, f.env.Now(), f.env.Now()); err != nil {
		t.Fatal(err)
	}
	if a := readReceipt(t, f); !a.Continued || a.ReviewFirst {
		t.Fatal(a)
	}
}
func TestTaskReviewScratchIsAnonymousAndSeparate(t *testing.T) {
	f, idx := makeReceipt(t)
	yes, no := true, false
	idx.Threads[0].Scratch = &taskHistory{End: idx.At, Final: &yes, Linked: &no}
	f.file(".codex/visualizations/2026/01/12/00000000-0000-0000-0000-000000000001/demo-private-lab/old-preview.mov", 1<<16)
	for n := 0; n < 3; n++ {
		if n == 1 {
			idx.Threads[0].Scratch.Linked = &yes
		}
		if n == 2 {
			idx.Threads[0].State = "busy"
		}
		saveReceipt(t, f, idx)
		r, err := InspectTasks(context.Background(), f.env, time.Minute)
		if err != nil {
			t.Fatal(err)
		}
		s := r.Scratch
		if s == nil || s.Matched != 1 || s.Count != 1 || s.Bytes <= 0 || len(r.Rows) != 2 || s.Ended+s.Linked+s.Active+s.Unclear != s.Bytes {
			t.Fatal(s)
		}
		if n == 0 && s.Answered != 1 || n == 1 && s.Linked != s.Bytes || n == 2 && s.Active != s.Bytes {
			t.Fatal(n, s)
		}
		b, _ := json.Marshal(r)
		for _, v := range []string{"00000000-0000-", "private-lab", "old-preview", "visualizations"} {
			if strings.Contains(string(b), v) {
				t.Fatal("temporary metadata leaked", v)
			}
		}
	}
}

func TestTaskReviewMediaPreservesCleanAndMasterOverPreview(t *testing.T) {
	for file, role := range map[string]string{"previewClean.mp4": "master", "final/playblast.mov": "master", "试渲/无水印母版.mp4": "master", "4K/demo/preview.mov": "master", "preview.mp4": "trial", "粗剪.mov": "trial", "/media/take03.mp4": ""} {
		if got := taskMediaRole(file); got != role {
			t.Fatal(file, got)
		}
	}
	f, idx := makeReceipt(t)
	f.file(sampleWork+"/previewClean.mp4", 1<<16)
	f.file(sampleWork+"/preview.mp4", 1<<16)
	saveReceipt(t, f, idx)
	r, err := InspectTasks(context.Background(), f.env, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range r.Rows {
		if strings.HasSuffix(a.Folder, "work/shot") {
			if a.Masters == 0 || a.Trials == 0 || a.Masters+a.Trials != a.Media || a.Media > a.Exclusive {
				t.Fatal(a)
			}
			return
		}
	}
	t.Fatal("missing work area")
}

func TestTaskReviewVideoHeaderIsOptionalAndBoundToTheTurn(t *testing.T) {
	f, idx := makeReceipt(t)
	unit := avcTestNALs(4, avcTestIDR)
	video := avcTestMovie{width: 4, chunks: [][][]byte{{unit}}}.build()
	master := avcTestMovie{width: 4, chunks: [][][]byte{{unit, unit}}}.build()
	pos := bytes.Index(master, []byte("avc1\x00\x00\x00\x00")) + 4
	if pos < 4 {
		t.Fatal("fixture")
	}
	binary.BigEndian.PutUint16(master[pos+24:], 1920)
	if err := os.WriteFile(f.p(sampleWork+"/master.mp4"), master, 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f.p(sampleOutput), video, 0644); err != nil {
		t.Fatal(err)
	}
	s := goalStat(t, f.p(sampleOutput))
	idx.Threads[0].Events[0].Outputs = []string{idx.fileToken(sampleOutput, &s)}
	saveReceipt(t, f, idx)
	for n := 0; n < 3; n++ {
		inspect := InspectTasks
		if n != 0 {
			inspect = InspectTaskVideos
		}
		if n == 2 {
			idx.Threads[0].State = "busy"
			saveReceipt(t, f, idx)
		}
		r, e := inspect(context.Background(), f.env, time.Minute)
		if e != nil {
			t.Fatal(e)
		}
		found := false
		for _, a := range r.Rows {
			if !strings.HasSuffix(a.Folder, "work/shot") {
				continue
			}
			found = true
			c := a.Comparison
			if n == 1 {
				if c == nil || c.Example.Width != 1280 || c.Master.Width != 1920 || c.Example.Samples != 1 || c.Master.Samples != 2 {
					t.Fatal(a, c)
				}
			} else if c != nil {
				t.Fatal("read video without scope or during activity")
			}
		}
		if !found {
			t.Fatal("work area missing")
		}
	}
	if _, ok := taskFormat(context.Background(), bytes.NewReader(video[:len(video)/2]), int64(len(video))); ok {
		t.Fatal("truncated header")
	}
}
func TestTaskReviewCalendarAndProtection(t *testing.T) {
	f, idx := makeReceipt(t)
	saveReceipt(t, f, idx)
	old := f.env.Now()
	f.env.Now = func() time.Time { return old.Add(8 * 24 * time.Hour) }
	if a := readReceipt(t, f); a.ReviewFirst || !a.Incomplete {
		t.Fatal("stale index", a)
	}
	f.env.Now = func() time.Time { return old }
	wrong := f.file("Documents/Codex/2026-01-12/demo/work/unknown/note.txt", 4096)
	if err := os.Symlink(wrong, f.p(sampleWork+"/shortcut")); err != nil {
		t.Fatal(err)
	}
	if a := readReceipt(t, f); !a.Partial {
		t.Fatal("link must be excluded", a)
	}
}

func TestTaskReviewPauseRespectsBulkBirthTimestamp(t *testing.T) {
	f, idx := makeReceipt(t)
	saveReceipt(t, f, idx)
	g := goalScan{e: f.env, pauses: goalPauses{}}
	g.pauseCopy(&goalFile{stat: goalStat(t, f.p(sampleWork+"/scene.blend"))})
	if err := g.savePauses(); err != nil {
		t.Fatal(err)
	}
	if a := readReceipt(t, f); !a.Paused || a.ReviewFirst || a.State != "busy" {
		t.Fatal(a)
	}
}
