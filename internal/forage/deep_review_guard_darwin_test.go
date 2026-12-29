package forage

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Build a scope from the fixture's actual APFS allocation, independently of
// DeepInspect. A file can occupy a different number of bytes than its length.
func deepGuardRef(t *testing.T, f *fixture, rel string) DeepRef {
	t.Helper()
	s := goalStat(t, f.p(rel))
	fd, err := unix.Open(f.p(rel), goalRead, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	a, ok := goalAttributes(fd, s.Ino)
	if !ok {
		t.Fatal("cannot obtain fixture allocation")
	}
	return DeepRef{Path: rel, Inode: s.Ino, Size: s.Size, Modified: s.Mtim.Sec, Changed: s.Ctim.Sec, Private: a.private}
}

func deepGuardScope(t *testing.T, files []DeepRef, refs ...DeepRef) []byte {
	t.Helper()
	b, err := json.Marshal(DeepScope{Schema: DeepSchema, Files: files, References: refs})
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func deepGuardInspect(t *testing.T, f *fixture, payload []byte) *DeepReview {
	t.Helper()
	r, err := DeepInspect(t.Context(), f.env, 15*time.Second, payload)
	if err != nil || r == nil || r.Limited || r.Schema != DeepSchema || r.At != f.env.Now().Unix() {
		t.Fatalf("incomplete fixture report: %+v, %v", r, err)
	}
	return r
}

func TestDeepReviewActivityVeto(t *testing.T) {
	for _, mode := range []string{"busy", "unknown", "resumed"} {
		t.Run(mode, func(t *testing.T) {
			f, _ := goalSetup(t)
			const rel = "Downloads/snapshot.zip"
			f.file(rel, 256<<10)
			ref := deepGuardRef(t, f, rel)
			resumed := false
			f.env.Sys = goalZipSys{fakeSys: f.sys, probe: func(path string) (bool, bool) {
				if path != f.p(rel) {
					return false, true
				}
				return mode == "busy" || resumed, mode != "unknown"
			}}
			f.env.InspectionProgress = func(stage string, _, _ int) {
				if stage == "volumeCheck" && mode == "resumed" {
					resumed = true
				}
			}
			r := deepGuardInspect(t, f, deepGuardScope(t, []DeepRef{ref}))
			if len(r.Rows) != 1 || !r.Rows[0].Busy || len(r.Rows[0].Members) != 1 || r.Rows[0].Members[0].Peer != nil {
				t.Fatalf("active or uncertain item was not isolated: %+v", r)
			}
		})
	}
}

func TestDeepReviewRetainedDuringReview(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.fromDisk = true
	const rel = "Documents/Studio/reel.mov"
	fp, err := fingerprint(f.file(rel, 160<<10))
	if err != nil {
		t.Fatal(err)
	}
	payload := deepGuardScope(t, []DeepRef{deepGuardRef(t, f, rel)})
	if err := os.MkdirAll(f.env.DataDir, 0700); err != nil {
		t.Fatal(err)
	}
	held := false
	f.env.InspectionProgress = func(stage string, _, _ int) {
		if stage == "volumeCheck" && !held {
			if err := writeJSON(filepath.Join(f.env.DataDir, "personal-holds-v1.json"), []string{personalStamp(fp)}); err != nil {
				t.Fatal(err)
			}
			held = true
		}
	}
	r, err := DeepInspect(t.Context(), f.env, 15*time.Second, payload)
	if !held {
		t.Fatal("did not reach the review checkpoint")
	}
	if err != nil && (!errors.Is(err, errWorkChanged) || r != nil) || err == nil && (r == nil || len(r.Rows) != 0 || r.Protected != 1) {
		t.Fatalf("new opt-out failed to veto stale review: %+v, %v", r, err)
	}
	f.env.InspectionProgress = nil
	if r := deepGuardInspect(t, f, payload); len(r.Rows) != 0 || r.Protected != 1 {
		t.Fatalf("stored opt-out was lost: %+v", r)
	}
}

func TestDeepReviewScopeRejection(t *testing.T) {
	f := newFixture(t)
	a := DeepRef{Path: "Downloads/a.zip", Inode: 1, Size: 13, Modified: 1, Changed: 1, Private: 4096}
	scope := func(v DeepRef) []byte { return deepGuardScope(t, []DeepRef{v}) }
	good := scope(a)
	b := a
	b.Path = "Downloads/b.zip"
	c := a
	c.Inode++
	bad := map[string][]byte{
		"empty":           {},
		"trailing":        append(bytes.Clone(good), []byte("{}")...),
		"empty files":     deepGuardScope(t, nil, a),
		"duplicate inode": deepGuardScope(t, []DeepRef{a}, b),
		"duplicate path":  deepGuardScope(t, []DeepRef{a, c}),
		"decision field":  bytes.Replace(good, []byte(`"inode"`), []byte(`"selected":true,"inode"`), 1),
		"duplicate key":   bytes.Replace(good, []byte(`"inode"`), []byte(`"inode":2,"inode"`), 1),
		"case alias":      bytes.Replace(good, []byte(`"path"`), []byte(`"Path"`), 1),
		"wrong schema":    bytes.Replace(good, []byte(DeepSchema), []byte("other"), 1),
	}
	for _, path := range []string{
		"/Downloads/a.zip", "Downloads/../Desktop/a.zip", "Library/a.zip",
		"Downloads/.hidden.mov", "Documents/Kit/node_modules/t.zip", "Downloads/wallet.zip",
		"Downloads/身份证.zip", "Downloads/private key.zip", "Movies/Clip.app/clip.mov",
	} {
		v := a
		v.Path = path
		bad[path] = scope(v)
	}
	for name, payload := range bad {
		t.Run(name, func(t *testing.T) {
			if r, err := DeepInspect(t.Context(), f.env, time.Second, payload); r != nil || !errors.Is(err, errDeepScope) {
				t.Fatalf("invalid scope accepted: %+v, %v", r, err)
			}
		})
	}
}

// Every displayed byte must be traced to exactly one requested file. Reference
// files contribute evidence only, even if a reference is larger than the row.
func deepGuardCheckRows(t *testing.T, r *DeepReview, want ...DeepRef) {
	t.Helper()
	var encoded struct {
		Rows []struct {
			Bytes int64 `json:"bytes"`
		} `json:"rows"`
	}
	raw, err := json.Marshal(r)
	if err != nil || json.Unmarshal(raw, &encoded) != nil || len(encoded.Rows) != len(r.Rows) {
		t.Fatal("invalid desktop report")
	}
	left := make(map[string]DeepRef, len(want))
	for _, item := range want {
		left[item.Path] = item
	}
	for i, row := range r.Rows {
		if len(row.Members) == 0 || i > 0 && row.Bytes > r.Rows[i-1].Bytes {
			t.Fatalf("empty row or incorrect size order at %d: %+v", i, r.Rows)
		}
		var total int64
		for _, m := range row.Members {
			if w, ok := left[m.File.Path]; !ok || w != m.File {
				t.Fatalf("unexpected or repeated member: %+v", m.File)
			}
			delete(left, m.File.Path)
			total += m.File.Private
		}
		if total != row.Bytes || total <= 0 || encoded.Rows[i].Bytes != total {
			t.Fatalf("exclusive bytes: sum %d, row %d, JSON %d", total, row.Bytes, encoded.Rows[i].Bytes)
		}
	}
	if len(left) != 0 {
		t.Fatalf("missing fixture members: %+v", left)
	}
}

func TestDeepReviewExactCopies(t *testing.T) {
	f, _ := goalSetup(t)
	const root = "Movies/Feature/"
	const n = 256<<10 + 13
	makeMovie := func(path string) DeepRef {
		f.file(root+path, n)
		return deepGuardRef(t, f, root+path)
	}
	a, b := makeMovie("a.mp4"), makeMovie("b.mp4")
	output := makeMovie("outputs/reel.mp4")
	different := makeMovie("cut.mp4")
	fd, err := os.OpenFile(f.p(different.Path), os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, err = fd.WriteAt([]byte("y"), n/2)
	if fd.Close() != nil || err != nil {
		t.Fatal("failed to write differing byte")
	}
	different = deepGuardRef(t, f, different.Path)
	files := []DeepRef{b, different, output, a}
	r := deepGuardInspect(t, f, deepGuardScope(t, files))
	deepGuardCheckRows(t, r, files...)
	if r.Requested != 4 || r.Visited != 4 || !r.Activity || len(r.Rows) != 3 || r.Rows[0].Kind != "same" || len(r.Rows[0].Members) != 2 {
		t.Fatalf("wrong proof group: %+v", r)
	}
	for _, row := range r.Rows {
		if row.Folder != "Movies/Feature" || row.Busy {
			t.Fatalf("incorrect project/activity: %+v", row)
		}
		for _, m := range row.Members {
			switch m.File.Path {
			case a.Path, b.Path:
				if row.Kind != "same" || m.Peer == nil || *m.Peer != output || row.Output {
					t.Fatalf("copy lost its surviving output: %+v", row)
				}
			case output.Path:
				if row.Kind != "anchor" || m.Peer != nil || !row.Output {
					t.Fatalf("expected a protected output: %+v", row)
				}
			case different.Path:
				if row.Kind != "video" || m.Peer != nil {
					t.Fatalf("one-byte difference ignored: %+v", row)
				}
			}
		}
	}
	r = deepGuardInspect(t, f, deepGuardScope(t, []DeepRef{b, a}, output))
	deepGuardCheckRows(t, r, a, b)
	if r.Requested != 2 || r.Visited != 3 || len(r.Rows) != 1 || r.Rows[0].Kind != "same" {
		t.Fatalf("reference entered displayed inventory: %+v", r)
	}
	for _, m := range r.Rows[0].Members {
		if m.Peer == nil || *m.Peer != output {
			t.Fatalf("missing proof: %+v", m)
		}
	}
	for _, want := range files {
		if got := deepGuardRef(t, f, want.Path); got != want {
			t.Fatalf("inspection changed %q", want.Path)
		}
	}
	if _, err := os.Lstat(f.env.DataDir); !os.IsNotExist(err) {
		t.Fatal("read-only review wrote app state")
	}
}

func TestDeepReviewDiscoverAndReplay(t *testing.T) {
	f, _ := goalSetup(t)
	makeFile := func(rel string, size int, fill byte) DeepRef {
		f.file(rel, size, fill)
		return deepGuardRef(t, f, rel)
	}
	// Neither archive reaches the discovery threshold alone.
	const root = "Documents/ChatGPT/work/Museum/"
	first := makeFile(root+"early.zip", 17<<20, 'a')
	second := makeFile(root+"later.zip", 16<<20, 'b')
	f.file("Documents/ChatGPT/work/Gallery/small.zip", 512<<10)
	f.file(root+"cache/archive.apk", 256<<10)
	f.file(root+"held.apk", 256<<10)
	f.env.Config.Protect = []string{root + "held.apk"}

	// Same package, same version code, even the same size. A changed DEX
	// excludes the third APK from the group of byte-for-byte matches.
	xml := apkFixtureXML(true, "3.14")
	apk := func(name, salt string) DeepRef {
		rel := "Downloads/" + name + ".apk"
		raw := apkFixtureZip(t, xml, zip.Store, false, salt+strings.Repeat("z", 96<<10))
		if err := os.MkdirAll(filepath.Dir(f.p(rel)), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(f.p(rel), raw, 0600); err != nil {
			t.Fatal(err)
		}
		return deepGuardRef(t, f, rel)
	}
	x, y, other := apk("reader-v1", "a"), apk("reader-v999", "a"), apk("reader-copy", "b")
	files := []DeepRef{first, second, x, y, other}
	for _, payload := range [][]byte{nil, deepGuardScope(t, files)} {
		r := deepGuardInspect(t, f, payload)
		deepGuardCheckRows(t, r, files...)
		if len(r.Rows) != 4 || r.Rows[0].Kind != "archive" || r.Rows[0].Folder != "Documents/ChatGPT/work/Museum" || len(r.Rows[0].Members) != 2 {
			t.Fatalf("incorrect project group: %+v", r)
		}
		var keeper, referenced DeepRef
		for _, row := range r.Rows[1:] {
			if row.Family != "org.example.reader" || row.Folder != "Downloads" || row.Busy || len(row.Members) != 1 {
				t.Fatalf("incorrect APK group: %+v", row)
			}
			m := row.Members[0]
			if m.Code != 73 || m.Version != "3.14" {
				t.Fatalf("filename outweighed manifest: %+v", m)
			}
			switch row.Kind {
			case "sameAPK":
				if m.Peer == nil || *m.Peer == m.File || m.File == other {
					t.Fatalf("invalid duplicate: %+v", m)
				}
				referenced = *m.Peer
			case "anchor":
				if m.File == other || m.Peer != nil {
					t.Fatalf("invalid reference: %+v", m)
				}
				keeper = m.File
			case "latestAPK":
				if m.File != other || m.Peer != nil {
					t.Fatalf("incorrect alternate build: %+v", m)
				}
			default:
				t.Fatalf("unexpected package judgment: %+v", row)
			}
		}
		if referenced != keeper || keeper.Path == "" {
			t.Fatalf("no surviving APK for exact copy: %+v", r)
		}
	}
}

func TestDeepReviewChangedAndProtected(t *testing.T) {
	f, _ := goalSetup(t)
	file := func(rel string) DeepRef {
		f.file(rel, 144<<10)
		return deepGuardRef(t, f, rel)
	}
	held := file("Downloads/Hold/archive.zip")
	f.env.Config.Protect = []string{"Downloads/Hold"}
	moved := file("Downloads/revised.zip")
	if err := os.Rename(f.p(moved.Path), f.p("Downloads/other.zip")); err != nil {
		t.Fatal(err)
	}
	// The replacement has the same length and bytes but a new identity.
	f.file(moved.Path, int(moved.Size))
	hard := file("Downloads/hard.zip")
	if err := os.Link(f.p(hard.Path), f.p("Downloads/link.zip")); err != nil {
		t.Fatal(err)
	}
	symlink := file("Downloads/source.zip")
	symlink.Path = "Downloads/alias.zip"
	if err := os.Symlink(f.p("Downloads/source.zip"), f.p(symlink.Path)); err != nil {
		t.Fatal(err)
	}
	stale := file("Downloads/stale.zip")
	stale.Private++
	files := []DeepRef{held, moved, hard, symlink, stale}
	r := deepGuardInspect(t, f, deepGuardScope(t, files))
	if len(r.Rows) != 0 || r.Protected != 1 || r.Changed != 4 || r.Requested != len(files) {
		t.Fatalf("unsafe or obsolete versions survived: %+v", r)
	}
}

func TestDeepReviewParentLinkDuringReview(t *testing.T) {
	f, _ := goalSetup(t)
	const dir = "Documents/Studio"
	const rel = dir + "/sample.mov"
	f.file(rel, 160<<10)
	p := deepGuardScope(t, []DeepRef{deepGuardRef(t, f, rel)})
	switched := false
	f.env.InspectionProgress = func(stage string, _, _ int) {
		if stage == "volumeCheck" && !switched {
			// Keep the file inode and every time stamp intact, replacing only
			// an ancestor. A leaf-only Lstat would miss this change.
			if err := os.Rename(f.p(dir), f.p(dir+"-moved")); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(f.p(dir+"-moved"), f.p(dir)); err != nil {
				t.Fatal(err)
			}
			switched = true
		}
	}
	r := deepGuardInspect(t, f, p)
	if !switched || len(r.Rows) != 0 || r.Changed != 1 {
		t.Fatalf("late parent alias survived final review: %+v", r)
	}
}

func TestDeepReviewCargoAssets(t *testing.T) {
	f, _ := goalSetup(t)
	const root = "Documents/course/test"
	f.file(root+"/Cargo.toml", 1024)
	f.file(root+"/Cargo.lock", 1024)
	files := []DeepRef{}
	for _, name := range []string{"deps/s1.rmeta", "build/s2.pcm", "deps/s3.o", "build/src/font.ttf", "build/generated.rs", "deps/tool", "deps/libapp.a", "deps/libplugin.dylib"} {
		path := root + "/target/debug/" + name
		f.file(path, 128<<10)
		files = append(files, deepGuardRef(t, f, path))
	}
	r := deepGuardInspect(t, f, deepGuardScope(t, files))
	if len(r.Rows) != 2 || r.Rows[0].Kind != "buildExtra" || len(r.Rows[0].Members) != 5 || r.Rows[1].Kind != "rust" || len(r.Rows[1].Members) != 3 {
		t.Fatalf("Cargo must not treat deployable or custom files as cache: %v", r)
	}
}

func TestDeepReviewScriptNotes(t *testing.T) {
	f, _ := goalSetup(t)
	const root = "Movies/Feature/"
	f.file(root+"short.mp4", 220<<10)
	f.file(root+"outputs/kept.mp4", 220<<10)
	a := deepGuardRef(t, f, root+"short.mp4")
	b := deepGuardRef(t, f, root+"outputs/kept.mp4")
	for fn, data := range map[string]string{"load.py": "load('film/short.mp4')", "other.js": "long-short.mp4 short.mp4x", "private/key.py": "short.mp4", "config.py": "short.mp4", "unsafe.secret.py": "short.mp4", "vendor/code.js": "short.mp4"} {
		p := f.file(root+fn, 1)
		if err := os.WriteFile(p, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(f.p(root+"load.py"), f.p(root+"alias.py")); err != nil {
		t.Fatal(err)
	}
	r := deepGuardInspect(t, f, deepGuardScope(t, []DeepRef{a}, b))
	if len(r.Rows) != 1 || r.Rows[0].Kind != "same" || r.Rows[0].Notes == nil || r.Rows[0].Notes.Scripts != 2 || r.Rows[0].Members[0].Mentions != 1 {
		t.Fatalf("script boundaries, protected paths or references: %+v", r.Rows)
	}
}
func TestDeepReviewDependencies(t *testing.T) {
	f, _ := goalSetup(t)
	const root = "Documents/course/sample/"
	head := "# This file is automatically @generated by Cargo.\nversion = 4\n"
	one := "\n[[package]]\nname = \"leaf\"\nversion = \"1.2.3\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n"
	two := strings.Replace(one, "leaf", "missing", 1)
	if deepCrateList([]byte(head+strings.Replace(one, "leaf", "../escape", 1))) != nil {
		t.Fatal("invalid crate identifier")
	}
	lf := f.file(root+"Cargo.lock", 12)
	if err := os.WriteFile(lf, []byte(head+one+two), 0600); err != nil {
		t.Fatal(err)
	}
	f.file(root+"Cargo.toml", 123)
	f.file(".cargo/registry/src/index.crates.io-0123456789abcdef/leaf-1.2.3/Cargo.toml", 113)
	const item = root + "target/debug/deps/a.rmeta"
	f.file(item, 128<<10)
	r := deepGuardInspect(t, f, deepGuardScope(t, []DeepRef{deepGuardRef(t, f, item)}))
	if len(r.Rows) != 1 || r.Rows[0].Notes == nil {
		t.Fatal("missing local-only lock comparison")
	}
	info := r.Rows[0].Notes
	if !info.Compared || info.Registry != 2 || info.Unconfirmed != 1 {
		t.Fatalf("bad local comparison: %+v", info)
	}
}
