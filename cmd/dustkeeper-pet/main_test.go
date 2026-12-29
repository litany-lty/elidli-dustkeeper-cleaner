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

func TestCLITreatCannotChangeState(t *testing.T) {
	home := t.TempDir()
	var menu forage.Menu
	invoke(t, home, &menu, "scan")
	state := filepath.Join(home, ".dustkeeper-pet", "state.json")
	before, err := os.ReadFile(state)
	if err != nil {
		t.Fatal(err)
	}
	for _, extra := range [][]string{nil, {"--kind", "rice"}, {"--kind", "omurice", "--json"}} {
		args := append([]string{"treat", "--home", home}, extra...)
		var out, stderr bytes.Buffer
		if code := run(args, &out, &stderr); code == 0 {
			t.Fatalf("accepted obsolete command %v", args)
		}
		after, err := os.ReadFile(state)
		if err != nil || !bytes.Equal(before, after) {
			t.Fatalf("%v changed state: %v", args, err)
		}
	}
	if bytes.Contains([]byte(usage), []byte("treat")) {
		t.Fatal("help still offers virtual food")
	}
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
	setTestConfig(t, home, `{"auto_snacks":true,"auto_snacks_consent":"391f066c-b4ea-49a6-896a-83a921c94e38"}`)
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
		{"digest", "--ids", "item", "--snacks"},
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
	if code := run([]string{"version"}, &out, &out); code != 0 || out.String() != "1.0.0-preview.1\n" {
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

func TestCLIChooseDuplicateKeeperAndSubset(t *testing.T) {
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	a := syntheticFile(t, home, "Desktop/旅行照片.jpg", 1<<20)
	b := syntheticFile(t, home, "Downloads/相册/保留.jpg", 1<<20)
	c := syntheticFile(t, home, "Downloads/其他.jpg", 1<<20)
	open, err := os.Open(syntheticFile(t, home, "Downloads/in-use.jpg", 1<<20))
	if err != nil {
		t.Fatal(err)
	}
	defer open.Close()
	var menu forage.Menu
	invoke(t, home, &menu, "scan")
	if len(menu.Candidates) != 1 {
		t.Fatal(menu.Candidates, menu.Notes)
	}
	group := menu.Candidates[0]
	if group.KeepPath != a || group.KeepLocked || len(group.DuplicateFiles) != 3 || group.Selected {
		t.Fatal(group)
	}
	encoded, err := json.Marshal(map[string]forage.DuplicateChoice{group.ID: {KeepPath: b, Paths: []string{a}}})
	if err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"eat", "--snacks", "--duplicates", string(encoded)},
		{"eat", "--ids", group.ID, "--duplicates", ""},
		{"eat", "--ids", group.ID, "--duplicates", "{}"},
		{"eat", "--ids", group.ID, "--duplicates", "null"},
		{"eat", "--ids", group.ID, "--duplicates", string(encoded) + "{}"},
		{"eat", "--ids", group.ID, "--duplicates", string(encoded), "--duplicates", string(encoded)},
		{"eat", "--ids", group.ID, "--duplicates", `{"` + group.ID + `":{"paths":[],"keep_path":""}}`},
		{"eat", "--ids", group.ID, "--duplicates", `{"` + group.ID + `":null,` + string(encoded[1:])},
		{"eat", "--ids", group.ID, "--duplicates", `{"` + group.ID + `":{"extra":true}}`},
		{"feed", "--duplicates", string(encoded), c},
	} {
		var stdout, stderr bytes.Buffer
		all := append([]string{args[0], "--json", "--home", home}, args[1:]...)
		if code := run(all, &stdout, &stderr); code == 0 || !bytes.Contains(stdout.Bytes(), []byte(`"error"`)) {
			t.Fatal(code, args, stdout.String(), stderr.String())
		}
	}
	var r forage.EatResult
	invoke(t, home, &r, "eat", "--ids", group.ID, "--duplicates", string(encoded))
	if len(r.Eaten) != 1 || len(r.Eaten[0].Bites) != 1 || r.Eaten[0].Bites[0].Orig != a || r.Eaten[0].KeepPath != b {
		t.Fatal(r)
	}
	if _, err := os.Stat(c); err != nil {
		t.Fatal(err)
	}
	var restored forage.RestoreResult
	invoke(t, home, &restored, "spit", "--batch", r.BatchID)
	if len(restored.RestoredPaths) != 1 || restored.RestoredPaths[0] != a {
		t.Fatal(restored)
	}
}

func setTestConfig(t *testing.T, home, config string) {
	t.Helper()
	dir := filepath.Join(home, ".dustkeeper-pet")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "config.json"), []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
}

