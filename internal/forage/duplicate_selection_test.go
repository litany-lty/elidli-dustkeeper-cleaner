package forage

import (
	"os"
	"slices"
	"strings"
	"testing"
)

func chooseGroup(f *fixture, c *Candidate, keep string, paths ...string) (*EatResult, error) {
	return EatWithDuplicates(f.env, []string{c.ID}, false,
		map[string]DuplicateChoice{c.ID: {KeepPath: keep, Paths: paths}})
}

func TestRestoredMemberNeverHidesNewDuplicates(t *testing.T) {
	f := newFixture(t)
	a := f.file("Downloads/海报.png", 8192)
	b := f.file("Downloads/海报 (1).png", 8192)
	f.age("Downloads", 3)
	c := f.want(f.scan(), "Downloads/海报 (1).png", TierMeal, KindDuplicate)
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 {
		t.Fatal(err, r)
	}
	if _, skips, err := Spit(f.env, r.Eaten[0].ID); err != nil || len(skips) > 0 {
		t.Fatal(err, skips)
	}
	menu := f.scan()
	f.never(menu, "Downloads/海报.png")
	f.never(menu, "Downloads/海报 (1).png")

	newCopy := f.file("Downloads/海报 (2).png", 8192)
	f.age("Downloads/海报 (2).png", 2)
	menu = f.scan()
	group := f.want(menu, "Downloads/海报 (2).png", TierMaybe, KindDuplicate)
	if !group.KeepLocked || group.KeepPath != a || group.Selected || !slices.Equal(group.Paths, []string{newCopy}) ||
		len(group.DuplicateFiles) != 2 || !strings.Contains(strings.Join(menu.Notes, ""), "恢复") {
		t.Fatal(group, menu.Notes)
	}
	for _, member := range group.DuplicateFiles {
		if member.Path == b {
			t.Fatal("restored member became selectable", member)
		}
	}
	for _, p := range []string{a, b} {
		if _, err := chooseGroup(f, group, newCopy, p); err == nil {
			t.Fatal("moved a locked member", p)
		}
	}
	if err := os.Remove(a); err != nil {
		t.Fatal(err)
	}
	group = f.want(f.scan(), "Downloads/海报 (2).png", TierMaybe, KindDuplicate)
	if !group.KeepLocked || group.KeepPath != b || len(group.Paths) != 1 {
		t.Fatal("restored member should serve only as keeper", group)
	}
	r, err = chooseGroup(f, group, b, newCopy)
	if err != nil || len(r.Eaten) != 1 || exists(newCopy) || !exists(b) {
		t.Fatal(err, r)
	}
}

func TestBothRestoredCanAnchorLaterDuplicates(t *testing.T) {
	f := newFixture(t)
	a := f.file("Desktop/first.png", int(mb))
	b := f.file("Downloads/second.jpg", int(mb))
	f.age("Desktop", 4)
	f.age("Downloads", 4)
	r, err := Feed(f.env, []string{a, b})
	if err != nil || len(r.Eaten) != 2 {
		t.Fatal(err, r)
	}
	if batch, err := Restore(f.env, "", r.BatchID, false); err != nil || len(batch.RestoredPaths) != 2 {
		t.Fatal(err, batch)
	}
	p := f.file("Downloads/Folder/third.mov", int(mb))
	f.age("Downloads/Folder", 2)
	menu := f.scan()
	group := f.want(menu, "Downloads/Folder/third.mov", TierMaybe, KindDuplicate)
	if !group.KeepLocked || group.KeepPath != a || !slices.Equal(group.Paths, []string{p}) {
		t.Fatal(group)
	}
	f.never(menu, "Desktop/first.png")
	f.never(menu, "Downloads/second.jpg")
}

