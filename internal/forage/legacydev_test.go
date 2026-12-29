package forage

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

type legacyProbe struct {
	fakeSys
	opened        map[string]time.Time
	busy, unknown string
	onUse         func(string)
}

func (s legacyProbe) Open(p string, _ bool) (bool, bool) { return p == s.busy, p != s.unknown }
func (s legacyProbe) LastUsed(p string) (time.Time, bool) {
	if s.onUse != nil {
		s.onUse(p)
	}
	at, ok := s.opened[p]
	return at, ok
}

func legacyTestHome(t *testing.T) *fixture {
	f := newFixture(t)
	now := time.Now().Add(90 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	f.env.Sys = legacyProbe{fakeSys: f.sys}
	return f
}

func legacyWrite(t *testing.T, p string, b []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, b, 0644); err != nil {
		t.Fatal(err)
	}
}

func legacyTestZip(t *testing.T, pairs ...string) []byte {
	t.Helper()
	var raw bytes.Buffer
	z := zip.NewWriter(&raw)
	for i := 0; i < len(pairs); i += 2 {
		f, err := z.Create(pairs[i])
		if err != nil {
			t.Fatal(err)
		}
		if _, err := f.Write([]byte(pairs[i+1])); err != nil {
			t.Fatal(err)
		}
	}
	if err := z.Close(); err != nil {
		t.Fatal(err)
	}
	return raw.Bytes()
}

func legacyAppJar(t *testing.T, entry string, index int) []byte {
	return legacyTestZip(t,
		"META-INF/MANIFEST.MF", "Manifest-Version: 1.0\r\nMain-Class: org.springframework.boot.loader.launch.JarLauncher\r\nStart-Class: "+entry+"\r\n\r\n",
		"org/springframework/boot/loader/launch/JarLauncher.class", "\xca\xfe\xba\xbe\x00\x00\x00\x3d\x00\x01",
		"BOOT-INF/classes/"+strings.ReplaceAll(entry, ".", "/")+".class", fmt.Sprintf("\xca\xfe\xba\xbe\x00\x00\x00\x3d\x00\x01%d", index))
}

func legacyRuntimeFixture(f *fixture, project, dir string, digits int) []string {
	t := f.t
	legacyWrite(t, f.p(project+"/pom.xml"), []byte("<project><artifactId>sample-server</artifactId><version>1.2</version></project>"))
	var files []string
	for i := 0; i < 5; i++ {
		b := legacyAppJar(t, "demo.Server", i)
		h := sha256.Sum256(b)
		p := f.p(project + "/" + dir + "/sample-server-" + hex.EncodeToString(h[:])[:digits] + ".jar")
		legacyWrite(t, p, b)
		stamp := time.Now().Add(time.Duration(i-10) * 24 * time.Hour)
		if err := os.Chtimes(p, stamp, stamp); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			legacyWrite(t, f.p(project+"/target/sample-server-1.2.jar"), b)
		}
		files = append(files, p)
	}
	return files
}

