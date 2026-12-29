package forage

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func writeReviewExample(t *testing.T, f *fixture, name string, data []byte) string {
	t.Helper()
	p := f.file(goalProject+name, 1)
	if err := os.WriteFile(p, data, 0644); err != nil {
		t.Fatal(err)
	}
	return p
}
func artifactDataForTest() []byte {
	header := "\x93NUMPY\x01\x00\x76\x00{'descr': '<f4', 'fortran_order': False, 'shape': (262144,), }"
	return append([]byte(header+strings.Repeat(" ", 127-len(header))+"\n"), make([]byte, 1<<20)...)
}

func TestArtifactRepeatedArrayNeverDeletesPath(t *testing.T) {
	f, g := goalSetup(t)
	data := artifactDataForTest()
	a := writeReviewExample(t, f, "work/job/a/grid.npy", data)
	b := writeReviewExample(t, f, "work/job/b/grid.npy", data)
	c := writeReviewExample(t, f, "work/other/backup/grid.npy", data)
	goalExpect(t, g, 0)
	now := time.Now().Add(9 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	g.cutoff = now.Add(-goalMinAge).UnixNano()
	m := goalExpect(t, g, 1)[0]
	if !m.ManualOnly || m.Kind != goalArray || m.Path != b || m.Keep != a {
		t.Fatalf("%#v", m)
	}
	before := goalStat(t, b)
	other := goalStat(t, c)
	receipt, err := ShareGoal(context.Background(), f.env, []string{m.ID}, 1<<60, time.Minute)
	if err != nil || receipt.Pending || receipt.Shared != before.Blocks*512 || len(receipt.Done) != 1 {
		t.Fatalf("unexpected share %+v %v", receipt, err)
	}
	if goalStat(t, b).Ino == before.Ino || !goalSame(other, goalStat(t, c)) {
		t.Fatal("incorrect scope")
	}
	if os.WriteFile(b, []byte("only this copy"), 0644) != nil {
		t.Fatal("write")
	}
	if got, err := os.ReadFile(a); err != nil || !bytes.Equal(got, data) {
		t.Fatal("keeper followed edit")
	}
}
func TestArtifactRefusals(t *testing.T) {
	for _, tt := range []struct {
		name, first, second string
		isReport, bad       bool
		want                int
	}{
		{"object", "work/a/x.npy", "work/b/x.npy", false, true, 0},
		{"different-role", "work/a/weights/x.npy", "work/b/x.npy", false, false, 0},
		{"weights", "work/a/weights.npy", "work/b/weights.npy", false, false, 0},
		{"version", "work/a/备份-2025/x.npy", "work/b/x.npy", false, false, 0},
		{"nested report", "outputs/export/p.html", "work/a/成品/preview/p.html", true, false, 0},
		{"different-name", "work/a/x.npy", "work/b/y.npy", false, false, 0},
		{"array-delivery", "outputs/a/x.npy", "work/b/x.npy", false, false, 0},
		{"manifest", "work/a/x.npz", "work/b/x.npz", false, false, 0},
		{"report", "outputs/study/p.html", "work/b/成品/p.html", true, false, 1},
		{"plain", "outputs/study/p.html", "work/b/成品/p.html", true, true, 0},
		{"no-delivery", "work/a/成品/p.html", "work/b/成品/p.html", true, false, 0},
		{"source", "outputs/study/p.html", "work/b/src/p.html", true, false, 0},
		{"different-title", "outputs/study/q.html", "work/b/成品/p.html", true, false, 0},
	} {
		t.Run(tt.name, func(t *testing.T) {
			f, g := goalSetup(t)
			now := time.Now().Add(9 * 24 * time.Hour)
			f.env.Now = func() time.Time { return now }
			g.cutoff = now.Add(-goalMinAge).UnixNano()
			data := artifactDataForTest()
			if tt.isReport {
				copy(data, []byte(testEmbeddedReport))
			}
			if tt.bad {
				data[0] = 0
			}
			writeReviewExample(t, f, tt.first, data)
			writeReviewExample(t, f, tt.second, data)
			choices := goalExpect(t, g, tt.want)
			if len(choices) > 0 && (!choices[0].ManualOnly || !choices[0].Delivered || filepath.Base(choices[0].Keep) != "p.html") {
				t.Fatalf("%#v", choices)
			}
		})
	}
}
func TestArtifactRespectNewWork(t *testing.T) {
	f, g := goalSetup(t)
	now := time.Now().Add(9 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	g.cutoff = now.Add(-goalMinAge).UnixNano()
	data := artifactDataForTest()
	writeReviewExample(t, f, "work/jobs/slice1/values.npy", data)
	orig := writeReviewExample(t, f, "work/jobs/slice2/values.npy", data)
	m := goalExpect(t, g, 1)[0]
	id := goalStat(t, orig)
	f.file(goalProject+"work/jobs/edit.fcpxml", 1)
	r, err := ShareGoal(context.Background(), f.env, []string{m.ID}, 1<<60, time.Minute)
	if err != nil || r.Pending || r.Shared != 0 || !goalSame(goalStat(t, orig), id) {
		t.Fatal("stale candidate changed", r, err)
	}
}
