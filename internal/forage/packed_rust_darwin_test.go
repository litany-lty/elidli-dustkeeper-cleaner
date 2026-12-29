package forage

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const sampleBuild = "Documents/Studio/work/Example/build/cargo-output"

func packedLab(t *testing.T, bitcode, static bool) (*fixture, string, string) {
	t.Helper()
	f, _ := goalSetup(t)
	now := time.Now().Add(11 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	root := f.p(sampleBuild)
	base := root
	if bitcode {
		base = filepath.Join(root, "arm64-apple-darwin")
	}
	for _, p := range []string{base, root} {
		testWrite(t, filepath.Join(p, "CACHEDIR.TAG"), []byte("Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n"))
	}
	testWrite(t, filepath.Join(root, ".rustc_info.json"), []byte(`{"rustc_fingerprint":21,"outputs":{"42":{"success":true,"stdout":"rustc 1.90.0 (1234abcde 2025-03-04)\n"}}}`))
	mode := filepath.Join(base, "release")
	for _, n := range []string{".fingerprint", "build"} {
		if err := os.MkdirAll(filepath.Join(mode, n), 0755); err != nil {
			t.Fatal(err)
		}
	}
	testWrite(t, filepath.Join(mode, ".cargo-lock"), nil)
	dir := filepath.Join(mode, "deps")
	src := f.p("Projects/Example/src/lib.rs")
	testWrite(t, src, []byte("pub fn add(){}"))
	stem := "library-0123456789abcdef"
	if err := os.MkdirAll(filepath.Join(mode, ".fingerprint", stem), 0755); err != nil {
		t.Fatal(err)
	}
	name := stem + ".library.123456789abcdef-cgu.01.rcgu.o"
	file := filepath.Join(dir, name)
	lib := filepath.Join(dir, "lib"+stem+".rlib")
	if static {
		lib = strings.TrimSuffix(lib, ".rlib") + ".a"
	}
	dep := filepath.Join(dir, stem+".d")
	names := []string{dep, lib}
	if !static {
		meta := strings.TrimSuffix(lib, ".rlib") + ".rmeta"
		testWrite(t, meta, []byte("metadata"))
		names = append(names, meta)
	}
	records := ""
	for _, n := range names {
		records += n + ": " + src + "\n"
	}
	testWrite(t, dep, []byte(records))
	data := bytes.Repeat([]byte{45}, 300<<10)
	le := binary.LittleEndian
	if bitcode {
		le.PutUint32(data, 0x0b17c0de)
		le.PutUint32(data[4:], 0)
		le.PutUint32(data[8:], 20)
		le.PutUint32(data[12:], uint32(len(data)-28))
		le.PutUint32(data[20:], 0xdec04342)
		clear(data[len(data)-8:])
	} else {
		le.PutUint32(data, 0xfeedfacf)
		le.PutUint32(data[4:], 0x100000c)
		le.PutUint32(data[12:], 1)
	}
	var ar bytes.Buffer
	ar.WriteString("!<arch>\n")
	add := func(n string, b []byte) {
		n += strings.Repeat("\x00", 8-len(n)%8)
		fmt.Fprintf(&ar, "%-16s%-12d%-6d%-6d%-8d%-10d`\n", "#1/"+fmt.Sprint(len(n)), 0, 0, 0, 644, len(n)+len(b))
		ar.WriteString(n)
		ar.Write(b)
	}
	if !static {
		add("lib.rmeta", []byte("metadata"))
	}
	add(name, data)
	testWrite(t, file, data)
	testWrite(t, lib, ar.Bytes())
	return f, file, lib
}
func TestPackedRustRecover(t *testing.T) {
	for _, op := range []string{"bitcode", "object", "static", "modified-library", "occupied", "corrupt-backup", "moved-parent", "permission", "missing-record"} {
		t.Run(op, func(t *testing.T) {
			f, p, lib := packedLab(t, op == "bitcode", op == "static")
			orig, err := os.ReadFile(p)
			if err != nil {
				t.Fatal(err)
			}
			var st unix.Stat_t
			unix.Lstat(p, &st)
			a := auditLab(t, f, 1).Choices[0]
			if a.Kind != "packed" || a.Files != 1 || a.Bytes < 1 || len(a.Members) != 1 {
				t.Fatal(a)
			}
			if ValidWorkConsent("packed", "retain-compiled-archive") {
				t.Fatal("unsafe consent")
			}
			ctx := context.Background()
			rec, err := ClearWork(ctx, f.env, "packed", "keep-library-and-restore-copy", []string{a.ID}, 1<<55, time.Minute)
			if err != nil || rec.Files != 1 || rec.Deleted != a.Bytes {
				t.Fatalf("save %+v %v", rec, err)
			}
			if _, err := os.Stat(p); !os.IsNotExist(err) {
				t.Fatal("not removed")
			}
			rows, err := ListObjects(ctx, f.env, time.Minute)
			if err != nil || len(rows.Rows) != 1 {
				t.Fatalf("index %+v %v", rows, err)
			}
			id := rows.Rows[0].ID
			switch op {
			case "modified-library":
				testWrite(t, lib, []byte("new archive"))
			case "occupied":
				testWrite(t, p, []byte("user replacement"))
			case "corrupt-backup":
				paths, _ := filepath.Glob(filepath.Join(f.env.DataDir, objectStore, "lib-*"))
				if len(paths) != 1 {
					t.Fatal(paths)
				}
				testWrite(t, paths[0], []byte("damaged"))
			case "moved-parent":
				if e := os.Rename(filepath.Dir(p), filepath.Dir(p)+"-old"); e != nil {
					t.Fatal(e)
				}
				if e := os.Mkdir(filepath.Dir(p), 0755); e != nil {
					t.Fatal(e)
				}
			case "permission":
				if e := os.Chmod(filepath.Dir(p), 0777); e != nil {
					t.Fatal(e)
				}
			case "missing-record":
				testWrite(t, filepath.Join(f.env.DataDir, objectStore, id+".json"), []byte("{}"))
			}
			result, err := RestoreObject(ctx, f.env, id, time.Minute)
			if op == "occupied" || op == "corrupt-backup" || op == "moved-parent" || op == "permission" || op == "missing-record" {
				if err == nil || result != nil {
					t.Fatal("unexpected restoration", result)
				}
				if op == "occupied" {
					b, _ := os.ReadFile(p)
					if string(b) != "user replacement" {
						t.Fatal("overwritten")
					}
				}
				return
			}
			if err != nil || !result.Restored {
				t.Fatal(result, err)
			}
			data, err := os.ReadFile(p)
			if err != nil || !bytes.Equal(data, orig) {
				t.Fatal("restored bytes")
			}
			var s unix.Stat_t
			unix.Lstat(p, &s)
			if s.Mode != st.Mode || s.Uid != st.Uid || s.Gid != st.Gid || s.Mtim != st.Mtim || s.Btim != st.Btim {
				t.Fatal("metadata")
			}
			auditLab(t, f, 0) // a restored file is never silently nominated again
			if _, err := RestoreObject(ctx, f.env, id, time.Minute); err == nil {
				t.Fatal("double restore")
			}
		})
	}
}
func TestPackedRustBlockers(t *testing.T) {
	for _, op := range []string{"sidecar", "permission", "attrs", "build", "script", "glob", "fresh", "changed", "alias", "hardlink", "owner", "missing", "revision", "symlink", "tracked", "ref", "cloned", "lock"} {
		t.Run(op, func(t *testing.T) {
			f, file, lib := packedLab(t, false, false)
			id := auditLab(t, f, 1).Choices[0].ID
			repo := filepath.Dir(filepath.Dir(f.p(sampleBuild)))
			var err error
			switch op {
			case "sidecar":
				testWrite(t, filepath.Join(filepath.Dir(file), "note.md"), []byte("mine"))
			case "permission":
				err = os.Chmod(file, 0640)
			case "attrs":
				err = unix.Setxattr(file, "org.demo.meta", []byte("test"), 0)
			case "build":
				f.env.Sys = &labBusy{fakeSys: f.sys, path: repo}
			case "script":
				testWrite(t, filepath.Join(repo, "build.sh"), []byte("cat "+file))
			case "glob":
				testWrite(t, filepath.Join(repo, "scripts/run.py"), []byte("list(root.rglob('*.o'))"))
			case "fresh":
				f.env.Now = time.Now
			case "changed":
				testWrite(t, lib, []byte("new lib"))
			case "alias":
				err = os.Link(lib, lib+"-link")
			case "hardlink":
				err = os.Link(file, f.p("linked"))
			case "owner":
				f.env.Config.Protect = []string{file}
			case "missing":
				err = os.Remove(f.p("Projects/Example/src/lib.rs"))
			case "revision":
				testWrite(t, file, []byte("user data"))
			case "symlink":
				err = os.Rename(lib, lib+".original")
				if err == nil {
					err = os.Symlink(lib+".original", lib)
				}
			case "tracked":
				testWrite(t, filepath.Join(repo, ".git", "index"), []byte("git"))
			case "ref":
				testWrite(t, filepath.Join(filepath.Dir(lib), "consumer.d"), []byte("uses: "+file))
			case "cloned":
				err = unix.Clonefile(file, f.p("clone"), 0)
			case "lock":
				lock, e := os.Open(filepath.Join(filepath.Dir(filepath.Dir(file)), ".cargo-lock"))
				if e != nil {
					t.Fatal(e)
				}
				defer lock.Close()
				err = unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB)
			}
			if err != nil {
				t.Fatal(err)
			}
			auditLab(t, f, 0)
			result, e := ClearWork(context.Background(), f.env, "packed", "keep-library-and-restore-copy", []string{id}, 1<<55, time.Minute)
			if e == nil && result.Files > 0 {
				t.Fatal("stale selection")
			}
			if _, e := os.Stat(file); e != nil {
				t.Fatal(e)
			}
		})
	}
}
