package forage

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestPersonalJudgment(t *testing.T) {
	for _, x := range []struct{ path, kind string }{
		{"Downloads/phone_v2_full_ota.zip", "update"},
		{"Documents/Kit/upstream/V3.img", "image"},
		{"Documents/Studio/.local/release/history/Editor.dmg", "installer"},
		{"Documents/Kit/.local/secrets/data.zip", ""},
		{"Documents/Studio/renders/frame0045.exr", "frames"},
		{"Desktop/Screenshot 2026-08-19.png", "screens"},
		{"Movies/preview/片头测试.mp4", "trial"},
		{"Movies/preview/成片.mp4", "export"},
		{"Movies/preview/存档母版.mov", "export"},
		{"Documents/Film/outputs/工程.zip", "archive"},
		{"Documents/Kit/dist/Kit.tar.gz", "build"},
		{"Downloads/today.zip.part", ""},
		{"Downloads/passwords.zip", ""},
	} {
		got, _ := personalClass(x.path, 800<<20, 45)
		if got != x.kind {
			t.Errorf("class %s got %q", x.path, got)
		}
	}
	for _, k := range []string{"x.app", ".git", ".Trash", "node_modules", "Backups.backupdb", "Pictures.photoslibrary", "Example.utm", "secret", "app.download"} {
		if personalDir(k, 3) {
			t.Error(k)
		}
	}
}
func TestPersonalFocusAndKeep(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = func() time.Time { return time.Now().Add(10 * 24 * time.Hour) }
	ctx := context.Background()
	for _, paths := range [][]string{{}, {"/Applications"}, {"Desktop/.."}, {"Library"}, {"Downloads/.Trash"}, {"Documents/X/.git"}, {"Movies/Link.app"}} {
		if _, err := PersonalChoices(ctx, f.env, time.Minute, paths); err == nil {
			t.Fatal(paths)
		}
	}
	p := f.file("Downloads/Offline.img", 9<<20)
	fp, err := fingerprint(p)
	if err != nil {
		t.Fatal(err)
	}
	v := preferences{personal: map[string]bool{personalStamp(fp): true}}
	if hold, _ := v.decision(fp, TierSnack); !hold {
		t.Fatal("kept installer became eligible")
	}
	fp.ChangeNS++
	if hold, _ := v.decision(fp, TierSnack); hold {
		t.Fatal("choice inherited by a different version")
	}
	f.file("Downloads/hardware_draft.zip", 4<<20)
	f.file("Documents/Output/X.zip", 9<<20)
	if err := os.Symlink(p, filepath.Join(filepath.Dir(p), "wrong.img")); err != nil {
		t.Fatal(err)
	}
	report, err := PersonalChoices(ctx, f.env, time.Minute, []string{"Downloads"})
	if err != nil || len(report.Rows) != 2 {
		t.Fatalf("focused files %v, err %v", report, err)
	}
	for _, item := range report.Rows {
		if item.Folder != "Downloads" || len(item.Members) != 1 || item.Members[0].Path == "Downloads/wrong.img" {
			t.Fatal("wrong scope")
		}
	}
}

// A decision from the foreground must veto the previously opted-in automatic
// installer rule too, even after its observation period elapses.
func TestPersonalKeepStopsAutomaticInstaller(t *testing.T) {
	f := sortFixture(t)
	a := sortPackageFile(t, f, "Downloads/installer.zip", 'q')
	if got := sortPass(t, f, 0); got.Watching != 1 {
		t.Fatal(got)
	}
	fp, err := fingerprint(a)
	if err != nil {
		t.Fatal(err)
	}
	key := personalStamp(fp)
	if err = os.WriteFile(filepath.Join(f.env.DataDir, "personal-holds-v1.json"), []byte("[\""+key+"\"]"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := sortPass(t, f, 48); got.Staged != 0 || !exists(a) {
		t.Fatalf("explicit opt-out: %+v", got)
	}
}
