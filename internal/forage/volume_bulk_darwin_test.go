package forage

import (
	"encoding/binary"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
)

func TestVolumeBulkNative(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "大照片.png")
	if err := os.WriteFile(p, make([]byte, 1555555), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, "cache"), 0700); err != nil {
		t.Fatal(err)
	}
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	b := make([]byte, 65536)
	n, err := volumeBulk(fd, b)
	if n != 2 || err != nil {
		t.Fatalf("entries %d: %v", n, err)
	}
	for j := 0; j < n; j++ {
		size := binary.LittleEndian.Uint32(b)
		entry := b[:size]
		v, ok := volumeParse(entry)
		if !ok {
			t.Fatalf("invalid %x", entry[:min(len(entry), 180)])
		}
		var st unix.Stat_t
		if unix.Fstatat(fd, v.name, &st, unix.AT_SYMLINK_NOFOLLOW) != nil || v.inode != st.Ino || v.dev != st.Dev || v.uid != st.Uid || v.birth != st.Btim.Sec || v.change != st.Ctim.Sec || v.mod != st.Mtim.Sec || v.access != st.Atim.Sec {
			t.Fatalf("%+v", v)
		}
		if v.name == "大照片.png" {
			if !v.certain || v.private != st.Blocks*512 || v.logical != st.Size || v.links != 1 {
				t.Fatalf("%+v", v)
			}
			for _, p := range []int{0, 4, 16, 24, 28, 112, 120} {
				x := append([]byte(nil), entry...)
				clear(x[p : p+4])
				if _, ok := volumeParse(x); ok {
					t.Fatal("accepted malformed entry", p)
				}
			}
			for _, p := range []int{20, 140, 148, 156} {
				x := append([]byte(nil), entry...)
				if p == 140 || p == 156 {
					for j := p; j < p+8; j++ {
						x[j] = 255
					}
				} else {
					clear(x[p : p+8])
				}
				if e, ok := volumeParse(x); ok && (e.private != 0 || e.certain) {
					t.Fatal("trusted uncertain extent", p)
				}
			}
		} else if v.kind != vmDirectory {
			t.Fatal("bad folder")
		}
		b = b[size:]
	}
}
