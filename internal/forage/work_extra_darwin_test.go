package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTrackProofFinalVeto(t *testing.T) {
	for _, kind := range []string{"full", "lost", "changed", "returning"} {
		t.Run(kind, func(t *testing.T) {
			f, raw, _ := testTrack(t, true)
			a := testTrackAudit(t, f)
			if len(a.Choices) != 1 {
				t.Fatal(a)
			}
			dir := filepath.Join(f.env.DataDir, trackDir)
			if kind == "full" {
				if err := os.MkdirAll(dir, 0700); err != nil {
					t.Fatal(err)
				}
				for n := 0; n < maxTrackRecords; n++ {
					if err := os.WriteFile(filepath.Join(dir, fmt.Sprint(n)), []byte("a"), 0600); err != nil {
						t.Fatal(err)
					}
				}
			}
			if kind == "returning" {
				at := f.env.Now()
				if os.Chtimes(f.p(trackRaw), at, at.Add(-9*24*time.Hour)) != nil {
					t.Fatal("touch")
				}
			}
			trip := false
			probe := func(string) (int64, error) {
				if (kind == "lost" || kind == "changed") && !trip {
					if _, err := os.Lstat(f.p(trackRaw)); os.IsNotExist(err) {
						records, _ := filepath.Glob(filepath.Join(dir, "*.json"))
						if len(records) != 1 {
							t.Fatal("missing receipt")
						}
						if kind == "lost" {
							if os.Rename(records[0], records[0]+".invalid") != nil {
								t.Fatal("rename")
							}
						} else {
							testWrite(t, records[0], []byte("{}"))
						}
						trip = true
					}
				}
				return 1 << 30, nil
			}
			r, err := clearWork(context.Background(), f.env, "stream", []string{a.Choices[0].ID}, 10<<30, time.Minute, probe)
			if err != nil || r.Files != 0 || ((kind == "lost" || kind == "changed") && !trip) {
				t.Fatal(r, err, trip)
			}
			if b, err := os.ReadFile(f.p(trackRaw)); err != nil || !bytes.Equal(raw, b) {
				t.Fatal("no rollback")
			}
		})
	}
}
func TestTrackColdAccess(t *testing.T) {
	f, raw, video := testTrack(t, false)
	for name, b := range map[string][]byte{trackRaw: raw, trackMovie: video} {
		p := f.p(name)
		if os.Remove(p) != nil {
			t.Fatal("fixture")
		}
		testWrite(t, p, b)
		at := time.Now().Add(-8 * 24 * time.Hour)
		if os.Chtimes(p, at, at) != nil {
			t.Fatal("set dates")
		}
	}
	x := goalStat(t, f.p(trackRaw))
	y := goalStat(t, f.p(trackMovie))
	a := testTrackAudit(t, f)
	if x.Atim != goalStat(t, f.p(trackRaw)).Atim || y.Atim != goalStat(t, f.p(trackMovie)).Atim {
		if len(a.Choices) != 0 {
			t.Fatal("activity not vetoed")
		}
	} else if len(a.Choices) != 1 {
		t.Fatal("idle sample rejected", a)
	}
}
func TestRustDebugMapAndArchive(t *testing.T) {
	f := labRust(t)
	mode := f.p(labProject + "/target/debug")
	dir := filepath.Join(mode, "deps")
	stem := "spoon-eebbaaee11223344"
	obj := stem + ".spoon.98764321abcdef12-cgu.02.rcgu.o"
	a := filepath.Join(dir, "lib"+stem+".rlib")
	record := a + "(" + obj + ")"
	names := map[string]rustWitness{}
	rustOSO(names, dir, record)
	if names[obj].archive != a {
		t.Fatal(names)
	}
	for _, s := range []string{"spoon.rcgu.o", "../" + obj, stem + ".mismatch.98764321abcdef12-cgu.02.rcgu.o", obj + ".bak"} {
		if rustObjectStem(s) != "" {
			t.Fatal(s)
		}
	}
	rustOSO(names, dir, filepath.Join(dir, obj))
	rustOSO(names, dir, record)
	if !names[obj].direct || names[obj].archive != "" {
		t.Fatal("direct veto lost")
	}
	var ar bytes.Buffer
	ar.WriteString("!<arch>\n")
	member := func(n string, b []byte) {
		n += strings.Repeat("\x00", 8-len(n)%8)
		fmt.Fprintf(&ar, "%-16s%-12d%-6d%-6d%-8d%-10d`\n", "#1/"+fmt.Sprint(len(n)), 0, 0, 0, 644, len(n)+len(b))
		ar.WriteString(n)
		ar.Write(b)
	}
	le := binary.LittleEndian
	payload := bytes.Repeat([]byte{44}, 320<<10)
	le.PutUint32(payload, 0xfeedfacf)
	le.PutUint32(payload[12:], 1)
	member("lib.rmeta", []byte("test"))
	member(obj, payload)
	testWrite(t, a, ar.Bytes())
	src := filepath.Join(dir, obj)
	testWrite(t, src, payload)
	testWrite(t, strings.TrimSuffix(a, ".rlib")+".rmeta", []byte("test"))
	dep := filepath.Join(dir, stem+".d")
	var text string
	for _, name := range []string{dep, a, strings.TrimSuffix(a, ".rlib") + ".rmeta"} {
		text += name + ": /registry/src/crate/src/lib.rs\n"
	}
	testWrite(t, dep, []byte(text))
	for n := 0; n < ar.Len(); n += 10007 {
		if _, ok := bsdRustMembers(bytes.NewReader(ar.Bytes()), int64(n)); ok {
			t.Fatal("truncated ar", n)
		}
	}
	app := filepath.Join(mode, "spoon")
	mach := make([]byte, 72+len(record)+2)
	for off, val := range map[int]uint32{0: 0xfeedfacf, 4: 0x0100000c, 12: 2, 16: 1, 20: 24, 32: 2, 36: 24, 40: 56, 44: 1, 48: 72, 52: uint32(len(record) + 2), 56: 1} {
		le.PutUint32(mach[off:], val)
	}
	mach[60] = 0x66
	copy(mach[73:], record)
	for n := 0; n < len(mach); n++ {
		if readRustSymbols(bytes.NewReader(mach), int64(n), dir, map[string]rustWitness{}) {
			t.Fatal("truncated symbols", n)
		}
	}
	testWrite(t, app, mach)
	if os.Chmod(app, 0755) != nil {
		t.Fatal("chmod")
	}
	testWrite(t, app+".d", []byte(app+": src/main.rs\n"))
	if _, err := os.ReadFile(src); err != nil {
		t.Fatal(err)
	}
	x := testTrackAudit(t, f)
	var id string
	for _, v := range x.Choices {
		if v.Kind == "rustobj" {
			id = v.ID
		}
	}
	if id == "" {
		t.Fatal(x)
	}
	// A fresh byte in a previously matching archive invalidates the proof.
	altered := bytes.Clone(ar.Bytes())
	altered[len(altered)-1] ^= 1
	testWrite(t, a, altered)
	q, err := clearWork(context.Background(), f.env, "rustobj", []string{id}, 1<<51, time.Minute, func(string) (int64, error) { return 2 << 30, nil })
	if err != nil || q.Files != 0 {
		t.Fatal(q, err)
	}
	if saved, err := os.ReadFile(src); err != nil || !bytes.Equal(saved, payload) {
		t.Fatal("loose object lost")
	}
	member(obj, payload)
	if _, ok := bsdRustMembers(bytes.NewReader(ar.Bytes()), int64(ar.Len())); ok {
		t.Fatal("duplicate member")
	}
}
func TestOnlyKnownBackupMetadata(t *testing.T) {
	b := make([]byte, 163)
	be := binary.BigEndian
	for off, n := range map[int]uint32{0: 0x00051607, 4: 0x00020000, 26: 9, 30: 50, 34: 113, 38: 2, 42: 163, 92: 163, 96: 152, 100: 11, 120: 152, 124: 11} {
		be.PutUint32(b[off:], n)
	}
	copy(b[8:], "Mac OS X        ")
	b[25] = 2
	copy(b[84:], "ATTR")
	b[119] = 1
	b[130] = 21
	copy(b[131:], "com.apple.provenance")
	b[152] = 1
	b[153] = 2
	if !knownAppleDouble(b) {
		t.Fatal("canonical")
	}
	for off := 0; off < 154; off++ {
		c := bytes.Clone(b)
		c[off] ^= 1
		if knownAppleDouble(c) {
			t.Fatal("unaccounted byte", off)
		}
	}
	for _, x := range [][]byte{{0}, {1, 2, 1, 0, 1}, {0x55, 0x58, 8, 0, 0}, {0x55, 0x54, 1, 0, 7}} {
		if knownZIPExtra(x) {
			t.Fatal(x)
		}
	}
	if !knownZIPExtra([]byte{0x55, 0x58, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0}) {
		t.Fatal("ditto extra")
	}
}
func TestCreativeContainerClassification(t *testing.T) {
	f, g := goalSetup(t)
	for _, bad := range []bool{false, true} {
		var buf bytes.Buffer
		z := zip.NewWriter(&buf)
		names := []string{"index.html", "local/skies.png"}
		if bad {
			names = append(names, "../other")
		}
		for _, n := range names {
			w, err := z.CreateHeader(&zip.FileHeader{Name: n, Method: zip.Store})
			if err != nil {
				t.Fatal(err)
			}
			w.Write(bytes.Repeat([]byte("a"), 260<<10))
		}
		if z.Close() != nil {
			t.Fatal("zip")
		}
		p := f.p("demo.zip")
		testWrite(t, p, buf.Bytes())
		q, err := os.Open(p)
		if err != nil {
			t.Fatal(err)
		}
		if (g.creativeType(int(q.Fd()), ".zip", int64(buf.Len())) == goalOffline) == bad {
			t.Fatal("zip", bad)
		}
		q.Close()
	}
	f.env.Now = func() time.Time { return time.Now().Add(15 * 24 * time.Hour) }
	g.cutoff = f.env.Now().Add(-goalMinAge).UnixNano()
	for _, n := range []string{"work/Shot/Scene.blend", "outputs/Final/Scene.blend"} {
		p := f.p("Documents/Sample/" + n)
		testWrite(t, p, append([]byte("BLENDER-v306"), bytes.Repeat([]byte("b"), 2<<20)...))
	}
	plan := goalOptions(t, g)
	if len(plan) != 1 || plan[0].Kind != goalScene || !plan[0].ManualOnly {
		t.Fatalf("%+v %+v", plan, g.plan.Scope)
	}
	testWrite(t, f.p("Documents/Sample/.git/HEAD"), []byte("ref: demo"))
	if len(goalOptions(t, g)) != 0 {
		t.Fatal("tracked workspace")
	}
}
