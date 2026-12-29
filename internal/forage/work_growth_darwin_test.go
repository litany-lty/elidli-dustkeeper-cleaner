package forage

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestRecentUseIsIsolated(t *testing.T) {
	f, _ := goalSetup(t)
	now := time.Now()
	date := now.Format("2006/01/02")
	root := ".codex/visualizations/" + date + "/"
	task := root + "00000000-0000-0000-0000-000000000000/"
	project := goalProject + "work/active/"
	f.file("Documents/ChatGPT/other/work/empty/notes.png", 300)
	f.file(project+"shot.mp4", 17<<20)
	a := f.file(task+"sub/app/build/outputs/apk/release/working.apk", 20<<20)
	f.file(task+"secrets/source.apk", 18<<20)
	f.file(task+"keep/veto.apk", 18<<20)
	f.file(task+"shy/account.key", 2<<20)
	f.file(root+"not-a-task/file.apk", 20<<20)
	if err := os.Symlink(a, f.p(task+"ignored.apk")); err != nil {
		t.Fatal(err)
	}
	f.env.Config.Protect = []string{task + "keep"}
	f.env.Now = time.Now
	get := func() *WorkspaceReview {
		t.Helper()
		report, err := ReviewWorkspace(f.env, 30*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		if len(report.Renders.Groups) != 0 || report.Usage.Work >= 18<<20 || report.Usage.Exclusive != 17<<20 {
			t.Fatalf("scratch included in cleanup or usage %+v", report)
		}
		raw, _ := json.Marshal(report.Recent)
		for _, bad := range []string{"working", "release", ".codex", "00000000", "R1.", "G1.", "/", "ticket", "path"} {
			if bytes.Contains(raw, []byte(bad)) {
				t.Fatalf("private metadata leaked into observation: %s", bad)
			}
		}
		return report
	}
	rows := get().Recent
	if len(rows) != 2 || rows[0] != (RecentUse{"scratch", "android", 1, 20 << 20}) || rows[1] != (RecentUse{"work", "media", 1, 17 << 20}) {
		t.Fatalf("unexpected growth %+v", rows)
	}
	if err := unix.Clonefile(a, f.p(task+"copy.apk"), 0); err != nil {
		t.Fatal(err)
	}
	if rows = get().Recent; len(rows) != 1 || rows[0].Area != "work" {
		t.Fatalf("shared package double counted %+v", rows)
	}
	f.env.Now = func() time.Time { return now.Add(17 * time.Minute) }
	if len(get().Recent) != 0 {
		t.Fatal("older than observation window")
	}
}
func TestGrowthLimits(t *testing.T) {
	now := time.Now()
	m := recentUseMap{}
	st := unix.Stat_t{Size: 40 << 20, Blocks: 81920, Btim: unix.NsecToTimespec(now.Add(-time.Minute).UnixNano()), Mtim: unix.NsecToTimespec(now.Add(-time.Minute).UnixNano())}
	for _, name := range []string{"app.apk", "movie.mov", "image.png", "frame.blend", "data.zip", "shader.a"} {
		m.add("scratch", name, st, 32<<20, now)
	}
	if len(m.rows()) != 6 {
		t.Fatal(m.rows())
	}
	m.add("scratch", "key.txt", st, 32<<20, now)
	m.add("scratch", "video.mp4", st, 41<<20, now)
	m.add("scratch", "video.mp4", st, 32<<20, now.Add(-2*time.Minute))
	for _, row := range m.rows() {
		if row.Files != 1 || row.Private != 32<<20 {
			t.Fatal(row)
		}
	}
}
