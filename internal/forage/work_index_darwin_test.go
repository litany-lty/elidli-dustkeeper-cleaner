package forage

import (
	"bytes"
	"compress/zlib"
	"context"
	"encoding/binary"
	"fmt"
	"golang.org/x/sys/unix"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Build the seven length-delimited records without requiring an IDE, a
// compiler or any network access on the machine running the tests.
func labClang(t *testing.T) (*fixture, string) {
	t.Helper()
	f, _ := goalSetup(t)
	now := time.Now().Add(15 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	root := f.p(labProject)
	src := filepath.Join(root, "hello.cc")
	testWrite(t, src, []byte("int sum(int a,int b){return a+b;}\n"))
	db := fmt.Sprintf(`[{"directory":%q,"file":%q,"arguments":["clang++","-c","hello.cc"]}]`, root, src)
	testWrite(t, filepath.Join(root, "compile_commands.json"), []byte(db))
	uri := (&url.URL{Scheme: "file", Path: src}).String()
	payload := "\x00" + uri + "\x00" + src + "\x00"
	var table, body bytes.Buffer
	le := binary.LittleEndian
	table.Write(le.AppendUint32(nil, uint32(len(payload))))
	z := zlib.NewWriter(&table)
	if _, err := z.Write([]byte(payload)); err != nil {
		t.Fatal(err)
	}
	if err := z.Close(); err != nil {
		t.Fatal(err)
	}
	body.WriteString("CdIx")
	for _, k := range []string{"meta", "stri", "symb", "refs", "rela", "srcs", "cmdl"} {
		b := []byte{0, 1, 2}
		if k == "meta" {
			b = le.AppendUint32(nil, 20)
		}
		if k == "stri" {
			b = table.Bytes()
		}
		body.WriteString(k)
		body.Write(le.AppendUint32(nil, uint32(len(b))))
		body.Write(b)
		if len(b)%2 == 1 {
			body.WriteByte(0)
		}
	}
	data := le.AppendUint32([]byte("RIFF"), uint32(body.Len()))
	relative := labProject + "/.cache/clangd/index/hello.cc.1234567890ABCDEF.idx"
	testWrite(t, f.p(relative), append(data, body.Bytes()...))
	return f, relative
}
func TestWorkIndexSafety(t *testing.T) {
	for _, op := range []string{"verified", "active", "lock", "extra", "fake", "truncated", "recent", "manifest", "different-source", "outside", "hardlink", "protected", "bad-format"} {
		t.Run(op, func(t *testing.T) {
			f, p := labClang(t)
			a := auditLab(t, f, 1).Choices[0]
			if a.Kind != "clang" || len(a.Members) != 1 || ValidWorkConsent("clang", "rebuild-index") || ValidWorkConsent("ide", "rebuild-index") {
				t.Fatal(a)
			}
			file := f.p(p)
			src := f.p(labProject + "/hello.cc")
			switch op {
			case "active":
				f.env.Sys = &labBusy{fakeSys: f.sys, path: f.p(labProject)}
			case "lock":
				f.file(labProject+"/.cache/clangd/.lock", 0)
			case "extra":
				f.file(filepath.Dir(p)+"/notes.txt", 100)
			case "fake":
				f.file(filepath.Dir(p)+"/hello.cc.0123456789ABCDEF.idx", 4096)
			case "truncated":
				if err := os.Truncate(file, 64); err != nil {
					t.Fatal(err)
				}
			case "recent":
				f.env.Now = time.Now
			case "manifest":
				testWrite(t, f.p(labProject+"/compile_commands.json"), []byte("[]"))
			case "different-source":
				testWrite(t, src, []byte("int changed;"))
			case "outside":
				if err := os.Rename(src, f.p("renamed.cc")); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(file, f.p("outside")); err != nil {
					t.Fatal(err)
				}
			case "protected":
				f.env.Config.Protect = []string{file}
			case "bad-format":
				b, err := os.ReadFile(file)
				if err != nil {
					t.Fatal(err)
				}
				b[len(b)-10] ^= 1
				testWrite(t, file, b)
			}
			rec, err := ClearWork(context.Background(), f.env, "clang", "rebuild-clangd-index", []string{a.ID}, 1<<55, time.Minute)
			if op == "verified" {
				if err != nil || rec.Files != 1 || rec.Deleted != a.Bytes || len(rec.Completed) != 1 {
					t.Fatal(rec, err)
				}
				for _, q := range []string{src, f.p(labProject + "/compile_commands.json")} {
					if _, e := os.Stat(q); e != nil {
						t.Fatal(e)
					}
				}
			} else {
				if err == nil && (rec.Files != 0 || rec.Deleted != 0) {
					t.Fatal(rec)
				}
				if _, e := os.Stat(file); e != nil {
					t.Fatal(e)
				}
				if op != "different-source" {
					auditLab(t, f, 0)
				}
			}
		})
	}
}
func TestWorkIndexOwnerOnly(t *testing.T) {
	for _, op := range []string{"owner", "active", "history", "mixed", "wrong-ide", "lock", "missing", "malformed", "alias"} {
		t.Run(op, func(t *testing.T) {
			f, _ := goalSetup(t)
			product := "IntelliJIdea2025.2"
			d := f.p("Library/Caches/JetBrains/" + product)
			app := f.p("Applications/IDE.app/Contents")
			testWrite(t, filepath.Join(d, ".home"), []byte(app))
			testWrite(t, filepath.Join(d, ".appinfo"), []byte("protocol.version=1"))
			testWrite(t, filepath.Join(d, "caches", "vfs"), []byte("kept"))
			testWrite(t, filepath.Join(d, "LocalHistory", "changes"), []byte("keep local edits"))
			if op != "missing" {
				if op == "wrong-ide" {
					product += ".9"
				}
				info := fmt.Sprintf(`{"dataDirectoryName":%q,"productCode":"IU","pad":%q}`, product, strings.Repeat("x", 400000))
				testWrite(t, filepath.Join(app, "Resources/product-info.json"), []byte(info))
			}
			index := filepath.Join(d, "index")
			for _, stem := range []string{"IdIndex", "Trigram.Index", "Stubs"} {
				base := filepath.Join(index, strings.ToLower(stem), stem)
				testWrite(t, base+".storage", binary.LittleEndian.AppendUint32(nil, 0x0ebb4c9b))
				testWrite(t, base+".storage.len", binary.BigEndian.AppendUint64(nil, 4))
				testWrite(t, base+".ver", []byte("1234"))
			}
			switch op {
			case "active":
				f.env.Sys = &labBusy{fakeSys: f.sys, path: d}
			case "history":
				testWrite(t, filepath.Join(index, "LocalHistory", "x.storage"), []byte("changes"))
			case "mixed":
				testWrite(t, filepath.Join(index, "stubs", "photo.jpg"), []byte("me"))
			case "lock":
				testWrite(t, filepath.Join(d, ".lock"), []byte("1"))
			case "malformed":
				testWrite(t, filepath.Join(index, "stubs", "Stubs.storage.len"), binary.BigEndian.AppendUint64(nil, 5))
			case "alias":
				if e := os.Symlink(d, filepath.Join(index, "elsewhere")); e != nil {
					t.Fatal(e)
				}
			}
			a := auditLab(t, f, 0)
			if len(a.Observations) != 1 || a.Observations[0].Kind != "ide" || a.Observations[0].State != map[bool]string{true: "owner", false: map[bool]string{true: "active", false: "incomplete"}[op == "active"]}[op == "owner"] {
				t.Fatal(a)
			}
			b, e := os.ReadFile(filepath.Join(d, "LocalHistory", "changes"))
			if e != nil || string(b) != "keep local edits" {
				t.Fatal(e)
			}
		})
	}
}
func TestWorkCargoProof(t *testing.T) {
	for _, op := range []string{"no-index", "mixed", "partial", "marker", "compiler", "manifest", "locked", "outside-index"} {
		t.Run(op, func(t *testing.T) {
			f := labRust(t)
			switch op {
			case "no-index":
				for _, n := range rustIndexes {
					if e := os.Remove(f.p(labSession + "/" + n)); e != nil {
						t.Fatal(e)
					}
				}
			case "mixed":
				f.file(labInc+"/journal.md", 100)
			case "partial":
				if e := os.Remove(f.p(labSession + "/query-cache.bin")); e != nil {
					t.Fatal(e)
				}
			case "marker":
				f.file(labProject+"/Cargo.lock", 100)
			case "compiler":
				f.file(labProject+"/target/.rustc_info.json", 100)
			case "manifest":
				f.file(labProject+"/Cargo.toml", 100)
			case "locked":
				lock, e := os.Open(f.p(labS + ".lock"))
				if e != nil {
					t.Fatal(e)
				}
				defer lock.Close()
				if unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB) != nil {
					t.Fatal("flock")
				}
			case "outside-index":
				if e := os.Link(f.p(labSession+"/dep-graph.bin"), f.p("outside")); e != nil {
					t.Fatal(e)
				}
			}
			a := auditLab(t, f, 0)
			if len(a.Observations) != 1 || a.Observations[0].Kind != "rust" || (op == "no-index") != (a.Observations[0].State == "outputs") {
				t.Fatal(a)
			}
		})
	}
}
