package forage

import (
	"golang.org/x/sys/unix"
	"os"
)

// Sample the metadata of files already open at the first process observation.
// Sampled paths and process identifiers are never included in the report.
type volumeSample struct {
	f      volumeFile
	before unix.Stat_t
}

func (w *volumeWalk) readSample(f volumeFile) (unix.Stat_t, bool) {
	var st unix.Stat_t
	if w.stop() || f.e.birth <= 0 || w.reserved[f.e.inode] || protectedBy(w.e.userAvoid, f.path, true) {
		return st, false
	}
	// O_EVTONLY, with no data reads or writes; reject links anywhere in the path.
	fd, err := unix.Open(f.path, unix.O_EVTONLY|unix.O_NOFOLLOW_ANY|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return st, false
	}
	defer unix.Close(fd)
	if unix.Fstat(fd, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Dev != w.dev || st.Ino != f.e.inode || st.Uid != uint32(os.Getuid()) || st.Flags != 0 || st.Nlink != 1 || st.Btim.Sec != f.e.birth || st.Blocks < 0 || st.Blocks > w.out.Capacity/512 || st.Size < 0 {
		return st, false
	}
	if len(w.pauses) > 0 && w.pauses[pauseKey(&goalFile{stat: st})] > 0 {
		return st, false
	}
	return st, true
}

func (w *volumeWalk) noteOpen(v volumeEntry, a *volumeBucket, base string) {
	p := base + "/" + v.name
	if !w.open[pathKey(p)] || !w.open[pathKey(a.path)] || !v.certain || v.links != 1 {
		return
	}
	if len(w.watch) >= 4096 {
		return
	}
	f := volumeFile{v, a, p}
	st, ok := w.readSample(f)
	if ok {
		w.watch = append(w.watch, volumeSample{f, st})
	}
}

func (w *volumeWalk) finishOpen() {
	// The change in allocated blocks is a write-pressure clue. Never add it
	// to private space, the reclaimable budget or the net free-space change.
	for _, s := range w.watch {
		if w.stop() {
			return
		}
		f, before := s.f, s.before
		st, ok := w.readSample(f)
		if !ok || before.Btim != st.Btim {
			continue
		}
		a := f.a
		if volumeFormat(f.e.name) == "disk" {
			a.OpenImages++
		}
		if before.Mtim == st.Mtim && st.Size == before.Size && st.Blocks == before.Blocks {
			continue
		}
		a.ChangedLarge++
		extra := (st.Blocks - before.Blocks) * 512
		if extra > 0 && extra <= w.out.Capacity-a.AllocatedGrowth {
			a.AllocatedGrowth += extra
		}
	}
	w.watch = nil
}
