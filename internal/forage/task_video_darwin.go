package forage

import (
	"context"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// The optional video check only visits a matched output and the largest
// tagged MP4 in its associated work area. Bounds are independent of file
// length. Do not decode tracks, invoke a player, or follow external media.
type taskHeader struct {
	f           io.ReaderAt
	left, reads int
}

func (h *taskHeader) ReadAt(buf []byte, pos int64) (int, error) {
	if pos < 0 || len(buf) > h.left || h.reads <= 0 {
		return 0, errAVCFormat
	}
	h.left -= len(buf)
	h.reads--
	return h.f.ReadAt(buf, pos)
}

func taskFormat(ctx context.Context, source io.ReaderAt, size int64) (TaskVideo, bool) {
	h := &taskHeader{source, 256 << 10, 1024}
	r := avcSource{ctx: ctx, src: h}
	idx, err := r.index(size)
	if err != nil || ctx.Err() != nil || r.visualWidth < 1 || r.visualHeight < 1 || idx.samples < 1 {
		return TaskVideo{}, false
	}
	return TaskVideo{r.visualWidth, r.visualHeight, idx.samples}, true
}

func (w *taskWalk) videoHeader(ctx context.Context, p *goalFile) (TaskVideo, bool) {
	var none TaskVideo
	if ctx.Err() != nil || p == nil || w.g.blocked[pathKey(p.path)] || w.g.pauses[pauseKey(p)] > 0 || w.reserved[p.stat.Ino] || protectedBy(w.g.e.userAvoid, p.path, false) ||
		!goalRegularFloor(p.stat, w.g.dev, w.out.ScannedAt*1e9, 1) || !plainPath(p.path, false) || !goalLive(p.path, p.stat, true) {
		return none, false
	}
	fd, err := unix.Open(p.path, goalRead, 0)
	if err != nil {
		return none, false
	}
	f := os.NewFile(uintptr(fd), "video-header")
	defer f.Close()
	current := func() bool {
		var st unix.Stat_t
		if unix.Fstat(fd, &st) != nil || !goalSame(p.stat, st) || st.Ctim != p.stat.Ctim || !goalLive(p.path, st, true) {
			return false
		}
		_, ok := goalAttributes(fd, st.Ino)
		return ok
	}
	if !current() {
		return none, false
	}
	format, ok := taskFormat(ctx, f, p.stat.Size)
	if !ok || !current() {
		return none, false
	}
	return format, true
}

func (w *taskWalk) videoExamples() error {
	ctx, cancel := context.WithDeadline(w.ctx, minDeadline(w.g.deadline, 12*time.Second))
	defer cancel()
	left := 32
	for j, a := range w.areas {
		if left <= 0 || ctx.Err() != nil {
			break
		}
		row := &w.out.Rows[j]
		if !row.ReviewFirst || row.Web || a.master == nil || !strings.EqualFold(filepath.Ext(row.Example), ".mp4") {
			continue
		}
		p, ok := w.found[a.outputKey]
		if !ok || !w.checkProof(a.outputKey, p) {
			continue
		}
		if err := w.guard(); err != nil {
			return err
		}
		left--
		output := &goalFile{path: w.g.e.rel(p.rel)}
		if unix.Lstat(output.path, &output.stat) != nil || w.idx.fileToken(p.rel, &output.stat) != a.outputKey {
			continue
		}
		out, ok := w.videoHeader(ctx, output)
		if !ok {
			continue
		}
		master, ok := w.videoHeader(ctx, a.master)
		if !ok || !w.checkProof(a.outputKey, p) || !goalLive(a.master.path, a.master.stat, true) {
			continue
		}
		row.Comparison = &TaskComparison{Example: out, Master: master}
	}
	return w.ctx.Err()
}
