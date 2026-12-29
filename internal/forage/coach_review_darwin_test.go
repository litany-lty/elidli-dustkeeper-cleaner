package forage

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func runReview(t *testing.T, f *fixture) *CoachReview {
	t.Helper()
	r, err := InspectCoachReview(context.Background(), f.env, 8*time.Second)
	if err != nil || r == nil || !r.ReadOnly || !r.ActivityKnown || r.Finished < r.Started {
		t.Fatalf("read-only review: %v %v", r, err)
	}
	data, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{f.home, "digest", `"id"`, "ticket", "remove", "stomach", "proof_key", "eligible", "payload"} {
		if strings.Contains(string(data), bad) {
			t.Fatal("leaked path or action", bad)
		}
	}
	for _, row := range r.Groups {
		if row.Files < 1 || row.Numbered < 0 || row.Numbered > row.Files || row.Days < 0 || row.Unchanged < row.Days || row.Private <= 0 || len(row.Pairs) > 3 || len(row.Pairs) < 1 {
			t.Fatal(row)
		}
		for _, item := range row.Pairs {
			if !strings.HasPrefix(item.File, row.Folder+"/") || (item.Peer != "") != (row.Kind == "copies") || item.Peer == item.File || item.Bytes <= 0 || item.Bytes > row.Private {
				t.Fatal(item)
			}
		}
	}
	return r
}

