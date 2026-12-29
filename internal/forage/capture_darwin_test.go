package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const captureTask = goalProject + "work/material/"
const captureHTML = "<html><body>synthetic build</body></html>"

func captureStateList(n int) []map[string]float64 {
	v := make([]map[string]float64, n)
	for k := range v {
		v[k] = map[string]float64{"x": float64(k) / 5}
	}
	return v
}
func fakeCaptureMeta(movie bool, n int) map[string]any {
	m := map[string]any{"fps": 29.97, "sha": fmt.Sprintf("%x", sha256.Sum256([]byte(captureHTML))), "errors": []string{}}
	if movie {
		m["complete"] = true
		m["sun"] = captureStateList(n)
		m["cloud"] = captureStateList(n / 2)
	} else {
		m["route"] = "do-not-export-this-route"
		m["path"] = "../../never-use-this-path.html"
		m["seed"] = 0
		m["states"] = captureStateList(n)
	}
	return m
}
func captureWriteMeta(t *testing.T, f *fixture, rel string, m map[string]any) {
	t.Helper()
	raw, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	testWrite(t, f.p(rel), raw)
}
func captureWriteFrames(t *testing.T, f *fixture, folder string, n, stride int, jpg []byte) {
	t.Helper()
	for k := 0; k < n; k += stride {
		testWrite(t, f.p(fmt.Sprintf("%s/%04d.jpg", folder, k)), jpg)
	}
}
func captureSample(t *testing.T, root string) *fixture {
	t.Helper()
	f, _ := goalSetup(t)
	jpg := testCaptureJPEG(t, 160, 90)
	captureWriteFrames(t, f, root+"sea", 60, 2, jpg)
	testWrite(t, f.p(root+"sea/all.jpg"), jpg)
	captureWriteMeta(t, f, root+"sea/take.json", fakeCaptureMeta(false, 60))
	testWrite(t, f.p(root+"game/outputs/demo.html"), []byte(captureHTML))
	testWrite(t, f.p(root+"trailer.py"), []byte("shots = [('cloud',0,12)]\n"))
	return f
}
func captureReport(t *testing.T, f *fixture, want int) *WorkspaceReview {
	t.Helper()
	r, err := ReviewWorkspace(f.env, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Captures.Groups) != want {
		t.Fatalf("want %d, got %+v usage=%+v", want, r.Captures, r.Usage)
	}
	for _, g := range r.Captures.Groups {
		if !g.ReadOnly || g.Reason == "" || !filepath.IsLocal(g.Folder) || g.Private > r.Usage.Exclusive {
			t.Fatal(g)
		}
	}
	return r
}

func TestCaptureReadOnlyStrideAndScope(t *testing.T) {
	for _, root := range []string{captureTask, "Documents/ChatGPT/project/work/second/"} {
		f := captureSample(t, root)
		r := captureReport(t, f, 1)
		g := r.Captures.Groups[0]
		if g.Format != "take" || g.Kind != "trial" || g.Count != 30 || g.Step != 2 || g.Total != 30 || g.Status != "complete" || g.Source != "same" || g.VideoHint || g.Linked != 0 || g.Days < 4 {
			t.Fatal(g)
		}
		if r.Captures.Limited || len(r.Renders.Groups) > 0 {
			t.Fatal("unexpected action or limitation")
		}
		raw, _ := json.Marshal(r.Captures)
		for _, forbidden := range []string{"R1.", "all_id", "outside_id", "do-not-export", "never-use", "demo.html", f.home, "0000.jpg"} {
			if bytes.Contains(raw, []byte(forbidden)) {
				t.Fatal("capture response contains private data or selector")
			}
		}
		usage, err := MeasureGoalUsage(f.env, time.Minute)
		data, _ := json.Marshal(usage)
		if err != nil || bytes.Contains(data, []byte("captures")) || usage.Work != r.Usage.Work || usage.Exclusive != r.Usage.Exclusive {
			t.Fatal("occupancy changed")
		}
		// The only mode used by trim has no capture reader or group map.
		idx := renderIndex{ctx: context.Background(), stamp: f.env.Now().Unix()}
		if _, err = inspectUsage(f.env, time.Minute, &idx); err != nil || idx.captures != nil || len(idx.groups) != 0 {
			t.Fatal("capture entered trim")
		}
		if _, ok := idx.selected([]string{g.Folder}); ok {
			t.Fatal("folder became a selector")
		}
		if _, err = os.Stat(f.env.DataDir); !os.IsNotExist(err) {
			t.Fatal("inspection persisted data")
		}
	}
}

