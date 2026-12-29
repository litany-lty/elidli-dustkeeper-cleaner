package forage

import (
	"archive/zip"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const recoveryFolder = "Documents/Studio/build"
const recoveryApp = recoveryFolder + "/Example-previous.app.bak"
const recoveryZIP = recoveryFolder + "/Example-rollback.zip"

func backupFixture(t *testing.T, f *fixture, extra string) {
	t.Helper()
	parts := map[string]string{
		"Info.plist":    "<plist><dict><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleIdentifier</key><string>com.example.Backup</string><key>CFBundleShortVersionString</key><string>1.9.2</string><key>CFBundleVersion</key><string>53</string><key>CFBundleExecutable</key><string>Example</string></dict></plist>",
		"MacOS/Example": "executable", "_CodeSignature/CodeResources": "test-signature", "Resources/text.txt": "archive", "Resources/subdir/a.png": "fixture"}
	file, err := os.Create(f.file(recoveryZIP, 0))
	if err != nil {
		t.Fatal(err)
	}
	z := zip.NewWriter(file)
	put := func(name, body string) {
		e, err := z.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = e.Write([]byte(body)); err != nil {
			t.Fatal(err)
		}
	}
	for k, v := range parts {
		path := f.file(recoveryApp+"/Contents/"+k, 1)
		if err := os.WriteFile(path, []byte(v), 0644); err != nil {
			t.Fatal(err)
		}
		put("Example.app/Contents/"+k, v)
	}
	put("__MACOSX/Example.app/Contents/._Info.plist", "sidecar")
	if extra != "" {
		put(extra, "not included")
	}
	if z.Close() != nil || file.Close() != nil {
		t.Fatal("writing ZIP")
	}
}
func TestVolumeRollbackMatchesOnlyUnderDeepReview(t *testing.T) {
	f, _ := goalSetup(t)
	backupFixture(t, f, "")
	run := func(full bool) VolumeRow { return atlasTestFind(t, atlasTestRun(t, f, full), "build", recoveryFolder) }
	if r := run(false); len(r.Backups) != 0 {
		t.Fatal("contentless mode produced evidence")
	}
	before := goalStat(t, f.p(recoveryZIP))
	r := run(true)
	if len(r.Backups) != 1 || r.Backups[0].Files != 5 || r.Backups[0].Private <= 0 || r.Backups[0].Private > r.Private || r.Overlap != 0 || r.Backups[0].Archive != filepath.Base(recoveryZIP) || r.Backups[0].Bundle != filepath.Base(recoveryApp) {
		t.Fatalf("independent view: %+v", r)
	}
	after := goalStat(t, f.p(recoveryZIP))
	if !goalSame(before, after) || before.Ctim != after.Ctim {
		t.Fatal("touched recovery package")
	}
	f.file(recoveryApp+"/Contents/Resources/text.txt", 7, 'q')
	if len(run(true).Backups) != 0 {
		t.Fatal("accepted same-size edited resource")
	}
}
func TestVolumeRollbackDoesNotTrustNames(t *testing.T) {
	for _, x := range []string{"../Example", "Example.app/Contents/../other", "Example.app/Contents/Resources/extra", "Another.app/Contents/MacOS/Other", "Example.app/Contents/INFO.PLIST", "Example.app/Contents/Info.plist", "__MACOSX/private", "Example.app/Contents/credentials/key"} {
		f, _ := goalSetup(t)
		backupFixture(t, f, x)
		if r := atlasTestFind(t, atlasTestRun(t, f, true), "build", recoveryFolder); len(r.Backups) > 0 {
			t.Fatal("ambiguous or extra entry", x)
		}
	}
}
func TestVolumeRollbackProtectsLiveAndHeldFiles(t *testing.T) {
	for _, change := range []string{"busy-zip", "busy-folder", "extra", "protected", "link", "hardlink", "pause", "missing", "hot-again"} {
		t.Run(change, func(t *testing.T) {
			f, _ := goalSetup(t)
			backupFixture(t, f, "")
			p := recoveryApp + "/Contents/Resources/text.txt"
			switch change {
			case "busy-zip":
				f.env.Sys = usageBusy{f.sys, f.p(recoveryZIP)}
			case "busy-folder":
				f.env.Sys = usageBusy{f.sys, f.p(recoveryApp)}
			case "extra":
				f.file(recoveryApp+"/Contents/Resources/other", 1)
			case "protected":
				f.env.Config.Protect = []string{p}
			case "link":
				if err := os.Symlink(f.p(p), f.p(recoveryApp+"/Contents/Resources/link")); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(f.p(p), f.p("Documents/second")); err != nil {
					t.Fatal(err)
				}
			case "pause":
				g := goalScan{e: f.env}
				if err := g.readPauses(); err != nil {
					t.Fatal(err)
				}
				g.pauseCopy(&goalFile{stat: goalStat(t, f.p(p))})
				if err := g.savePauses(); err != nil {
					t.Fatal(err)
				}
			case "missing":
				if err := os.Rename(f.p(p), f.p("Documents/away")); err != nil {
					t.Fatal(err)
				}
			case "hot-again":
				f.env.InspectionProgress = func(s string, _, _ int) {
					if s == "volumeCompare" {
						f.file(p, 7, 'x')
					}
				}
			}
			if r := atlasTestFind(t, atlasTestRun(t, f, true), "build", recoveryFolder); len(r.Backups) != 0 {
				t.Fatal(change, r)
			}
		})
	}
}
func TestVolumeTaskSubfoldersStayPrivate(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now().Add(time.Hour * 96)
	f.env.Now = func() time.Time { return now }
	parent := ".codex/visualizations/2026/01/12/private-conversation"
	f.file(parent+"/idle-secret/a.dat", 1<<20)
	f.file(parent+"/hot-secret/b.dat", 2<<20)
	full := atlasTestRun(t, f, false)
	raw, _ := json.Marshal(full)
	if strings.Contains(string(raw), "private-conversation") || strings.Contains(string(raw), "idle-secret") {
		t.Fatal("exposed scratch names")
	}
	row := atlasTestFind(t, full, "scratch", ".codex/visualizations")
	if !strings.Contains(row.Detail, "2 处") {
		t.Fatal(row)
	}
	dev, _ := goalVolume(f.env)
	w := volumeWalk{e: f.env, dev: dev, ctx: context.Background(), now: now.Unix(), until: time.Now().Add(time.Minute), out: &VolumeMap{ActivityKnown: true}, open: map[string]bool{pathKey(f.p(parent + "/hot-secret")): true}, buckets: map[volumeKey]*volumeBucket{}}
	a := w.bucket(volumeKey{"home", ".codex/visualizations", "scratch"})
	for _, name := range []string{"idle-secret", "hot-secret"} {
		w.noteScratch(a, f.p(parent+"/"+name), volumeEntry{birth: 1, mod: 1, change: 1, access: 1, private: 1 << 30, uid: uint32(unix.Getuid())})
	}
	w.finishScratch()
	if !strings.Contains(a.Detail, "1 处") || !strings.Contains(a.Detail, "1.00 GiB") {
		t.Fatal(a.Detail)
	}
}
