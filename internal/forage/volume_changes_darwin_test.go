package forage

import (
	"context"
	"golang.org/x/sys/unix"
	"os"
	"testing"
	"time"
)

func TestVolumeActiveImageObservation(t *testing.T) {
	f, _ := goalSetup(t)
	path := f.file("Documents/Lab/disk.qcow2", 1<<20)
	var st unix.Stat_t
	if unix.Lstat(path, &st) != nil {
		t.Fatal("missing test disk")
	}
	key := volumeKey{"home", "Documents/Lab", "project"}
	for _, mode := range []string{"unchanged", "extend", "rewrite", "rename", "link", "reserved", "missing", "shrink"} {
		t.Run(mode, func(t *testing.T) {
			path = f.file("Documents/Lab/disk.qcow2", 1<<20)
			if unix.Lstat(path, &st) != nil {
				t.Fatal("stat")
			}
			w := volumeWalk{ctx: context.Background(), dev: st.Dev, e: f.env, until: time.Now().Add(time.Minute), now: time.Now().Unix(), out: &VolumeMap{Capacity: 1 << 40, ActivityKnown: true}, buckets: map[volumeKey]*volumeBucket{}, seen: map[uint64]bool{}, reserved: map[uint64]bool{}, open: map[string]bool{pathKey(f.p(key.folder)): true, pathKey(path): true}}
			a := w.bucket(key)
			v := volumeEntry{name: "disk.qcow2", birth: st.Btim.Sec, mod: st.Mtim.Sec, access: st.Atim.Sec, change: st.Ctim.Sec, uid: st.Uid, links: 1, inode: st.Ino, logical: st.Size, alloc: st.Blocks * 512, private: st.Blocks * 512, certain: true}
			w.add(v, a, a.path)
			if len(w.watch) != 1 {
				t.Fatal("open image not sampled")
			}
			var changed = 0
			images := 1
			growth := false
			switch mode {
			case "extend":
				h, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
				if err != nil {
					t.Fatal(err)
				}
				if _, err = h.Write(make([]byte, 1<<20)); err != nil {
					t.Fatal(err)
				}
				if err = h.Sync(); err != nil {
					t.Fatal(err)
				}
				h.Close()
				changed = 1
				growth = true
			case "rewrite":
				mt := time.Now().Add(5 * time.Second)
				if err := os.Chtimes(path, mt, mt); err != nil {
					t.Fatal(err)
				}
				changed = 1
			case "rename":
				if os.Rename(path, path+".bak") != nil {
					t.Fatal("rename")
				}
				f.file("Documents/Lab/disk.qcow2", 2<<20)
				images = 0
			case "link":
				if os.Rename(path, path+".original") != nil || os.Symlink(path+".original", path) != nil {
					t.Fatal("symlink")
				}
				defer os.Remove(path)
				images = 0
			case "reserved":
				w.reserved[st.Ino] = true
				images = 0
			case "missing":
				if os.Remove(path) != nil {
					t.Fatal("unlink fixture")
				}
				images = 0
			case "shrink":
				if os.Truncate(path, 4096) != nil {
					t.Fatal("truncate fixture")
				}
				changed = 1
			}
			w.finishOpen()
			w.rows()
			got := w.out.Rows[0]
			if got.OpenImages != images || got.ChangedLarge != changed || (got.AllocatedGrowth > 0) != growth || !got.Active || got.QuietDays != 0 || got.Private != v.private || w.out.Private != v.private {
				t.Fatalf("disagrees: %+v", got)
			}
		})
	}
}
