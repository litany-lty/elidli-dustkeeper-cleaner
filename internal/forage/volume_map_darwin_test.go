package forage

import (
	"archive/zip"
	"context"
	"encoding/json"
	"fmt"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func atlasTestRun(t *testing.T, f *fixture, compare bool) *VolumeMap {
	t.Helper()
	r, err := InspectVolume(context.Background(), f.env, time.Minute, compare)
	if err != nil {
		t.Fatal(err)
	}
	var sum, dup int64
	for _, v := range r.Rows {
		if v.Quarter > v.Month || v.Month > v.Week || v.Week > v.Private || v.Largest > v.Private || v.Overlap > v.Private || v.Private == 0 {
			t.Fatal("bad totals", v)
		}
		sum += v.Private
		dup += v.Overlap
	}
	if !r.ReadOnly || r.Limited || sum+r.Omitted != r.Private || r.Free > r.Capacity || r.Private > r.Allocated || dup > r.Overlap || r.Overlap > r.Private {
		t.Fatalf("invalid report %+v", r)
	}
	return r
}
func atlasTestFind(t *testing.T, r *VolumeMap, kind, folder string) VolumeRow {
	t.Helper()
	for _, a := range r.Rows {
		if a.Kind == kind && a.Folder == folder {
			return a
		}
	}
	t.Fatalf("missing %q %q, rows %v", kind, folder, r.Rows)
	return VolumeRow{}
}
func TestVolumeCoveragePrivateFiles(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = func() time.Time { return time.Now().Add(40 * 24 * time.Hour) }
	f.env.Config.Protect = []string{"Documents/Work/hidden", "Documents/ProjectX/work/café"}
	f.env.Sys = usageBusy{f.sys, f.p("Documents/Work/work/run")}
	for _, p := range []string{"Documents/Work/hidden/never.dat", "Documents/ProjectX/work/cafe\u0301/private.mp4", ".ssh/secret.mp4", "Library/Mobile Documents/file.bin", "Library/CloudStorage/file.mov", "Music/Music/media/data.mp4", "Pictures/source.png", "Desktop/secret.mov", "Movies/TV/media.mp4", "Movies/clip.imovielibrary/item.mov", "Library/Application Support/com.apple.knowledge/index.png", "Library/Application Support/CloudDocs/sample.mov", "Library/Containers/mail/foo.mp4", ".codex/credentials/password.dat", "Documents/Work/application-local.yml", "Documents/Work/.env.dev", "Library/Keychains/passwords", "Documents/Work/secrets/demo.jpg"} {
		f.file(p, 1<<20)
	}
	f.file("Documents/Work/work/run/"+strings.Repeat("nested/", 18)+"user.mov", 2<<20)
	f.file("Documents/Work/outputs/final.mp4", 3<<20)
	f.file(".codex/sessions/original-conversation/data.jsonl", 4<<20)
	f.file(".codex/visualizations/2026/02/01/test-x/work/a.apk", 5<<20)
	f.file("Library/Application Support/Editor/snapshots/stores/001.pack", 6<<20)
	if err := os.Symlink(f.p("Documents/Work/hidden"), f.p("Documents/Work/linked")); err != nil {
		t.Fatal(err)
	}
	now := atlasTestRun(t, f, false)
	if now.Private != 20<<20 || now.Month != now.Private || now.Quarter != 0 || now.Week != now.Private || len(now.Rows) != 5 || !now.ActivityKnown || now.Compared || now.Overlap != 0 {
		t.Fatalf("%+v", now)
	}
	if a := atlasTestFind(t, now, "work", "Documents/Work/work/run"); !a.Active || a.Format != "media" {
		t.Error(a)
	}
	if a := atlasTestFind(t, now, "history", "Library/Application Support/Editor/snapshots"); a.Format != "pack" {
		t.Error(a)
	}
	raw, _ := json.Marshal(now)
	for _, s := range []string{f.home, "original-conversation", "user.mov", "hidden", "private.mp4", "final.mp4", "test-x", "001.pack", "password", "ticket", "actionable", "stage_id", "selector"} {
		if strings.Contains(string(raw), s) {
			t.Fatal("unexpected output", s)
		}
	}
	if _, err := os.Stat(f.env.DataDir); !os.IsNotExist(err) {
		t.Fatal("created store")
	}
}
func TestVolumeFullComparisonAndBlocks(t *testing.T) {
	f, _ := goalSetup(t)
	base := "Documents/Project/work/"
	p := f.file(base+"test/01.png", 2<<20)
	q := f.file(base+"trial/01.png", 2<<20)
	c := f.file(base+"other/01.png", 2<<20)
	file, err := os.OpenFile(c, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.WriteAt([]byte{'q'}, 376812); err != nil {
		t.Fatal(err)
	}
	file.Close()
	r := f.file(base+"linked/original.png", 2<<20)
	if err := os.Link(r, f.p(base+"linked/again.png")); err != nil {
		t.Fatal(err)
	}
	cp := f.file(base+"clones/x.png", 3<<20)
	if err := unix.Clonefile(cp, f.p(base+"clones/y.png"), 0); err != nil {
		t.Fatal(err)
	}
	f.file(".codex/sessions/active/x.png", 2<<20)
	a, b := goalStat(t, p), goalStat(t, q)
	pre := atlasTestRun(t, f, false)
	if pre.Overlap != 0 || pre.MatchGroups != 0 {
		t.Fatal(pre)
	}
	result := atlasTestRun(t, f, true)
	if result.MatchGroups != 1 || result.Overlap != 2<<20 || result.Private != 8<<20 || result.Allocated != 14<<20 || result.CompareLimited {
		t.Fatalf("%+v", result)
	}
	for path, st := range map[string]unix.Stat_t{p: a, q: b} {
		after := goalStat(t, path)
		if after.Ctim != st.Ctim || after.Mtim != st.Mtim || after.Ino != st.Ino {
			t.Fatal("changed file")
		}
	}
}
func TestVolumeBudgetAndUnknownInputs(t *testing.T) {
	f, _ := goalSetup(t)
	f.file("work/f.mp4", 1<<20)
	for _, d := range []time.Duration{0, -1, 11 * time.Minute} {
		if _, e := InspectVolume(context.Background(), f.env, d, false); e == nil {
			t.Fatal("invalid budget")
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := InspectVolume(ctx, f.env, time.Minute, false); err == nil {
		t.Fatal("cancel ignored")
	}
	if r, e := InspectVolume(context.Background(), f.env, time.Nanosecond, true); e != nil || !r.Limited || r.Overlap != 0 {
		t.Fatal("limit", r, e)
	}
	f.env.Config.Protect = []string{"~"}
	if _, e := InspectVolume(context.Background(), f.env, time.Minute, false); e == nil {
		t.Fatal("full exclusion bypassed")
	}
}
func TestVolumeTimeIsNotProof(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = func() time.Time { return time.Now().Add(180 * 24 * time.Hour) }
	for n := 0; n < 9; n++ {
		f.file(fmt.Sprintf("Documents/pcdn_ng/data/%048X.dat", n), 2<<20)
	}
	a := atlasTestFind(t, atlasTestRun(t, f, false), "parts", "Documents/pcdn_ng/data")
	if strings.Contains(a.Detail, "吻合") {
		t.Fatal(a)
	}
	f.file("Documents/pcdn_ng/meta/newmyself.dat", 64)
	f.file("Documents/pcdn_ng/meta/report.dat", 24)
	a = atlasTestFind(t, atlasTestRun(t, f, false), "parts", "Documents/pcdn_ng/data")
	if !strings.Contains(a.Detail, "吻合") {
		t.Fatal(a)
	}
	f.file("Documents/pcdn_ng/data/custom.dat", 24)
	a = atlasTestFind(t, atlasTestRun(t, f, false), "parts", "Documents/pcdn_ng/data")
	if strings.Contains(a.Detail, "吻合") {
		t.Fatal(a)
	}
}
func TestVolumeDependencyProof(t *testing.T) {
	f, _ := goalSetup(t)
	name := "Documents/Web/node_modules"
	f.file(name+"/a/index.js", 17<<20)
	expected := `{"packages":{"node_modules/a":{"version":"1","integrity":"sha512-A"}}}`
	if err := os.WriteFile(f.p("Documents/Web/package-lock.json"), []byte(expected), 0644); err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct{ input, want string }{{expected, "1 项与锁文件对应"}, {strings.Replace(expected, `"1"`, `"2"`, 1), "无法与锁文件核实"}, {`{"packages":[],"packages":{}}`, "先核实锁文件"}} {
		if err := os.WriteFile(f.p(name+"/.package-lock.json"), []byte(test.input), 0644); err != nil {
			t.Fatal(err)
		}
		r := atlasTestFind(t, atlasTestRun(t, f, true), "deps", name)
		if !strings.Contains(r.Detail, test.want) {
			t.Fatal(r.Detail)
		}
	}
}
func TestVolumeUpdateProof(t *testing.T) {
	f, _ := goalSetup(t)
	name := "Library/Caches/sample-updater"
	plist := `<plist version="1.0"><dict><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleIdentifier</key><string>com.example.Unit</string><key>CFBundleShortVersionString</key><string>1.2.3</string><key>CFBundleVersion</key><string>17</string><key>CFBundleExecutable</key><string>Example</string></dict></plist>`
	parts := map[string]string{"Info.plist": plist, "MacOS/Example": "program", "_CodeSignature/CodeResources": "Resources"}
	f.file(name+"/update.zip", 1)
	archive, err := os.Create(f.p(name + "/update.zip"))
	if err != nil {
		t.Fatal(err)
	}
	z := zip.NewWriter(archive)
	for p, value := range parts {
		target := "Example.app/Contents/" + p
		file, err := z.Create(target)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = file.Write([]byte(value)); err != nil {
			t.Fatal(err)
		}
		full := f.file("Applications/"+target, 4)
		if err = os.WriteFile(full, []byte(value), 0755); err != nil {
			t.Fatal(err)
		}
	}
	if err = z.Close(); err != nil {
		t.Fatal(err)
	}
	archive.Close()
	it := func() string { return atlasTestFind(t, atlasTestRun(t, f, true), "update", name).Detail }
	if d := it(); !strings.Contains(d, "主程序与已安装应用一致") {
		t.Fatal(d)
	}
	f.file("Applications/Example.app/Contents/MacOS/Example", 11)
	if d := it(); !strings.Contains(d, "主程序不同") {
		t.Fatal(d)
	}
	f.env.Config.Protect = []string{"Applications/Example.app"}
	if d := it(); strings.Contains(d, "主程序不同") {
		t.Fatal("protected source was read")
	}
}
func TestVolumeRowBound(t *testing.T) {
	f, _ := goalSetup(t)
	for i := 0; i < 530; i++ {
		f.file(fmt.Sprintf("Documents/Project%d/one.txt", i), 4096)
	}
	m := atlasTestRun(t, f, false)
	if len(m.Rows) != 512 || m.Omitted != 18*4096 {
		t.Fatal(len(m.Rows), m.Omitted)
	}
}
func TestVolumeExternalSymlink(t *testing.T) {
	f, _ := goalSetup(t)
	x := filepath.Join(t.TempDir(), "other")
	if err := os.WriteFile(x, []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}
	f.file("Documents/Other/a", 4096)
	if err := os.Symlink(x, f.p("Documents/Other/temp")); err != nil {
		t.Fatal(err)
	}
	if r := atlasTestRun(t, f, false); r.Files != 1 || r.Private != 4096 {
		t.Fatal(r.Files)
	}
}

func TestVolumeNestedAppAndIdentity(t *testing.T) {
	f, _ := goalSetup(t)
	a := "Library/Application Support/Unit/update"
	const pkg = "Unit.app/Contents/"
	plist := "<plist version=\"1.0\"><dict><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleIdentifier</key><string>com.example.Unit</string><key>CFBundleShortVersionString</key><string>1.2.3</string><key>CFBundleVersion</key><string>17</string><key>CFBundleExecutable</key><string>Example</string></dict></plist>"
	for _, root := range []string{"Applications/", a + "/"} {
		m := f.file(root+pkg+"Info.plist", 4096)
		if err := os.WriteFile(m, []byte(plist), 0600); err != nil {
			t.Fatal(err)
		}
		f.file(root+pkg+"MacOS/Example", 512<<10)
		f.file(root+pkg+"_CodeSignature/CodeResources", 1024)
		f.file(root+pkg+"Helpers/Sample.app/Contents/Info.plist", 2048)
	}
	row := func() VolumeRow { return atlasTestFind(t, atlasTestRun(t, f, true), "update", a) }
	if v := row(); v.Evidence != "matchesInstallation" {
		t.Fatal(v)
	}
	f.file(a+"/"+pkg+"_CodeSignature/CodeResources", 1024, 'q')
	if v := row(); v.Evidence != "checkUpdate" || !strings.Contains(v.Detail, "主程序不同") {
		t.Fatal(v)
	}
	f.file(a+"/Other.app/Contents/Info.plist", 2048)
	if v := row(); v.Evidence != "checkUpdate" || !strings.Contains(v.Detail, "多套") {
		t.Fatal(v)
	}
}
func TestVolumeBoundedLocationsAndSensitiveFolders(t *testing.T) {
	f, _ := goalSetup(t)
	for _, n := range []string{"one", "two", "three", "four", "five", "six", "seven", "eight", "private", ".secret", "backup", "wallet", "vault", "application-local.yml", ".git", "auth-token", ".local"} {
		f.file("Documents/E/work/"+n+"/input.mov", 1<<20)
	}
	r := atlasTestRun(t, f, true)
	if r.MatchGroups != 1 || len(r.Matches) != 1 || r.Matches[0].Count != 8 || len(r.Matches[0].Paths) != 6 || r.Overlap != 7<<20 || r.Matches[0].Overlap != r.Overlap {
		t.Fatalf("%+v", r.Matches)
	}
	for _, p := range r.Matches[0].Paths {
		if !filepath.IsLocal(p) || !strings.HasPrefix(p, "Documents/E/work/") {
			t.Fatal(p)
		}
	}
	for _, a := range r.Rows {
		total := int64(0)
		for _, n := range a.Mix {
			total += n
		}
		if total != a.Private {
			t.Fatal(a)
		}
	}
	if v := atlasTestRun(t, f, false); len(v.Matches) != 0 || v.Overlap != 0 {
		t.Fatal(v)
	}
}

func TestVolumeOverflowBucketRetainsCounters(t *testing.T) {
	f, _ := goalSetup(t)
	w := volumeWalk{e: f.env, out: &VolumeMap{}, buckets: map[volumeKey]*volumeBucket{}}
	for i := 0; i < 32005; i++ {
		k := volumeKey{"home", fmt.Sprintf("folder%d", i), "work"}
		w.bucket(k).Files++
	}
	if !w.out.Limited || w.buckets[volumeKey{"home", "", "personal"}].Files != 5 {
		t.Fatal("lost entries")
	}
}
func TestVolumeHoldInhibitsHashing(t *testing.T) {
	f, _ := goalSetup(t)
	path := f.file("Documents/H/work/a/first.mov", 2<<20)
	f.file("Documents/H/work/b/second.mov", 2<<20)
	if r := atlasTestRun(t, f, true); r.MatchGroups != 1 {
		t.Fatal(r)
	}
	scan := goalScan{e: f.env}
	if err := scan.readPauses(); err != nil {
		t.Fatal(err)
	}
	scan.pauseCopy(&goalFile{stat: goalStat(t, path)})
	if err := scan.savePauses(); err != nil {
		t.Fatal(err)
	}
	hold := goalStat(t, f.env.pausePath())
	if r := atlasTestRun(t, f, true); r.MatchGroups != 0 || !r.CompareLimited {
		t.Fatal(r)
	}
	if newer := goalStat(t, f.env.pausePath()); hold.Ctim != newer.Ctim || hold.Ino != newer.Ino {
		t.Fatal("changed veto")
	}
}

func TestVolumeDerivativesDoNotSwallowHistoryOrRelease(t *testing.T) {
	f, _ := goalSetup(t)
	j := "Library/Caches/JetBrains/TestIDE/"
	g := ".gradle/caches/8.0/"
	tDir := "Documents/Work/target/"
	for _, p := range []string{j + "index/data", j + "LocalHistory/changes", j + "plugins/foo", g + "transforms/foo", g + "settings", tDir + "debug/incremental/test", tDir + "release/product.zip", "Downloads/.dustkeeper/objects/demo"} {
		f.file(p, 65536)
	}
	r := atlasTestRun(t, f, false)
	for path, kind := range map[string]string{j + "index": "derived", j + "LocalHistory": "history", j + "plugins": "tool", g + "transforms": "derived", tDir + "debug/incremental": "derived", "Documents/Work/target": "build", ".gradle/caches": "cache"} {
		if a := atlasTestFind(t, r, kind, path); a.Private != 65536 {
			t.Fatal(a)
		}
	}
	if r.Private != 7*65536 {
		t.Fatal("included private recovery stash")
	}
}

func TestVolumeNodeVersionPins(t *testing.T) {
	f, _ := goalSetup(t)
	base := ".nvm/versions/node/"
	for _, v := range []string{"v20.2.2", "v20.2.23", "v20.20.0"} {
		f.file(base+v+"/bin/node", 16384)
	}
	for p, s := range map[string]string{"app1/.nvmrc": "20.2", "app2/.node-version": "v20.2.2\n", "app3/.nvmrc": "$(false)", "app4/.local/.nvmrc": "20.20.0", "held/.nvmrc": "20.20.0"} {
		path := f.file("Documents/"+p, 4096)
		if err := os.WriteFile(path, []byte(s), 0600); err != nil {
			t.Fatal(err)
		}
	}
	f.env.Config.Protect = []string{"Documents/held"}
	raw := atlasTestRun(t, f, false)
	r := atlasTestRun(t, f, true)
	for v, prefix := range map[string]string{"v20.2.2": "有 2 份", "v20.2.23": "有 1 份", "v20.20.0": "本次未见"} {
		if a := atlasTestFind(t, r, "software", base+v); !strings.HasPrefix(a.Detail, prefix) {
			t.Fatal(a)
		}
		if a := atlasTestFind(t, raw, "software", base+v); strings.Contains(a.Detail, "声明") {
			t.Fatal(a)
		}
	}
}

// Split parents, protected descendants, active folders, links and even
// zero-private recent files cannot authorize a whole-directory trial.
func TestVolumeWholeDirectoryRequiresCoverage(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = func() time.Time { return time.Now().Add(40 * 24 * time.Hour) }
	f.env.Config.Protect = []string{"Documents/Holder/keep"}
	f.env.Sys = usageBusy{f.sys, f.p("Documents/Busy")}
	for _, p := range []string{"Quiet/a", "Parent/a", "Parent/outputs/final.mp4", "Holder/a", "Holder/keep/t", "Busy/a", "Linked/a", "Masked/a", "Masked/.env"} {
		f.file("Documents/"+p, 4096)
	}
	if err := os.Symlink(f.p("Documents/Quiet"), f.p("Documents/Linked/link")); err != nil {
		t.Fatal(err)
	}
	f.file(".local/share/paint/editors/v1/app", 8192)
	f.file(".serena/language_servers/demo/node", 8192)
	r := atlasTestRun(t, f, false)
	for _, name := range []string{"Quiet", "Parent", "Holder", "Busy", "Linked", "Masked"} {
		x := atlasTestFind(t, r, "project", "Documents/"+name)
		if x.Month != x.Private || (name == "Quiet") != (x.QuietDays >= 30) {
			t.Fatal(name, x)
		}
	}
	for _, p := range []string{".local/share/paint/editors", ".serena/language_servers"} {
		atlasTestFind(t, r, "software", p)
	}
}
func TestVolumeRecentClonePreventsFullDirectoryTrial(t *testing.T) {
	f, _ := goalSetup(t)
	at := time.Now()
	w := volumeWalk{e: f.env, now: at.Unix(), out: &VolumeMap{Capacity: 1 << 40, ActivityKnown: true}, seen: map[uint64]bool{}, buckets: map[volumeKey]*volumeBucket{}}
	a := w.bucket(volumeKey{"home", "Documents/Test", "project"})
	old := at.Add(-100 * 24 * time.Hour).Unix()
	v := volumeEntry{name: "old.mp4", certain: true, uid: uint32(os.Getuid()), alloc: 4096, private: 4096, birth: old, mod: old, access: old, change: old}
	w.add(v, a, a.path)
	v.name = "new.mp4"
	v.private = 0
	v.access = at.Unix()
	w.add(v, a, a.path)
	w.rows()
	if w.out.Rows[0].QuietDays != 0 || a.Quarter != 4096 {
		t.Fatal(w.out.Rows[0])
	}
}

func TestVolumeNewFilesNotRecentReads(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Unix()
	w := volumeWalk{e: f.env, now: now, out: &VolumeMap{Capacity: 1 << 40, ActivityKnown: true}, seen: map[uint64]bool{}, buckets: map[volumeKey]*volumeBucket{}}
	a := w.bucket(volumeKey{"home", "Documents/Current", "project"})
	for i, delta := range []int64{0, 3599, 3600, 86399, 86400, 86400 * 8, -4, 5, 6} {
		v := volumeEntry{name: "test.mov", certain: i != 7, uid: uint32(os.Getuid()), alloc: 16384, private: 4096, birth: now - delta, mod: now, access: now, change: now}
		if i == 8 {
			v.private = 0
		}
		w.add(v, a, a.path)
	}
	w.rows()
	if w.out.NewHour != 8192 || w.out.NewDay != 16384 || w.out.NewHour != a.NewHour || w.out.NewDay != a.NewDay || a.Private != 7*4096 || a.Week != 0 || w.out.Uncertain != 1 {
		t.Fatalf("new files counted reads, shared, future or uncertain data: %+v", w.out)
	}
}
