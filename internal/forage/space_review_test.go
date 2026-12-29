package forage

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func manualReview(t *testing.T, f *fixture) *SpaceReview {
	t.Helper()
	paths := []string{f.env.ledgerPath(), f.env.statePath(), f.env.logPath(), f.env.configPath(), f.env.preferencesPath(), f.env.menuPath()}
	snapshots := map[string][]byte{}
	for _, path := range paths {
		snapshots[path], _ = os.ReadFile(path)
	}
	r, err := ReviewSpace(f.env, 4*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range paths {
		after, _ := os.ReadFile(path)
		if !bytes.Equal(after, snapshots[path]) || (after == nil) != (snapshots[path] == nil) {
			t.Fatalf("changed %s", filepath.Base(path))
		}
	}
	return r
}

func stageForReview(t *testing.T, f *fixture, p string) Entry {
	t.Helper()
	result, err := Feed(f.env, []string{p})
	if err != nil || len(result.Eaten) != 1 {
		t.Fatal(err, result)
	}
	return result.Eaten[0]
}

func TestSpaceReviewNoMutationOrImpliedAuthority(t *testing.T) {
	f := newFixture(t)
	empty := manualReview(t, f)
	if len(empty.Stored) != 0 || empty.PriorityBytes != 0 || exists(f.env.DataDir) {
		t.Fatal(empty)
	}
	grantSnacks(f.env)
	grantRelief(f.env)
	movie := stageForReview(t, f, f.file("Desktop/片段 02.mov", 213444, 'x'))
	keep := f.file("Projects/Atlas/releases/changed-name.MOV", 213444, 'x')
	if err := os.Chmod(keep, 0600); err != nil {
		t.Fatal(err)
	}
	// No Spotlight or keeper hint. A different name and file permissions
	// must not hide an exact match in an alternate home.
	report := manualReview(t, f)
	if len(report.Stored) != 1 || report.PriorityBytes != movie.Bytes || report.Stored[0].Kind != "verified_copy" || report.Stored[0].Reference != keep {
		t.Fatal(report)
	}
	ledger, err := loadLedger(f.env)
	if err != nil || ledger.Entries[0].KeepPath != "" || !ledger.Entries[0].DigestPaused || ledger.Entries[0].SnackMarker != "" {
		t.Fatal(err, ledger)
	}
	if !exists(movie.Bites[0].Stored) || !exists(keep) {
		t.Fatal("read-only advice moved a file")
	}
	f.env.Config.Protect = []string{"Projects/Atlas"}
	if r := manualReview(t, f); r.PriorityBytes != 0 {
		t.Fatal("exclusion ignored", r)
	}
	f.env.Config.Protect = nil
	for _, s := range []*activitySys{{busy: true, known: true}, {known: false}} {
		f.env.Sys = s
		if r := manualReview(t, f); r.PriorityBytes != 0 {
			t.Fatal("busy or unknown", r)
		}
	}
	f.env.Sys = f.sys
	// Same name and length are insufficient. Change only the last byte.
	h, err := os.OpenFile(keep, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = h.WriteAt([]byte("Y"), 213443); err != nil {
		t.Fatal(err)
	}
	h.Close()
	if r := manualReview(t, f); r.PriorityBytes != 0 {
		t.Fatal("different tail accepted", r)
	}
	if r, err := ReviewSpace(f.env, time.Nanosecond); err != nil || !r.Limited || r.PriorityBytes != 0 {
		t.Fatal(err, r)
	}
}

func TestSpaceReviewNoCandidateFromFakeCopies(t *testing.T) {
	for _, mode := range []string{"alias", "hardlink", "protected", "missing", "pending", "partial", "hidden", "mixed", "other-account"} {
		t.Run(mode, func(t *testing.T) {
			f := newFixture(t)
			e := stageForReview(t, f, f.file("Desktop/movie.mp4", 78654))
			keep := f.p("Desktop/matching.mp4")
			switch mode {
			case "alias":
				if err := os.Symlink(e.Bites[0].Stored, keep); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(e.Bites[0].Stored, keep); err != nil {
					t.Fatal(err)
				}
			case "protected":
				f.file("Desktop/matching.mp4", 78654)
				f.env.Config.Protect = []string{"Desktop/movie.mp4"}
			case "missing":
				f.file("Downloads/short.mp4", 78653)
			case "pending":
				f.file("Desktop/matching.mp4", 78654)
				l, err := loadLedger(f.env)
				if err != nil {
					t.Fatal(err)
				}
				l.Entries[0].Pending = "digest"
				if err = saveLedger(f.env, l); err != nil {
					t.Fatal(err)
				}
			case "partial":
				f.file("Desktop/matching.mp4", 78654)
				f.file("Desktop/matching.mp4.aria2", 64)
			case "hidden":
				f.file("Downloads/.offline/movie.mp4", 78654)
			case "mixed":
				f.file("Downloads/Backup.app/Contents/movie.mp4", 78654)
			case "other-account":
				other := newFixture(t)
				other.file("Downloads/movie.mp4", 78654)
				f.env.Config.ProjectRoots = []string{other.p("Downloads")}
			}
			r := manualReview(t, f)
			if len(r.Stored) != 1 || r.PriorityBytes != 0 || r.Stored[0].Kind != "keep" {
				t.Fatal(r)
			}
		})
	}
}

func TestSpaceReviewLegacyKeepsEveryMember(t *testing.T) {
	f := newFixture(t)
	e := stageForReview(t, f, f.file("Desktop/demo.mp4", 87345))
	ref := f.file("Downloads/retained.mp4", 87345)
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	v := &l.Entries[0]
	v.Kind = KindDuplicate
	v.Bites[0].Print = Fingerprint{}
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	r := manualReview(t, f)
	if r.PriorityBytes != e.Bytes || r.Stored[0].Reference != ref || !strings.Contains(r.Stored[0].Reason, "旧记录") {
		t.Fatal(r)
	}
	if err := os.Rename(ref, f.p("Downloads/retained.bin")); err != nil {
		t.Fatal(err)
	}
	if r = manualReview(t, f); r.PriorityBytes != 0 {
		t.Fatal("stale reference", r)
	}
	if err := os.Rename(f.p("Downloads/retained.bin"), ref); err != nil {
		t.Fatal(err)
	}
	b := v.Bites[0]
	b.Orig = f.p("Desktop/different.mp4")
	b.Stored = filepath.Join(filepath.Dir(b.Stored), "002-different.mp4")
	if err = os.WriteFile(b.Stored, bytes.Repeat([]byte("z"), 87345), 0644); err != nil {
		t.Fatal(err)
	}
	v.Bites = append(v.Bites, b)
	v.Bytes += b.Bytes
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	if r = manualReview(t, f); r.PriorityBytes != 0 {
		t.Fatal("partial group", r)
	}
}

func TestSpaceReviewRealLayoutAndRegeneration(t *testing.T) {
	f := newFixture(t)
	const folder = "unit-cache/org.blenderfoundation.blender"
	const root = folder + "/com.apple.gpuarchiver"
	f.env.blenderCacheOverride = f.p(folder)
	generate := func(suffix string) {
		for _, name := range []string{"air64_v42/default-1cca11.metallib", "reflection/reflection-c4cafe.airr", "descriptor/descriptor-165f02.airp", "PersistentState"} {
			f.file(root+"/gpuarchiver-"+suffix+"/"+name, 512)
		}
	}
	generate("189afe")
	f.age(root, 7)
	v := stageForReview(t, f, f.p(root))
	if r := manualReview(t, f); r.PriorityBytes > 0 {
		t.Fatal("no regenerated directory", r)
	}
	generate("abc331")
	if r := manualReview(t, f); r.PriorityBytes != v.Bytes || r.Stored[0].Kind != "rebuilt_cache" {
		t.Fatal(r)
	}
	if err := os.WriteFile(filepath.Join(v.Bites[0].Stored, "scene.blend"), []byte("local work"), 0644); err != nil {
		t.Fatal(err)
	}
	if r := manualReview(t, f); r.PriorityBytes > 0 || !r.Stored[0].Changed {
		t.Fatal("changed tree", r)
	}
}

func syntheticArchive(t *testing.T) []byte {
	t.Helper()
	toc := []byte("<xar><toc><file><name>Content</name></file><file><name>Metadata</name></file></toc></xar>")
	var zipped bytes.Buffer
	w := zlib.NewWriter(&zipped)
	if _, err := w.Write(toc); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	h := make([]byte, 28)
	copy(h, "xar!")
	binary.BigEndian.PutUint16(h[4:], 28)
	binary.BigEndian.PutUint16(h[6:], 1)
	binary.BigEndian.PutUint64(h[8:], uint64(zipped.Len()))
	binary.BigEndian.PutUint64(h[16:], uint64(len(toc)))
	return append(append(h, zipped.Bytes()...), make([]byte, 2048)...)
}

func TestSpaceReviewInstallerMatchIsConditional(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS bundle metadata")
	}
	for _, tc := range []struct {
		name, app, version, identifier string
		valid, match                   bool
	}{
		{"Xcode_21.8_Apple_silicon.xip", "Xcode", "21.8", "com.apple.dt.Xcode", true, true},
		{"Xcode_21.8_Apple_silicon.xip", "Xcode", "21.9", "com.apple.dt.Xcode", true, false},
		{"Xcode_21.8.xip", "Xcode", "21.8", "org.elsewhere.Editor", true, false},
		{"Xcode_21.8.xip", "Xcode", "21.8", "com.apple.dt.Xcode", false, false},
		{"SketchTool-v2.7.3-arm64.dmg", "SketchTool", "2.7.3", "org.example.SketchTool", true, true},
		{"SketchTool-v2.7.3-beta.dmg", "SketchTool", "2.7.3", "org.example.SketchTool", true, false},
		{"SketchTool-2.7.dmg", "SketchTool", "2.7", "org.example.SketchTool", false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFixture(t)
			app := "Applications/" + tc.app + ".app/Contents/"
			exe := f.file(app+"MacOS/Engine", 1024)
			if err := os.Chmod(exe, 0755); err != nil {
				t.Fatal(err)
			}
			pl := "<plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>" + tc.version + "</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleIdentifier</key><string>" + tc.identifier + "</string><key>CFBundleExecutable</key><string>Engine</string></dict></plist>"
			if err := os.WriteFile(f.p(app+"Info.plist"), []byte(pl), 0644); err != nil {
				t.Fatal(err)
			}
			path := f.file("Downloads/"+tc.name, 65536)
			if tc.valid {
				payload := syntheticArchive(t)
				if strings.HasSuffix(path, ".dmg") {
					payload = make([]byte, 8192)
					copy(payload[8192-512:], "koly")
				}
				if err := os.WriteFile(path, payload, 0644); err != nil {
					t.Fatal(err)
				}
			}
			stageForReview(t, f, path)
			r := manualReview(t, f)
			if (r.Stored[0].Kind == "installed_version") != tc.match {
				t.Fatal(r)
			}
		})
	}
}

func TestSpotlightRetryIsBoundedAndRejectsPartialResults(t *testing.T) {
	for _, tc := range []struct {
		name               string
		succeed, wantCalls int
		budget             time.Duration
	}{
		{"success", 1, 1, 16 * time.Second}, {"retry", 2, 2, 16 * time.Second}, {"failure", 3, 2, 16 * time.Second},
		{"almost-expired", 2, 1, 2 * time.Second}, {"expired", 1, 0, -time.Second},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			end := time.Now().Add(tc.budget)
			paths, ok := queryExportIndex([]int64{1024}, end, func(sizes []int64, stop time.Time) ([]string, bool) {
				calls++
				if len(sizes) != 1 || sizes[0] != 1024 || stop.After(end) || calls > 1 && stop.After(end.Add(-2*time.Second)) {
					t.Fatal("deadline", calls, stop)
				}
				if calls == tc.succeed {
					return []string{"complete.mov"}, true
				}
				return []string{"partial.mov"}, false
			})
			if calls != tc.wantCalls || ok != (calls >= tc.succeed) || !ok && paths != nil || ok && (len(paths) != 1 || paths[0] != "complete.mov") {
				t.Fatal(paths, ok, calls)
			}
		})
	}
}
