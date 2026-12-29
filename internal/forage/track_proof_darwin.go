package forage

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"golang.org/x/sys/unix"
	"io"
	"path/filepath"
	"strings"
	"time"
)

// A matching frame count, codec, duration, picture hash, file name or
// compressed payload alone never authorises removing an elementary stream.
// Verify every byte, even the Annex B delimiters, parameter sets and SEI.
// Only two unambiguous delimiter conventions can be replayed.
type trackRecipe struct {
	Raw         string `json:"raw"`
	Movie       string `json:"movie"`
	Bytes       int64  `json:"bytes"`
	Digest      string `json:"digest"`
	ShortIDR    bool   `json:"short_idr"`
	MovieID     uint64 `json:"movie_id"`
	MovieBirth  int64  `json:"movie_birth"`
	MovieChange int64  `json:"movie_change"`
	MovieSize   int64  `json:"movie_size"`
}

func (m trackRecipe) id() string {
	b, _ := json.Marshal(m)
	sum := sha256.Sum256(b)
	return "T1." + base64.RawURLEncoding.EncodeToString(sum[:])
}
func (m trackRecipe) match(s unix.Stat_t) bool {
	return m.MovieID == s.Ino && m.MovieBirth == s.Btim.Nano() && m.MovieChange == s.Ctim.Nano() && m.MovieSize == s.Size
}
func (m trackRecipe) good() bool {
	if m.Bytes < goalMinSize || m.Bytes > 2<<30 || m.MovieSize < goalMinSize || m.MovieSize > 3<<30 || m.MovieID == 0 || m.MovieBirth <= 0 || m.MovieChange <= 0 || !trackID.MatchString("T1."+m.Digest) {
		return false
	}
	return trackPath(m.Raw, m.Movie)
}
func trackPath(raw, mp4 string) bool {
	if !filepath.IsLocal(raw) || !filepath.IsLocal(mp4) || filepath.Clean(raw) != raw || filepath.Clean(mp4) != mp4 || filepath.Dir(raw) != filepath.Dir(mp4) || !strings.EqualFold(filepath.Ext(raw), ".h264") || !strings.EqualFold(filepath.Ext(mp4), ".mp4") || !goalComponent(filepath.Base(mp4)) {
		return false
	}
	a := strings.Split(raw, "/")
	if len(a) < 5 || len(a) > 17 || a[0] != "Documents" {
		return false
	}
	start := 2
	switch strings.ToLower(a[1]) {
	case "chatgpt":
		start = 3
	case "codex":
		start = 4
	case "antigravity":
		return false
	}
	if len(a) < start+3 || a[start] != "work" {
		return false
	}
	for i, name := range a {
		if !goalComponent(name) || i > 0 && protectedArtifactPart(name) {
			return false
		}
	}
	return true
}

type trackReadAt struct {
	fd    int
	cost  *int64
	limit int64
}