func TestCaptureChannelsAndLiteralCuts(t *testing.T) {
	f, _ := goalSetup(t)
	jpg := testCaptureJPEG(t, 800, 450)
	captureWriteFrames(t, f, captureTask+"movie/sun", 24, 1, jpg)
	captureWriteFrames(t, f, captureTask+"movie/cloud", 12, 1, jpg)
	captureWriteMeta(t, f, captureTask+"movie/record.json", fakeCaptureMeta(true, 24))
	testWrite(t, f.p(captureTask+"index.html"), []byte(captureHTML))
	testWrite(t, f.p(captureTask+"cut.py"), []byte("from pathlib import Path\nPath("+fmt.Sprintf("%q", f.p("must-not-run"))+").touch()\nshots=[('sun',1,10),\n  (\"sun\",8,11),]\n"))
	testWrite(t, f.p(captureTask+"trailer.py"), []byte("shots=[('sun',20,21),('cloud',2,4)]\n"))
	f.file(captureTask+"film/export.mp4", 100)
	r := captureReport(t, f, 2)
	var private int64
	for _, g := range r.Captures.Groups {
		if g.Format != "record" || g.Kind != "edit" || !g.VideoHint || g.Source != "same" || g.Status != "complete" || g.Step != 1 || g.Total != g.Count {
			t.Fatal(g)
		}
		if strings.HasSuffix(g.Folder, "sun") && (g.Count != 24 || g.Referenced != 11) || strings.HasSuffix(g.Folder, "cloud") && (g.Count != 12 || g.Referenced != 2) {
			t.Fatal(g)
		}
		private += g.Private
	}
	if private == 0 || private != r.Renders.Held || len(r.Renders.Groups) > 0 {
		t.Fatal("frame occupancy counted twice or promoted")
	}
	if _, err := os.Stat(f.p("must-not-run")); !os.IsNotExist(err) {
		t.Fatal("script executed")
	}
	// Private bytes disappear on clone, the frame itself remains part of
	// the sequence and must never become an independent action.
	img := f.p(captureTask + "movie/sun/0001.jpg")
	size := goalStat(t, img).Blocks * 512
	if err := unix.Clonefile(img, f.p("other.jpg"), 0); err != nil {
		t.Fatal(err)
	}
	after := captureReport(t, f, 2)
	if after.Renders.Held != private-size || after.Captures.Groups[0].Private+after.Captures.Groups[1].Private != after.Renders.Held {
		t.Fatal("shared frame double-counted")
	}
	m := fakeCaptureMeta(true, 24)
	m["complete"] = false
	captureWriteMeta(t, f, captureTask+"movie/record.json", m)
	for _, g := range captureReport(t, f, 2).Captures.Groups {
		if g.Status != "incomplete" {
			t.Fatal(g)
		}
	}
}

func TestCaptureLinksKeepOriginals(t *testing.T) {
	f := captureSample(t, captureTask)
	preview := f.p(goalProject + "outputs/review")
	if err := os.MkdirAll(preview, 0755); err != nil {
		t.Fatal(err)
	}
	for k := 0; k < 25; k++ {
		path := f.p(fmt.Sprintf("%ssea/%04d.jpg", captureTask, 2*(k%24)))
		if k%2 == 0 {
			path, _ = filepath.Rel(preview, path)
		}
		if err := os.Symlink(path, filepath.Join(preview, fmt.Sprintf("still_%03d.jpg", k))); err != nil {
			t.Fatal(err)
		}
	}
	g := captureReport(t, f, 1).Captures.Groups[0]
	if g.Linked != 24 || g.Kind == "trial" || !strings.Contains(g.Reason, "链接") {
		t.Fatal(g)
	}
	if err := os.Symlink(f.p(captureTask+"sea"), filepath.Join(preview, "whole")); err != nil {
		t.Fatal(err)
	}
	if g = captureReport(t, f, 1).Captures.Groups[0]; g.Linked != g.Count {
		t.Fatal(g)
	}
}