func TestCLIConsentIsExplicitAndIndependent(t *testing.T) {
	const snackID = "CE223959-0C19-48EA-809E-D98A69B2535B"
	const reliefID = "507c24fd-7963-4f8e-9645-6e1d37cb40d0"
	home := t.TempDir()
	for _, tc := range []struct {
		config         string
		snacks, relief bool
	}{
		{"", false, false},
		{`{"auto_snacks": true, "auto_relief": true}`, false, false},
		{`{"auto_snacks": true, "auto_snacks_consent":null, "auto_relief":true,"auto_relief_consent":"invalid"}`, false, false},
		{`{"auto_snacks": true,"auto_snacks_consent":"` + snackID + `","auto_relief":true,"other_setting":0.25}`, true, false},
		{`{"auto_snacks": true,"auto_relief":true,"auto_relief_consent":"` + reliefID + `"}`, false, true},
		{`{"auto_snacks": true,"auto_snacks_consent":"` + snackID + `","auto_relief":true,"auto_relief_consent":"` + reliefID + `"}`, true, true},
	} {
		if tc.config != "" {
			setTestConfig(t, home, tc.config)
		}
		var out bytes.Buffer
		var s forage.Status
		if code := run([]string{"status", "--home", home, "--json"}, &out, &out); code != 0 || json.Unmarshal(out.Bytes(), &s) != nil ||
			s.AutoSnacks != tc.snacks || s.AutoRelief != tc.relief || bytes.Contains(out.Bytes(), []byte("consent")) ||
			bytes.Contains(out.Bytes(), []byte(snackID)) || bytes.Contains(out.Bytes(), []byte(reliefID)) {
			t.Fatal(code, out.String())
		}
		if !tc.snacks {
			var tick tickResult
			invoke(t, home, &tick, "tick")
			if tick.Ate != nil || tick.Digested != nil || tick.Status.AutoSnacks || len(tick.Errors) != 0 {
				t.Fatal(tick)
			}
			var digest forage.DigestResult
			invoke(t, home, &digest, "digest")
			if len(digest.Digested) != 0 || digest.Bytes != 0 {
				t.Fatal(digest)
			}
			out.Reset()
			if code := run([]string{"eat", "--home", home, "--json", "--snacks"}, &out, &out); code == 0 || !bytes.Contains(out.Bytes(), []byte("开启")) {
				t.Fatal(code, out.String())
			}
		}
		if !tc.relief {
			var r forage.ReliefResult
			invoke(t, home, &r, "relieve")
			if r.Ran || r.DeletedCount != 0 {
				t.Fatal(r)
			}
		}
		if tc.config != "" {
			b, err := os.ReadFile(filepath.Join(home, ".dustkeeper-pet", "config.json"))
			if err != nil || string(b) != tc.config {
				t.Fatal("settings rewritten", err)
			}
		}
	}
	for _, raw := range []string{
		`{"auto_snacks":false,"auto_snacks":true,"auto_snacks_consent":"` + snackID + `"}`,
		`{"auto_relief":false,"AUTO_RELIEF":true,"auto_relief_consent":"` + reliefID + `"}`,
		`{"auto_snacks":true,"auto_snacks_consent":true}`,
	} {
		setTestConfig(t, home, raw)
		var out bytes.Buffer
		if code := run([]string{"tick", "--home", home, "--json"}, &out, &out); code == 0 || !bytes.Contains(out.Bytes(), []byte("error")) {
			t.Fatal(code, out.String())
		}
	}
}

func TestCLIReviewSpaceRejectsHintsAndDoesNotWrite(t *testing.T) {
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	var report forage.SpaceReview
	invoke(t, home, &report, "review-space", "--budget", "2s")
	if len(report.Stored) > 0 || report.PriorityBytes != 0 || len(report.Temporary) > 0 {
		t.Fatal(report)
	}
	for _, args := range [][]string{{"--confirm"}, {"--path", home}, {"--ids", "previous"}, {"--id", "known"}, {"--snacks"}, {"--budget", "0s"}, {"--rename"}, {"file.mov"}} {
		var out bytes.Buffer
		if code := run(append([]string{"review-space", "--home", home, "--json"}, args...), &out, &out); code == 0 {
			t.Fatal(args)
		}
	}
	contents, err := os.ReadDir(home)
	if err != nil || len(contents) != 0 {
		t.Fatal("unexpected writes", err, contents)
	}
}

