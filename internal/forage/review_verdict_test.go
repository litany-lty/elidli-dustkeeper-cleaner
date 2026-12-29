package forage

import (
	"crypto/sha512"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func verdictApp(t *testing.T, f *fixture, version string) {
	pl := bundleFixture("org.test.editor", version, "404")
	dir := f.p("Applications/Editor.app/Contents/")
	webWrite(t, filepath.Join(dir, "Info.plist"), pl)
	exe := filepath.Join(dir, "MacOS/Canvas")
	webWrite(t, exe, []byte("just a fixture"))
	if err := os.Chmod(exe, 0755); err != nil {
		t.Fatal(err)
	}
}

func verdictMigration(t *testing.T, root, version string) {
	pl := bundleFixture("org.test.editor", version, "202")
	webWrite(t, filepath.Join(root, "downloads/update.zip"), appZIP(t, pl, ""))
	webWrite(t, filepath.Join(root, "extracted", version+".123", "Editor.app/Contents/Info.plist"), pl)
	for _, name := range []string{"install-in-progress.json", "pending-update.json"} {
		webWrite(t, filepath.Join(root, name), []byte(fmt.Sprintf("{\"version\":%q,\"targetBundleId\":\"org.test.editor\",\"phase\":\"prepared\",\"zipPath\":\"../never-follow.zip\"}", version+".123")))
	}
}
func TestVerdictMigrationNeedsSuccessor(t *testing.T) {
	for _, mode := range []string{"current", "wrong_id", "wrong_phase", "absent", "protected", "invalid", "prior", "mismatch", "link"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			root := f.p("Library/Caches/org.test.editor.BundleMigration")
			verdictApp(t, f, "3.9")
			verdictMigration(t, root, "3.8")
			entry := holdFixture(t, f, root, KindCache)
			if mode != "absent" {
				verdictMigration(t, root, "3.10")
			}
			switch mode {
			case "wrong_id":
				webWrite(t, root+"/pending-update.json", []byte("{\"version\":\"3.10.123\",\"targetBundleId\":\"org.wrong.app\"}"))
			case "wrong_phase":
				webWrite(t, root+"/install-in-progress.json", []byte("{\"version\":\"3.10.123\",\"targetBundleId\":\"org.test.editor\",\"phase\":\"installing\"}"))
			case "invalid":
				webWrite(t, root+"/pending-update.json", []byte("{invalid}"))
			case "protected":
				f.env.Config.Protect = []string{root + "/pending-update.json"}
			case "prior":
				verdictMigration(t, root, "3.7")
			case "mismatch":
				webWrite(t, root+"/extracted/3.10.123/Editor.app/Contents/Info.plist", bundleFixture("org.other.app", "3.10", "202"))
			case "link":
				if err := os.Rename(root, root+".other"); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(root+".other", root); err != nil {
					t.Fatal(err)
				}
			}
			r := manualReview(t, f)
			v := r.Stored[0].Verdict
			if v == nil || (v.Kind == "superseded") != (mode == "current") || r.Stored[0].Kind != "keep" || r.PriorityBytes != 0 || !exists(entry.Bites[0].Stored) {
				t.Fatal(mode, v, r.Stored[0].Reason)
			}
		})
	}
}
func TestVerdictPendingIntegrity(t *testing.T) {
	for _, mode := range []string{"installed", "older", "newer", "digest", "bad-name", "different"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			root := f.p("Library/Caches/editor-updater")
			verdictApp(t, f, "3.9")
			version, want := "3.9", "keep"
			switch mode {
			case "installed":
				want = "installed"
			case "older":
				version, want = "3.7", "superseded"
			case "newer":
				version = "3.10"
			}
			pkg := appZIP(t, bundleFixture("org.test.editor", version, "404"), "")
			webWrite(t, root+"/pending/payload.zip", pkg)
			webWrite(t, root+"/update.zip", pkg)
			if mode == "different" {
				webWrite(t, root+"/update.zip", []byte("not the same"))
			}
			digest := sha512.Sum512(pkg)
			if mode == "digest" {
				digest[3] ^= 0x40
			}
			name := "payload.zip"
			if mode == "bad-name" {
				name = "../payload.zip"
			}
			webWrite(t, root+"/pending/update-info.json", []byte(fmt.Sprintf("{\"fileName\":%q,\"sha512\":%q}", name, base64.StdEncoding.EncodeToString(digest[:]))))
			holdFixture(t, f, root, KindCache)
			r := manualReview(t, f)
			v := r.Stored[0].Verdict
			if v == nil || v.Kind != want || r.Stored[0].Kind != "keep" || r.PriorityBytes != 0 {
				t.Fatal(mode, v, r.Stored[0].Reason)
			}
		})
	}
}
func TestVerdictUnrelatedSameContent(t *testing.T) {
	f := idleFixture(t)
	entry := stageForReview(t, f, f.file("Desktop/first.mov", 108244))
	keeper := f.file("Desktop/second.mov", 108244)
	archiveAdvance(f, 10*archiveDay)
	result := manualReview(t, f)
	if got := result.Stored[0].Verdict; got == nil || got.Kind != "equivalent" {
		t.Fatal(got)
	}
	entry.Kind = KindDuplicate
	entry.KeepPath = f.p("Desktop/absent.mov")
	r := StoredAdvice{EntryID: entry.ID, Bytes: entry.Bytes, Reason: "missing", Kind: "keep", inspected: true, Changed: true}
	got := f.env.storedVerdict(&r, entry, result, time.Now().Add(time.Second))
	if got.Kind != "missing" || !exists(keeper) {
		t.Fatal(got)
	}
}
func TestVerdictNestedKeeper(t *testing.T) {
	f := idleFixture(t)
	f.file("tmp/Editor/a.txt", 20480)
	keep := f.file("Downloads/Editor/a.txt", 20480)
	entry := holdFixture(t, f, f.p("tmp"), "temp_dir")
	b := entry.Bites[0]
	if err := os.Chmod(keep, 0600); err != nil {
		t.Fatal(err)
	}
	b.Print.Device++
	ref := filepath.Dir(keep)
	print, _ := fingerprint(ref)
	out := &SpaceReview{Stored: []StoredAdvice{{Reference: ref, Kind: "verified_copy", checked: print}}}
	probe := func() *StoredVerdict { return f.env.nestedKeeper(b, out, time.Now().Add(3*time.Second)) }
	if v := probe(); v == nil || v.EvidenceBytes != entry.Bytes || !strings.Contains(v.Note, "逐一相同") {
		t.Fatal(v)
	}
	f.file("Downloads/Editor/a.txt", 20480, 'z')
	if v := probe(); v != nil {
		t.Fatal("same size mismatch", v)
	}
	f.file("Downloads/Editor/a.txt", 20480)
	webWrite(t, filepath.Join(b.Stored, "hidden.data"), []byte("extra"))
	if v := probe(); v != nil {
		t.Fatal("extra file", v)
	}
}

