package forage

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestVolumeGenerationSurvivesDiscovery(t *testing.T) {
	f, g := goalSetup(t)
	p := f.file("project/asset.zip", 8192)
	dir, err := (directoryScope{dev: g.dev}).open(filepath.Dir(p), 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(dir.fd)
	seen := 0
	for v, ok := range dir.records(make([]byte, 4096), func() bool { return false }) {
		seen++
		st := goalStat(t, p)
		r := volumeFile{e: v, path: p}
		if !ok || v.name != "asset.zip" || !r.match(st, g.dev) {
			t.Fatal("generation lost between bulk read and verification")
		}
		for _, which := range []string{"change", "birth", "write"} {
			s := st
			at := map[string]*unix.Timespec{"change": &s.Ctim, "birth": &s.Btim, "write": &s.Mtim}[which]
			at.Nsec = (at.Nsec + 1) % 1e9
			if r.match(s, g.dev) {
				t.Fatalf("%s within same second accepted", which)
			}
		}
	}
	if seen != 1 || !dir.current() {
		t.Fatal("incomplete observation", seen, dir.err)
	}
	f.file("project/other", 123)
	if dir.current() {
		t.Fatal("changed directory still current")
	}
}

// A protection update can arrive after the last free-space probe starts.
// Recheck after that call, while the exact target is still isolated.
func TestManualSelectionRevokedDuringFinalProbe(t *testing.T) {
	for _, kind := range []string{"render", "rust"} {
		t.Run(kind, func(t *testing.T) {
			var f *fixture
			var id, dir string
			if kind == "rust" {
				f = labRust(t)
				id, dir = auditLab(t, f, 1).Choices[0].ID, labSession
			} else {
				f = renderExample(t, false)
				id, dir = testGroups(t, f, 1)[0].AllID, renderReel
			}
			f.env.fromDisk = true
			before, err := os.ReadDir(f.p(dir))
			if err != nil {
				t.Fatal(err)
			}
			inodes := map[string]uint64{}
			for _, ent := range before {
				inodes[ent.Name()] = goalStat(t, f.p(filepath.Join(dir, ent.Name()))).Ino
			}
			tripped := false
			read := func(string) (int64, error) {
				held, err := filepath.Glob(filepath.Join(f.p(dir), ".dustkeeper-*"))
				if err != nil {
					t.Fatal(err)
				}
				if len(held) > 0 && !tripped {
					tripped = true
					testWrite(t, f.env.configPath(), []byte(`{"protect":["`+dir+`"]}`))
				}
				return 1 << 30, nil
			}
			check := func(files, groups, remaining int, bytes int64, after *int64, err error) {
				if !tripped || err != nil || files != 0 || groups != 0 || remaining != 1 || bytes != 0 || after == nil || *after != 1<<30 {
					t.Fatalf("revoked selection reported as applied (%t, %d, %d, %d, %d, %v)", tripped, files, groups, remaining, bytes, err)
				}
			}
			if kind == "render" {
				r, err := trimRenders(context.Background(), f.env, []string{id}, 10<<30, time.Minute, read)
				if err != nil {
					t.Fatal(err)
				}
				check(r.Files, r.Completed, r.Remaining, r.Deleted, r.After, err)
			} else {
				r, err := clearWork(context.Background(), f.env, "rust", []string{id}, 10<<30, time.Minute, read)
				if err != nil {
					t.Fatal(err)
				}
				check(r.Files, len(r.Completed), r.Remaining, r.Deleted, r.After, err)
			}
			after, err := os.ReadDir(f.p(dir))
			if err != nil || len(after) != len(before) {
				t.Fatal("isolation not rolled back", err)
			}
			for _, ent := range after {
				if inodes[ent.Name()] != goalStat(t, f.p(filepath.Join(dir, ent.Name()))).Ino {
					t.Fatal("original target or identity changed", ent.Name())
				}
			}
		})
	}
}

func TestPinnedFeedParentRequiredAtRename(t *testing.T) {
	f := newFixture(t)
	src := f.file("Downloads/sub/file", 10)
	fp, err := fingerprint(src)
	if err != nil {
		t.Fatal(err)
	}
	parent, err := fingerprint(filepath.Dir(src))
	if err != nil {
		t.Fatal(err)
	}
	modified := fp.ModTime.UnixNano()
	v := &feedSelection{Path: src, Device: fp.Device, Inode: fp.Inode, Changed: fp.ChangeNS, Modified: &modified, ParentDevice: parent.Device, ParentInode: parent.Inode + 1}
	dst := f.p("staged")
	if err := moveExclusive(f.home, src, f.home, dst, fp, v); err != errFeedChanged {
		t.Fatalf("wrong parent accepted: %v", err)
	}
	if _, err := os.Lstat(src); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(dst); !os.IsNotExist(err) {
		t.Fatal("unexpected destination", err)
	}
}

func TestPhysicalDirectoryInventory(t *testing.T) {
	f, g := goalSetup(t)
	path := f.file("project/asset.zip", 4096)
	f.file("project/other.mov", 8192)
	dir := filepath.Dir(path)
	st := goalStat(t, dir)
	s := directoryScope{dev: g.dev}
	if fileDevice(-1) != uint64(^uint32(0)) {
		t.Fatal("dev_t sign extension")
	}
	if d, err := s.read(dir, &st, 1); d != nil || err != unix.E2BIG {
		t.Fatal("overflow returned a partial inventory", err)
	}
	d, err := s.read(dir, &st, 2)
	if err != nil || len(d.names) != 2 {
		t.Fatal("expected complete manifest", err)
	}
	d.Close()
	for _, mode := range []string{"done", "cancel", "break", "replace"} {
		t.Run(mode, func(t *testing.T) {
			list, err := s.read(dir, &st, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer list.Close()
			count := 0
			for name := range list.entries(1, func() bool { return mode == "cancel" && count > 0 }) {
				count++
				got, err := list.member(name)
				if err != nil || got.Ino == 0 {
					t.Fatal("lost metadata", err)
				}
				if mode == "replace" {
					if err := os.Rename(dir, dir+".old"); err != nil {
						t.Fatal(err)
					}
					if err := os.Mkdir(dir, 0700); err != nil {
						t.Fatal(err)
					}
				}
				if mode == "break" || mode == "replace" {
					break
				}
			}
			switch mode {
			case "done":
				if count != 2 || list.err != nil {
					t.Fatal(count, list.err)
				}
			case "cancel", "break":
				if count != 1 || list.err != unix.ECANCELED {
					t.Fatal("ignored cancellation", count, list.err)
				}
			case "replace":
				if count != 1 || list.err != unix.ESTALE {
					t.Fatal("lost a parent replacement", count, list.err)
				}
				if next, err := s.read(dir, &st, 0); next != nil || err != unix.ESTALE {
					t.Fatal("accepted previous object identity", err)
				}
			}
		})
	}
}

func TestRecoveryPublicationBindsTemporaryName(t *testing.T) {
	for _, mode := range []string{"normal", "replaced", "changed", "moved parent", "occupied"} {
		t.Run(mode, func(t *testing.T) {
			f, _ := goalSetup(t)
			src := f.file("recovery/temp", 8192)
			original := goalStat(t, src)
			dst := f.p("recovery/target")
			r, err := newWorkRun(context.Background(), f.env, 10*time.Second, 0, "restore")
			if err != nil {
				t.Fatal(err)
			}
			defer r.root.Close()
			dir, err := r.root.OpenDir([]byte("recovery"))
			if err != nil {
				t.Fatal(err)
			}
			defer dir.Close()
			fd, err := unix.Open(src, goalRead, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer unix.Close(fd)
			switch mode {
			case "replaced":
				if err := os.Rename(src, src+".original"); err != nil {
					t.Fatal(err)
				}
				f.file("recovery/temp", 8192)
			case "changed":
				time.Sleep(2 * time.Millisecond)
				f.file("recovery/temp", 8192, 'z')
				m := time.Unix(0, original.Mtim.Nano())
				if err := os.Chtimes(src, m, m); err != nil {
					t.Fatal(err)
				}
			case "moved parent":
				if err := os.Rename(f.p("recovery"), f.p("recovery-old")); err != nil {
					t.Fatal(err)
				}
				f.file("recovery/temp", 8192)
			case "occupied":
				f.file("recovery/target", 212)
			}
			out := r.publishRecovery(dir, "temp", fd, original, dir, "target", TrackReceipt{Size: 8192})
			if mode == "normal" {
				if out == nil || !out.Restored || goalStat(t, dst).Ino != original.Ino {
					t.Fatal("missing independent receipt", out)
				}
			} else if out != nil || !exists(src) || mode == "occupied" && goalStat(t, dst).Size != 212 || mode != "occupied" && exists(dst) {
				t.Fatal("stale operation was published", out)
			}
		})
	}
}

func TestGoalExpiryDuringFinalCapacityRead(t *testing.T) {
	for _, mode := range []string{"expire", "cancel"} {
		t.Run(mode, func(t *testing.T) {
			f, g := goalSetup(t)
			keeper := f.file(goalProject+"outputs/page.mp4", goalMinSize)
			work := f.file(goalProject+"work/a.mp4", goalMinSize)
			original := goalStat(t, work)
			selected := goalExpect(t, g, 1)[0]
			now := f.env.Now()
			f.env.Now = func() time.Time { return now }
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			reads := 0
			r, err := shareGoal(ctx, f.env, []string{selected.ID}, 1<<40, time.Minute, func(string) (int64, error) {
				reads++
				if reads == 5 {
					if mode == "cancel" {
						cancel()
					} else {
						now = now.Add(goalLifetime)
					}
				}
				return 512 << 20, nil
			})
			if err != nil || reads < 5 || r.Shared != 0 || len(r.Done) != 0 || r.Pending || !exists(keeper) || !goalSame(original, goalStat(t, work)) {
				t.Fatalf("authority expired at the final capacity read: probes=%d result=%+v err=%v", reads, r, err)
			}
		})
	}
}