func TestCLIRenewalRequiresSeparateConsentAndNativeHome(t *testing.T) {
	const token = "dcd0e38a-ad06-45d0-b11b-42450eb78891"
	home := t.TempDir()
	item := syntheticFile(t, home, "Downloads/project.xip", 1024)
	for _, tc := range []struct {
		config string
		on     bool
	}{
		{`{"auto_renewable":true}`, false},
		{`{"auto_renewable":false,"auto_renewable_consent":"` + token + `"}`, false},
		{`{"auto_renewable":true,"auto_renewable_consent":"` + token + `","auto_snacks_consent":"` + token + `"}`, false},
		{`{"auto_renewable":true,"auto_renewable_consent":"` + token + `"}`, true},
	} {
		setTestConfig(t, home, tc.config)
		var r tickResult
		invoke(t, home, &r, "tick")
		if len(r.Errors) != 0 || r.Status.AutoRenewable != tc.on || r.Status.AutoSnacks || r.Status.AutoRelief || r.Digested != nil || r.Ate != nil || r.Renewal != nil || r.Status.Renewal != nil {
			t.Fatal(r)
		}
		if _, err := os.Stat(item); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(filepath.Join(home, ".dustkeeper-pet", "renewal.json")); !os.IsNotExist(err) {
			t.Fatal("alternate home must never run automatic maintenance")
		}
	}
}

func TestArchiveObservationRejectsParameters(t *testing.T) {
	home := t.TempDir()
	for _, cmd := range []string{"archive-observe", "archive-stop", "web-observe", "web-stop", "update-preview", "update-observe", "update-stop"} {
		for _, args := range [][]string{{"--home", home}, {"--data", home}, {"--id", "fake"}, {"--confirm"}, {"--ids", "group"}, {"--path", home}, {"--kind", "fish"}, {"--duplicates", "[]"}, {"--budget", "-1s"}, {"--budget", "10m"}, {home}} {
			var out, stderr bytes.Buffer
			if run(append([]string{cmd, "--json"}, args...), &out, &stderr) == 0 {
				t.Fatal("accepted", args)
			}
			if _, err := os.Lstat(filepath.Join(home, ".dustkeeper-pet")); !os.IsNotExist(err) {
				t.Fatal("unexpected write", err)
			}
		}
	}
}

func TestWebProtectionRejectsPathsAndOverrides(t *testing.T) {
	home := t.TempDir()
	for _, args := range [][]string{{"--home", home}, {"--data", home}, {"--path", home}, {"--ids", "other"}, {"--confirm"}, {home}} {
		var out, stderr bytes.Buffer
		if run(append([]string{"protect-web", "--json", "--id", "w.invalid"}, args...), &out, &stderr) == 0 {
			t.Fatal("accepted", args)
		}
	}
}

func TestInspectionProgressUsesOnlyStderr(t *testing.T) {
	var out, log bytes.Buffer
	if n := run([]string{"review-space", "--home", t.TempDir(), "--json", "--progress", "--budget", "1s"}, &out, &log); n != 0 || !json.Valid(out.Bytes()) || !bytes.Contains(log.Bytes(), []byte("@inspect index 0 0")) || bytes.Contains(out.Bytes(), []byte("@inspect")) {
		t.Fatal(n, log.String(), out.String())
	}
	out.Reset()
	log.Reset()
	if n := run([]string{"care-apply", "--progress"}, &out, &log); n == 0 {
		t.Fatal("progress allowed outside inspection")
	}
}

func TestSmartOverviewAndStageBoundaries(t *testing.T) {
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	var out, progress bytes.Buffer
	keep := syntheticFile(t, home, "Downloads/keep.txt", 1024)
	var report forage.DiskReport
	if run([]string{"overview", "--home", home, "--progress", "--json"}, &out, &progress) != 0 || json.Unmarshal(out.Bytes(), &report) != nil || report.Web == nil {
		t.Fatal(out.String(), progress.String())
	}
	for _, stage := range []string{"inventory", "inventoryFiles", "inventoryWeb", "finish"} {
		if !bytes.Contains(progress.Bytes(), []byte("@inspect "+stage+" 0 0")) {
			t.Fatal(progress.String())
		}
	}
	for _, args := range [][]string{{"overview", "--confirm"}, {"overview", "--path", keep}, {"overview", "--budget", "-1s"}, {"stage-disk", "--ids", "f.a"}, {"stage-disk", "--confirm", "--ids", keep}, {"stage-disk", "--confirm", "--ids", "w.fake"}, {"stage-disk", "--confirm", "--path", keep}, {"stage-disk", "--confirm", "--ids", "f.a", keep}} {
		out.Reset()
		progress.Reset()
		if run(append([]string{args[0], "--home", home, "--json"}, args[1:]...), &out, &progress) == 0 {
			t.Fatal(args, out.String())
		}
	}
	if _, err := os.Stat(keep); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(home, ".dustkeeper-pet")); !os.IsNotExist(err) {
		t.Fatal("unexpected state change", err)
	}
}
