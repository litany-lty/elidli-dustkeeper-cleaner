package forage

import (
	"archive/zip"
	"bytes"
	"dustkeeper/internal/assess"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func holdFixture(t *testing.T, f *fixture, path, kind string) Entry {
	t.Helper()
	entry := stageForReview(t, f, path)
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	l.Entries[0].Kind = kind
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	entry.Kind = kind
	return entry
}

func TestPartialCachesDoNotPromoteWholeGroup(t *testing.T) {
	f := newFixture(t)
	cache := "Library/Caches/OtherBrowser/Default/Cache/Cache_Data/"
	magic := "\x30\x5c\x72\xa7\x1b\x6d\xfb\xfc"
	compilerFixtureFile(f, cache+"index", magic, 64)
	f.file(cache+"index-dir/the-real-index", 256)
	file := cache + "0123456789abcdef_0"
	compilerFixtureFile(f, file, magic, 32768)
	f.file("Library/Caches/OtherBrowser/Default/unrelated.bin", 512)
	entry := holdFixture(t, f, f.p("Library/Caches/OtherBrowser"), KindCache)
	if len(manualReview(t, f).Stored[0].Details) > 0 {
		t.Fatal("hot cache")
	}
	f.env.Now = func() time.Time { return time.Now().Add(5 * 24 * time.Hour) }
	r := manualReview(t, f)
	if r.PriorityBytes != 0 || len(r.Stored[0].Details) != 1 || r.Stored[0].Details[0].Bytes >= entry.Bytes || r.Stored[0].Kind != "keep" {
		t.Fatal(r.Stored)
	}
	f.env.Config.Protect = []string{entry.Bites[0].Stored}
	if len(manualReview(t, f).Stored[0].Details) > 0 {
		t.Fatal("excluded stored path")
	}
	f.env.Config.Protect = nil
	root := filepath.Join(entry.Bites[0].Stored, "Default/Cache/Cache_Data")
	if err := os.WriteFile(filepath.Join(root, filepath.Base(file)), bytes.Repeat([]byte("x"), 32768), 0644); err != nil {
		t.Fatal(err)
	}
	if simpleCachePayload(root, f.env.Now(), time.Now().Add(time.Second)) != 0 || len(manualReview(t, f).Stored[0].Details) != 0 {
		t.Fatal("forged header")
	}
}

func TestGeneratedPackageProof(t *testing.T) {
	for _, alt := range []string{"identical", "tail", "alias", "hardlink", "protected", "other-version", "recent", "active", "unknown", "backup"} {
		t.Run(alt, func(t *testing.T) {
			f := newFixture(t)
			f.env.Now = func() time.Time { return time.Now().Add(96 * time.Hour) }
			rel := "7.2/generated-gradle-jars/gradle-api-7.2.jar"
			a := f.file("temp/new-project/gradle/caches/"+rel, 65536)
			b := f.p(".gradle/caches/" + rel)
			if err := os.MkdirAll(filepath.Dir(b), 0755); err != nil {
				t.Fatal(err)
			}
			obs := assess.OpenObservation{Coverage: "visible_processes_only"}
			switch alt {
			case "alias":
				if err := os.Symlink(a, b); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(a, b); err != nil {
					t.Fatal(err)
				}
			case "other-version":
				f.file(".gradle/caches/7.1/generated-gradle-jars/gradle-api-7.1.jar", 65536)
			default:
				f.file(".gradle/caches/"+rel, 65536)
				switch alt {
				case "protected":
					f.env.Config.Protect = []string{".gradle/caches"}
					if err := f.env.loadProtection(); err != nil {
						t.Fatal(err)
					}
				case "tail":
					data := bytes.Repeat([]byte("x"), 65536)
					data[len(data)-1] = 'z'
					if err := os.WriteFile(b, data, 0600); err != nil {
						t.Fatal(err)
					}
				case "recent":
					f.env.Now = time.Now
				case "active":
					obs.Paths = map[string]bool{a: true}
				case "unknown":
					obs.Coverage = "unknown"
				case "backup":
					f.file("temp/new-project/backup/work", 1024)
				}
			}
			out := reviewTempFixture(f, obs)
			if alt == "identical" {
				if len(out) != 1 || out[0].Kind != "gradle_copy" || out[0].Path != a || out[0].Reference != b {
					t.Fatal(out)
				}
			} else if len(out) != 0 {
				t.Fatal(alt, out)
			}
		})
	}
}

func bundleFixture(id, version, build string) []byte {
	return []byte(fmt.Sprintf("<plist><dict><key>CFBundleIdentifier</key><string>%s</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleExecutable</key><string>Canvas</string><key>CFBundleShortVersionString</key><string>%s</string><key>CFBundleVersion</key><string>%s</string></dict></plist>", id, version, build))
}

func appZIP(t *testing.T, pl []byte, mode string) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	add := func(n string, b []byte) {
		v, err := w.Create(n)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = v.Write(b); err != nil {
			t.Fatal(err)
		}
	}
	name := "Editor.app/Contents/"
	if mode == "escape" {
		name = "../Editor.app/Contents/"
	}
	add(name+"Info.plist", pl)
	if mode != "no-exe" {
		add(name+"MacOS/Canvas", []byte("dummy executable"))
	}
	if mode == "duplicate" {
		add(name+"Info.plist", pl)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestUpdateVersionEvidenceIsNeverADeleteGrant(t *testing.T) {
	for _, tc := range []struct{ version, build, id, why string }{
		{"3.10", "404", "org.test.editor", "版本更高"},
		{"3.9", "302", "org.test.editor", "构建号也一致"},
		{"3.9", "309", "org.test.editor", "构建号不同"},
		{"3.8", "11", "org.test.editor", "更新包较旧"},
		{"3.10", "404", "org.other.editor", "未确认缓存用途"},
	} {
		t.Run(tc.version+tc.build+tc.id, func(t *testing.T) {
			f := newFixture(t)
			pl := bundleFixture("org.test.editor", "3.9", "302")
			installed := "Applications/Editor.app/Contents/"
			bin := f.file(installed+"MacOS/Canvas", 12)
			if err := os.Chmod(bin, 0755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(f.p(installed+"Info.plist"), pl, 0644); err != nil {
				t.Fatal(err)
			}
			data := appZIP(t, bundleFixture(tc.id, tc.version, tc.build), "")
			folder := "Library/Caches/editor-updater"
			for _, name := range []string{"pending/Editor-0.1.zip", "update.zip"} {
				path := f.file(folder+"/"+name, 1)
				if err := os.WriteFile(path, data, 0644); err != nil {
					t.Fatal(err)
				}
			}
			holdFixture(t, f, f.p(folder), KindCache)
			r := manualReview(t, f)
			if r.PriorityBytes != 0 || r.Stored[0].Kind != "keep" || !strings.Contains(r.Stored[0].Reason, tc.why) {
				t.Fatal(r.Stored)
			}
		})
	}
}

func TestArchiveRejections(t *testing.T) {
	f := newFixture(t)
	p := f.file("Downloads/review.zip", 512)
	for _, tc := range []string{"escape", "duplicate", "no-exe", "oversize", "malformed", "links", "truncated"} {
		pl := bundleFixture("org.test.editor", "1.9", "100")
		if tc == "oversize" {
			pl = append(pl, bytes.Repeat([]byte(" "), 600<<10)...)
		}
		if tc == "malformed" {
			pl = []byte("not a plist")
		}
		data := appZIP(t, pl, tc)
		if tc == "truncated" {
			data = data[:len(data)-12]
		}
		if err := os.WriteFile(p, data, 0600); err != nil {
			t.Fatal(err)
		}
		testPath := p
		if tc == "links" {
			testPath = f.p("Downloads/link.zip")
			if err := os.Symlink(p, testPath); err != nil {
				t.Fatal(err)
			}
		}
		if _, ok := readAppArchive(testPath, time.Now().Add(time.Second)); ok {
			t.Fatal(tc)
		}
	}
}

func TestSwiftLookalikeRejected(t *testing.T) {
	f := newFixture(t)
	f.env.Now = func() time.Time { return time.Now().Add(100 * time.Hour) }
	dir := "temp/work/swift-cache"
	pcm := clangCompilerFixture(f, dir, 2048)
	if ev, recent := inspectCompiler(f.env, f.p("temp/work"), f.p(dir), time.Now().Add(time.Second)); recent || ev.Kind != "swift_modules" {
		t.Fatal(ev)
	}
	f.file(pcm, 2048)
	if ev, _ := inspectCompiler(f.env, f.p("temp/work"), f.p(dir), time.Now().Add(time.Second)); ev.Bytes != 0 {
		t.Fatal("replacement accepted")
	}
}

func TestTemporarySQLIsNotALiveDatabase(t *testing.T) {
	f := newFixture(t)
	f.file("temp/work/migrations/001.sql", 128)
	r := DiskReport{}
	r.reviewTemporary(f.env, f.p("temp"), time.Now().Add(time.Second), 1, assess.OpenObservation{Coverage: "visible_processes_only"})
	if len(r.Items) != 1 || !strings.Contains(r.Items[0].Reason, "SQL") || strings.Contains(r.Items[0].Reason, "含数据库") || len(r.Items[0].Evidence) != 0 {
		t.Fatal(r.Items)
	}
}