func (s trackReadAt) ReadAt(p []byte, off int64) (int, error) {
	if off < 0 || int64(len(p)) > s.limit-*s.cost {
		return 0, errTrack
	}
	return (goalSampleFD{s.fd, s.cost}).ReadAt(p, off)
}
func trackBytes(ctx context.Context, mp4 io.ReaderAt, orig io.Reader, target io.Writer, m *trackRecipe) error {
	if ctx.Err() != nil || m == nil || m.Bytes <= 0 || m.Bytes > 2<<30 || (orig == nil) == (target == nil) {
		return errTrack
	}
	sum := sha256.New()
	prefix := [4]byte{0, 0, 0, 1}
	var received int64
	var scratch [128 << 10]byte
	var shortSeen bool
	var raw *bufio.Reader
	if orig != nil {
		raw = bufio.NewReaderSize(orig, 128<<10)
	}
	send := func(b []byte) error {
		if len(b) == 0 || int64(len(b)) > m.Bytes-received || ctx.Err() != nil {
			return errTrack
		}
		if raw != nil {
			for pos := 0; pos < len(b); {
				n := min(len(b)-pos, len(scratch))
				if _, err := io.ReadFull(raw, scratch[:n]); err != nil || !bytes.Equal(b[pos:pos+n], scratch[:n]) {
					return errTrack
				}
				pos += n
			}
		} else if n, err := target.Write(b); err != nil || n != len(b) {
			return errTrack
		}
		sum.Write(b)
		received += int64(len(b))
		return nil
	}
	count, err := streamAVC(ctx, mp4, m.MovieSize, func(unit []byte) error {
		if len(unit) == 0 {
			return errTrack
		}
		idr := unit[0]&31 == 5
		if idr && !shortSeen {
			shortSeen = true
			if raw != nil {
				p, err := raw.Peek(4)
				if err != nil {
					return errTrack
				}
				m.ShortIDR = bytes.Equal(p[:3], prefix[1:])
			}
		}
		begin := 0
		if idr && m.ShortIDR {
			begin = 1
		}
		if send(prefix[begin:]) != nil {
			return errTrack
		}
		return send(unit)
	})
	if err != nil || !shortSeen || count < 5 || received != m.Bytes || ctx.Err() != nil {
		return errTrack
	}
	digest := base64.RawURLEncoding.EncodeToString(sum.Sum(nil))
	if raw != nil {
		if _, err := raw.ReadByte(); err != io.EOF {
			return errTrack
		}
		if m.Digest != "" && m.Digest != digest {
			return errTrack
		}
		m.Digest = digest
	} else if m.Digest != digest {
		return errTrack
	}
	return nil
}
func (r *workRun) streamCandidate(g *goalScan, f *goalFile) bool {
	s := f.stat
	return !f.output && s.Size <= 3<<30 && min(s.Atim.Sec, s.Btim.Sec, s.Ctim.Sec, s.Mtim.Sec) > 0 &&
		max(s.Btim.Sec, s.Mtim.Sec, s.Ctim.Sec) <= r.stamp-7*86400 && s.Atim.Sec <= r.stamp-3*86400 &&
		r.allowed(f.path, s) && g.taskHold[pathKey(goalWorkArea(f))] == "" && !g.referenced(f) && g.clear(f) && r.idle(f.path)
}
func (r *workRun) streams() {
	// Isolate the media budget so a very large library does not cancel an
	// otherwise complete Rust/rollback review. Never promote a partial tree.
	deadline := minDeadline(r.until.Add(-2*time.Second), 75*time.Second)
	ctx, cancel := context.WithDeadline(r.ctx, deadline)
	defer cancel()
	g := &goalScan{e: r.e, dev: r.dev, deadline: deadline, streamOnly: true, reviewCanceled: func() bool { return ctx.Err() != nil || goalInterrupted(r.e) }, cutoff: time.Unix(r.stamp-3*86400, 0).UnixNano(), plan: &GoalPlan{}, pauses: r.pauses}
	if !g.handles() {
		r.report.Limited = true
		return
	}
	// Do not use a per-entry cancellation probe that hits the disk.
	g.reviewCanceled = func() bool { return ctx.Err() != nil }
	g.gather()
	r.out.Visited += g.plan.Visited
	if g.stopped() || g.plan.Blocked != "" || !g.handles() {
		r.report.Limited = true
		return
	}
	if g.plan.Limited {
		r.report.Limited = true
	}
	groups := map[string][]*goalFile{}
	var raw []*goalFile
	for _, f := range g.files {
		if !r.streamCandidate(g, f) {
			continue
		}
		if f.ext == ".mp4" {
			d := filepath.Dir(f.path)
			groups[d] = append(groups[d], f)
			continue
		}
		if f.ext == ".h264" && f.candidate() && f.stat.Size <= 2<<30 && goalWorkArea(f) != "" {
			raw = append(raw, f)
		}
	}
	r.e.inspectionProgress("workStream", 0, len(raw))
	const maxBytes = 32 << 30
	var cost int64
	tries := 0
	checked := map[string]bool{}
	for i, a := range raw {
		if g.stopped() || cost >= maxBytes || tries >= 2048 || r.stop() || goalInterrupted(r.e) {
			r.report.Limited = true
			return
		}
		r.e.inspectionProgress("workStream", i+1, len(raw))
		area := goalWorkArea(a)
		if !r.idle(area) {
			continue
		}
		if _, ok := checked[area]; !ok {
			left := 30000
			checked[area] = g.quietTree(area, 0, &left)
		}
		if !checked[area] || g.referenced(a) {
			r.hold("stream", "同一任务仍有活动、引用或工程依赖。")
			continue
		}
		choices := groups[filepath.Dir(a.path)]
		if len(choices) > 2048 {
			r.report.Limited = true
			continue
		}
		var match *verifiedWork
		for _, b := range choices {
			if tries >= 2048 || cost >= maxBytes || g.stopped() {
				r.report.Limited = true
				return
			}
			if b.stat.Size < a.stat.Size-a.stat.Size/50 || b.stat.Size > a.stat.Size+a.stat.Size/4+(4<<20) || g.referenced(b) || a.stat.Ino == b.stat.Ino {
				continue
			}
			tries++
			match = r.verifyTrack(ctx, a, b, &cost, maxBytes)
			if match != nil {
				break
			}
		}
		if match == nil {
			r.hold("stream", "没有可逐字节重建的同目录视频，或裸流可能是原件。")
			continue
		}
		r.add(match)
	}
}
func (r *workRun) verifyTrack(ctx context.Context, a, b *goalFile, cost *int64, limit int64) *verifiedWork {
	raw, _ := filepath.Rel(r.e.Home, a.path)
	movie, _ := filepath.Rel(r.e.Home, b.path)
	if !trackPath(raw, movie) {
		return nil
	}
	src, ok := r.piece(a.path, 7, 2<<30, nil)
	if !ok || !goalSame(src.stat, a.stat) || src.stat.Ctim != a.stat.Ctim {
		return nil
	}
	movieFD := b.open(false)
	if movieFD < 0 {
		return nil
	}
	defer unix.Close(movieFD)
	movieFile := trackReadAt{movieFD, cost, limit}
	if count, err := avcCount(ctx, movieFile, b.stat.Size); err != nil || count < 5 {
		return nil
	}
	rawFD := a.open(false)
	if rawFD < 0 {
		return nil
	}
	defer unix.Close(rawFD)
	m := trackRecipe{Raw: raw, Movie: movie, Bytes: a.stat.Size, MovieID: b.stat.Ino, MovieSize: b.stat.Size, MovieBirth: b.stat.Btim.Nano(), MovieChange: b.stat.Ctim.Nano()}
	if trackBytes(ctx, movieFile, io.NewSectionReader(trackReadAt{rawFD, cost, limit}, 0, m.Bytes), nil, &m) != nil || !m.good() || !a.check(rawFD, true) || !b.check(movieFD, true) || !goalReadUnchanged(a) || !goalReadUnchanged(b) {
		return nil
	}
	v := &verifiedWork{WorkChoice: WorkChoice{Kind: "stream", Folder: raw, Evidence: "已从同目录 MP4 还原全部编码数据，与裸流逐字节相同。", Retain: "保留 " + filepath.Base(b.path) + " 和本机恢复记录。依赖原路径的脚本需要先恢复。"}, track: &m, scope: goalWorkArea(a), anchors: map[string]unix.Stat_t{b.path: b.stat}, locks: []string{b.path}, pieces: []workPiece{src}}
	return v
}
