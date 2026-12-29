package forage

import (
	"bytes"
	"context"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const trackTask = "Documents/ChatGPT/Sandbox/work/Shot"
const trackRaw = trackTask + "/scene.h264"
const trackMovie = trackTask + "/renamed.mp4"

func testTrackData(short bool) ([]byte, []byte) {
	movie := avcTestMovie{width: 4}
	var raw []byte
	add := func(n []byte) {
		if short && n[0]&31 == 5 {
			raw = append(raw, 0, 0, 1)
		} else {
			raw = append(raw, 0, 0, 0, 1)
		}
		raw = append(raw, n...)
	}
	for i := 0; i < 6; i++ {
		nal := bytes.Repeat([]byte{byte(90 + i)}, 200000)
		if i%3 == 0 {
			nal[0] = 0x65
			add(avcTestSPS)
			add(avcTestPPS)
		} else {
			nal[0] = 0x41
		}
		movie.chunks = append(movie.chunks, [][]byte{avcTestNALs(4, nal)})
		add(nal)
	}
	return raw, movie.build()
}
func testTrack(t *testing.T, short bool) (*fixture, []byte, []byte) {
	f, _ := goalSetup(t)
	at := time.Now().Add(13 * 24 * time.Hour)
	f.env.Now = func() time.Time { return at }
	raw, video := testTrackData(short)
	testWrite(t, f.p(trackRaw), raw)
	testWrite(t, f.p(trackMovie), video)
	// Avoid counting this fixture's own first read as renewed activity.
	for _, name := range []string{trackRaw, trackMovie} {
		if _, err := os.ReadFile(f.p(name)); err != nil {
			t.Fatal(err)
		}
	}
	return f, raw, video
}
func testTrackAudit(t *testing.T, f *fixture) *WorkAudit {
	t.Helper()
	a, err := AuditWork(context.Background(), f.env, time.Minute)
	if err != nil || a.Blocked != "" {
		t.Fatal(err, a)
	}
	return a
}
func testTrackClear(t *testing.T, f *fixture, id string) *WorkReceipt {
	t.Helper()
	v, err := clearWork(context.Background(), f.env, "stream", []string{id}, 100<<30, time.Minute, func(string) (int64, error) { return 1 << 30, nil })
	if err != nil {
		t.Fatal(err)
	}
	return v
}
func TestTrackRoundTrip(t *testing.T) {
	for _, short := range []bool{false, true} {
		f, raw, video := testTrack(t, short)
		a := testTrackAudit(t, f)
		if len(a.Choices) != 1 || a.Choices[0].Kind != "stream" || len(a.Tracks) > 0 {
			t.Fatalf("%+v", a)
		}
		if !ValidWorkConsent("stream", "depend-on-retained-mp4") || ValidWorkConsent("stream", "rebuild-index") {
			t.Fatal("wrong consent")
		}
		v := testTrackClear(t, f, a.Choices[0].ID)
		if v.Files != 1 || len(v.Completed) != 1 {
			t.Fatalf("%+v", v)
		}
		if _, err := os.Lstat(f.p(trackRaw)); !os.IsNotExist(err) {
			t.Fatal("not removed")
		}
		if b, _ := os.ReadFile(f.p(trackMovie)); !bytes.Equal(b, video) {
			t.Fatal("witness touched")
		}
		later := testTrackAudit(t, f)
		if len(later.Tracks) != 1 || !later.Tracks[0].Available || len(later.Choices) != 0 {
			t.Fatal(later)
		}
		id := later.Tracks[0].ID
		out, err := restoreTrack(context.Background(), f.env, id, time.Minute)
		if err != nil || !out.Restored || out.Size != int64(len(raw)) {
			t.Fatal(out, err)
		}
		if b, _ := os.ReadFile(f.p(trackRaw)); !bytes.Equal(b, raw) {
			t.Fatal("not identical")
		}
		s := goalStat(t, f.p(trackRaw))
		if s.Mode&0777 != 0600 {
			t.Fatal("bad permissions")
		}
		if _, err := restoreTrack(context.Background(), f.env, id, time.Minute); err == nil || goalStat(t, f.p(trackRaw)).Ino != s.Ino {
			t.Fatal("overwritten")
		}
		list := testTrackAudit(t, f).Tracks
		if len(list) != 1 || !list[0].Occupied || list[0].Available {
			t.Fatal("occupied original must stay visible and unavailable")
		}
		again := testTrackAudit(t, f)
		if len(again.Choices) != 0 {
			t.Fatal("restored media must be protected from future scans")
		}
	}
}
func TestTrackRejectChanges(t *testing.T) {
	for _, step := range []string{"one-byte", "missing", "wrong-video", "keeper-replaced", "protected", "link", "edit", "recent", "symlink", "recipe", "busy", "model-project", "moved", "hardlink"} {
		t.Run(step, func(t *testing.T) {
			f, raw, video := testTrack(t, false)
			a := testTrackAudit(t, f)
			if len(a.Choices) != 1 {
				t.Fatal(a)
			}
			p, k := f.p(trackRaw), f.p(trackMovie)
			switch step {
			case "one-byte":
				raw[len(raw)-1]++
				testWrite(t, p, raw)
			case "missing":
				if os.Remove(k) != nil {
					t.Fatal("missing")
				}
			case "wrong-video":
				video[128]++
				testWrite(t, k, video)
			case "keeper-replaced":
				if os.Remove(k) != nil {
					t.Fatal("remove witness")
				}
				testWrite(t, k, video)
			case "protected":
				f.env.Config.Protect = append(f.env.Config.Protect, trackMovie)
			case "link":
				if os.Symlink(p, f.p(trackTask+"/alias")) != nil {
					t.Fatal("alias")
				}
			case "edit":
				f.file(trackTask+"/film.fcpxml", 128)
			case "recent":
				q := f.file(trackTask+"/live.txt", 1)
				if os.Chtimes(q, f.env.Now(), f.env.Now()) != nil {
					t.Fatal("touch")
				}
			case "symlink":
				if os.Rename(k, k+".moved") != nil || os.Symlink(k+".moved", k) != nil {
					t.Fatal("link")
				}
			case "recipe":
				f.file(".dustkeeper-pet/track-recovery", 1)
			case "busy":
				f.env.Sys = &labBusy{fakeSys: f.sys, path: k}
			case "model-project":
				f.file(trackTask+"/models/sample.fcpxml", 1)
			case "moved":
				if os.Rename(k, k+".other.mp4") != nil {
					t.Fatal("rename")
				}
			case "hardlink":
				if os.Link(p, p+".bak") != nil {
					t.Fatal("link")
				}
			}
			got := testTrackClear(t, f, a.Choices[0].ID)
			if got.Files != 0 {
				t.Fatal(got)
			}
			if b, err := os.ReadFile(p); err != nil || !bytes.Equal(raw, b) {
				t.Fatal("source changed")
			}
		})
	}
}
func TestTrackNoUntrustedRestore(t *testing.T) {
	for _, step := range []string{"corrupt", "modified", "alias", "sibling", "id", "protected", "canceled"} {
		t.Run(step, func(t *testing.T) {
			f, _, video := testTrack(t, false)
			a := testTrackAudit(t, f)
			if len(a.Choices) != 1 || testTrackClear(t, f, a.Choices[0].ID).Files != 1 {
				t.Fatal(a)
			}
			q := testTrackAudit(t, f)
			if len(q.Tracks) != 1 {
				t.Fatal(q)
			}
			id := q.Tracks[0].ID
			path := f.p(trackRaw)
			k := f.p(trackMovie)
			recipe := filepath.Join(f.env.DataDir, trackDir, id+".json")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			switch step {
			case "corrupt":
				testWrite(t, recipe, []byte("{\"raw\":\"../../evil\"}"))
			case "modified":
				video[len(video)/2] ^= 1
				testWrite(t, k, video)
			case "alias":
				if os.Symlink("missing", path) != nil {
					t.Fatal("symlink")
				}
			case "sibling":
				testWrite(t, path, []byte("keep me"))
			case "id":
				id = "../" + id
			case "protected":
				f.env.Config.Protect = append(f.env.Config.Protect, trackRaw)
			case "canceled":
				cancel()
			}
			if _, err := restoreTrack(ctx, f.env, id, time.Minute); err == nil {
				t.Fatal("unsafe restore")
			}
			if step == "sibling" {
				if b, _ := os.ReadFile(path); string(b) != "keep me" {
					t.Fatal("overwritten")
				}
			} else if step == "alias" {
				if s := goalStat(t, path); s.Mode&unix.S_IFMT != unix.S_IFLNK {
					t.Fatal("overwritten")
				}
			} else if _, err := os.Lstat(path); !os.IsNotExist(err) {
				t.Fatal("unexpected write")
			}
		})
	}
}
func TestTrackPathBoundaries(t *testing.T) {
	for _, path := range []string{"Documents/ChatGPT/P/work/scene.h264", "Documents/ChatGPT/P/work/Shot/source.h264", "Documents/ChatGPT/P/work/Shot/models/scene.h264", "Documents/ChatGPT/P/outputs/Shot/scene.h264", "Documents/Codex/Date/X/work/T/../scene.h264", "Library/Test/work/task/scene.h264", "/etc/Test/work/T/x.h264", "Documents/P/work/T/.hidden.h264"} {
		if trackPath(path, filepath.Join(filepath.Dir(path), "test.mp4")) {
			t.Fatal(path)
		}
	}
}