func TestCaptureHoldsAndChanges(t *testing.T) {
	for _, why := range []string{"missing", "missing first", "missing edit", "invalid edit", "changed", "no page", "uncertain page", "video only", "no contact", "interrupted", "out of range", "cloned", "edited later"} {
		t.Run(why, func(t *testing.T) {
			f := captureSample(t, captureTask)
			rm := func(name string) {
				if err := os.Remove(f.p(captureTask + name)); err != nil {
					t.Fatal(err)
				}
			}
			status, source, kind := "complete", "same", "unknown"
			switch why {
			case "missing":
				rm("sea/0002.jpg")
				status = "missing"
			case "missing first":
				rm("sea/0000.jpg")
				status = "missing"
			case "missing edit":
				testWrite(t, f.p(captureTask+"cut.py"), []byte("shots=[('sea',0,8)]"))
				status = "missing"
				kind = "edit"
			case "invalid edit":
				testWrite(t, f.p(captureTask+"cut.py"), []byte("shots=[('sea', x, y)]"))
			case "changed":
				testWrite(t, f.p(captureTask+"game/outputs/demo.html"), []byte("<html>new build</html>"))
				source = "changed"
			case "no page":
				rm("game/outputs/demo.html")
				source = "missing"
			case "uncertain page":
				testWrite(t, f.p(captureTask+"second.html"), []byte("<html>second</html>"))
				source = "unknown"
			case "video only":
				rm("trailer.py")
				f.file(captureTask+"movie.mp4", 2048)
			case "no contact":
				rm("sea/all.jpg")
			case "interrupted":
				m := fakeCaptureMeta(false, 60)
				m["errors"] = []string{"aborted"}
				captureWriteMeta(t, f, captureTask+"sea/take.json", m)
				status = "incomplete"
			case "out of range":
				captureWriteMeta(t, f, captureTask+"sea/take.json", fakeCaptureMeta(false, 40))
				status = "unknown"
			case "edited later":
				modified := time.Now().Add(time.Minute)
				if err := os.Chtimes(f.p(captureTask+"sea/0002.jpg"), modified, modified); err != nil {
					t.Fatal(err)
				}
				status = "unknown"
			case "cloned":
				file := f.p(captureTask + "sea/0002.jpg")
				if err := unix.Clonefile(file, f.p("kept.jpg"), 0); err != nil {
					t.Fatal(err)
				}
				kind = "trial"
			}
			g := captureReport(t, f, 1).Captures.Groups[0]
			if g.Status != status || g.Source != source || g.Kind != kind || why == "missing edit" && g.Referenced != 4 || why == "video only" && (!g.VideoHint || !strings.Contains(g.Reason, "无法证明")) {
				t.Fatal(g)
			}
		})
	}
}

func TestCapturePreviewStructuralOnly(t *testing.T) {
	f, _ := goalSetup(t)
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewGray(image.Rect(0, 0, 128, 72))); err != nil {
		t.Fatal(err)
	}
	for k := 0; k < 12; k++ {
		for _, name := range []string{"diagnostic", "ordinary"} {
			testWrite(t, f.p(fmt.Sprintf("%s%s/frame_%06d.png", captureTask, name, k)), b.Bytes())
		}
	}
	g := captureReport(t, f, 1).Captures.Groups[0]
	if g.Format != "preview" || g.Kind != "preview" || g.Total != 0 || g.Count != 12 || g.Status != "unknown" || !strings.HasSuffix(g.Folder, "diagnostic") {
		t.Fatal(g)
	}
}

