package forage

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image"
	"image/jpeg"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const renderCut = goalProject + "work/waves/"
const renderReel = renderCut + "rushes/sea/"

func testWrite(t *testing.T, p string, b []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, b, 0644); err != nil {
		t.Fatal(err)
	}
}
func testCaptureJPEG(t *testing.T, w, h int) []byte {
	var b bytes.Buffer
	im := image.NewGray(image.Rect(0, 0, w, h))
	for j := range im.Pix {
		im.Pix[j] = byte(37*j + (j * j >> 8))
	}
	if err := jpeg.Encode(&b, im, &jpeg.Options{Quality: 100}); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}
func renderExample(t *testing.T, scaled bool) *fixture {
	t.Helper()
	f, _ := goalSetup(t)
	w, h := 800, 450
	if scaled {
		w, h = 960, 540
	}
	jpg := testCaptureJPEG(t, w, h)
	if len(jpg) < 256<<10 {
		t.Fatal("fixture too small")
	}
	var frames []map[string]int
	var csv strings.Builder
	for k := 0; k < 12; k++ {
		testWrite(t, f.p(fmt.Sprintf("%s%04d.jpg", renderReel, k)), jpg)
		frames = append(frames, map[string]int{"frame": k})
		fmt.Fprintf(&csv, "%d,sea,%d,0,0,1\n", k, k%6)
	}
	data, _ := json.Marshal(map[string]any{"clip": "sea", "sha256": strings.Repeat("ab", 32), "fps": 30, "frames": frames, "size": []int{800, 450}})
	testWrite(t, f.p(renderReel+"log.json"), data)
	testWrite(t, f.p(renderCut+"cut.py"), []byte("frame.shape; cv2.resize(frame, size); f'{k:04d}.jpg'"))
	testWrite(t, f.p(renderCut+"cadence.csv"), []byte(csv.String()))
	f.file(renderCut+"master.mp4", 10)
	return f
}
func testGroups(t *testing.T, f *fixture, want int) []RenderGroup {
	t.Helper()
	v, err := ReviewWorkspace(f.env, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if got := len(v.Renders.Groups); got != want {
		t.Fatalf("want %d groups, got %d: %+v, usage=%+v", want, got, v.Renders, v.Usage)
	}
	return v.Renders.Groups
}
func TestRenderReviewScope(t *testing.T) {
	for _, scaled := range []bool{false, true} {
		f := renderExample(t, scaled)
		a := testGroups(t, f, 1)[0]
		if a.Outside != 6 || a.Count != 12 || a.Total != 12 || a.OutsideBytes*2 != a.Bytes || a.AllID == a.OutsideID || a.Width != 800 || (a.CaptureWidth != 800) != scaled {
			t.Fatal(a)
		}
		plan, err := MeasureGoalUsage(f.env, time.Minute)
		raw, _ := json.Marshal(plan)
		if err != nil || bytes.Contains(raw, []byte("R1.")) {
			t.Fatal("occupancy leaked a selector")
		}
		if _, err = os.Stat(f.env.DataDir); !os.IsNotExist(err) {
			t.Fatal("preview wrote to disk")
		}
		v, err := TrimRenders(context.Background(), f.env, []string{a.OutsideID}, 1<<60, time.Minute)
		if err != nil || v.Files != 6 || v.Completed != 1 || v.Remaining != 0 || v.Deleted != a.OutsideBytes || v.After == nil {
			t.Fatalf("receipt %+v %v", v, err)
		}
		for n := 0; n < 12; n++ {
			_, err := os.Lstat(f.p(fmt.Sprintf("%s%04d.jpg", renderReel, n)))
			if (err == nil) != (n < 6) {
				t.Fatalf("wrong frame %d", n)
			}
		}
		for _, path := range []string{renderReel + "log.json", renderCut + "cut.py", renderCut + "master.mp4", renderCut + "cadence.csv"} {
			if _, err := os.Stat(f.p(path)); err != nil {
				t.Fatal(err)
			}
		}
		v, err = TrimRenders(context.Background(), f.env, []string{a.AllID}, 1<<60, time.Minute)
		if err != nil || v.Files != 0 || v.Remaining != 1 {
			t.Fatalf("stale selector %+v %v", v, err)
		}
	}
}

func TestRenderRefusesAmbiguousShots(t *testing.T) {
	for _, why := range []string{"broken timing", "corrupt", "extra", "wrong resolution", "rescale recipe missing", "user protected", "link", "hardlink", "repo", "busy", "new work", "locked edit", "reserved path", "4K"} {
		t.Run(why, func(t *testing.T) {
			f := renderExample(t, why == "rescale recipe missing")
			image := f.p(renderReel + "0005.jpg")
			switch why {
			case "broken timing":
				testWrite(t, f.p(renderCut+"cadence.csv"), []byte("0,sea,1,0,0,0\n1,sea,2,0,0,0"))
			case "corrupt":
				testWrite(t, image, []byte("not JPEG"))
			case "extra":
				f.file(renderReel+"notes.txt", 10)
			case "wrong resolution":
				testWrite(t, image, testCaptureJPEG(t, 920, 520))
			case "rescale recipe missing":
				testWrite(t, f.p(renderCut+"cut.py"), []byte("test.jpg"))
			case "user protected":
				f.env.Config.Protect = []string{renderReel + "0001.jpg"}
			case "link", "hardlink":
				alt := f.file("retained.jpg", 512<<10)
				if err := os.Remove(image); err != nil {
					t.Fatal(err)
				}
				link := os.Symlink
				if why == "hardlink" {
					link = os.Link
				}
				if err := link(alt, image); err != nil {
					t.Fatal(err)
				}
			case "repo":
				f.file(renderCut+".git/config", 1)
			case "busy":
				f.env.Sys = renderBusy{fakeSys: f.sys, held: f.p(renderReel + "0002.jpg")}
			case "new work":
				f.env.Now = time.Now
			case "locked edit":
				f.file(renderCut+"film.fcpbundle/db", 1)
			case "reserved path", "4K":
				name := "outputs"
				if why == "4K" {
					name = "native-4K"
				}
				if err := os.Rename(f.p(renderCut), filepath.Join(f.p(goalProject+"work"), name)); err != nil {
					t.Fatal(err)
				}
			}
			testGroups(t, f, 0)
		})
	}
}

type renderBusy struct {
	fakeSys
	held string
}

func (s renderBusy) Open(path string, dir bool) (bool, bool) { return path == s.held, true }
func TestRenderApprovalAndStop(t *testing.T) {
	for _, why := range []string{"all", "both", "stale", "replaced", "cancel", "returned", "goal", "written", "locked", "user changed", "shared"} {
		t.Run(why, func(t *testing.T) {
			f := renderExample(t, false)
			img := f.p(renderReel + "0008.jpg")
			if why == "shared" {
				if err := unix.Clonefile(img, f.p("retained.jpg"), 0); err != nil {
					t.Fatal(err)
				}
			}
			g := testGroups(t, f, 1)[0]
			ids := []string{g.AllID}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			calls := 0
			meter := func(string) (int64, error) {
				calls++
				if why == "goal" && calls >= 7 {
					return 111, nil
				}
				if calls == 3 && why == "returned" {
					f.env.Sys = renderBusy{fakeSys: f.sys, held: filepath.Clean(f.p(renderCut))}
				}
				return 10, nil
			}
			switch why {
			case "both":
				ids = append(ids, g.OutsideID)
			case "stale":
				now := f.env.Now()
				f.env.Now = func() time.Time { return now.Add(renderLifetime) }
			case "cancel":
				cancel()
			case "replaced":
				if err := os.Rename(img, f.p("saved.jpg")); err != nil {
					t.Fatal(err)
				}
				testWrite(t, img, testCaptureJPEG(t, 800, 450))
			case "written":
				testWrite(t, f.p(renderCut+"cut.py"), []byte("timeline changed"))
			case "user changed":
				f.env.Config.Protect = []string{renderReel}
			case "locked":
				h, err := os.Open(img)
				if err != nil {
					t.Fatal(err)
				}
				defer h.Close()
				if unix.Flock(int(h.Fd()), unix.LOCK_EX|unix.LOCK_NB) != nil {
					t.Fatal("test lock")
				}
			}
			if why == "returned" {
				f.env.Sys = &renderResume{fakeSys: f.sys, root: filepath.Clean(f.p(renderCut)), calls: &calls}
			}
			r, err := trimRenders(ctx, f.env, ids, 100, time.Minute, meter)
			if why == "stale" {
				if err == nil {
					t.Fatal("expired ID accepted")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			switch why {
			case "all":
				if r.Files != 12 || r.Remaining != 0 || r.Deleted != g.Bytes {
					t.Fatalf("%+v", r)
				}
			case "shared":
				if r.Files != 11 || g.Count != 11 {
					t.Fatal(r)
				}
				if _, err := os.Stat(img); err != nil {
					t.Fatal("shared copy touched")
				}
			case "goal":
				if r.Files < 1 || r.Files >= 12 || r.Remaining == 0 {
					t.Fatal(r)
				}
			default:
				if r.Files != 0 || r.Remaining != len(ids) {
					t.Fatalf("%s: %+v", why, r)
				}
			}
		})
	}
}

type renderResume struct {
	fakeSys
	root  string
	calls *int
}

func (s *renderResume) Open(p string, dir bool) (bool, bool) {
	return p == s.root && *s.calls >= 3, true
}

func TestRenderDescriptorProbe(t *testing.T) {
	f := renderExample(t, false)
	f.env.Sys = realSystem{}
	v, err := ReviewWorkspace(f.env, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if !v.Usage.ActivityKnown {
		t.Skip("No local activity probe")
	}
	if len(v.Renders.Groups) != 1 {
		t.Fatal("no verified clip")
	}
	g := v.Renders.Groups[0]
	r, err := TrimRenders(context.Background(), f.env, []string{g.AllID}, 1<<60, time.Minute)
	if err != nil || r.Files != 12 {
		t.Fatalf("native probe %+v %v", r, err)
	}
}
