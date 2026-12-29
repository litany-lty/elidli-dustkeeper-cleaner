package forage

import (
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestJudgmentDisjointEvidence(t *testing.T) {
	f := idleFixture(t)
	duplicate := stageForReview(t, f, f.file("Desktop/first.mov", 108244))
	keep := f.file("Desktop/second.mov", 108244)
	r := manualReview(t, f)
	j := r.Stored[0].Judgment
	if j == nil || j.Kind != "copy_recent" || j.SharedBytes != 0 {
		t.Fatal(j)
	}
	later := f.env.Now().Add(10 * 24 * time.Hour)
	f.env.Now = func() time.Time { return later }
	r = manualReview(t, f)
	if j = r.Stored[0].Judgment; j == nil || j.Kind != "copy_stable" || j.Days < 7 {
		t.Fatal(j)
	}
	if !exists(keep) || !exists(duplicate.Bites[0].Stored) {
		t.Fatal("mutated copy")
	}
	f.file("Desktop/first.mov", 212)
	if j = manualReview(t, f).Stored[0].Judgment; j == nil || j.Kind != "copy_replaced" {
		t.Fatal(j)
	}
	if p, err := PlanCare(f.env, 4*time.Second); err != nil || len(p.Choices) > 0 {
		t.Fatal(p, err)
	}
	if daysSince(later, time.Time{}) != -1 || daysSince(later, later.Add(3*time.Second)) != -1 {
		t.Fatal("invalid time promoted")
	}
}
func TestJudgmentLockAndOfflineStore(t *testing.T) {
	f := newFixture(t)
	root := "Projects/empty"
	data := []byte("test independent archive")
	sum := sha512.Sum512(data)
	k := hex.EncodeToString(sum[:])
	write := func(rel string, data []byte) string {
		p := f.file(rel, len(data))
		if err := os.WriteFile(p, data, 0600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	record := []byte(fmt.Sprintf(`{"lockfileVersion":3,"packages":{"node_modules/pkg":{"version":"1.0","hasInstallScript":true,"integrity":"sha512-%s"}}}`, base64.StdEncoding.EncodeToString(sum[:])))
	write(root+"/package-lock.json", record)
	old := write("stored/.package-lock.json", record)
	b := Bite{Orig: f.p(root + "/node_modules"), Stored: filepath.Dir(old)}
	check := func(kind, want string) {
		t.Helper()
		k, why := f.env.dependencyEvidence(b, time.Now().Add(time.Second))
		if k != kind || !strings.Contains(why, want) {
			t.Fatal(k, why, want)
		}
	}
	check("dependency_match", "0 项在本机")
	write(".npm/_cacache/content-v2/sha512/"+k[:2]+"/"+k[2:4]+"/"+k[4:], data)
	check("dependency_match", "1 项在本机")
	f.env.Config.Protect = []string{".npm"}
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	check("dependency_match", "0 项在本机")
	write(root+"/package-lock.json", []byte(strings.Replace(string(record), "1.0", "1.1", 1)))
	check("dependency_gap", "无法对应")
	if err := os.Rename(old, old+".saved"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(old+".saved", old); err != nil {
		t.Fatal(err)
	}
	check("", "")
}
func TestJudgmentMigrationFilesAndProtection(t *testing.T) {
	f := idleFixture(t)
	root := "Library/Caches/org.test.app.BundleMigration"
	f.file(root+"/install-in-progress.json", 37)
	f.file(root+"/data", 38000)
	entry := stageForReview(t, f, f.p(root))
	l, _ := loadLedger(f.env)
	l.Entries[0].Kind = KindCache
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	r := manualReview(t, f)
	if j := r.Stored[0].Judgment; j == nil || j.Kind != "migration" || r.PriorityBytes != 0 {
		t.Fatal(j)
	}
	f.env.Config.Protect = []string{entry.Bites[0].Stored}
	if j := manualReview(t, f).Stored[0].Judgment; j != nil && j.Kind == "migration" {
		t.Fatal("protected metadata", j)
	}
}
func TestJudgmentAPKAndFolderAge(t *testing.T) {
	f := idleFixture(t)
	a, b := f.file("folder/raw.apk", 40000), f.file("Downloads/second.apk", 40000)
	ev := ReviewEvidence{Kind: "apk_copy", Path: a, Reference: b, Bytes: 40000}
	now := f.env.Now()
	if got := tempJudgment(ev, now, time.Now().Add(time.Second)); got == nil || got.Kind != "apk_recent" {
		t.Fatal(got)
	}
	if got := tempJudgment(ev, now.Add(5*24*time.Hour), time.Now().Add(time.Second)); got == nil || got.Kind != "apk_stable" {
		t.Fatal(got)
	}
	f.file("folder/keep.doc", 512)
	f.file("folder/target/one.class", 512)
	why := folderContents(Bite{Stored: f.p("folder")}, time.Now().Add(time.Second))
	if !strings.Contains(why, "文档") || !strings.Contains(why, "编译") {
		t.Fatal(why)
	}
}
