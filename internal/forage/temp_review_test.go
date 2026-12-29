package forage

import (
	"bytes"
	"dustkeeper/internal/assess"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSwiftHintsNeedCompleteColdLayout(t *testing.T) {
	f := newFixture(t)
	const dir = "work/swift-cache"
	const bucket = dir + "/J3M2AB4K88/"
	for _, name := range []string{"A-123ABC.pcm", "B-123ABC.pcm", "C-123ABC.pcm", "modules.idx"} {
		marker := "CPCH"
		if name == "modules.idx" {
			marker = "BCGI"
		}
		compilerFixtureFile(f, bucket+name, marker, 2048)
	}
	f.file(dir+"/modules.timestamp", 0)
	deadline := time.Now().Add(time.Minute)
	swiftModuleBytes := func(path string, now, deadline time.Time) int64 {
		f.env.Now = func() time.Time { return now }
		ev, recent := inspectCompiler(f.env, filepath.Dir(path), path, deadline)
		if recent {
			return 0
		}
		return ev.Bytes
	}
	later := time.Now().Add(96 * time.Hour)
	if swiftModuleBytes(f.p(dir), time.Now(), deadline) != 0 || swiftModuleBytes(f.p(dir), later, deadline) == 0 {
		t.Fatal("recent or old cache misclassified")
	}
	if swiftModuleBytes(f.p(dir), later, time.Now().Add(-time.Second)) != 0 {
		t.Fatal("timed out cache")
	}
	f.file("work/sibling/.git/config", 8)
	if temporaryCheckout(f.p("work"), f.p(dir)) {
		t.Fatal("sibling checkout hid isolated cache")
	}
	f.file("work/.git", 8)
	if !temporaryCheckout(f.p("work"), f.p(dir)) {
		t.Fatal("repo not protected")
	}
	f.file(bucket+"local.swift", 4096)
	if swiftModuleBytes(f.p(dir), later, deadline) != 0 {
		t.Fatal("source in cache")
	}
}

func TestTemporarySignalsRemainAdvisory(t *testing.T) {
	f := newFixture(t)
	f.file("temp/old/server", 4096)
	f.file("temp/db/.devdb/private", 128)
	f.file("temp/db/notes", 4096)
	f.file("temp/image/copy.img", 4096)
	f.env.Now = func() time.Time { return time.Now().Add(60 * 24 * time.Hour) }
	obs := assess.OpenObservation{Paths: map[string]bool{f.p("temp/old/server"): true}, Coverage: "partial_visible_processes"}
	r := DiskReport{}
	r.reviewTemporary(f.env, f.p("temp"), time.Now().Add(time.Minute), 1, obs)
	if len(r.Items) != 3 {
		t.Fatal(r)
	}
	for _, i := range r.Items {
		if !i.ReviewOnly || i.Actionable || len(i.ReviewPaths) > 0 {
			t.Fatal(i)
		}
		switch i.Path {
		case f.p("temp/old"):
			if !strings.Contains(i.Reason, "进程") {
				t.Fatal(i)
			}
		case f.p("temp/db"):
			if i.Exact || !strings.Contains(i.Reason, "数据库") {
				t.Fatal(i)
			}
		case f.p("temp/image"):
			if !strings.Contains(i.Reason, "镜像") {
				t.Fatal(i)
			}
		}
	}
}
func TestTemporaryAPKsNeedEveryIndependentCopy(t *testing.T) {
	f := newFixture(t)
	f.env.Now = func() time.Time { return time.Now().Add(48 * time.Hour) }
	for _, prefix := range []string{"temp/set/", "Downloads/saved/"} {
		f.file(prefix+"app.apk", 2048)
		f.file(prefix+"arm64.apk", 2048)
	}
	check := func(want int) {
		t.Helper()
		if n := len(matchingAPKSet(f.env, f.p("temp/set"), time.Now().Add(time.Second))); n != want {
			t.Fatal(n, want)
		}
	}
	check(2)
	f.env.Config.Protect = []string{"Downloads/saved"}
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	check(0)
	f.env.Config.Protect = nil
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	f.file("Downloads/saved/arm64.apk", 2048, 'z')
	check(0)
	f.file("Downloads/saved/arm64.apk", 2048)
	f.file("temp/set/notes.txt", 1024)
	check(0)
}

func TestStoredReviewIsReadOnlyAndRequiresFullContent(t *testing.T) {
	f := newFixture(t)
	src := f.file("Desktop/export.mp4", 120000)
	keep := f.file("Documents/Exports/film.mp4", 120000)
	r, err := Feed(f.env, []string{src})
	if err != nil || len(r.Eaten) != 1 {
		t.Fatal(err, r)
	}
	id := r.Eaten[0].ID
	before, err := os.ReadFile(f.env.ledgerPath())
	if err != nil {
		t.Fatal(err)
	}
	check := func(path string, matched, changed bool) {
		t.Helper()
		v, err := ReviewStored(f.env, id, path, time.Minute)
		if err != nil || v.Changed != changed || v.Matched != matched {
			t.Fatal(v, err)
		}
	}
	check("", false, false)
	check(keep, true, false)
	check(r.Eaten[0].Bites[0].Stored, false, true)
	f.env.Config.Protect = []string{"Documents/Exports"}
	check(keep, false, true)
	f.env.Config.Protect = nil
	alias := f.p("Desktop/alias.mp4")
	if err := os.Symlink(keep, alias); err != nil {
		t.Fatal(err)
	}
	check(alias, false, true)
	file, err := os.OpenFile(keep, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := file.WriteAt([]byte("Q"), 119999); err != nil {
		t.Fatal(err)
	}
	file.Close()
	check(keep, false, true)
	after, err := os.ReadFile(f.env.ledgerPath())
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("review mutated ledger")
	}
}

func TestStoredReviewFlagsSameSizeDirectoryChange(t *testing.T) {
	f, l := volumeFixture(t)
	e := l.Entries[0]
	v, err := ReviewStored(f.env, e.ID, "", time.Minute)
	if err != nil || v.Changed || !strings.Contains(v.Message, "设备号") {
		t.Fatal(v, err)
	}
	file, err := os.OpenFile(e.Bites[0].Stored+"/README", os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = file.WriteAt([]byte("X"), 1); err != nil {
		t.Fatal(err)
	}
	file.Close()
	v, err = ReviewStored(f.env, e.ID, "", time.Minute)
	if err != nil || !v.Changed || !strings.Contains(v.Message, "指纹") {
		t.Fatal(v, err)
	}
}