func TestCaptureRefusesIndirectAndActiveFiles(t *testing.T) {
	for _, why := range []string{"corrupt", "truncated", "different size", "hardlink", "frame symlink", "log symlink", "log hardlink", "ambiguous", "recent", "protected", "held", "repo", "extra", "marker", "dangerous name", "oversize"} {
		t.Run(why, func(t *testing.T) {
			f := captureSample(t, captureTask)
			img := f.p(captureTask + "sea/0012.jpg")
			log := f.p(captureTask + "sea/take.json")
			switch why {
			case "corrupt":
				testWrite(t, img, bytes.Repeat([]byte("!"), 80))
			case "truncated":
				testWrite(t, img, append(testCaptureJPEG(t, 160, 90), 0))
			case "different size":
				testWrite(t, img, testCaptureJPEG(t, 180, 90))
			case "hardlink", "frame symlink", "log symlink", "log hardlink":
				from := img
				if strings.HasPrefix(why, "log") {
					from = log
				}
				vault := f.p("outside")
				if err := os.Rename(from, vault); err != nil {
					t.Fatal(err)
				}
				makeLink := os.Link
				if strings.HasSuffix(why, "symlink") {
					makeLink = os.Symlink
				}
				if err := makeLink(vault, from); err != nil {
					t.Fatal(err)
				}
			case "ambiguous":
				testWrite(t, log, []byte(`{"sha":"x","sha":"y"}`))
			case "recent":
				f.env.Now = time.Now
			case "protected":
				f.env.Config.Protect = []string{captureTask + "sea/0012.jpg"}
			case "held":
				f.env.Sys = renderBusy{fakeSys: f.sys, held: img}
			case "repo":
				f.file(captureTask+".git/config", 2)
			case "extra":
				f.file(captureTask+"sea/extra.txt", 10)
			case "marker":
				f.file(captureTask+"film.fcpbundle/entry", 1)
			case "dangerous name":
				if err := os.Rename(f.p(captureTask+"sea"), f.p(captureTask+"approved")); err != nil {
					t.Fatal(err)
				}
			case "oversize":
				if err := os.Truncate(log, captureLogLimit+1); err != nil {
					t.Fatal(err)
				}
			}
			captureReport(t, f, 0)
		})
	}
}

type captureReopen struct {
	fakeSys
	area    string
	calls   int
	recheck func() (bool, bool)
}

func (s *captureReopen) Open(p string, dir bool) (bool, bool) {
	if dir && p == s.area {
		s.calls++
		if s.calls == 2 {
			return s.recheck()
		}
	}
	return false, true
}

func TestCaptureEvidenceRechecked(t *testing.T) {
	for _, why := range []string{"open", "unknown", "changed image", "changed cut", "changed log", "changed source", "new file", "retargeted link"} {
		t.Run(why, func(t *testing.T) {
			f := captureSample(t, captureTask)
			link := f.p(goalProject + "outputs/link.jpg")
			if why == "retargeted link" {
				if err := os.MkdirAll(filepath.Dir(link), 0755); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(f.p(captureTask+"sea/0000.jpg"), link); err != nil {
					t.Fatal(err)
				}
			}
			s := &captureReopen{fakeSys: f.sys, area: filepath.Clean(f.p(captureTask))}
			s.recheck = func() (bool, bool) {
				switch why {
				case "open":
					return true, true
				case "unknown":
					return false, false
				case "changed image":
					testWrite(t, f.p(captureTask+"sea/0002.jpg"), testCaptureJPEG(t, 160, 90))
				case "changed cut":
					testWrite(t, f.p(captureTask+"trailer.py"), []byte("shots=[('sea',0,8)]"))
				case "changed log":
					captureWriteMeta(t, f, captureTask+"sea/take.json", fakeCaptureMeta(false, 21))
				case "changed source":
					testWrite(t, f.p(captureTask+"game/outputs/demo.html"), []byte("<html>edited!</html>"))
				case "new file":
					f.file(captureTask+"busy.txt", 32)
				case "retargeted link":
					if err := os.Remove(link); err != nil {
						t.Fatal(err)
					}
					if err := os.Symlink(f.p(captureTask+"sea/0002.jpg"), link); err != nil {
						t.Fatal(err)
					}
				}
				return false, true
			}
			f.env.Sys = s
			captureReport(t, f, 0)
			if s.calls < 2 {
				t.Fatal("activity recheck never ran")
			}
		})
	}
}