func TestVerdictPeersAreNotKeepers(t *testing.T) {
	for _, mode := range []string{"match", "tail", "different", "linked", "protected"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			a := sha512.Sum512([]byte("archive"))
			entries := []Entry{}
			out := &SpaceReview{}
			for i := 0; i < 2; i++ {
				folder := fmt.Sprintf("pkg/%d/stored", i)
				if mode == "different" && i == 1 {
					a[3]++
				}
				f.file(folder+"/pkg/assets/public.js", 142000)
				p := f.p(folder + "/pkg/assets/public.js")
				if mode == "tail" && i == 1 {
					handle, err := os.OpenFile(p, os.O_WRONLY, 0)
					if err != nil {
						t.Fatal(err)
					}
					if _, err := handle.WriteAt([]byte("z"), 141999); err != nil {
						t.Fatal(err)
					}
					handle.Close()
				}
				if mode == "linked" && i == 1 {
					if err := os.Link(p, f.p("not-an-independent-file")); err != nil {
						t.Fatal(err)
					}
				}
				if mode == "protected" && i == 1 {
					f.env.Config.Protect = []string{p}
					if err := f.env.loadProtection(); err != nil {
						t.Fatal(err)
					}
				}
				lock := fmt.Sprintf("{\"lockfileVersion\":3,\"packages\":{\"node_modules/pkg\":{\"version\":\"1.0\",\"integrity\":\"sha512-%s\"}}}", base64.StdEncoding.EncodeToString(a[:]))
				webWrite(t, f.p(folder+"/.package-lock.json"), []byte(lock))
				b := Bite{Stored: f.p(folder), Orig: f.p(fmt.Sprintf("project/%d/node_modules", i))}
				entries = append(entries, Entry{Kind: KindDeps, Bites: []Bite{b}})
				out.Stored = append(out.Stored, StoredAdvice{Kind: "keep", Path: b.Stored, Bytes: 200000, inspected: true, Judgment: judgment("dependency_match", "", "", 5), Verdict: verdict("keep", "", "", 0)})
			}
			f.env.peerEvidence(out, entries, time.Now().Add(4*time.Second))
			for _, v := range out.Stored {
				if (v.Verdict.Kind == "peer") != (mode == "match") || v.Kind != "keep" {
					t.Fatal(v.Verdict)
				}
			}
		})
	}
}