func TestChooseNewKeeperAndOnlySomeCopies(t *testing.T) {
	f := newFixture(t)
	a := f.file("Desktop/原件.pdf", int(mb))
	b := f.file("Downloads/Folder/保留件.pdf", int(mb))
	c := f.file("Downloads/Folder/Sub/另存.pdf", int(mb))
	d := f.file("Downloads/未选.pdf", int(mb))
	f.age("Desktop", 4)
	f.age("Downloads", 4)
	menu := f.scan()
	group := f.want(menu, "Downloads/Folder/Sub/另存.pdf", TierMaybe, KindDuplicate)
	if group.KeepLocked || group.KeepPath != a || len(group.DuplicateFiles) != 4 || group.KeepPrint.Path != a {
		t.Fatal(group)
	}
	r, err := chooseGroup(f, group, b, c, a)
	if err != nil || len(r.Eaten) != 1 || len(r.Skipped) != 0 || !exists(b) || !exists(d) || exists(a) || exists(c) {
		t.Fatal(err, r)
	}
	entry := r.Eaten[0]
	if entry.KeepPath != b || entry.KeepPrint.Path != b || entry.CandidateID != group.ID || !entry.DigestPaused ||
		len(entry.Bites) != 2 || !strings.Contains(entry.Reason, "保留件.pdf") || !strings.Contains(entry.Title, "2 个") {
		t.Fatal(entry)
	}
	if _, err := chooseGroup(f, group, b, d); err == nil || !exists(d) {
		t.Fatal("replayed a consumed selection")
	}
	// Even a failed menu rewrite cannot authorize a second move.
	if err := writeJSON(f.env.menuPath(), menu); err != nil {
		t.Fatal(err)
	}
	retry, err := chooseGroup(f, group, b, d)
	if err != nil || len(retry.Eaten) != 0 || len(retry.Skipped) == 0 || !exists(d) {
		t.Fatal(err, retry)
	}
	more := f.want(f.scan(), "Downloads/未选.pdf", TierMaybe, KindDuplicate)
	if more.KeepPath != b || !more.KeepLocked || len(more.Paths) != 1 || more.ID == group.ID {
		t.Fatal(more)
	}
	// Identical content under the same name is not the same keeper.
	if err := os.Rename(b, b+".old"); err != nil {
		t.Fatal(err)
	}
	f.file("Downloads/Folder/保留件.pdf", int(mb))
	result, err := Digest(f.env, []string{entry.ID})
	if err != nil || len(result.Digested) != 0 || len(result.Errors) != 2 {
		t.Fatal(err, result)
	}
	f.file("Desktop/原件.pdf", 1234)
	restore, err := Restore(f.env, entry.ID, "", false)
	if err != nil || !slices.Equal(restore.RestoredPaths, []string{c}) || len(restore.Skipped) != 1 {
		t.Fatal(err, restore)
	}
	restore, err = Restore(f.env, entry.ID, "", true)
	if err != nil || len(restore.RestoredPaths) != 1 || restore.RestoredPaths[0] == a || !exists(a) || !exists(d) {
		t.Fatal(err, restore)
	}
}

func TestRejectSelectionsOutsideCurrentGroup(t *testing.T) {
	f := newFixture(t)
	a := f.file("Downloads/a.pdf", 8192)
	b := f.file("Downloads/a (1).pdf", 8192)
	c := f.file("Downloads/tool.dmg", 16384)
	f.age("Downloads", 4)
	menu := f.scan()
	group := f.want(menu, "Downloads/a (1).pdf", TierMeal, KindDuplicate)
	installer := f.want(menu, "Downloads/tool.dmg", TierMeal, KindInstaller)
	for _, choice := range []DuplicateChoice{
		{a, nil}, {"", []string{b}}, {c, []string{a}}, {a, []string{a}}, {b, []string{a, a}},
		{a, []string{b, c}}, {b, []string{f.home + "/Downloads/../Downloads/a.pdf"}},
	} {
		if _, err := EatWithDuplicates(f.env, []string{installer.ID, group.ID}, false, map[string]DuplicateChoice{group.ID: choice}); err == nil {
			t.Fatalf("accepted invalid selection: %+v", choice)
		}
	}
	if _, err := chooseGroup(f, installer, a, b); err == nil {
		t.Fatal("installer accepted as duplicate group")
	}
	choice := map[string]DuplicateChoice{group.ID: {a, []string{b}}}
	for _, ids := range [][]string{nil, {installer.ID}, {group.ID, group.ID}, {group.ID, "unknown"}} {
		if _, err := EatWithDuplicates(f.env, ids, false, choice); err == nil {
			t.Fatal("accepted unrelated selection", ids)
		}
	}
	f.scan()
	if _, err := chooseGroup(f, group, a, b); err == nil || !exists(a) || !exists(b) || !exists(c) {
		t.Fatal("stale group or unexpected move")
	}
}

