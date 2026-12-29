package forage

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func newOriginWalk(t *testing.T, g *goalScan) *taskWalk {
	t.Helper()
	if err := g.e.goalGuard(); err != nil {
		t.Fatal(err)
	}
	return &taskWalk{
		g: *g, out: &TaskReview{ReadOnly: true, ScannedAt: g.e.Now().Unix(), ActivityKnown: true},
		guard: func() error { return nil }, ctx: context.Background(), idx: &taskIndex{},
		seen: map[uint64]bool{}, reserved: map[uint64]bool{}, byBase: map[string][]*taskThread{},
	}
}

func TestTaskOriginsRecognizeStructuresWithoutEvidence(t *testing.T) {
	f, g := goalSetup(t)
	files := []string{
		"Documents/NewAssistant/Scene/work/shot/0001.jpg",
		"Documents/NewAssistant/Scene/outputs/final.mp4",
		"Documents/Claude/Projects/Assistant/work/shot/preview.webm",
		"Documents/Claude/Projects/Assistant/outputs/final.mp4",
		"Documents/Blender/Film/ocean.blend",
		"Documents/Blender/Film/renders/preview.mp4",
		"Documents/dongmanmake/render.py",
		"Documents/dongmanmake/renders/Clip/preview/0001.png",
		"Documents/qoder/Launch/launch.code-workspace",
		"Documents/qoder/Launch/outputs/preview.mp4",
		"WorkBuddy/Pitch/AGENTS.md",
		"WorkBuddy/Pitch/exports/demo.mp4",
		"WorkBuddy/work/Sequence/preview.mov",
		"WorkBuddy/outputs/main.mov",
		"IdeaProjects/Video/project.json",
		"IdeaProjects/Video/frames/0001.png",
	}
	for _, file := range files {
		f.file(file, 16384)
	}
	w := newOriginWalk(t, g)
	type want struct {
		origin, layout string
		files          int
	}
	expected := map[string]want{
		"NewAssistant/Scene/work/shot":        {"本机项目", "paired", 1},
		"Claude/Projects/Assistant/work/shot": {"Claude", "paired", 1},
		"Blender/Film":                        {"Blender", "project", 2},
		"dongmanmake/renders/Clip":            {"动漫制作", "project", 1},
		"qoder/Launch":                        {"Qoder", "workspace", 1},
		"~/WorkBuddy/Pitch":                   {"WorkBuddy", "workspace", 1},
		"~/WorkBuddy/work/Sequence":           {"WorkBuddy", "paired", 1},
		"~/IdeaProjects/Video":                {"IdeaProjects", "workspace", 1},
	}
	// A matching-looking index does not confer provenance on a new root.
	for _, rel := range []string{"Documents/NewAssistant/Scene", "WorkBuddy/Pitch"} {
		w.byBase[w.idx.token("base", rel)] = []*taskThread{{State: "busy", Events: []taskTurn{{
			End: f.env.Now().Unix(), State: "stopped",
			Work: []string{w.idx.token("area", rel+"/work/shot"), w.idx.token("area", rel)},
		}}}}
	}
	first := goalStat(t, f.p(files[0]))
	w.discoverWorkOrigins()
	w.discoverWorkOrigins()
	if w.out.Limited || w.out.OriginLimited || w.err != nil || w.out.Loose != 0 || len(w.found) != 0 {
		t.Fatalf("scope leaked: %+v %v", w.out, w.err)
	}
	for _, a := range w.areas {
		w.associate(a, nil, nil)
		v, ok := expected[a.Folder]
		if !ok || a.Origin != v.origin || a.Layout != v.layout || a.Files != v.files || a.Exclusive <= 0 ||
			a.State != "unknown" || a.Batch != 0 || a.ReviewFirst || a.Related || a.Output != "" || a.Delivery != 0 || a.Open {
			t.Fatalf("unexpected area: %+v", a.TaskArea)
		}
		if st := goalStat(t, a.bucket.path); a.stamp != taskStamp(&st) {
			t.Fatalf("wrong directory identity: %s", a.Folder)
		}
		delete(expected, a.Folder)
	}
	if len(expected) != 0 || goalStat(t, f.p(files[0])).Ctim != first.Ctim {
		t.Fatal("missing or modified files", expected)
	}
}

