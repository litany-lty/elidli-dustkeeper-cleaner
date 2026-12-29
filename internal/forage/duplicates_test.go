package forage

import (
	"os"
	"strings"
	"testing"
	"time"
)

func TestRenamedLargeDuplicateNeedsReviewAndIntactKeeper(t *testing.T) {
	f := newFixture(t)
	grantSnacks(f.env)
	const size = int(renamedDuplicateMin)
	keep := f.file("Desktop/剪辑母版.mp4", size)
	copy := f.file("Downloads/a.bin", size)
	f.file("Downloads/a (1).bin", size)
	other := f.file("Downloads/different.mp4", size)
	// Same size, prefix and suffix. One changed byte must disqualify it.
	editMiddle(t, other)
	f.age("Downloads", 5)
	f.age("Desktop", 2)
	menu := f.scan()
	c := f.want(menu, "Downloads/a.bin", TierMaybe, KindDuplicate)
	if c.KeepPath != keep || c.Selected || len(c.Paths) != 2 || len(c.ContentHash) != 64 ||
		findByPath(menu, f.p("Downloads/a (1).bin")) != c ||
		!strings.Contains(c.Reason, "~/Desktop/剪辑母版.mp4") || !strings.Contains(c.Reason, "~/Downloads/") {
		t.Fatal(c)
	}
	f.never(menu, "Desktop/剪辑母版.mp4")
	f.never(menu, "Downloads/different.mp4")

	automatic, err := Eat(f.env, nil, true)
	if err != nil || len(automatic.Eaten) > 0 || !exists(copy) {
		t.Fatal(err, automatic)
	}
	editMiddle(t, keep)
	confirmed, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(confirmed.Eaten) != 0 || len(confirmed.Skipped) != 2 || !exists(copy) {
		t.Fatal(err, confirmed)
	}
}

