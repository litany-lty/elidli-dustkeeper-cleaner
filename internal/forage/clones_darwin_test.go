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

func TestDuplicateClonePartialSelection(t *testing.T) {
	f := newFixture(t)
	keep := f.file("Desktop/original.tif", int(mb))
	first := f.file("Downloads/copy.tif", int(mb))
	second := f.p("Downloads/clone.tif")
	if err := unix.Clonefile(first, second, 0); err != nil {
		t.Skip("clonefile unavailable", err)
	}
	f.age("Desktop", 2)
	f.age("Downloads", 2)
	group := f.want(f.scan(), "Downloads/copy.tif", TierMaybe, KindDuplicate)
	groups := map[string]string{}
	for _, file := range group.DuplicateFiles {
		groups[file.Path] = file.CloneGroup
	}
	if groups[first] == "" {
		t.Skip("volume does not expose full clone tracking")
	}
	if groups[first] != groups[second] || group.Bytes != mb {
		t.Fatal(group)
	}
	partial, err := selectDuplicates(*group, DuplicateChoice{KeepPath: keep, Paths: []string{first}}, f.home)
	if err != nil || partial.Bytes != 0 {
		t.Fatal(err, partial)
	}
	r, err := chooseGroup(f, group, keep, first)
	if err != nil || len(r.Eaten) != 1 || !exists(second) || !exists(keep) || exists(first) {
		t.Fatal(err, r)
	}
	d, err := Digest(f.env, []string{r.Eaten[0].ID})
	if err != nil || len(d.Digested) != 1 || len(d.Errors) > 0 || !exists(second) || !exists(keep) {
		t.Fatal(err, d)
	}
}