func TestTaskOriginsRejectProtectedAndAmbiguousTrees(t *testing.T) {
	f, g := goalSetup(t)
	for _, parent := range []string{
		".hidden", "OneDrive - Example", "iCloud", "Google Drive", "library", "App.app", "Photos.photoslibrary",
		"chat", "sessions", "History", "auth", "account", "private", "credentials", "Secrets", "cache",
		"客户合同", "云盘", "Personal", "profile", "Antigravity", "src", "node_modules", "vendor", "configuration",
		"indexedDB", "LocalStorage", "Sample.app.previous", "Plugin.appex", "host.xpc", "test.xcarchive", "~",
	} {
		f.file("Documents/"+parent+"/job/test.blend", 8192)
	}
	for _, file := range []string{
		"Documents/Studio/NoMarker/renders/out.mp4",
		"Documents/Studio/Missing/work/task/one.png",
		"Documents/Studio/Protected/project.json",
		"Documents/Studio/Protected/exports/photo.jpg",
		"Documents/Studio/Repo/.git/config",
		"Documents/Studio/Repo/clip.blend",
		"Documents/Studio/Renamed/clip.blend",
		"Documents/Studio/Deep/Inside/too-deep.blend",
		"WorkBuddy/Work/outputs/preview.mp4",
		"Documents/Studio/Blocked/blend.psd",
		"Documents/Studio/Partial/work/shot/0001.png",
		"Documents/Studio/Partial/outputs/final.mov",
		"Documents/Studio/Partial/work/shot/secret.mp4",
		"Documents/Studio/Partial/work/shot/chat-history/recording.mp4",
		"Documents/Studio/Partial/work/shot/src/source.mp4",
		"Documents/Studio/Partial/work/shot/mine.txt",
		"Documents/Studio/Partial/work/shot/run.py",
		"Documents/Studio/Partial/work/shot/config/auth.png",
		"Documents/Studio/Partial/work/shot/render.json",
		"Documents/Studio/Partial/work/shot/credentials.env",
		"Documents/Studio/Partial/work/shot/.hidden/evidence.mov",
		"Documents/Studio/Partial/work/shot/nested/work/task/preview.mov",
		"Documents/Studio/Partial/work/shot/nested/outputs/final.mov",
		"Documents/Studio/Partial/work/shot/pkg.app/photo.png",
		"Documents/Studio/Partial/work/shot/recordings/0001.png",
	} {
		f.file(file, 16384)
	}
	if err := os.Chmod(f.p("Documents/Studio/Blocked"), 0777); err != nil {
		t.Fatal(err)
	}
	f.env.Config.Protect = []string{f.p("Documents/Studio/Protected/exports/photo.jpg")}
	shot := f.p("Documents/Studio/Partial/work/shot")
	alias := f.file("other/alias/alias.blend", 8192)
	if err := os.Symlink(filepath.Dir(alias), filepath.Join(shot, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(alias, filepath.Join(shot, "hard.blend")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Dir(alias), f.p("Documents/Studio/Alias")); err != nil {
		t.Fatal(err)
	}
	w := newOriginWalk(t, g)
	w.reserved[goalStat(t, f.p("Documents/Studio/Renamed")).Ino] = true
	w.reserved[goalStat(t, filepath.Join(shot, "recordings/0001.png")).Ino] = true
	w.discoverWorkOrigins()
	for _, a := range w.areas {
		if a.Folder != "Studio/Partial/work/shot" || a.Files != 1 {
			t.Fatalf("unexpected content or scope: %+v", a.TaskArea)
		}
		b, err := json.Marshal(a.TaskArea)
		if err != nil || strings.Contains(string(b), f.home) || strings.Contains(string(b), ".png") {
			t.Fatal("leaked path")
		}
	}
	if len(w.areas) != 1 {
		t.Fatal("missing visible area")
	}
}

func TestTaskOriginsRespectPriorWalkAndLimits(t *testing.T) {
	f, g := goalSetup(t)
	f.file("Documents/Studio/work/shot/preview.mp4", 8192)
	f.file("Documents/Studio/outputs/final.mp4", 8192)
	f.file("Documents/Studio/scene.blend", 8192)
	f.file("Documents/Codex/nonstandard/path.blend", 8192)
	f.file("Documents/ChatGPT/Other/path.blend", 8192)
	w := newOriginWalk(t, g)
	w.g.visitLocalProjects(w.project)
	if len(w.areas) != 1 {
		t.Fatal("fixture was not scanned")
	}
	old := w.areas[0].TaskArea
	w.discoverWorkOrigins()
	if len(w.areas) != 1 || !reflect.DeepEqual(old, w.areas[0].TaskArea) {
		t.Fatal("supplement duplicated or changed existing task", len(w.areas))
	}
	w = newOriginWalk(t, g)
	w.out.Visited = 1999999
	w.discoverWorkOrigins()
	if !w.out.OriginLimited || w.out.Limited || len(w.areas) != 0 {
		t.Fatal("optional pass consumed primary budget", w.out)
	}
	w = newOriginWalk(t, g)
	ctx, cancel := context.WithDeadline(context.Background(), time.Unix(1, 0))
	defer cancel()
	w.ctx = ctx
	w.discoverWorkOrigins()
	if w.ctx.Err() == nil || len(w.areas) != 0 {
		t.Fatal("ignored cancellation")
	}
}

func TestTaskOriginsHonorPausesAndLiveGuard(t *testing.T) {
	f, g := goalSetup(t)
	f.file("Documents/Gemini/Scene/workflow.json", 8192)
	p := f.file("Documents/Gemini/Scene/export/preview.mp4", 32768)
	g.pauses = goalPauses{}
	g.pauseCopy(&goalFile{stat: goalStat(t, p)})
	w := newOriginWalk(t, g)
	w.discoverWorkOrigins()
	if len(w.areas) != 1 {
		t.Fatal("expected one workspace")
	}
	a := w.areas[0]
	w.associate(a, nil, nil)
	if !a.Paused || a.State != "busy" || a.ReviewFirst || a.Delivery != 0 || a.Trials <= 0 {
		t.Fatalf("missing pause or wrong media role: %+v", a.TaskArea)
	}
	w = newOriginWalk(t, g)
	w.out.Visited = 9999
	w.guard = func() error { return context.Canceled }
	w.discoverWorkOrigins()
	if w.err != context.Canceled || len(w.areas) != 0 || w.out.Visited != 10000 {
		t.Fatal("ignored a guard failure")
	}
}