func TestDuplicateSelectionRechecksEntireGroup(t *testing.T) {
	for _, changed := range []string{"unselected", "keeper", "chosen", "project", "protected", "busy", "unknown"} {
		t.Run(changed, func(t *testing.T) {
			f := newFixture(t)
			a := f.file("Desktop/first.txt", int(mb))
			b := f.file("Downloads/Folder/second.txt", int(mb))
			c := f.file("Downloads/third.txt", int(mb))
			f.age("Desktop", 3)
			f.age("Downloads", 3)
			group := f.want(f.scan(), "Downloads/third.txt", TierMaybe, KindDuplicate)
			switch changed {
			case "project":
				f.file("Downloads/Folder/go.mod", 32)
			case "protected":
				f.env.Config.Protect = []string{a}
			case "busy", "unknown":
				f.env.Sys = &activitySys{busy: changed == "busy"}
			default:
				p := map[string]string{"unselected": a, "keeper": b, "chosen": c}[changed]
				if err := os.Rename(p, p+".old"); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(p, []byte(strings.Repeat("x", int(mb))), 0644); err != nil {
					t.Fatal(err)
				}
			}
			r, err := chooseGroup(f, group, b, c)
			if err != nil || len(r.Eaten) > 0 || len(r.Skipped) == 0 || !exists(a) || !exists(b) || !exists(c) {
				t.Fatal(err, r)
			}
		})
	}
}

func TestLegacyGroupKeepsItsDefaultOnly(t *testing.T) {
	f := newFixture(t)
	a := f.file("Downloads/test.txt", 4096)
	b := f.file("Downloads/test (1).txt", 4096)
	f.age("Downloads", 3)
	menu := f.scan()
	group := f.want(menu, "Downloads/test (1).txt", TierMeal, KindDuplicate)
	group.DuplicateFiles = nil
	group.KeepPrint = nil
	group.ID = candidateID(menu.SnapshotID, *group)
	if err := writeJSON(f.env.menuPath(), menu); err != nil {
		t.Fatal(err)
	}
	if _, err := chooseGroup(f, group, b, a); err == nil {
		t.Fatal("legacy keeper had no fingerprint")
	}
	r, err := Eat(f.env, []string{group.ID}, false)
	if err != nil || len(r.Eaten) != 1 || !exists(a) || exists(b) {
		t.Fatal(err, r)
	}
}

func TestSelectedCloneEstimateExcludesEveryRetainedMember(t *testing.T) {
	files := []DuplicateFile{{"a", 100, "a"}, {"b", 100, "a"}, {"c", 100, "b"}, {"d", 100, "b"}, {"e", 100, ""}}
	set := map[string]bool{"a": true, "c": true}
	if got := selectedDuplicateBytes(files, set); got != 0 {
		t.Fatal(got)
	}
	set["b"], set["e"] = true, true
	if got := selectedDuplicateBytes(files, set); got != 200 {
		t.Fatal(got)
	}
}

func TestActiveDuplicateCannotBeClaimedByInstallerRule(t *testing.T) {
	f := newFixture(t)
	f.file("Desktop/source.dmg", int(mb))
	f.file("Downloads/copy.dmg", int(mb))
	f.age("Desktop", 4)
	f.age("Downloads", 4)
	for _, sys := range []*activitySys{{busy: true, known: true}, {known: false}} {
		f.env.Sys = sys
		menu := f.scan()
		f.never(menu, "Desktop/source.dmg")
		f.never(menu, "Downloads/copy.dmg")
		if !strings.Contains(strings.Join(menu.Notes, ""), "占用") {
			t.Fatal(menu.Notes)
		}
	}
}
