package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestWorkUseSeparateReferences(t *testing.T) {
	link := workExtent{id: 1, clone: 1, size: 2048, bytes: 4096, private: 4096, known: true, links: 2, refs: 1}
	other := link
	other.id = 2
	other.clone = 2
	other.links = 3
	copy1 := workExtent{id: 3, clone: 3, size: 7000, bytes: 8192, known: true, links: 1, refs: 3, all: true}
	copy2 := copy1
	copy2.id = 4
	opaque := workExtent{id: 5, links: 1, bytes: 4096}
	set := usageTally{}
	for _, a := range []workExtent{link, link, other, other, copy1, copy2, opaque} {
		if !set.add(a) {
			t.Fatal("observation")
		}
	}
	if set.add(link) {
		t.Fatal("inconsistent link count")
	}
	seen := set.result("rust", true)
	if seen.Files != 5 || seen.Allocated != 28672 || seen.OutsideClones != 16384 || seen.Unknown != 4096 || seen.InsidePrivate != 4096 || seen.OutsideLinks != 4096 || seen.Linked != 8192 || seen.Private != 0 {
		t.Fatal(seen)
	}
	partial := set.result("rust", false)
	if partial.OutsideClones+partial.OutsideLinks+partial.InsidePrivate != 0 {
		t.Fatal(partial)
	}
	third := copy2
	third.id = 6
	if !set.add(third) || set.result("clones", true).OutsideClones != 0 {
		t.Fatal("every clone inside")
	}
	for _, change := range []string{"ref", "bytes", "size", "private", "unknown"} {
		s := usageTally{}
		s.add(copy1)
		b := copy2
		switch change {
		case "ref":
			b.refs++
		case "bytes":
			b.bytes += 4096
		case "size":
			b.size++
		case "private":
			b.all = false
			b.private = 4096
		case "unknown":
			b.known = false
		}
		if !s.add(b) || s.result("clones", true).OutsideClones != 0 {
			t.Fatal(change)
		}
	}
}

func TestWorkUseNativeAPFS(t *testing.T) {
	f, _ := goalSetup(t)
	inside := f.file("Projects/Box/a", 65536)
	out := f.file("outside", 131072)
	if err := os.Link(inside, f.p("Projects/Box/b")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(out, f.p("Projects/Box/c")); err != nil {
		t.Fatal(err)
	}
	source := f.file("source", 262144)
	if err := unix.Clonefile(source, f.p("Projects/Box/d"), 0); err != nil {
		t.Fatal(err)
	}
	r, err := newWorkRun(context.Background(), f.env, time.Minute, 0, "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.root.Close()
	box := f.p("Projects/Box")
	o := r.usage(box, "clones", 12)
	if !o.Complete || o.Files != 3 || o.Linked != 196608 || o.OutsideLinks != 131072 || o.Private > 0 {
		t.Fatal(o)
	}
	if o.Unknown == 0 && (o.OutsideClones != 262144 || o.InsidePrivate != 65536) {
		t.Fatal(o)
	}
	p := r.usage(box, "clones", 3)
	if p.Complete || p.OutsideClones+p.OutsideLinks+p.InsidePrivate != 0 {
		t.Fatal(p)
	}
	if err := os.Rename(source, f.p("Projects/Box/e")); err != nil {
		t.Fatal(err)
	}
	o = r.usage(box, "clones", 12)
	if !o.Complete || o.OutsideClones != 0 || o.Files != 4 {
		t.Fatal(o)
	}
}

func TestWorkZIPDoesNotRelaxProtection(t *testing.T) {
	for _, op := range []string{"plain", "archive", "metadata", "basename", "changed", "access", "already-shared", "different-task"} {
		t.Run(op, func(t *testing.T) {
			f, g := goalSetup(t)
			f.env.Now = func() time.Time { return time.Now().Add(15 * 24 * time.Hour) }
			g.cutoff = f.env.Now().Add(-goalMinAge).UnixNano()
			var buf bytes.Buffer
			z := zip.NewWriter(&buf)
			for _, name := range []string{"index.html", "media/image.png"} {
				w, err := z.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store})
				if err != nil {
					t.Fatal(err)
				}
				if _, err := w.Write(bytes.Repeat([]byte("x"), 1<<20)); err != nil {
					t.Fatal(err)
				}
			}
			if err := z.Close(); err != nil {
				t.Fatal(err)
			}
			base := f.p("Documents/Sample")
			a := filepath.Join(base, "work", "Preview", "site.zip")
			b := filepath.Join(base, "outputs", "Final", "site.zip")
			switch op {
			case "archive":
				a = filepath.Join(base, "work", "backup", "site.zip")
			case "basename":
				a = filepath.Join(base, "work", "Preview", "variant.zip")
			case "different-task":
				b = f.p("Documents/Second/outputs/Final/site.zip")
			}
			testWrite(t, b, buf.Bytes())
			if op == "already-shared" {
				if err := os.MkdirAll(filepath.Dir(a), 0700); err != nil {
					t.Fatal(err)
				}
				if err := unix.Clonefile(b, a, 0); err != nil {
					t.Fatal(err)
				}
			} else {
				if op == "changed" {
					buf.Bytes()[65536] ^= 1
				}
				testWrite(t, a, buf.Bytes())
			}
			if op == "access" {
				if e := os.Chmod(a, 0640); e != nil {
					t.Fatal(e)
				}
				if e := os.Chmod(b, 0600); e != nil {
					t.Fatal(e)
				}
			}
			if op == "metadata" {
				if e := unix.Setxattr(a, "org.example.attachment", []byte("extra"), 0); e != nil {
					t.Fatal(e)
				}
			}
			choices := goalOptions(t, g)
			if op == "plain" {
				if len(choices) != 1 || !choices[0].ManualOnly || choices[0].Kind != goalOffline {
					t.Fatalf("%+v", g.plan)
				}
			} else if len(choices) > 0 {
				t.Fatal(choices)
			}
		})
	}
}
