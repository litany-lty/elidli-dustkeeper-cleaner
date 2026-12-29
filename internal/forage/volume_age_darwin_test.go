package forage

import (
	"os"
	"testing"
	"time"
)

func TestVolumeAgeSlicesAndRepeatedShare(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Add(37 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	base := goalProject + "work/sample"
	for _, name := range []string{"a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg", "f.jpg", "g.jpg", "h.jpg"} {
		f.file(base+"/"+name, 384<<10)
	}
	f.file(base+"/archive.npy", 23040)
	f.file(base+"/frame0463.jpg", 65000)
	f.file(base+"/notes.txt", 1024)
	plain := atlasTestRun(t, f, false)
	if len(plain.Matches) != 0 || plain.Overlap != 0 {
		t.Fatal("metadata check ran content review")
	}
	report := atlasTestRun(t, f, true)
	row := atlasTestFind(t, report, "work", base)
	if report.MatchGroups != 1 || len(report.Matches) != 1 || report.Overlap != 7*(384<<10) || row.Repeated.Week != report.Overlap || row.Repeated.Month != report.Overlap || row.Repeated.Quarter != 0 {
		t.Fatalf("bad repeated totals %+v", row)
	}
	m := report.Matches[0]
	if m.Reason != "small" || len(m.Paths) != 6 || len(m.More) != 2 || m.Count != 8 || report.LocationLimit {
		t.Fatal(m)
	}
	var sum int64
	for _, v := range row.Idle {
		sum += v.Week
		if v.Month != v.Week || v.Quarter != 0 {
			t.Fatal(v)
		}
	}
	for _, role := range []string{"image", "frames", "document", "array"} {
		if row.Idle[role].Month == 0 {
			t.Fatal(role, row.Idle)
		}
	}
	if sum != row.Week || sum != row.Private {
		t.Fatal(sum, row)
	}
}
func TestVolumeProofCannotAuthorizeAutomaticModules(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Add(10 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	base := goalProject + "work/sample"
	build := base + "/swiftcache"
	add := func(name, prefix string) {
		path := f.file(build+"/"+name, 0)
		if err := os.WriteFile(path, append([]byte(prefix), make([]byte, 1024)...), 0600); err != nil {
			t.Fatal(err)
		}
	}
	f.file(base+"/personal.jpg", 40000)
	f.file(build+"/modules.timestamp", 0)
	add("A-A123456.swiftmodule", "\xe2\x9c\xa8\x0e")
	add("B-A123456.swiftmodule", "\xe2\x9c\xa8\x0e")
	for _, name := range []string{"A", "B", "C"} {
		add("ABCDEF0123/"+name+"-A123456.pcm", "CPCH")
	}
	check := func(deep bool) VolumeRow { return atlasTestFind(t, atlasTestRun(t, f, deep), "work", base) }
	if r := check(false); r.Evidence == "swiftModules" || r.Idle["modules"].Week != 0 {
		t.Fatal("passive probe opened modules")
	}
	if r := check(true); r.Evidence != "swiftModules" || r.Idle["modules"].Week == 0 || r.Idle["modules"].Week != r.Mix["compiled"] || r.Idle["image"].Week == 0 || r.Idle["compiled"].Week != 0 {
		t.Fatalf("module evidence %+v", r)
	}
	if s, _ := readCompilerLayout(f.env, f.p(base), f.p(build), false, time.Now().Add(time.Second)); s.Bytes != 0 {
		t.Fatal("index-free custom job became a care target")
	}
	add("OnlyCopy.txt", "text")
	if r := check(true); r.Evidence == "swiftModules" || r.Idle["modules"].Week != 0 {
		t.Fatal("foreign file in cache")
	}
}

func TestVolumeEvidenceStrictTimeAndRole(t *testing.T) {
	now := int64(86400 * 100)
	x := volumeEntry{birth: 1, mod: 1, change: 1, access: now - 86400*7}
	if x.idleDays(now) != 7 {
		t.Fatal(x)
	}
	x.mod = 0
	if x.idleDays(now) != -1 {
		t.Fatal("unknown date")
	}
	x.mod = now + 1
	if x.idleDays(now) != -1 {
		t.Fatal("future date")
	}
	a := &volumeBucket{}
	a.Kind = "work"
	a.Area = "home"
	a.Folder = "Documents/Codex/day/job/work/b"
	if !volumeWeb(a, "/b/成品", "preview.html") || volumeWeb(a, "/b/src", "source.js") {
		t.Fatal("web role")
	}
	if volumeRole(a, "/work/stock", "one.ppm") != "raw" || volumeRole(a, "/work/.git", "data.npz") != "internal" || volumeRole(a, "/work/backup", "data.npz") != "original" {
		t.Fatal("ambiguous roles")
	}
}

func TestVolumeAndGoalShareProofForColdStudioImages(t *testing.T) {
	for _, tc := range []struct {
		name   string
		size   int64
		pairs  int
		reason string
	}{
		{"one-mebibyte", 1 << 20, 1, "work"}, {"manual-minimum", 512 << 10, 1, "work"}, {"below-minimum", 508 << 10, 0, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, g := goalSetup(t)
			now := time.Now().Add(11 * 24 * time.Hour)
			f.env.Now = func() time.Time { return now }
			g.cutoff = now.Add(-goalMinAge).UnixNano()
			const project = "Documents/Studio/"
			f.file(project+"work/sketch/sky.png", int(tc.size))
			f.file(project+"outputs/sky.png", int(tc.size))
			report := atlasTestRun(t, f, true)
			choices := goalOptions(t, g)
			if len(choices) != tc.pairs || len(report.Matches) != tc.pairs || tc.pairs > 0 && report.Matches[0].Reason != tc.reason {
				t.Fatalf("map=%+v, goal choices=%d", report.Matches, len(choices))
			}
			if tc.pairs > 0 && tc.size < goalMinSize && !choices[0].ManualOnly {
				t.Fatal("small image requires explicit selection")
			}
		})
	}
}
func TestVolumeFileChangeResetsIdleWindow(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Unix()
	old := now - 100*86400
	for _, tc := range []struct {
		label   string
		change  int64
		partial bool
	}{{"recent", now - 1, false}, {"unknown", 0, true}, {"future", now + 1, true}} {
		t.Run(tc.label, func(t *testing.T) {
			w := volumeWalk{e: f.env, now: now, out: &VolumeMap{Capacity: 1 << 40, ActivityKnown: true}, seen: map[uint64]bool{}, buckets: map[volumeKey]*volumeBucket{}}
			a := w.bucket(volumeKey{"home", "Documents/Studio", "project"})
			file := volumeEntry{name: "sky.png", certain: true, uid: uint32(os.Getuid()), alloc: 4096, private: 4096, birth: old, mod: old, access: old, change: tc.change}
			w.add(file, a, a.path)
			w.rows()
			if file.idleDays(now) >= 7 || a.Week != 0 || w.out.Week != 0 || len(a.Idle) != 0 || a.RecentlyRead != 0 || a.Partial != tc.partial || w.out.Rows[0].QuietDays != 0 {
				t.Fatalf("bad idle evidence: %+v", a.VolumeRow)
			}
		})
	}
}

func TestVolumeLocalImageReviewNeverBypassesProtection(t *testing.T) {
	for _, tc := range []struct{ name, reason string }{
		{"no outputs", ""}, {"protected", ""}, {"repository", ""}, {"linked", "reference"}, {"timeline", "task"}, {"under cutoff", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, g := goalSetup(t)
			now := time.Now().Add(10 * 24 * time.Hour)
			f.env.Now = func() time.Time { return now }
			g.cutoff = now.Add(-goalMinAge).UnixNano()
			const root = "Documents/Workshop/"
			size := 580 << 10
			if tc.name == "under cutoff" {
				size = 508 << 10
			}
			path := f.file(root+"work/sketch/set.png", size)
			if tc.name == "no outputs" {
				f.file(root+"work/archive-test/set.png", size)
			} else {
				f.file(root+"outputs/set.png", size)
			}
			switch tc.name {
			case "protected":
				f.env.Config.Protect = []string{root + "work/sketch"}
			case "repository":
				f.file(root+".git/HEAD", 32)
			case "linked":
				if err := os.Symlink(path, f.p(root+"work/sketch/linked")); err != nil {
					t.Fatal(err)
				}
			case "timeline":
				f.file(root+"work/sketch/clip.otio", 73)
			}
			prev := goalStat(t, path)
			r := atlasTestRun(t, f, true)
			if tc.reason == "" && len(r.Matches) > 0 || tc.reason != "" && (len(r.Matches) != 1 || r.Matches[0].Reason != tc.reason) {
				t.Fatalf("unexpected: %+v", r.Matches)
			}
			if len(goalOptions(t, g)) > 0 {
				t.Fatal("protection bypass")
			}
			if cur := goalStat(t, path); !goalSame(prev, cur) || prev.Ctim != cur.Ctim {
				t.Fatal("review changed original")
			}
		})
	}
}
