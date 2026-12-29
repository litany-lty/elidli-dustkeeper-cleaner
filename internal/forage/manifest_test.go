package forage

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"dustkeeper/internal/fsops"
)

func TestCompilerVetoWhileIsolated(t *testing.T) {
	f := idleFixture(t)
	cache := "temp/session/build/swift-cache"
	clangCompilerFixture(f, cache, 32<<20)
	idx := f.p(cache + "/ABCD123456/modules.idx")
	original, err := os.Lstat(idx)
	if err != nil {
		t.Fatal(err)
	}
	plan, err := PlanCare(f.env, 8*time.Second)
	if err != nil || len(plan.Choices) != 1 {
		t.Fatal(err)
	}
	isolated := false
	r, err := applyCare(f.env, []string{plan.Choices[0].ID}, 100, 10*time.Second, func(string) (int64, error) {
		tmp, err := filepath.Glob(filepath.Join(filepath.Dir(idx), ".dustkeeper-*"))
		if len(tmp) > 0 {
			isolated = true
			return 102, err
		}
		return 1, err
	})
	if err != nil || !isolated || r.Deleted != 0 || r.Files != 0 || r.Reason != errCareEnough.Error() {
		t.Fatalf("expected an authorized stop before unlink: %+v %v", r, err)
	}
	after, err := os.Lstat(idx)
	if err != nil || !os.SameFile(original, after) {
		t.Fatal("lost the selected index", err)
	}
}

func TestArchiveVetoWhileIsolated(t *testing.T) {
	f := newFixture(t)
	path := f.file("history/cache/old/data", 65536)
	f.file("history/cache/old/index", 4096)
	st, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	root, err := fsops.OpenRoot(f.home)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	until := time.Now().Add(5 * time.Second)
	stored := f.p("history/cache")
	m := measure(stored, until, nil)
	p := &archiveProof{snapshot: m.Print, bytes: diskBytes(st), names: []string{"old/data"}}
	batch, err := prepareArchive(root, Bite{Stored: stored, Bytes: m.Bytes}, p, until)
	if err != nil {
		t.Fatal(err)
	}
	isolated := false
	n, err := batch.clearGroup(root, batch.files[0], until, func() error {
		names, err := filepath.Glob(filepath.Join(filepath.Dir(path), ".dustkeeper-*"))
		if len(names) != 0 {
			isolated = true
			return errArchiveChange
		}
		return err
	})
	if !isolated || err == nil || n != 0 {
		t.Fatal("expected veto after isolation", isolated, n, err)
	}
	after, err := os.Lstat(path)
	if err != nil || !os.SameFile(st, after) {
		t.Fatal("lost archived object", err)
	}
}