func legacyRead(t *testing.T, f *fixture) *LegacyDevReport {
	t.Helper()
	report, err := ReviewLegacyDev(f.env, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if !report.ReadOnly || report.Partial || report.Groups != len(report.Items) {
		t.Fatalf("unexpected scope %+v", report)
	}
	return report
}

func legacySnapshot(t *testing.T, root string) map[string]Fingerprint {
	t.Helper()
	m := map[string]Fingerprint{}
	if err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		m[p] = filePrint(p, info)
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	return m
}

func TestLegacyDevReportIsReadOnlyAndKeepsRollback(t *testing.T) {
	f := legacyTestHome(t)
	a := legacyRuntimeFixture(f, "Documents/工具箱", ".local/runtime/local/releases", 16)
	b := legacyRuntimeFixture(f, "IdeaProjects/test-server", ".run-runtime", 64)
	f.env.Config.ProjectRoots = []string{"IdeaProjects", "~/Documents/工具箱", "~/Documents"}
	f.env.Sys = legacyProbe{fakeSys: f.sys, opened: map[string]time.Time{a[1]: f.env.Now().Add(-31 * 24 * time.Hour)}}
	legacyRuntimeFixture(f, "Documents/工具箱", ".local/runtime/production/releases", 16)
	legacyRuntimeFixture(f, ".ssh/private", ".run-runtime", 64)
	f.env.Config.ProjectRoots = append(f.env.Config.ProjectRoots, ".ssh")
	before := legacySnapshot(t, f.home)
	report := legacyRead(t, f)
	if !reflect.DeepEqual(before, legacySnapshot(t, f.home)) || exists(f.env.DataDir) {
		t.Fatal("changed files or created app state")
	}
	if report.Groups != 2 || report.Skipped != 8 {
		t.Fatalf("kept versions: %+v", report)
	}
	var total int64
	for _, item := range report.Items {
		if item.Kind != "runtime_jar" || item.Path != a[1] && item.Path != b[1] || len(item.Evidence) < 2 || item.Bytes <= 0 ||
			item.Files != 1 || item.IdleDays < 30 || item.Path == a[1] && item.IdleDays != 31 {
			t.Fatalf("bad item: %+v", item)
		}
		data, err := os.ReadFile(item.Path)
		if err != nil {
			t.Fatal(err)
		}
		if item.Fingerprint != fmt.Sprintf("%x", sha256.Sum256(data)) {
			t.Fatal("not full sha256")
		}
		total += item.Bytes
	}
	bs, err := json.Marshal(report)
	if err != nil || report.Bytes != total || bytes.Contains(bs, []byte("\"id\":")) || !bytes.Contains(bs, []byte("\"read_only\":true")) {
		t.Fatalf("unexpected authorization or totals %s", bs)
	}
}

func TestLegacyDevRuntimeVetoes(t *testing.T) {
	const project = "workspace/service"
	const target = project + "/target/sample-server-1.2.jar"
	for _, name := range []string{"mismatch", "otherEntry", "targetMissing", "otherTarget", "symlink", "hardlink", "tie", "busy", "unknown", "recent", "opened", "protected", "restored", "renamedRestore", "ignored", "inProgress", "missingGit", "changedDuringRead", "targetChanged", "lateChange", "currentMarker", "invalidPom", "unsafeZip"} {
		t.Run(name, func(t *testing.T) {
			f := legacyTestHome(t)
			j := legacyRuntimeFixture(f, project, ".run-runtime", 64)
			p := j[1]
			setTime := func(p string, at time.Time) {
				t.Helper()
				if err := os.Chtimes(p, at, at); err != nil {
					t.Fatal(err)
				}
			}
			when := time.Now().Add(-9 * 24 * time.Hour)
			switch name {
			case "mismatch":
				legacyWrite(t, p, legacyAppJar(t, "demo.Server", 99))
				setTime(p, when)
			case "otherEntry", "unsafeZip":
				b := legacyAppJar(t, "demo.Another", 10)
				if name == "unsafeZip" {
					b = legacyTestZip(t, "../evil", "bad")
				}
				q := filepath.Join(filepath.Dir(p), fmt.Sprintf("sample-server-%x.jar", sha256.Sum256(b)))
				if err := os.Rename(p, q); err != nil {
					t.Fatal(err)
				}
				legacyWrite(t, q, b)
				setTime(q, when)
			case "targetMissing":
				if err := os.Rename(f.p(target), f.p("held.jar")); err != nil {
					t.Fatal(err)
				}
			case "otherTarget":
				f.file(project+"/target/another.jar", 128)
			case "symlink":
				if err := os.Symlink(p, f.p(project+"/.run-runtime/current.jar")); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(p, f.p("also.jar")); err != nil {
					t.Fatal(err)
				}
			case "tie":
				info, _ := os.Stat(j[2])
				setTime(p, info.ModTime())
			case "busy":
				f.env.Sys = legacyProbe{busy: p}
			case "unknown":
				f.env.Sys = legacyProbe{unknown: p}
			case "recent":
				if err := os.Chtimes(p, f.env.Now().Add(-time.Hour), when); err != nil {
					t.Fatal(err)
				}
			case "opened":
				f.env.Sys = legacyProbe{opened: map[string]time.Time{p: f.env.Now().Add(-29 * 24 * time.Hour)}}
			case "protected":
				f.env.Config.Protect = []string{p}
			case "restored", "renamedRestore", "inProgress":
				fp, _ := fingerprint(p)
				orig := p
				if name == "renamedRestore" {
					orig = f.p("original.jar")
					fp.Path = orig
				}
				entry := Entry{ID: "prior", State: StateSpat, Bites: []Bite{{Orig: orig, RestoredTo: orig, Print: fp, Gone: true}}}
				if name == "inProgress" {
					entry.State = StateInStomach
					entry.Bites[0].RestoredTo = ""
					entry.Bites[0].Gone = false
					entry.Bites[0].Print.Tree = "held"
				}
				if err := saveLedger(f.env, &Ledger{[]Entry{entry}}); err != nil {
					t.Fatal(err)
				}
			case "ignored":
				if err := writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{p: {Count: 1}}}); err != nil {
					t.Fatal(err)
				}
			case "missingGit":
				f.file(project+"/.git/HEAD", 99)
			case "changedDuringRead", "targetChanged", "lateChange":
				f.env.Sys = legacyProbe{onUse: func(path string) {
					if path == p {
						switch name {
						case "targetChanged":
							legacyWrite(t, f.p(target), []byte("changed"))
						case "lateChange":
							legacyWrite(t, filepath.Join(filepath.Dir(p), "new.jar"), []byte("changed"))
						default:
							legacyWrite(t, p, []byte("changed"))
						}
					}
				}}
			case "currentMarker":
				f.file(project+"/.run-runtime/current", 20)
			case "invalidPom":
				f.file(project+"/pom.xml", 8)
			}
			if out := legacyRead(t, f); out.Groups != 0 || out.Bytes != 0 {
				t.Fatalf("unsafe suggestion: %+v", out)
			}
		})
	}
}

