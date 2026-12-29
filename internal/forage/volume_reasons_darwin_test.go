package forage

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"
)

func TestVolumeRecheckFollowsGoalVetoes(t *testing.T) {
	for _, test := range []struct{ label, one, two, reason string }{
		{"raw", "a/dawn.f32le", "b/dawn.f32le", "raw"},
		{"waveform", "a/theme.wav", "b/theme.wav", "raw"},
		{"normal", "a/look.jpg", "b/look.jpg", "work"},
		{"reference", "a/look.jpg", "b/look.jpg", "reference"},
		{"marker", "a/look.jpg", "b/look.jpg", "task"},
		{"array identity", "a/coordinates.npy", "b/no.npy", "role"},
		{"array format", "a/coordinates.npy", "b/coordinates.npy", "format"},
		{"folder", "a/source/x.jpg", "b/x.jpg", "role"},
		{"version", "a/旧版存档/x.jpg", "b/x.jpg", "history"},
		{"other task", "a/x.png", "b/x.png", "role"},
	} {
		t.Run(test.label, func(t *testing.T) {
			f, _ := goalSetup(t)
			clock := time.Now().Add(10 * 24 * time.Hour)
			f.env.Now = func() time.Time { return clock }
			work := goalProject + "work/"
			x := f.file(work+test.one, 2<<20)
			second := work
			if test.label == "other task" {
				second = "Documents/Codex/2025-08-17-codex/other/work/"
			}
			y := f.file(second+test.two, 2<<20)
			if test.label == "marker" {
				f.file(work+"a/movie.otio", 400)
			}
			if test.label == "reference" {
				if err := os.Symlink(x, f.p(work+"b/link")); err != nil {
					t.Fatal(err)
				}
			}
			before, _ := os.Stat(x)
			keeper, _ := os.Stat(y)
			r := atlasTestRun(t, f, true)
			if len(r.Matches) != 1 || r.Matches[0].Reason != test.reason || r.Overlap != 2<<20 {
				t.Fatalf("misleading match: %+v", r.Matches)
			}
			after, _ := os.Stat(x)
			kept, _ := os.Stat(y)
			if !os.SameFile(before, after) || !os.SameFile(keeper, kept) {
				t.Fatal("read-only changed a path")
			}
		})
	}
}
func TestVolumeUsefulIdleLabelsAreMetadataOnly(t *testing.T) {
	a := &volumeBucket{path: "/job/work/unit"}
	a.Kind = "work"
	a.Area = "home"
	a.Folder = "Documents/ChatGPT/job/work/unit"
	for n, want := range map[string]string{"library.JSON": "record", "data.jsonl": "record", "project.XML": "record", "book.pdf": "document", "atlas.mesh": "geometry", "index.vertices": "geometry", "heights.hgt": "geometry", "index.u16": "binary", "unit.bin": "binary", "model.cs": "code", "source.ts": "code", "run.log": "log", "name.tif": "image", "menu.exe": "program", "unused.something": "other"} {
		if got := volumeRole(a, a.path, n); got != want {
			t.Errorf("%s: %s, want %s", n, got, want)
		}
		if volumeMayCompare(a, "/job/work/unit", n) {
			t.Errorf("metadata expansion must not open %s", n)
		}
	}
	if volumeRole(a, a.path+"/.history", "data.json") != "internal" || volumeRole(a, a.path+"/备份", "data.json") != "original" {
		t.Fatal("protect prior role")
	}
}
func TestVolumeUseCheckStopsOnChanges(t *testing.T) {
	for _, which := range []string{"stop", "source changes", "task resumes", "incomplete group"} {
		t.Run(which, func(t *testing.T) {
			f, _ := goalSetup(t)
			clock := time.Now().Add(10 * 24 * time.Hour)
			f.env.Now = func() time.Time { return clock }
			work := goalProject + "work/"
			x := f.file(work+"a/x.jpg", 2<<20)
			f.file(work+"b/x.jpg", 2<<20)
			if which == "incomplete group" {
				f.file(work+"b/source/x.jpg", 2<<20)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			reached := false
			f.env.InspectionProgress = func(stage string, _, _ int) {
				if stage == "goalWalk" || stage == "goalCompare" {
					t.Fatal("volume inspection emitted a different command's stage")
				}
				if stage != "volumeReferences" || reached {
					return
				}
				reached = true
				switch which {
				case "stop":
					cancel()
				case "source changes":
					if err := os.Truncate(x, 3000); err != nil {
						t.Fatal(err)
					}
				case "task resumes":
					f.file(work+"a/audio.prproj", 129)
				}
			}
			r, err := InspectVolume(ctx, f.env, time.Minute, true)
			if !reached {
				t.Fatal("not checked")
			}
			if which == "stop" {
				if !errors.Is(err, context.Canceled) || r != nil {
					t.Fatal("canceled inspection must return no report")
				}
				return
			}
			if err != nil || r == nil {
				t.Fatal(err)
			}
			if which == "source changes" {
				if len(r.Matches) != 0 || r.Overlap != 0 || !r.CompareLimited {
					t.Fatal("changed source was counted")
				}
			} else if len(r.Matches) != 1 || r.Matches[0].Reason == "work" {
				t.Fatal("insufficient evidence", r.Matches)
			}
		})
	}
}