func editMiddle(t *testing.T, p string) {
	t.Helper()
	file, err := os.OpenFile(p, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if _, err := file.WriteAt([]byte("!"), renamedDuplicateMin/2); err != nil {
		t.Fatal(err)
	}
}

func TestRenamedDuplicateRecheckedAtDigest(t *testing.T) {
	f := newFixture(t)
	keep := f.file("Desktop/original.dmg", int(renamedDuplicateMin))
	f.file("Downloads/offline-installer.dmg", int(renamedDuplicateMin))
	f.age("Downloads", 4)
	f.age("Desktop", 4)
	menu := f.scan()
	c := f.want(menu, "Downloads/offline-installer.dmg", TierMaybe, KindDuplicate)
	f.never(menu, "Desktop/original.dmg")
	r, err := Eat(f.env, []string{c.ID}, false)
	if err != nil || len(r.Eaten) != 1 || !exists(keep) {
		t.Fatal(err, r)
	}
	entry := r.Eaten[0]
	editMiddle(t, keep)
	d, err := Digest(f.env, []string{entry.ID})
	if err != nil || len(d.Digested) != 0 || len(d.Errors) != 1 || !exists(entry.Bites[0].Stored) {
		t.Fatal(err, d)
	}
}

func TestDuplicateIgnoresIneligibleFiles(t *testing.T) {
	f := newFixture(t)
	const size = int(renamedDuplicateMin)
	f.env.Config.Protect = []string{"Downloads/Protected.mov"}
	f.env.Config.ProjectRoots = []string{"~/Downloads/Configured"}
	f.file("Desktop/source.mov", size)
	f.file("Desktop/tiny.bin", 8192)
	f.file("Downloads/tiny.pdf", 8192)
	f.file("Downloads/protected.mov", size)
	f.file("Downloads/credentials.json", size)
	f.file("Downloads/suspended.CRDOWNLOAD", size)
	f.file("Downloads/partial.download", size)
	f.file("Downloads/cloud.icloud", size)
	f.file("Downloads/paused.part", size)
	f.file("Downloads/paused.bin", size)
	f.file("Downloads/paused.bin.aria2", 5)
	f.file("Downloads/Package.app/movie.mp4", size)
	f.file("Downloads/Folder/Sub/TooDeep/movie.mp4", size)
	f.file("Downloads/Team/.git/HEAD", 32)
	f.file("Downloads/Team/movie.mp4", size)
	f.file("Downloads/Configured/movie.mp4", size)
	f.file("Downloads/Export/package.json", 24)
	f.file("Downloads/Export/src/movie.mp4", size)
	f.file("Downloads/.hidden/movie.mp4", size)
	f.file("Downloads/Unfinished.download/movie.mp4", size)
	f.file("Downloads/Images/.hidden.mp4", size)
	hard := f.file("Downloads/hard.mov", size)
	if err := os.Link(hard, f.p("Downloads/hard (1).mov")); err != nil {
		t.Fatal(err)
	}
	f.age("Desktop", 3)
	f.age("Downloads", 3)
	f.file("Downloads/fresh.mov", size)
	if err := os.Symlink(f.p("Desktop/source.mov"), f.p("Downloads/alias.mov")); err != nil {
		t.Fatal(err)
	}
	for _, c := range f.scan().Candidates {
		if c.Kind == KindDuplicate {
			t.Fatalf("unexpected duplicate from excluded inputs: %+v", c)
		}
	}
}

func TestDuplicateReadLimitsAndUnsafeTrees(t *testing.T) {
	f := newFixture(t)
	p := f.file("Downloads/a.bin", 4096)
	b := duplicateBudget{deadline: time.Now().Add(time.Second), left: 4096}
	if _, ok := b.hash(p); !ok || b.left != 0 {
		t.Fatal("exact budget should suffice", b.left)
	}
	if sig, ok := b.hash(p); ok || sig != "" || !b.limited {
		t.Fatal("exhausted budget yielded a signature", b.left)
	}
	if _, ok := contentHash(p, time.Now().Add(-time.Second)); ok {
		t.Fatal("timed out hash accepted")
	}
	for _, name := range []string{"Album/episode.part", "Album (1)/episode.part", "Film.app/project.mov", "Film (1).app/project.mov"} {
		f.file("Downloads/"+name, 8192)
	}
	f.age("Downloads", 4)
	for _, c := range f.scan().Candidates {
		if c.Kind == KindDuplicate {
			t.Fatal("duplicate contains partial download or package", c)
		}
	}
}

func TestDuplicateBytesShareOnlyConfirmedClones(t *testing.T) {
	items := []DiskItem{{CloneGroup: "a", Bytes: 1024}, {CloneGroup: "a", Bytes: 1024}}
	if got, shared := duplicateBytes(items); got != 0 || !shared {
		t.Fatal(got, shared)
	}
	items = append(items, DiskItem{CloneGroup: "b", Bytes: 1024}, DiskItem{CloneGroup: "b", Bytes: 1024}, DiskItem{Bytes: 1024})
	if got, shared := duplicateBytes(items); got != 2048 || !shared {
		t.Fatal(got, shared)
	}
}

func TestDuplicatePrefixFilterBounded(t *testing.T) {
	f := newFixture(t)
	a := f.file("Downloads/first.mp4", 1<<20, 'a')
	b := f.file("Desktop/second.mp4", 1<<20, 'b')
	c := f.file("Desktop/third.mp4", 1<<20, 'a')
	budget := duplicateBudget{deadline: time.Now().Add(time.Second), left: 3 * (64 << 10)}
	paths := budget.matchingPrefixes([]string{a, b, c})
	if len(paths) != 2 || paths[0] != a || paths[1] != c || budget.left != 0 {
		t.Fatal(paths, budget.left)
	}
	if _, ok := budget.hash(a); ok {
		t.Fatal("prefix proof accepted as a full duplicate")
	}
}
