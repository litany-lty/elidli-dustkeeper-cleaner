package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const film = jubaopenWork + "/project/runs/one/work/film"
const frameDir = film + "/build/frames"
const clip = film + "/out/成片.mp4"

func (f *fixture) frames(dir string) {
	f.t.Helper()
	for i := 0; i < 12; i++ {
		f.file(fmt.Sprintf("%s/f_%05d.png", dir, i), 4096)
	}
}

func (f *fixture) ticket() string {
	f.t.Helper()
	item := f.disk()[f.p(frameDir)]
	if item.Frames == nil || len(item.Frames.Videos) != 1 || item.Frames.Videos[0].Ticket == "" {
		f.t.Fatal(item)
	}
	return item.Frames.Videos[0].Ticket
}

func TestSmallFramesVisibleOnlyInsideRenderProjects(t *testing.T) {
	f := idleFixture(t)
	work := codexWork + "/2026-12-15-codex/abc/work"
	dong := animationWork + "/benchmark/final/_assembled/frames"
	for _, dir := range []string{frameDir, dong, work + "/scene/frames_v4_1024", work + "/source/frames",
		work + "/outputs/frames", film + "/node_modules/render/frames", film + "/.git/frames",
		film + "/protected/frames", film + "/assets/frames", jubaopenWork + "/x/runs/1/outputs/movie/frames",
		"Documents/personal/frames", "Library/Application Support/other/runs/work/movie/frames"} {
		f.frames(dir)
	}
	f.file(clip, 1024)
	f.file(animationWork+"/benchmark/final/delivery.mp4", 1024)
	f.env.Config.Protect = []string{film + "/protected/frames/f_00002.png"}
	if err := os.Symlink(f.p(frameDir), f.p(film+"/frames_v2")); err != nil {
		t.Fatal(err)
	}
	items := f.disk()
	if len(items) != 3 || exists(f.env.DataDir) {
		t.Fatal("unexpected scope or state writes", items)
	}
	for _, dir := range []string{frameDir, dong, work + "/scene/frames_v4_1024"} {
		item := items[f.p(dir)]
		s := item.Frames
		if s == nil || s.Count != 12 || item.Actionable || !item.Exact || item.Group != "sequence" || item.Bytes != measure(f.p(dir), time.Time{}, nil).Bytes {
			t.Fatal(dir, item)
		}
		if len(s.Samples) != 3 || filepath.Base(s.Samples[1]) != "f_00006.png" {
			t.Fatal(s.Samples)
		}
		if dir != frameDir && dir != dong {
			continue
		}
		if len(s.Videos) != 1 || s.Videos[0].Ticket == "" {
			t.Fatal(s)
		}
		for _, id := range []string{item.ID, s.Videos[0].Ticket} {
			r, err := Release(f.env, []string{id})
			if err != nil || r.DeletedCount != 0 || len(r.Skipped) != 1 {
				t.Fatal(r, err)
			}
		}
	}
	if exists(f.env.DataDir) {
		t.Fatal("review IDs reached release")
	}
}

func TestFrameReviewOnly(t *testing.T) {
	for _, scenario := range []string{"mixed", "gap", "protectedVideo", "absent", "recent", "hardlink", "symlink", "nested"} {
		t.Run(scenario, func(t *testing.T) {
			f := idleFixture(t)
			f.frames(frameDir)
			if scenario != "absent" {
				f.file(clip, 1024)
			}
			switch scenario {
			case "mixed":
				f.file(frameDir+"/source.blend", 4096)
			case "gap":
				f.file(frameDir+"/f_00042.png", 4096)
			case "protectedVideo":
				f.env.Config.Protect = []string{clip}
			case "recent":
				f.env.Now = time.Now
			case "nested":
				f.file(frameDir+"/assets/x.png", 1024)
			case "hardlink":
				if err := os.Link(f.p(clip), f.p(frameDir+"/f_00012.png")); err != nil {
					t.Fatal(err)
				}
			case "symlink":
				if err := os.Symlink(f.p(clip), f.p(frameDir+"/f_00012.png")); err != nil {
					t.Fatal(err)
				}
			}
			item := f.disk()[f.p(frameDir)]
			if item.Frames == nil || item.Actionable || item.Reason == "" {
				t.Fatal(item)
			}
			for _, v := range item.Frames.Videos {
				if v.Ticket != "" {
					t.Fatal(v)
				}
			}
		})
	}
}

