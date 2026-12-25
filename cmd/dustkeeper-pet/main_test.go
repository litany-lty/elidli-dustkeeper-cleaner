package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"dustkeeper/internal/forage"
)

func invoke(t *testing.T, home string, result any, args ...string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	argv := append([]string{args[0], "--json", "--home", home}, args[1:]...)
	if code := run(argv, &stdout, &stderr); code != 0 {
		t.Fatal(code, stdout.String(), stderr.String())
	}
	if err := json.Unmarshal(stdout.Bytes(), result); err != nil {
		t.Fatal(err, stdout.String())
	}
}

func syntheticFile(t *testing.T, home, rel string, n int) string {
	t.Helper()
	p := filepath.Join(home, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, bytes.Repeat([]byte{'a'}, n), 0600); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-30 * 24 * time.Hour)
	for _, name := range []string{p, filepath.Dir(p)} {
		if err := os.Chtimes(name, old, old); err != nil {
			t.Fatal(err)
		}
	}
	return p
}

func TestCLIFromLegacyMenuToBatchRestoreAndPreferences(t *testing.T) {
	home := t.TempDir()
	home, err := filepath.EvalSymlinks(home)
	if err != nil {
		t.Fatal(err)
	}
	data := filepath.Join(home, ".dustkeeper-pet")
	if err := os.MkdirAll(data, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(data, "menu.json"), []byte(`{"candidates":[],"home":"old"}`), 0600); err != nil {
		t.Fatal(err)
	}
	p := syntheticFile(t, home, "Downloads/Player.dmg", 2<<20)
	var tick tickResult
	invoke(t, home, &tick, "tick")
	if !tick.Scanned || !tick.Status.Menu.Fresh || tick.Ate != nil {
		t.Fatal(tick)
	}
	var m forage.Menu
	invoke(t, home, &m, "menu")
	if len(m.Candidates) != 1 || m.SnapshotID == "" || m.MealDigestDays != 7 || m.SnackDigestHours != 24 {
		t.Fatal(m)
	}
	var ignored struct{ Ignored []string }
	invoke(t, home, &ignored, "ignore", "--ids", m.Candidates[0].ID, "--always")
	if len(ignored.Ignored) != 1 {
		t.Fatal(ignored)
	}
	var protected struct{ Paths []string }
	invoke(t, home, &protected, "protected")
	if len(protected.Paths) != 1 || protected.Paths[0] != p {
		t.Fatal(protected)
	}
	var ok struct{ OK bool }
	invoke(t, home, &ok, "unprotect", "--path", p)
	if !ok.OK {
		t.Fatal("unprotect failed")
	}
	invoke(t, home, &protected, "protected")
	if protected.Paths == nil || len(protected.Paths) != 0 {
		t.Fatal(protected)
	}
	q := syntheticFile(t, home, "Desktop/Photo.pkg", 3<<20)
	invoke(t, home, &m, "scan")
	var space forage.Space
	invoke(t, home, &space, "space")
	if len(m.Candidates) != 2 || space.PreviousAt == nil || space.TotalBytes < 5<<20 || len(space.Items) != 2 {
		t.Fatal(space)
	}
	var eaten forage.EatResult
	invoke(t, home, &eaten, "eat", "--ids", m.Candidates[0].ID+","+m.Candidates[1].ID)
	if len(eaten.Eaten) != 2 || eaten.BatchID == "" {
		t.Fatal(eaten)
	}
	syntheticFile(t, home, "Downloads/Player.dmg", 42)
	var batch forage.RestoreResult
	invoke(t, home, &batch, "spit", "--batch", eaten.BatchID)
	if len(batch.Skipped) != 1 || len(batch.RestoredPaths) != 1 || batch.RestoredPaths[0] != q {
		t.Fatal(batch)
	}
	var stomach []forage.Entry
	invoke(t, home, &stomach, "stomach")
	if len(stomach) != 1 || !stomach[0].DigestPaused {
		t.Fatal(stomach)
	}
	var single struct {
		Entry forage.Entry
		Paths []string `json:"restored_paths"`
	}
	invoke(t, home, &single, "spit", "--id", stomach[0].ID, "--rename")
	if single.Entry.State != forage.StateSpat || len(single.Paths) != 1 || single.Paths[0] == p {
		t.Fatal(single)
	}
	if data, err := os.ReadFile(p); err != nil || len(data) != 42 {
		t.Fatal("existing object was replaced")
	}
}

