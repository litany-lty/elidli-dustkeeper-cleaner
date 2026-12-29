package forage

import (
	"os"
	"testing"
	"time"
)

func TestManualWorkActivityCountsSmallFilesAndProtectsProjects(t *testing.T) {
	f := newFixture(t)
	base := chatWork + "/demo/work/"
	a := f.file(base+"film/a.raw", 9<<20)
	b := f.file(base+"film/part/b.raw", 12<<20)
	f.file(codexWork+"/2026-12-01/demo/work/movie/data", 17<<20)
	for _, rel := range []string{"demo/outputs/movie.mp4", "demo/work/outputs/never.dat", "demo/work/film/protected/test", "demo/work/film/.git/large", "demo/work/film/node_modules/big", "demo/work/film/母版/movie", "demo/work/film/a.app/note", "private/note", "demo/work/film/temp"} {
		f.file(chatWork+"/"+rel, 4096)
	}
	if err := os.Link(f.p(base+"film/temp"), f.p(base+"film/temp2")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(a, f.p(base+"film/link")); err != nil {
		t.Fatal(err)
	}
	f.env.Config.Protect = []string{base + "film/protected"}
	report, err := Disk(f.env, 5*time.Second)
	if err != nil || len(report.Items) > 0 || len(report.RecentWork) != 2 {
		t.Fatalf("review: %+v %v", report, err)
	}
	first := report.RecentWork[0]
	if first.Files != 2 || first.Path != f.p(base+"film") || first.LargestPath != b || first.Bytes != measure(a, time.Time{}, nil).Bytes+measure(b, time.Time{}, nil).Bytes {
		t.Fatal(first)
	}
	if exists(f.env.DataDir) {
		t.Fatal("wrote state")
	}
	now := time.Now().Add(25 * time.Hour)
	f.env.Now = func() time.Time { return now }
	report, err = Disk(f.env, 5*time.Second)
	if err != nil || len(report.RecentWork) != 0 {
		t.Fatal(report, err)
	}
}