func TestCoachReviewDiverseAndExact(t *testing.T) {
	f, _ := goalSetup(t)
	dir := "Developer/Sunrise/previews/"
	const n = 121
	original := f.file(dir+"stage.png", 512<<10)
	prior := goalStat(t, original)
	for i := 1; i < n; i++ {
		f.file(dir+fmt.Sprintf("pose-%d-test.png", i), 512<<10)
	}
	// The first/middle/last samples match. A one-byte difference elsewhere must survive.
	near := f.file(dir+"other.png", 512<<10)
	fd, err := os.OpenFile(near, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fd.WriteAt([]byte{'!'}, 70000); err != nil {
		t.Fatal(err)
	}
	if err := fd.Close(); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 10; i++ {
		f.file(fmt.Sprintf("Documents/Studio/frames/run%04d.png", i), 1<<20, byte(i+1))
	}
	for i := 0; i < 3; i++ {
		f.file(fmt.Sprintf("Projects/Camping/build/night%d.apk", i), 4<<20, byte(i+1))
	}
	for i := 0; i < 7; i++ {
		f.file(fmt.Sprintf("Documents/Studio/frames/other%04d.jpg", i), 2<<20, byte(i+1))
	}
	for i := 0; i < 32; i++ {
		base := fmt.Sprintf("%s/scene-%d/", coachTestTask, i)
		f.file(base+"a.jpg", 256<<10, byte(i+2))
		f.file(base+"b.jpg", 256<<10, byte(i+2))
	}
	r := runReview(t, f)
	if len(r.Groups) != 35 || r.Groups[0].Kind != "copies" || r.Groups[1].Kind != "package" || r.Groups[2].Kind != "series" {
		t.Fatalf("lost variety, got %v", r.Groups)
	}
	b := r.Groups[0]
	if b.Files != n-1 || b.Private != (n-1)*prior.Blocks*512 || r.Compared < n+1 || len(b.Pairs) != 3 || r.Groups[1].Files != 3 || r.Groups[2].Files != 10 || r.Groups[2].Numbered != 10 {
		t.Fatalf("false matches: %v / %d", b, r.Compared)
	}
	for _, ex := range b.Pairs {
		if strings.HasSuffix(ex.File, "other.png") || strings.HasSuffix(ex.Peer, "other.png") {
			t.Fatal("near match reported")
		}
	}
	if now := goalStat(t, original); now.Ino != prior.Ino || now.Ctim != prior.Ctim || now.Mtim != prior.Mtim {
		t.Fatal("changed original")
	}
	t.Logf("One folder, %d equal files and a near match, %d extra files grouped in one row, %d examples", n, b.Files, len(b.Pairs))
}

func TestCoachReviewSafeLocations(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Config.Protect = []string{"Documents/Studio/build/café", "~/.workbuddy", "Documents/Refuse"}
	forbidden := []string{"Documents/Studio/build/cafe\u0301", "Documents/Refuse/build", "Documents/Studio/backup/build", "Documents/CloudStorage/build",
		"Documents/Studio/build/final", "Documents/Studio/build/Keys", "Documents/Studio/build/auth", "Documents/Studio/build/public", "Documents/Studio/build/Keychains", "Documents/Studio/build/Applications", "Documents/Studio/build/Profiles", "Documents/Studio/build/logs", "Documents/Studio/build/outputs", "Documents/Studio/build/交付",
		"Documents/Studio/build/private", "Documents/Studio/build/密钥", "Documents/Studio/build/.git", "Documents/Studio/build/vendor", "Documents/Studio/build/archive.app",
		".minimax/bunny/accounts", ".minimax/bunny/spaces/credentials", coachTestTask + "/chat", ".codex/sessions", ".workbuddy/workspace/Temp", "Library/Caches/OtherEditor", ".ssh"}
	for _, dir := range forbidden {
		f.file(dir+"/test.png", 1<<20)
	}
	good := ".minimax/bunny/spaces/Island/"
	f.file(good+"a.png", 1<<20)
	f.file(good+"b.png", 1<<20)
	link := f.file(good+"c.png", 1<<20)
	if err := os.Link(link, f.p(good+"d.png")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.p("Documents/Refuse"), f.p(good+"stack")); err != nil {
		t.Fatal(err)
	}
	r := runReview(t, f)
	if r.Compared != 2 || len(r.Groups) != 1 || r.Groups[0].Files != 1 || r.Groups[0].Folder+"/" != good {
		t.Fatalf("unsafe location: %d %v", r.Compared, r.Groups)
	}
}

func TestCoachReviewRecheck(t *testing.T) {
	for _, mode := range []string{"cancel", "occupied", "changed", "newProtection", "replaced", "freshAccess"} {
		t.Run(mode, func(t *testing.T) {
			f, _ := goalSetup(t)
			dir := "Documents/Editor/build/"
			a := f.file(dir+"a.png", 1<<20)
			b := f.file(dir+"b.png", 1<<20)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if mode == "newProtection" {
				f.env.fromDisk = true
			}
			if mode == "occupied" {
				f.env.Sys = usageBusy{path: a}
			}
			seen := false
			f.env.InspectionProgress = func(stage string, done, total int) {
				if stage != "volumeFinish" || seen {
					return
				}
				seen = true
				switch mode {
				case "cancel":
					cancel()
				case "changed":
					f.file(dir+"a.png", 1<<20, 'Z')
				case "newProtection":
					if err := os.MkdirAll(f.env.DataDir, 0700); err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(f.env.configPath(), []byte("{}"), 0600); err != nil {
						t.Fatal(err)
					}
				case "replaced":
					if err := os.Rename(a, b); err != nil {
						t.Fatal(err)
					}
				case "freshAccess":
					if err := os.Chmod(a, 0666); err != nil {
						t.Fatal(err)
					}
				}
			}
			r, err := InspectCoachReview(ctx, f.env, 3*time.Second)
			if !seen || (r != nil && len(r.Groups) > 0) || ((mode == "cancel" || mode == "newProtection") && err == nil) {
				t.Fatalf("ignored revocation %v %+v", err, r)
			}
		})
	}
}

func TestCoachReviewPickedRootOnly(t *testing.T) {
	f, _ := goalSetup(t)
	dir := "StudioLocal/Wildflower"
	for _, base := range []string{dir, "Documents/Lab/frames", "StudioLocal/Neighbor", "StudioLocal/refused", "StudioLocal/keys", "Documents/作品/草稿/层次"} {
		f.file(base+"/a.jpg", 512<<10)
		f.file(base+"/b.jpg", 512<<10)
	}
	f.env.Config.Protect = []string{"StudioLocal/refused"}
	if err := os.Symlink(f.p(dir), f.p("StudioLocal/alias")); err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	for _, root := range []string{dir, "Documents/作品/草稿/层次"} {
		r, err := InspectCoachFolder(ctx, f.env, 5*time.Second, root)
		if err != nil || len(r.Groups) != 1 || r.Groups[0].Folder != root || r.Groups[0].Files != 1 || r.Compared != 2 {
			t.Fatalf("chosen folder %s: %+v, %v", root, r, err)
		}
	}
	for _, root := range []string{"", ".", "/", "Documents", "StudioLocal/../Documents", "../", "StudioLocal//Wildflower", "StudioLocal/alias", "StudioLocal/keys", "StudioLocal/refused", f.p(dir), "Library", "Documents/NoSuchFolder"} {
		if r, err := InspectCoachFolder(ctx, f.env, time.Second, root); err == nil || r != nil {
			t.Fatalf("broad or protected %q", root)
		}
	}
	if _, err := InspectCoachReview(ctx, f.env, 151*time.Second); err == nil {
		t.Fatal("unbounded scan")
	}
}

func TestCoachReviewNoDoubleCharge(t *testing.T) {
	f, _ := goalSetup(t)
	for i := 0; i < 18; i++ {
		f.file(fmt.Sprintf("WorkBuddy/Game/renders/k%03d.png", i), 1<<20, byte(i%9+1))
	}
	r := runReview(t, f)
	if len(r.Groups) != 1 || r.Groups[0].Kind != "copies" || r.Groups[0].Files != 9 || r.Groups[0].Numbered != 9 || r.Groups[0].Private != 9<<20 {
		t.Fatalf("overcounted sequence %v", r)
	}
}

func TestCoachReviewCustomRootsAndMedia(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Config.ProjectRoots = []string{"~/MovieLab", "MovieLab/Sound", "NotAllowed", "OneDrive Studio", "Linked", "Library", "."}
	f.env.Config.Protect = []string{"NotAllowed"}
	for _, root := range []string{"MovieLab", "NotAllowed", "OneDrive Studio", "Neighbor", "Library", "src", "go/src"} {
		f.file(root+"/Sound/previews/first.flac", 512<<10)
		f.file(root+"/Sound/previews/next.flac", 512<<10)
	}
	if err := os.Symlink(f.p("Neighbor"), f.p("Linked")); err != nil {
		t.Fatal(err)
	}
	for i, ext := range []string{".dmg", ".ipa", ".msi"} {
		f.file("work/App/build/test"+ext, 4<<20, byte(i+2))
	}
	for i := 0; i < 9; i++ {
		f.file(fmt.Sprintf("cursor_work/Lab/previews/test%04d.exr", i), 1<<20, byte(i+3))
	}
	f.file("Projects/Sky/previews/a0001.png", 512<<10, 8)
	f.file("Projects/Sky/previews/z.png", 512<<10, 8)
	r := runReview(t, f)
	if len(r.Groups) != 4 {
		t.Fatal("unexpected coverage", r.Groups)
	}
	for _, row := range r.Groups {
		switch row.Folder {
		case "work/App/build":
			if row.Kind != "package" || row.Files != 3 {
				t.Fatal(row)
			}
		case "cursor_work/Lab/previews":
			if row.Kind != "series" || row.Numbered != 9 {
				t.Fatal(row)
			}
		case "MovieLab/Sound/previews":
			if row.Kind != "copies" || row.Files != 1 {
				t.Fatal(row)
			}
		case "Projects/Sky/previews":
			if row.Kind != "copies" || row.Numbered != 1 {
				t.Fatal("missing peer sequence warning", row)
			}
		default:
			t.Fatal("crossed project boundary", row)
		}
	}
}
func TestCoachBulkLimit(t *testing.T) {
	f, _ := goalSetup(t)
	for i := 0; i < 10; i++ {
		f.file(fmt.Sprintf("Developer/Lab/work%d.png", i), 1024)
	}
	deadline := time.Now().Add(5 * time.Second)
	w, _ := newCoachWalk(context.Background(), f.env, deadline)
	if w == nil {
		t.Fatal("no walk")
	}
	st, err := w.verify("Developer/Lab", 0)
	if err != nil {
		t.Fatal(err)
	}
	w.visited = coachVisitLimit - 1
	q := &coachQueue{base: "Developer", project: true}
	defer q.close()
	w.read(q, coachDir{rel: "Developer/Lab", ino: st.Ino}, deadline)
	if w.visited != coachVisitLimit || !w.limited {
		t.Fatal(w.visited, w.limited)
	}
}

func TestCoachSelectedProjectKeepsSubfolders(t *testing.T) {
	f, _ := goalSetup(t)
	const project = "StudioLocal/Glacier"
	for j, dir := range []string{"/trialA", "/trialB"} {
		for i := 0; i < 9; i++ {
			f.file(fmt.Sprintf("%s%s/result%04d.exr", project, dir, i), 1<<20, byte(i+1+10*j))
		}
		f.file(project+dir+"/demo.dmg", 5<<20, byte(j+41))
		f.file(project+dir+"/solo.jpg", 512<<10, byte(42+j))
	}
	r, err := InspectCoachFolder(context.Background(), f.env, 8*time.Second, project)
	if err != nil || r == nil || len(r.Groups) != 2 {
		t.Fatal(err, r)
	}
	for i, g := range r.Groups {
		if g.Kind != "series" || g.Files != 9 || g.Numbered != 9 || g.Folder != project+[]string{"/trialA", "/trialB"}[i] || g.Private != 9<<20 {
			t.Fatal("lost per-folder evidence or combined single packages", g)
		}
	}
}

func TestCoachReviewSharedReferenceIsNumbered(t *testing.T) {
	f, _ := goalSetup(t)
	ref := f.file("Developer/Sketch/previews/movie0012.png", 512<<10, 23)
	if err := unix.Clonefile(ref, f.p("other.png"), 0); err != nil {
		t.Skip("clonefile unavailable", err)
	}
	f.file("Developer/Sketch/previews/extra.png", 512<<10, 23)
	r := runReview(t, f)
	if len(r.Groups) != 1 || r.Groups[0].Files != 1 || r.Groups[0].Numbered != 1 || r.Groups[0].Private != 512<<10 {
		t.Fatal("shared frame lost its sequence protection", r.Groups)
	}
}
