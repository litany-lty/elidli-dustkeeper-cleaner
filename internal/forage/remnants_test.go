package forage

import (
	"os"
	"strings"
	"testing"
	"time"
)

func TestRemnantsStayManualAndRestore(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	transfer := "Downloads/电影.mp4.crdownload"
	p := f.file(transfer, 64<<10)
	f.file("Desktop/包.download/Info.plist", 256)
	f.file("Desktop/包.download/Installer.dmg", 64<<10)
	f.file("Downloads/unknown.download/用户文档.docx", 64<<10)
	f.file("Downloads/archive.zip", 100<<10)
	f.file("Downloads/archive.zip.aria2", 4)
	f.file("Downloads/protected.part", 64<<10)
	f.env.Config.Protect = []string{"Downloads/protected.part"}
	f.file("Downloads/hard.part", 64<<10)
	if err := os.Link(f.p("Downloads/hard.part"), f.p("Desktop/link.part")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(p, f.p("Desktop/elsewhere.part")); err != nil {
		t.Fatal(err)
	}
	f.age("Downloads/电影.mp4.crdownload", 90)
	first := f.scan()
	f.never(first, transfer) // a recent metadata change overrides the old mtime
	if !strings.Contains(strings.Join(first.Notes, " "), "最近 7 天内文件内容或属性有变化") {
		t.Fatal("missing reason for a recent transfer", first.Notes)
	}
	now := time.Now().Add(70 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	m := f.scan()
	c := f.want(m, transfer, TierMaybe, kindPartial)
	f.want(m, "Desktop/包.download", TierMaybe, kindPartial)
	for _, rel := range []string{"Downloads/unknown.download", "Downloads/archive.zip", "Downloads/protected.part",
		"Downloads/hard.part", "Desktop/link.part", "Desktop/elsewhere.part"} {
		f.never(m, rel)
	}
	if c.Selected || len(m.Candidates) != 2 {
		t.Fatal(m.Candidates)
	}
	if auto, err := Eat(f.env, nil, true); err != nil || len(auto.Eaten) != 0 || !exists(p) {
		t.Fatal(auto, err)
	}
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 || !r.Eaten[0].DigestPaused || exists(p) {
		t.Fatal(r, err)
	}
	if _, skipped, err := Spit(f.env, r.Eaten[0].ID); err != nil || len(skipped) != 0 || !exists(p) {
		t.Fatal(skipped, err)
	}
	f.never(f.scan(), transfer)
}

func TestColdBuildCacheScopeAndActivity(t *testing.T) {
	f := newFixture(t)
	build := derivedData + "/Editor-a/Build/Intermediates.noindex"
	gradle := gradleCaches + "/build-cache-1"
	f.file(build+"/Objects-normal/a.o", 48<<10)
	f.file(gradle+"/dd54", 48<<10)
	f.file(derivedData+"/Editor-a/SourcePackages/source.swift", 48<<10)
	f.file(derivedData+"/Editor-b/Build/Intermediates.noindex/settings.json", 48<<10)
	f.file(".gradle/gradle.properties", 48<<10)
	f.file("Downloads/something.part", 64<<10)
	now := time.Now().Add(65 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	sys := &activitySys{fakeSys: f.sys, known: true}
	f.env.Sys = sys
	menu := f.scan()
	xcode := f.want(menu, build, TierMaybe, kindBuildCache)
	cold := f.want(menu, gradle, TierMaybe, kindBuildCache)
	download := f.want(menu, "Downloads/something.part", TierMaybe, kindPartial)
	f.never(menu, derivedData+"/Editor-a/SourcePackages")
	f.never(menu, derivedData+"/Editor-b")
	f.never(menu, ".gradle/gradle.properties")

	sys.busy = true
	r, err := Eat(f.env, []string{xcode.ID, download.ID}, false)
	if err != nil || len(r.Skipped) != 2 || len(r.Eaten) != 0 {
		t.Fatal(r, err)
	}
	sys.busy = false
	f.file(gradle+"/changed", 4)
	if r, err := Eat(f.env, []string{cold.ID}, false); err != nil || len(r.Eaten) != 0 {
		t.Fatal(r, err)
	}
	sys.known = false
	if found := f.scan().Candidates; len(found) != 0 {
		t.Fatal(found)
	}
}