func TestLegacyDevGitIndexAndHead(t *testing.T) {
	if _, err := os.Stat("/usr/bin/git"); err != nil {
		t.Skip("git unavailable")
	}
	f := legacyTestHome(t)
	const project = "dev/sample"
	jars := legacyRuntimeFixture(f, project, ".run-runtime", 16)
	git := func(args ...string) {
		t.Helper()
		cmd := exec.Command("/usr/bin/git", args...)
		cmd.Dir = f.p(project)
		cmd.Env = []string{"HOME=" + f.home, "PATH=/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_ALLOW_PROTOCOL=", "GIT_AUTHOR_NAME=test", "GIT_AUTHOR_EMAIL=test@example.invalid", "GIT_COMMITTER_NAME=test", "GIT_COMMITTER_EMAIL=test@example.invalid"}
		if data, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("synthetic checkout: %v %s", err, data)
		}
	}
	git("init", "--quiet")
	git("add", "pom.xml")
	git("commit", "--quiet", "-m", "fixture")
	before := legacySnapshot(t, f.home)
	if out := legacyRead(t, f); out.Groups != 1 || out.Items[0].Path != jars[1] {
		t.Fatalf("untracked build: %+v", out)
	}
	if !reflect.DeepEqual(before, legacySnapshot(t, f.home)) {
		t.Fatal("observer modified repository")
	}
	git("add", "--", jars[1])
	if out := legacyRead(t, f); out.Groups != 0 {
		t.Fatal("offered tracked build")
	}
	git("commit", "--quiet", "-m", "track")
	git("rm", "--cached", "--", jars[1])
	if out := legacyRead(t, f); out.Groups != 0 {
		t.Fatal("offered file still tracked in HEAD")
	}
}

const (
	legacyTestApp    = "Applications/IntelliJ IDEA.app/Contents/"
	legacyTestIDE    = "Library/Application Support/JetBrains/"
	legacyTestOld    = legacyTestIDE + "IntelliJIdea2025.9/plugins/Legacy Tools"
	legacyTestActive = legacyTestIDE + "IntelliJIdea2025.10/plugins/Tools"
)

func legacyDescriptor(t *testing.T, id string, version string) []byte {
	return legacyTestZip(t, "META-INF/plugin.xml", "<idea-plugin><id>"+id+"</id><name>Tools</name><version>"+version+"</version></idea-plugin>", "test/Entrypoint.class", "\xca\xfe\xba\xbe\x00\x00\x00\x3d\x00\x01")
}

func legacyIDEFixture(f *fixture) {
	t := f.t
	legacyWrite(t, f.p(legacyTestApp+"Info.plist"), []byte("<plist><dict><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleIdentifier</key><string>com.jetbrains.intellij</string><key>CFBundleShortVersionString</key><string>2025.10.1</string><key>CFBundleVersion</key><string>900.1.2</string><key>CFBundleExecutable</key><string>idea</string></dict></plist>"))
	legacyWrite(t, f.p(legacyTestApp+"Resources/product-info.json"), []byte("{\"productCode\":\"IU\",\"version\":\"2025.10.1\",\"dataDirectoryName\":\"IntelliJIdea2025.10\"}"))
	exe := f.file(legacyTestApp+"MacOS/idea", 64)
	if err := os.Chmod(exe, 0755); err != nil {
		t.Fatal(err)
	}
	legacyWrite(t, f.p(legacyTestActive+"/lib/plugin.jar"), legacyDescriptor(t, "demo.id", "2"))
	legacyWrite(t, f.p(legacyTestOld+"/lib/plugin.jar"), legacyDescriptor(t, "demo.id", "1"))
	legacyWrite(t, f.p(legacyTestOld+"/lib/helper.jar"), legacyTestZip(t, "test/Helper.class", "\xca\xfe\xba\xbe\x00\x00\x00\x3d\x00\x01"))
	lib := make([]byte, 128)
	copy(lib, []byte{0xcf, 0xfa, 0xed, 0xfe})
	lib[12] = 6
	legacyWrite(t, f.p(legacyTestOld+"/lib/arm64/helper.dylib"), lib)
}