type framesInUse struct{ fakeSys }

func (framesInUse) Open(string, bool) (bool, bool) { return true, true }

func TestFrameSelectionExpiresAndRevalidates(t *testing.T) {
	for _, scenario := range []string{"expired", "changed", "rewritten", "video", "protected", "open", "another", "tracked", "link"} {
		t.Run(scenario, func(t *testing.T) {
			f := idleFixture(t)
			f.frames(frameDir)
			f.file(clip, 1024)
			id := f.ticket()
			dir := f.p(frameDir)
			switch scenario {
			case "expired":
				now := f.env.Now().Add(16 * time.Minute)
				f.env.Now = func() time.Time { return now }
			case "changed":
				f.file(frameDir+"/keep.txt", 42)
			case "rewritten":
				f.file(frameDir+"/f_00002.png", 8192)
			case "video":
				f.file(clip, 2048)
			case "protected":
				f.env.Config.Protect = []string{frameDir + "/f_00001.png"}
			case "open":
				f.env.Sys = framesInUse{}
			case "another":
				dir = f.p(film)
			case "tracked":
				f.file(film+"/.git/HEAD", 48)
			case "link":
				if err := os.Rename(dir, dir+"-moved"); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(dir+"-moved", dir); err != nil {
					t.Fatal(err)
				}
			}
			res, err := StageFrames(f.env, dir, id)
			if err == nil && (len(res.Eaten) > 0 || len(res.Skipped) == 0) || !exists(f.p(frameDir)) {
				t.Fatal(res, err)
			}
		})
	}
}

func TestStagedFramesRequireManualDigestAndIntactVideo(t *testing.T) {
	for _, scenario := range []string{"restore", "manual", "changed", "protected", "writer"} {
		t.Run(scenario, func(t *testing.T) {
			f := idleFixture(t)
			f.frames(frameDir)
			f.file(clip, 1024)
			dir := f.p(frameDir)
			ticket := f.ticket()
			if r, err := Feed(f.env, []string{dir}); err != nil || len(r.Eaten) > 0 {
				t.Fatal(r, err)
			}
			res, err := StageFrames(f.env, dir, ticket)
			if err != nil || len(res.Eaten) != 1 || exists(dir) {
				t.Fatal(res, err)
			}
			e := res.Eaten[0]
			if !e.DigestPaused || e.Kind != kindFrames || !strings.Contains(e.Note, "成片.mp4") {
				t.Fatal(e)
			}
			if _, err := StageFrames(f.env, dir, ticket); err == nil {
				t.Fatal("ticket replayed")
			}
			later := f.env.Now().Add(31 * 24 * time.Hour)
			f.env.Now = func() time.Time { return later }
			d, err := Digest(f.env, nil)
			if err != nil || len(d.Digested) != 0 || !exists(e.Bites[0].Stored) {
				t.Fatal(d, err)
			}
			switch scenario {
			case "restore":
				if _, skips, err := Spit(f.env, e.ID); err != nil || len(skips) > 0 || !exists(dir) {
					t.Fatal(skips, err)
				}
				if v := f.disk()[dir].Frames.Videos[0]; v.Ticket != "" {
					t.Fatal("restored frames offered again")
				}
				return
			case "changed":
				f.file(clip, 2048)
			case "protected":
				f.env.Config.Protect = []string{film}
			case "writer":
				f.env.Sys = framesInUse{}
			}
			d, err = Digest(f.env, []string{e.ID})
			if err != nil || !exists(f.p(clip)) {
				t.Fatal(err, d)
			}
			if scenario == "manual" {
				if len(d.Digested) != 1 || exists(e.Bites[0].Stored) {
					t.Fatal(d)
				}
			} else if len(d.Errors) == 0 || !exists(e.Bites[0].Stored) {
				t.Fatal(d)
			}
		})
	}
}
