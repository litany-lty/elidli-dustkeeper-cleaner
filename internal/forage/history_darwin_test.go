package forage

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestHistoryIdentity(t *testing.T) {
	now := time.Now().Unix()
	for _, p := range []string{"Documents/Album/render_00012.png", "Documents/Film/frame_00004.png", "Documents/A/v1.py", "Documents/Film/第4集/镜头02.png", "Documents/Film/private-key-v3.png", "Documents/A/.git/render-v1.mp4", "Documents/Film/frames/1001.png", "Documents/Test/shot03.mov"} {
		if got, ok := historyIdentity(p, now); ok {
			t.Fatalf("frame, scene or protected input mistaken for version: %q %#v", p, got)
		}
	}
	for _, p := range [][2]string{
		{"Documents/Film/render/v02/hero_0001.exr", "Documents/Film/render/v10/hero_0002.exr"},
		{"Documents/Film/对比-第2版.png", "Documents/Film/对比-第12版.png"},
		{"Documents/Film/preview_v1.2.mp4", "Documents/Film/preview_v1.10.mp4"},
		{"Documents/Film/pose_test_02/compare.png", "Documents/Film/pose_test_10/compare.png"},
		{"Pictures/Job/渲染/2024-02-01/a.png", "Pictures/Job/渲染/2024-03-12/a.png"},
		{"Documents/Film/review/test-v2_frame001.png", "Documents/Film/review/test-v10_frame520.png"},
	} {
		a, x := historyIdentity(p[0], now)
		b, y := historyIdentity(p[1], now)
		if !x || !y || a.root != b.root || a.name != b.name || a.version >= b.version || a.role == "other" {
			t.Errorf("not a version pair: %#v %#v", a, b)
		}
	}
	if v, ok := historyIdentity("Documents/X/preview_v1.blend", now); !ok || v.role != "other" {
		t.Fatal("editable project treated as preview")
	}
}
func TestHistoryFramesAndReference(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Add(45 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	root := "Documents/Orchard"
	for i, v := range []string{"v01", "v02", "v10"} {
		sub := root + "/render/" + v
		f.file(sub+"/frame_0001.png", 1024)
		f.file(sub+"/frame_0002.png", 129<<10)
		f.age(sub, 20-i*5)
	}
	scan := func() historyFamily {
		report, err := ProjectHistory(context.Background(), f.env, 30*time.Second, []string{root})
		if err != nil || report.Limited || !report.Activity || len(report.Families) != 1 {
			t.Fatalf("report=%+v,err=%v", report, err)
		}
		return report.Families[0]
	}
	m := scan()
	old := m.Revisions[2]
	if m.Root != root || len(old.Files) != 2 || old.Reason != "review" || m.Revisions[0].Label != "v10" || m.Revisions[1].Reason != "rollback" {
		t.Fatalf("expected two keepers and full old sequence, got %+v", m)
	}
	if next := scan(); next.Stamp != m.Stamp {
		t.Fatal("stable rescan must not depend on map iteration")
	}
	proof := f.file(root+"/assemble.py", 1024)
	if err := os.WriteFile(proof, []byte("path = 'render/v01/frame_0001.png'\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if r := scan(); r.Revisions[2].Reason != "reference" || len(r.Revisions[2].Files) != 0 || r.Stamp == m.Stamp {
		t.Fatalf("script link must veto selection: %+v", r)
	}
	if err := os.WriteFile(proof, []byte("print('test')\n"), 0600); err != nil {
		t.Fatal(err)
	}
	f.file(root+"/render/v01/frame_0003.png", 4096)
	if v := scan(); v.Stamp == m.Stamp || v.Revisions[2].Reason == "review" {
		t.Fatalf("new activity in sequence was ignored: %+v", v)
	}
}
func TestHistoryProtectionAndScope(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Add(40 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	for _, scope := range [][]string{{}, {"Downloads"}, {"Documents/../Trash"}, {"Library/A"}, {"Documents/X/.local"}, {"Documents/SecretKeys"}} {
		if _, err := ProjectHistory(context.Background(), f.env, 30*time.Second, scope); err == nil {
			t.Fatalf("bad scope %q", scope)
		}
	}
	root := "Documents/Meadow"
	for _, set := range []string{"preview/final_v", "scene_v", "compare/take_v", "renders/part_v", "compare/refs_v"} {
		for n, version := range []string{"1", "2", "3"} {
			ext := ".png"
			if set == "scene_v" {
				ext = ".blend"
			}
			rel := root + "/" + set + version + ext
			f.file(rel, 64<<10)
			f.age(rel, 30-10*n)
		}
	}
	if err := os.Link(f.p(root+"/renders/part_v1.png"), filepath.Join(f.env.Home, "part-link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.p(root+"/compare/refs_v1.png"), f.p(root+"/compare/refs_v0.png")); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		out, err := ProjectHistory(context.Background(), f.env, 30*time.Second, []string{root})
		if err != nil || len(out.Families) < 4 {
			t.Fatalf("inventory %v %#v", err, out)
		}
		for _, g := range out.Families {
			for _, r := range g.Revisions {
				if len(r.Files) > 0 && (g.Role != "compare" || r.Reason != "review" || r.Days < 14) {
					t.Fatalf("protected versions eligible: %+v", r)
				}
			}
		}
	}
}
func TestHistoryDatedComparisons(t *testing.T) {
	f, _ := goalSetup(t)
	t0 := time.Now().Add(35 * 24 * time.Hour)
	f.env.Now = func() time.Time { return t0 }
	for i, name := range []string{"blue", "red", "green"} {
		rel := "Documents/Example/compare/" + name + ".jpg"
		f.file(rel, 100<<10)
		f.age(rel, 18-i*3)
	}
	r, err := ProjectHistory(context.Background(), f.env, time.Minute, []string{"Documents/Example"})
	if err != nil || len(r.Families) != 1 || !r.Families[0].Dated || len(r.Families[0].Revisions) != 3 || len(r.Families[0].Revisions[2].Files) != 1 {
		t.Fatalf("compare batches %v %+v", err, r)
	}
}

func TestHistoryManualOnly(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Add(50 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	root := "Documents/Work"
	for i, stem := range []string{"v1", "v2", "v10"} {
		p := root + "/banner_" + stem + ".png"
		f.file(p, 128<<10)
		f.age(p, 15-5*i)
	}
	f.file(root+"/compare/blue-diff.png", 96<<10)
	scan, err := ProjectHistory(context.Background(), f.env, 30*time.Second, []string{root})
	if err != nil || len(scan.Families) != 2 {
		t.Fatalf("%+v %v", scan, err)
	}
	first, single := false, false
	for _, g := range scan.Families {
		for _, r := range g.Revisions {
			if r.Reason == "review" {
				t.Fatal("cannot bulk-select a single proof or potentially unique design")
			}
			first = first || r.Reason == "manual"
			single = single || r.Reason == "oneOff"
		}
	}
	if !first || !single {
		t.Fatalf("missing distinct review types %+v", scan)
	}
}