func TestLegacyDevPluginGroupIncludesEveryMember(t *testing.T) {
	f := legacyTestHome(t)
	legacyIDEFixture(f)
	latest := f.env.Now().Add(-30 * 24 * time.Hour)
	f.env.Sys = legacyProbe{opened: map[string]time.Time{f.p(legacyTestOld + "/lib/arm64/helper.dylib"): latest}}
	f.file(legacyTestIDE+"IntelliJIdea2025.9/options/options.xml", 10)
	f.file(legacyTestIDE+"IntelliJIdea2025.9/plugins/Settings/state.json", 50)
	f.file(legacyTestIDE+"IntelliJIdea2025.10/options/options.xml", 20)
	before := legacySnapshot(t, f.home)
	out := legacyRead(t, f)
	if !reflect.DeepEqual(before, legacySnapshot(t, f.home)) {
		t.Fatal("changed state")
	}
	if out.Groups != 1 || out.Skipped < 1 {
		t.Fatalf("plugin selection %+v", out)
	}
	item := out.Items[0]
	if item.Path != f.p(legacyTestOld) || item.Files != 3 || item.Bytes <= 0 || item.Bytes != out.Bytes || item.Kind != "ide_plugin" || len(item.Fingerprint) != 64 || item.IdleDays != 30 || !item.Latest.Equal(latest) {
		t.Fatalf("incomplete group %+v", item)
	}
}

func TestLegacyDevPluginVetoes(t *testing.T) {
	for _, name := range []string{"currentLink", "oldLink", "hardlink", "userData", "hidden", "wrongID", "busyChild", "newNative", "recentUse", "invalidJar", "corruptLibrary", "protected", "git", "invalidApp", "wrongVersion", "otherInstall", "unknownConfig", "newerProfile", "currentChanged", "groupChanged", "oldUnavailable", "noDescriptor"} {
		t.Run(name, func(t *testing.T) {
			f := legacyTestHome(t)
			legacyIDEFixture(f)
			plugin := f.p(legacyTestOld + "/lib/plugin.jar")
			library := f.p(legacyTestOld + "/lib/arm64/helper.dylib")
			active := f.p(legacyTestActive + "/lib/plugin.jar")
			switch name {
			case "currentLink":
				if err := os.Symlink(plugin, f.p(legacyTestActive+"/lib/copy.jar")); err != nil {
					t.Fatal(err)
				}
			case "oldLink":
				if err := os.Symlink(active, f.p(legacyTestOld+"/lib/another.jar")); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(plugin, f.p("elsewhere.jar")); err != nil {
					t.Fatal(err)
				}
			case "userData":
				f.file(legacyTestOld+"/lib/key.xml", 42)
			case "hidden":
				f.file(legacyTestOld+"/lib/.cache", 8)
			case "wrongID":
				legacyWrite(t, active, legacyDescriptor(t, "other.id", "2"))
			case "busyChild":
				f.env.Sys = legacyProbe{busy: library}
			case "newNative":
				if err := os.Chtimes(library, f.env.Now(), time.Now()); err != nil {
					t.Fatal(err)
				}
			case "recentUse":
				f.env.Sys = legacyProbe{opened: map[string]time.Time{library: f.env.Now().Add(-legacyQuiet + 1)}}
			case "invalidJar":
				legacyWrite(t, plugin, []byte("not a jar"))
			case "corruptLibrary":
				legacyWrite(t, library, []byte("settings"))
			case "protected":
				f.env.Config.Protect = []string{library}
			case "git":
				f.file(legacyTestIDE+"IntelliJIdea2025.9/.git/HEAD", 128)
			case "invalidApp":
				f.file(legacyTestApp+"Info.plist", 128)
			case "wrongVersion":
				legacyWrite(t, f.p(legacyTestApp+"Resources/product-info.json"), []byte("{\"productCode\":\"IU\",\"version\":\"2025.8\",\"dataDirectoryName\":\"IntelliJIdea2025.8\"}"))
			case "otherInstall":
				f.file("Applications/IntelliJ IDEA 2025.app/Contents/MacOS/idea", 90)
			case "unknownConfig":
				f.file(legacyTestIDE+"IntelliJIdea2025.10/idea.properties", 64)
			case "newerProfile":
				f.file(legacyTestIDE+"IntelliJIdea2026.1/plugins/.index", 8)
			case "currentChanged", "groupChanged":
				f.env.Sys = legacyProbe{onUse: func(p string) {
					if p == plugin {
						if name == "currentChanged" {
							legacyWrite(t, active, []byte("replaced"))
						} else {
							f.file(legacyTestOld+"/secret.txt", 8)
						}
					}
				}}
			case "oldUnavailable":
				if err := os.Chmod(library, 0); err != nil {
					t.Fatal(err)
				}
			case "noDescriptor":
				legacyWrite(t, plugin, legacyTestZip(t, "test/Class.class", "\xca\xfe\xba\xbe\x00\x00\x00\x3d\x00\x01"))
			}
			if out := legacyRead(t, f); out.Groups != 0 || out.Bytes != 0 {
				t.Fatalf("unsafe plugin: %+v", out)
			}
		})
	}
}