func TestCLITickNeverEatsIncompleteOrRestoredCache(t *testing.T) {
	home := t.TempDir()
	cache := filepath.Join(home, "Library/Caches/pip")
	syntheticFile(t, home, "Library/Caches/pip/archive", 51<<20)
	recent := syntheticFile(t, home, "Library/Caches/pip/current/recent", 128)
	if err := os.Chtimes(recent, time.Now(), time.Now()); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-48 * time.Hour)
	if err := os.Chtimes(cache, old, old); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Dir(recent)
	if err := os.Chmod(dir, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(dir, 0700)
	var tick tickResult
	invoke(t, home, &tick, "tick")
	if tick.Ate != nil {
		t.Fatal("moved incomplete cache", tick)
	}
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(recent); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(recent, old, old); err != nil {
		t.Fatal(err)
	}
	var r forage.EatResult
	invoke(t, home, &r, "feed", cache)
	if len(r.Eaten) != 1 {
		t.Fatal(r)
	}
	var restored struct{ Entry forage.Entry }
	invoke(t, home, &restored, "spit", "--id", r.Eaten[0].ID)
	if restored.Entry.State != forage.StateSpat {
		t.Fatal(restored)
	}
	var menu forage.Menu
	invoke(t, home, &menu, "scan")
	for _, c := range menu.Candidates {
		if c.Tier == forage.TierSnack {
			t.Fatal(c)
		}
	}
	invoke(t, home, &tick, "tick")
	if tick.Ate != nil {
		t.Fatal(tick)
	}
	if _, err := os.Stat(recent); err != nil {
		t.Fatal(err)
	}
}

func TestCLIDiskAndExplicitReleaseOnly(t *testing.T) {
	home := t.TempDir()
	var report forage.DiskReport
	invoke(t, home, &report, "disk", "--budget", "2s")
	if report.Items == nil || report.Notes == nil || report.TotalBytes <= 0 || report.ScannedAt.IsZero() {
		t.Fatal(report)
	}
	var relief forage.ReliefResult
	invoke(t, home, &relief, "relieve")
	if relief.Ran || relief.DeletedCount != 0 || relief.Skipped == nil {
		t.Fatal(relief)
	}
	var result forage.ReleaseResult
	invoke(t, home, &result, "release", "--ids", "review-only", "--confirm")
	if result.DeletedCount > 0 || result.DeletedBytes > 0 || len(result.Skipped) != 1 {
		t.Fatal(result)
	}
	for _, args := range [][]string{
		{"relieve", "--ids", "item"},
		{"relieve", "--confirm"},
		{"relieve", "--path", home},
		{"relieve", "some-path"},
		{"release", "--ids", "item"},
		{"release", "--confirm"},
		{"release", "--ids", ", ,", "--confirm"},
		{"release", "--ids", "item", "--confirm", "--snacks"},
		{"release", "--ids", "item", "--confirm", "another-path"},
		{"stage-frames", "--id", "frames-test", "--path", home},
		{"stage-frames", "--path", home, "--confirm"},
		{"stage-frames", "--id", "review-only", "--path", home, "--confirm"},
		{"stage-frames", "--id", "frames-test", "--path", home, "--confirm", "--snacks"},
		{"digest", "--ids", ""},
		{"digest", "--ids", ", ,"},
	} {
		var stdout, stderr bytes.Buffer
		all := append([]string{args[0], "--json", "--home", home}, args[1:]...)
		if code := run(all, &stdout, &stderr); code == 0 || !bytes.Contains(stdout.Bytes(), []byte(`"error"`)) {
			t.Fatal(code, args, stdout.String(), stderr.String())
		}
	}
	if _, err := os.Stat(filepath.Join(home, ".dustkeeper-pet")); !os.IsNotExist(err) {
		t.Fatal("read-only disk or invalid request wrote data", err)
	}
}

func TestCLIDataDirectoryConfigAndVersion(t *testing.T) {
	var out bytes.Buffer
	if code := run([]string{"version"}, &out, &out); code != 0 || out.String() != "0.9.0\n" {
		t.Fatal(code, out.String())
	}
	home := t.TempDir()
	data := t.TempDir()
	if err := os.WriteFile(filepath.Join(data, "config.json"), []byte(`{"protect":["Downloads/Player.dmg"],"meal_digest_days":15,"auto_snacks":false}`), 0600); err != nil {
		t.Fatal(err)
	}
	syntheticFile(t, home, "Downloads/Player.dmg", 2<<20)
	var menu forage.Menu
	invoke(t, home, &menu, "scan", "--data", data)
	if menu.MealDigestDays != 15 || len(menu.Candidates) != 0 {
		t.Fatal(menu)
	}
	var status forage.Status
	invoke(t, home, &status, "status", "--data", data)
	if status.AutoSnacks {
		t.Fatal(status)
	}
}