func TestCaptureMalformedManifest(t *testing.T) {
	good := fakeCaptureMeta(false, 24)
	data, _ := json.Marshal(good)
	for _, wrong := range [][]byte{
		append([]byte(`{"fps":10,`), data[1:]...),
		append([]byte(`{"nest":`+strings.Repeat("[", 25)+"0"+strings.Repeat("]", 25)+","), data[1:]...),
		append(bytes.Clone(data), '0'),
		append(bytes.Clone(data), 0xff),
		bytes.Repeat([]byte(" "), captureLogLimit+1),
	} {
		if _, ok := parseCaptureManifest(wrong, false); ok {
			t.Fatal("unsafe JSON accepted")
		}
	}
	for name, value := range map[string]any{"sha": "zz", "fps": 0, "seed": nil, "errors": nil, "states": []any{1, nil}, "path": true, "route": ""} {
		m := fakeCaptureMeta(false, 12)
		m[name] = value
		raw, _ := json.Marshal(m)
		if _, ok := parseCaptureManifest(raw, false); ok {
			t.Fatalf("invalid %s", name)
		}
	}
	big := bytes.Replace(data, []byte(`"states":[`), []byte(`"states":[`+strings.Repeat("{},", captureFrameLimit)), 1)
	if _, ok := parseCaptureManifest(big, false); ok {
		t.Fatal("oversize state list")
	}
}

func TestCaptureStrictLiteralOnly(t *testing.T) {
	good := []string{"shots=[('dawn',0,2)]", "shots   =  [\n('黎明',0,300), (\"dusk_2\",23,10000), ] # local\nedit(shots)"}
	for _, s := range good {
		if len(parseCaptureShots([]byte(s))) == 0 {
			t.Errorf("rejected %q", s)
		}
	}
	for _, s := range []string{
		"# shots=[('dawn',0,2)]", "shots=[('../../x',0,2)]", "shots=[('dawn',1,1)]", "shots=[('dawn',-1,2)]",
		"shots += [('dawn',0,2)]", "shots=[('dawn',1,10001)]", "shots=[('dawn',0,2)] + extras",
		"shots=[('dawn',0,evaluate())]", "shots=[('dawn',0,2)]\nshots=[('dusk',1,3)]",
		"shots=[('x',1,2)];something()", "shots=[('x',1,2)]\nshots.append(('y',0,9))",
		"'''\nshots=[('x',1,2)]\n'''", "shots=[('x',1,2) ('x',2,3)]", "shots=[('x',1,2),f()]",
		"shots=[" + strings.Repeat("('foo',0,1),", 2049) + "]",
	} {
		if parseCaptureShots([]byte(s)) != nil {
			t.Errorf("accepted %q", s[:min(80, len(s))])
		}
	}
}

func TestCaptureConcurrentReviewsIsolated(t *testing.T) {
	a := captureSample(t, captureTask)
	b := captureSample(t, captureTask)
	b.env.Config.Protect = []string{captureTask + "sea"}
	out := make(chan error, 8)
	for k := 0; k < 8; k++ {
		go func() {
			f, want := a, 1
			if k%2 == 1 {
				f, want = b, 0
			}
			r, err := ReviewWorkspace(f.env, time.Minute)
			if err == nil && (len(r.Captures.Groups) != want || len(r.Renders.Groups) > 0) {
				err = fmt.Errorf("crossed request %d", k)
			}
			out <- err
		}()
	}
	for k := 0; k < 8; k++ {
		if err := <-out; err != nil {
			t.Error(err)
		}
	}
}