func TestLegacyDevBoundsAndProtectionChanges(t *testing.T) {
	f := legacyTestHome(t)
	legacyRuntimeFixture(f, "projects/demo", ".run-runtime", 16)
	if _, err := ReviewLegacyDev(f.env, 0); err == nil {
		t.Fatal("accepted zero budget")
	}
	out, err := ReviewLegacyDev(f.env, time.Nanosecond)
	if err != nil || !out.Partial || out.Groups != 0 {
		t.Fatalf("budget %+v %v", out, err)
	}
	f.env.Sys = legacyProbe{onUse: func(p string) {
		if err := writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{p: {Always: true}}}); err != nil {
			t.Fatal(err)
		}
	}}
	if report, err := ReviewLegacyDev(f.env, time.Second); err == nil || report != nil {
		t.Fatalf("stale protection snapshot %+v", report)
	}
}

type legacyLateUse struct {
	legacyProbe
	want   string
	calls  int
	change func()
}

func (s *legacyLateUse) Open(p string, dir bool) (bool, bool) {
	if p == s.want {
		s.calls++
		if s.calls == 3 {
			if s.change == nil {
				return true, true
			}
			s.change()
		}
	}
	return false, true
}
func TestLegacyDevRechecksBeforeReturning(t *testing.T) {
	for _, name := range []string{"reopened", "retainedChanged", "currentChanged", "pluginReopened", "newCheckout"} {
		t.Run(name, func(t *testing.T) {
			f := legacyTestHome(t)
			probe := &legacyLateUse{}
			f.env.Sys = probe
			switch name {
			case "reopened", "retainedChanged", "newCheckout":
				p := legacyRuntimeFixture(f, "workspace/demo", ".run-runtime", 16)
				probe.want = p[1]
				if name == "newCheckout" {
					probe.change = func() { f.file("workspace/demo/.git/HEAD", 32) }
				}
				if name == "retainedChanged" {
					probe.change = func() { legacyWrite(t, p[4], []byte("rebuilt")) }
				}
			case "currentChanged", "pluginReopened":
				legacyIDEFixture(f)
				probe.want = f.p(legacyTestOld)
				if name == "currentChanged" {
					probe.change = func() { legacyWrite(t, f.p(legacyTestActive+"/lib/plugin.jar"), []byte("replaced")) }
				}
			}
			if out := legacyRead(t, f); out.Groups != 0 || out.Bytes != 0 || probe.calls != 3 {
				t.Fatalf("stale group after %d probes %+v", probe.calls, out)
			}
		})
	}
}

func TestLegacyDevRejectsFilesByContent(t *testing.T) {
	f := legacyTestHome(t)
	p := f.p("fake.dylib")
	legacyWrite(t, p, append([]byte{0xca, 0xfe, 0xba, 0xbe}, make([]byte, 124)...))
	fp, _ := fingerprint(p)
	if legacyNative(fp) {
		t.Fatal("class magic is not an Apple dylib")
	}
	for _, name := range []string{"fake.dll", "fake.so"} {
		p = f.p(name)
		legacyWrite(t, p, append([]byte("MZ"), make([]byte, 126)...))
		fp, _ = fingerprint(p)
		if legacyNative(fp) {
			t.Fatal("incomplete executable header")
		}
	}
	app := legacyTestZip(t, "META-INF/MANIFEST.MF", "Manifest-Version: 1.0\nMain-Class: demo.Server\n\n", "demo/Server.class", "not a class")
	z, err := zip.NewReader(bytes.NewReader(app), int64(len(app)))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := legacyLaunch(z); ok {
		t.Fatal("accepted ordinary ZIP as an executable JAR")
	}
}
