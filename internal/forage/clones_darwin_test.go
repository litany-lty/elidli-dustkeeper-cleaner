package forage

import (
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestFullClonesShareOneAllocation(t *testing.T) {
	f := newFixture(t)
	orig := f.file("Movies/source.mp4", 1<<20)
	copy := f.p("Movies/copy.mp4")
	if err := unix.Clonefile(orig, copy, 0); err != nil {
		t.Skip("clonefile unavailable", err)
	}
	other := f.file("Movies/other.mp4", 1<<20, 'b')
	report := func() map[string]string {
		rows, _, _ := largeFiles(f.env, time.Now().Add(3*time.Second), 1<<10)
		groups := map[string]string{}
		for _, item := range rows {
			groups[item.Path] = item.CloneGroup
		}
		return groups
	}
	groups := report()
	if len(groups) != 3 || groups[other] != "" || groups[copy] != groups[orig] {
		t.Fatal(groups)
	}
	if groups[orig] == "" {
		t.Skip("volume does not expose full clone tracking")
	}
	f.file("Movies/copy.mp4", 1<<20, 'c')
	if changed := report(); changed[copy] != "" {
		t.Fatal(changed)
	}
}
