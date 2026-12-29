package forage

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const sortTestToken = "66BA53F7-9DCF-4BF9-90FF-14A126741FEA"

func init() { lim.idleSort = 16 << 10 }

type sortSys struct {
	fakeSys
	used          time.Time
	busy, unknown bool
}

func (s sortSys) LastUsed(string) (time.Time, bool) { return s.used, !s.used.IsZero() }
func (s sortSys) Open(string, bool) (bool, bool)    { return s.busy, !s.unknown }
func sortFixture(t *testing.T) *fixture {
	f := newFixture(t)
	f.env.Sys = sortSys{used: time.Now()}
	f.env.Config.AutoSort = true
	f.env.Config.AutoSortConsent = sortTestToken
	now := time.Now().Add(120 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	return f
}
func sortPass(t *testing.T, f *fixture, h int) *SortResult {
	t.Helper()
	now := f.env.Now().Add(time.Duration(h) * time.Hour)
	f.env.Now = func() time.Time { return now }
	result, err := MaintainSorting(f.env, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	return result
}
func sortProof(t *testing.T, f *fixture) string {
	t.Helper()
	base := "Movies/demo/"
	path := f.file(base+"work/proof.rgba", 1280*720*4)
	f.file(base+"render.py", 1)
	if err := os.WriteFile(f.p(base+"render.py"), []byte("Path('work/proof.rgba').write_bytes(frames)\nout='delivery.mp4'"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f.p(base+"delivery.mp4"), exampleMovie("vide"), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}
func exampleMovie(handler string) []byte {
	box := func(kind string, body ...[]byte) []byte {
		b := append(make([]byte, 4), kind...)
		for _, chunk := range body {
			b = append(b, chunk...)
		}
		binary.BigEndian.PutUint32(b, uint32(len(b)))
		return b
	}
	h := box("hdlr", make([]byte, 8), []byte(handler))
	sizes := make([]byte, 12)
	binary.BigEndian.PutUint32(sizes[4:], 1024)
	binary.BigEndian.PutUint32(sizes[8:], 1200)
	samples := box("minf", box("stbl", box("stsz", sizes)))
	movie := box("moov", box("trak", box("mdia", h, samples)))
	b := box("ftyp", []byte("isom0000isom"))
	b = append(b, box("mdat", make([]byte, 2<<20))...)
	return append(b, movie...)
}

func TestSortRequireActualWriterAndVideoTrack(t *testing.T) {
	for _, src := range []string{
		"proof.rgba delivery.mp4 rawvideo",
		"with open('work/proof.rgba','rb') as f:\n    open('other','wb')",
		"# Path('work/proof.rgba').write_bytes(frames)",
		"Path('other/proof.rgba').write_bytes(frames)",
		"Path('work/proof-1.rgba').write_bytes(frames)",
		"\"\"\"\nPath('work/proof.rgba').write_bytes(frames)\n\"\"\"",
	} {
		if writesProof(src+"\nout='delivery.mp4'", "proof.rgba") {
			t.Fatalf("unsafe inference: %s", src)
		}
	}
	for _, src := range []string{"with open('work/proof.rgba', mode='wb') as f:", "Path(\"work/proof.rgba\").write_bytes(frame)"} {
		if !writesProof(src+"\nout='delivery.mp4'", "proof.rgba") {
			t.Fatal(src)
		}
	}
	valid := exampleMovie("vide")
	junk := make([]byte, 2<<20)
	copy(junk[4:], "ftyp")
	for _, bad := range [][]byte{junk, valid[:len(valid)-1], valid[:mb+24], exampleMovie("soun")} {
		if deliveredMovie(bytes.NewReader(bad), int64(len(bad))) {
			t.Fatal("invalid movie accepted")
		}
	}
}

func TestSortConsentIsolated(t *testing.T) {
	f := sortFixture(t)
	sortPackageFile(t, f, "Downloads/a.zip", 'x')
	f.env.Config.AutoSortConsent = ""
	if r := sortPass(t, f, 0); r != nil || exists(f.env.DataDir) {
		t.Fatal("boolean-only opt in", r)
	}
	f.env.Config.AutoSortConsent = sortTestToken
	f.env.Config.AutoWebConsent = strings.ToLower(sortTestToken)
	if r := sortPass(t, f, 0); r != nil || exists(f.env.DataDir) {
		t.Fatal("shared token", r)
	}
	f.env.Config.AutoWebConsent = ""
	if r := sortPass(t, f, 0); r.Watching != 1 || r.Staged > 0 {
		t.Fatal(r)
	}
	data, _ := os.ReadFile(f.env.sortPath())
	if strings.Contains(string(data), "a.zip") || strings.Contains(string(data), f.home) || strings.Contains(string(data), strings.ToLower(sortTestToken)) {
		t.Fatal("private history")
	}
	f.env.Config.AutoSortConsent = testRenewalToken
	if r := sortPass(t, f, 26); r.Watching != 1 || r.Staged > 0 {
		t.Fatal("inherited observation", r)
	}
	if r := sortPass(t, f, 3); r != nil {
		t.Fatal("rate limit", r)
	}
}
func TestSortNotTimeAlone(t *testing.T) {
	f := sortFixture(t)
	a := sortPackageFile(t, f, "Downloads/sample.zip", 'x')
	for _, name := range []string{"Documents/a.zip", "Downloads/sub/z.zip", "Downloads/trip.mp4", "Downloads/备份.zip", "Downloads/base.blend", "Downloads/.x.dmg", "Downloads/keep.dmg", "Downloads/photo.psd", "Movies/work/proof.rgba", "Downloads/weights.gguf"} {
		f.file(name, 32768)
	}
	f.env.Config.Protect = []string{"Downloads/keep.dmg"}
	if r := sortPass(t, f, 0); r.Watching != 1 || r.Staged != 0 || !exists(a) {
		t.Fatal(r)
	}
	if r := sortPass(t, f, 23); r.Staged != 0 {
		t.Fatal(r)
	}
	if r := sortPass(t, f, 7); r.Staged != 1 || exists(a) {
		t.Fatal(r)
	}
	entries, err := InStomach(f.env)
	if err != nil || len(entries) != 1 || !entries[0].SortActive || !entries[0].DigestPaused {
		t.Fatal("unsafe digest", err, len(entries))
	}
	p := entries[0].Bites[0].Stored
	if r := sortPass(t, f, 31*24); r.Cleared != 0 || r.Retained != 1 || !exists(p) {
		t.Fatal("uncertain sole copy", r)
	}
	sortPackageFile(t, f, "Downloads/sample.zip", 'z')
	if r := sortPass(t, f, 24); r.Cleared != 0 || !exists(p) {
		t.Fatal("same name/size, different contents", r)
	}
}
func TestSortConfirmedReplacement(t *testing.T) {
	f := sortFixture(t)
	a := sortPackageFile(t, f, "Downloads/sample.zip", 'x')
	sortPass(t, f, 0)
	if r := sortPass(t, f, 24); r.Staged != 1 {
		t.Fatal(r)
	}
	sortPackageFile(t, f, "Downloads/sample.zip", 'x')
	if r := sortPass(t, f, 29*24); r.Cleared != 0 || !exists(a) {
		t.Fatal(r)
	}
	if r := sortPass(t, f, 2*24); r.Cleared != 1 || !exists(a) || strings.Join(r.Samples, ",") != ".zip" {
		t.Fatal("verified replacement", r)
	}
}
func TestSortRenderGuards(t *testing.T) {
	for _, what := range []string{"ok", "video", "disabled", "newgrant", "busy", "changed", "protected", "script", "active", "different-source", "collision"} {
		t.Run(what, func(t *testing.T) {
			f := sortFixture(t)
			path := sortProof(t, f)
			if r := sortPass(t, f, 0); r.Watching != 0 || !exists(path) {
				t.Fatal(r)
			}
			if r := sortPass(t, f, 25); r.Staged != 0 || !exists(path) {
				t.Fatal("raw source moved", r)
			}
			stored := path
			switch what {
			case "video":
				f.file("Movies/demo/delivery.mp4", 100)
			case "newgrant":
				f.env.Config.AutoSortConsent = testRenewalToken
			case "disabled":
				f.env.Config.AutoSort = false
			case "busy":
				f.env.Sys = sortSys{busy: true}
			case "changed":
				if err := os.WriteFile(stored, []byte("new content"), 0600); err != nil {
					t.Fatal(err)
				}
			case "protected":
				f.env.Config.Protect = []string{"Movies/demo/work"}
			case "script":
				f.file("Movies/demo/render.py", 120)
			case "active":
				f.env.Sys = sortSys{used: f.env.Now().Add(29 * 24 * time.Hour)}
			case "different-source":
				f.file("Movies/demo/work/proof.rgba", 32000)
			case "collision":
				f.env.Config.AutoSnacksConsent = strings.ToLower(sortTestToken)
			}
			r := sortPass(t, f, 31*24)
			if r != nil && (r.Cleared != 0 || r.Staged != 0) || !exists(stored) {
				t.Fatal("raw frames must stay", what, r)
			}
		})
	}
}
func TestSortRecheckAndProtection(t *testing.T) {
	for _, why := range []string{"access", "unknown", "busy", "openUnknown", "symlink", "checkout", "protected", "changed", "missing", "gap"} {
		t.Run(why, func(t *testing.T) {
			f := sortFixture(t)
			a := sortPackageFile(t, f, "Downloads/game.dmg", 'x')
			if r := sortPass(t, f, 0); r.Watching != 1 {
				t.Fatal(r)
			}
			hours := 26
			switch why {
			case "access":
				f.env.Sys = sortSys{used: f.env.Now()}
			case "unknown":
				f.env.Sys = sortSys{}
			case "busy":
				f.env.Sys = sortSys{busy: true, used: time.Now()}
			case "openUnknown":
				f.env.Sys = sortSys{unknown: true, used: time.Now()}
			case "symlink":
				if os.Rename(a, a+".original") != nil || os.Symlink(a+".original", a) != nil {
					t.Fatal("fixture")
				}
			case "checkout":
				f.file("Downloads/.git/HEAD", 20)
			case "protected":
				f.env.Config.Protect = []string{a}
			case "changed":
				f.file("Downloads/game.dmg", 34000)
			case "missing":
				f.env.Config.AutoSort = false
			case "gap":
				hours = 8 * 24
			}
			r := sortPass(t, f, hours)
			if !exists(a) || r != nil && r.Staged > 0 {
				t.Fatal(why, r)
			}
		})
	}
}
func TestLargeActivityNoPermission(t *testing.T) {
	f := sortFixture(t)
	a := f.file("Downloads/ai.gguf", 32768)
	it := []DiskItem{{Path: a, Title: filepath.Base(a)}}
	describeLargeFiles(f.env, it, time.Now().Add(time.Second))
	if it[0].Category != "AI 模型" || it[0].Activity != "cold" || it[0].Actionable {
		t.Fatal(it)
	}
	f.env.Sys = sortSys{used: f.env.Now().Add(-time.Hour)}
	describeLargeFiles(f.env, it, time.Now().Add(time.Second))
	if it[0].Activity != "recent" {
		t.Fatal(it)
	}
	f.env.Sys = sortSys{}
	describeLargeFiles(f.env, it, time.Now().Add(time.Second))
	if it[0].Activity != "unknown" {
		t.Fatal(it)
	}
}

func TestSortRestoreCancelsEvenOnConflict(t *testing.T) {
	for _, conflict := range []bool{false, true} {
		f := sortFixture(t)
		a := sortPackageFile(t, f, "Downloads/game.zip", 'x')
		sortPass(t, f, 0)
		if r := sortPass(t, f, 25); r.Staged != 1 {
			t.Fatal(r)
		}
		entries, err := InStomach(f.env)
		if err != nil || len(entries) != 1 {
			t.Fatal(err)
		}
		if conflict {
			sortPackageFile(t, f, "Downloads/game.zip", 'x')
		}
		d, err := Restore(f.env, entries[0].ID, "", false)
		if err != nil || len(d.Skipped) > 0 != conflict {
			t.Fatal(err, d)
		}
		if r := sortPass(t, f, 121*24); r.Cleared != 0 || r.Watching != 0 || r.Staged != 0 || !exists(a) {
			t.Fatal(r)
		}
		if conflict && !exists(entries[0].Bites[0].Stored) {
			t.Fatal("restore conflict lost staged file")
		}
	}
}
func TestSortIgnoresUnrelatedOrProtectedRenders(t *testing.T) {
	f := sortFixture(t)
	sortProof(t, f)
	f.file("Movies/demo/render.py", 10)
	f.file("Movies/demo/work/shot0001.exr", 32768)
	f.file("Movies/demo/outputs/proof.rgba", 32768)
	f.file("Movies/demo/work/proof-final.rgba", 32768)
	f.file("Pictures/work/proof.rgba", 32768)
	f.file("Desktop/portfolio.blend", 32768)
	if r := sortPass(t, f, 0); r.Watching != 0 || r.Staged != 0 {
		t.Fatal(r)
	}
}
func TestSortRetentionAndHeartbeatBudget(t *testing.T) {
	f := sortFixture(t)
	for _, n := range []string{"a", "b", "c", "d", "e"} {
		sortPackageFile(t, f, "Downloads/"+n+".dmg", 'x')
	}
	if r := sortPass(t, f, 0); r.Watching != 5 || r.Staged != 0 {
		t.Fatal(r)
	}
	if r := sortPass(t, f, 24); r.Staged != 3 || r.Holding != 3 || r.Watching != 2 {
		t.Fatal(r)
	}
	if r := sortPass(t, f, 6); r.Staged != 2 || r.Holding != 5 || r.Watching != 0 {
		t.Fatal(r)
	}
}

func TestLargeFormatGroups(t *testing.T) {
	for ext, want := range map[string]string{"HTML": "网页与交互作品", "npz": "数据与数据库", "H264": "视频", "mesh": "工程与模型", "bin": "二进制数据", "asdf": "其他大文件", "rgba": "渲染与中间文件", "blend": "工程与模型"} {
		if got := largeCategory("example." + ext); got != want {
			t.Fatal(ext, got)
		}
	}
}
