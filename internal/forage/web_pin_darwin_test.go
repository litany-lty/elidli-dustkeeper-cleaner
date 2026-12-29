package forage

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"dustkeeper/internal/domain"
	"golang.org/x/sys/unix"
)

// Optional local integration test. Only synthetic files in a private temp
// directory, with an ordinary non-locking reader we start and reap here.
func TestWebRealVisibleReader(t *testing.T) {
	if os.Getenv("WHALE_TEST_VISIBLE_READER") != "1" {
		t.Skip("local lsof integration")
	}
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(tmp, "Example", "Cache")
	e := &Env{Home: tmp, Sys: realSystem{}}
	loc := webLocation{app: filepath.Dir(dir), path: dir, http: true}
	original := filepath.Join(dir, "test-entry")
	name := ".dustkeeper-isolated-sample"
	pinned := filepath.Join(dir, name)
	webWrite(t, original, []byte("test"))
	file, err := os.Open(original)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var st unix.Stat_t
	if err := unix.Fstat(int(file.Fd()), &st); err != nil {
		t.Fatal(err)
	}
	f := compilerEntry{id: domain.FileIdentity{Inode: st.Ino, Device: uint64(st.Dev)}}
	check := func(label string, want bool) {
		t.Helper()
		start := time.Now()
		if got := e.webPinIdle(loc, name, f, start.Add(6*time.Second)); got != want {
			t.Fatalf("%s idle=%v want %v", label, got, want)
		}
		t.Log(label, time.Since(start).Round(time.Millisecond))
	}
	withReader := func(path string, run func()) {
		t.Helper()
		reader, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		child := exec.Command("/bin/cat")
		child.ExtraFiles = []*os.File{reader}
		wake, err := child.StdinPipe()
		if err != nil {
			reader.Close()
			t.Fatal(err)
		}
		if err = child.Start(); err != nil {
			reader.Close()
			wake.Close()
			t.Fatal(err)
		}
		reader.Close()
		defer func() {
			wake.Close()
			if e := child.Wait(); e != nil {
				t.Error(e)
			}
		}()
		run()
	}
	withReader(original, func() {
		if err := os.Rename(original, pinned); err != nil {
			t.Fatal(err)
		}
		check("original reader survives rename", false)
	})
	check("only own descriptor", true)
	neighbor := filepath.Join(loc.app, "other")
	webWrite(t, neighbor, []byte("active"))
	withReader(neighbor, func() { check("app reopened", false) })
	check("app closed again", true)
}
