package forage

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// This analysis is deliberately independent of execution. Even a matching
// range is not a recovery recipe. Do not grant permission, suppress recency
// guards, create a track ticket or add these bytes to a target plan.
type workVideo struct {
	path, ext          string
	size, private, mod int64
}
type workUnit struct {
	size   int
	digest [32]byte
}
type workStream struct {
	units      []workUnit
	private    int64
	full, part bool
}

func annexPrefix(b []byte) int {
	if len(b) >= 4 && b[0] == 0 && b[1] == 0 && b[2] == 0 && b[3] == 1 {
		return 4
	}
	if len(b) >= 3 && b[0] == 0 && b[1] == 0 && b[2] == 1 {
		return 3
	}
	return 0
}
func splitAnnex(b []byte, eof bool) (int, []byte, error) {
	if len(b) == 0 && eof {
		return 0, nil, nil
	}
	if len(b) < 5 && !eof {
		return 0, nil, nil
	}
	head := annexPrefix(b)
	if head == 0 || len(b) <= head {
		return 0, nil, errTrack
	}
	off := bytes.Index(b[head:], []byte{0, 0, 1})
	if off < 0 {
		if !eof {
			return 0, nil, nil
		}
		return len(b), b, nil
	}
	off += head
	if off > head && b[off-1] == 0 {
		off--
	}
	if off <= head {
		return 0, nil, errTrack
	}
	return off, b[:off], nil
}

func workAnnex(ctx context.Context, r io.Reader, size int64, limit int) ([]workUnit, bool) {
	s := bufio.NewScanner(r)
	s.Buffer(make([]byte, 128<<10), 16<<20)
	s.Split(splitAnnex)
	n := int64(0)
	var out []workUnit
	idr := -1
	for s.Scan() {
		block := s.Bytes()
		lead := annexPrefix(block)
		if lead == 0 || len(block) <= lead || ctx.Err() != nil || len(out) >= limit {
			return nil, false
		}
		raw := block[lead:]
		kind := raw[0] & 31
		if raw[0]&128 != 0 || kind == 0 || kind > 23 {
			return nil, false
		}
		if kind == 5 {
			if idr != -1 && idr != lead {
				return nil, false
			}
			idr = lead
		} else if lead != 4 {
			return nil, false
		}
		n += int64(len(block))
		out = append(out, workUnit{len(raw), sha256.Sum256(raw)})
	}
	return out, s.Err() == nil && n == size && idr != -1 && len(out) >= 5 && ctx.Err() == nil
}
func workMovie(ctx context.Context, rd io.ReaderAt, size int64) ([]workUnit, bool) {
	var units []workUnit
	count, err := streamAVC(ctx, rd, size, func(b []byte) error {
		if len(units) >= 100000 || len(b) == 0 || ctx.Err() != nil {
			return errTrack
		}
		units = append(units, workUnit{len(b), sha256.Sum256(b)})
		return nil
	})
	return units, err == nil && count >= 5 && count <= len(units)
}

// KMP keeps repetitive frames from turning comparison into a quadratic scan.
func containsUnits(track, needle []workUnit) bool {
	if len(needle) < 5 || len(needle) > len(track) {
		return false
	}
	skip := make([]int, len(needle))
	for i, j := 1, 0; i < len(needle); i++ {
		for j > 0 && needle[j] != needle[i] {
			j = skip[j-1]
		}
		if needle[j] == needle[i] {
			j++
		}
		skip[i] = j
	}
	i := 0
	for _, u := range track {
		for i > 0 && needle[i] != u {
			i = skip[i-1]
		}
		if u == needle[i] {
			i++
		}
		if i == len(needle) {
			return true
		}
	}
	return false
}
func (w *taskWalk) inspectVideo(ctx context.Context, a *taskDir, item workVideo, stamps map[string]string, limit int) ([]workUnit, bool) {
	rel := strings.TrimPrefix(item.path, a.bucket.path+"/")
	if ctx.Err() != nil || w.stop() || w.guard() != nil || !workMemberName(rel) || w.mediaRead+item.size > 12<<30 || limit <= 0 {
		return nil, false
	}
	st, ok := w.standalone(item.path)
	if !ok || st.Size != item.size || st.Mtim.Sec != item.mod || st.Mode&0022 != 0 || max(st.Mtim.Sec, st.Ctim.Sec) > w.out.ScannedAt-86400 {
		return nil, false
	}
	fd, err := unix.Open(item.path, goalRead, 0)
	if err != nil {
		return nil, false
	}
	f := os.NewFile(uintptr(fd), "compare-video")
	defer f.Close()
	var current unix.Stat_t
	if unix.Fstat(fd, &current) != nil || taskStamp(&current) != taskStamp(&st) {
		return nil, false
	}
	attrs, ok := goalAttributes(fd, st.Ino)
	if !ok || attrs.private != item.private {
		return nil, false
	}
	w.g.e.inspectionProgress("workTracks", int(w.mediaRead>>20), 0)
	w.mediaRead += item.size
	var units []workUnit
	if item.ext == ".h264" {
		units, ok = workAnnex(ctx, f, item.size, limit)
	} else {
		units, ok = workMovie(ctx, f, item.size)
	}
	if !ok || ctx.Err() != nil || w.stop() || unix.Fstat(fd, &current) != nil || taskStamp(&current) != taskStamp(&st) || !goalLive(item.path, st, true) {
		return nil, false
	}
	stamps[item.path] = taskStamp(&st)
	return units, true
}
func (w *taskWalk) reviewMedia(a *taskDir) {
	s := &a.study
	if len(s.videoFiles) == 0 {
		return
	}
	movies := map[string][]workVideo{}
	sources := map[string][]workVideo{}
	var order []string
	for _, v := range s.videoFiles {
		dir := filepath.Dir(v.path)
		if v.ext == ".mp4" {
			movies[dir] = append(movies[dir], v)
		}
		if v.ext == ".h264" && v.private > 0 {
			if len(sources[dir]) == 0 {
				order = append(order, dir)
			}
			sources[dir] = append(sources[dir], v)
		}
	}
	// Size and chronology only identify a question to ask. A MOV may retain
	// alternate audio, edit lists or timecode which its MP4 does not have.
	for _, v := range s.videoFiles {
		if v.ext != ".mov" || v.private <= 0 || v.size < 10<<20 {
			continue
		}
		hits := 0
		for _, p := range movies[filepath.Dir(v.path)] {
			delta := p.mod - v.mod
			if delta >= 0 && delta <= 120 && p.size >= v.size*99/100 && p.size <= v.size*101/100 && taskMediaRole(filepath.Base(p.path)) == "master" {
				hits++
			}
		}
		if hits == 1 {
			s.RelatedMovies++
			s.MovieBytes += v.private
		}
	}
	pairs := a.ReviewFirst && !a.Cited && s.hasMaster && s.Trials > 0
	if !w.out.TracksChecked || w.focus != "" || len(sources) == 0 && !pairs || a.Layout != "" || a.Open || a.Paused || a.Updated || a.Continued || a.SiblingActive || a.Stopped || w.stop() || !w.out.ActivityKnown || w.g.e.inCheckout(a.bucket.path) || protectedBy(w.g.e.userAvoid, a.bucket.path, true) {
		return
	}
	timeout := min(w.g.deadline.Sub(time.Now()), 90*time.Second)
	ctx, cancel := context.WithTimeout(w.ctx, timeout)
	defer cancel()
	proof := &MediaCoverage{Limited: s.videoLimit}
	if pairs {
		var extra []string
		for dir, clips := range movies {
			if len(sources[dir]) == 0 && len(clips) > 1 {
				extra = append(extra, dir)
			}
		}
		sort.Strings(extra)
		order = append(order, extra...)
	}
	var aligned [][]string
	stamps := map[string]string{}
	for _, dir := range order {
		raw := sources[dir]
		proof.Total += len(raw)
		if len(movies[dir]) == 0 || len(raw) > 96 || len(movies[dir]) > 96 {
			proof.Limited = true
			continue
		}
		var pending []workStream
		left := 240000
		for _, v := range raw {
			units, ok := w.inspectVideo(ctx, a, v, stamps, min(100000, left))
			if !ok {
				proof.Limited = true
				continue
			}
			left -= len(units)
			pending = append(pending, workStream{units: units, private: v.private})
		}
		if len(pending) == 0 && (!pairs || len(movies[dir]) < 2) {
			continue
		}
		groups := map[[32]byte][]string{}
		for _, v := range movies[dir] {
			units, ok := w.inspectVideo(ctx, a, v, stamps, 100000)
			if !ok {
				proof.Limited = true
				continue
			}
			if pairs && len(v.path) <= 1200 {
				key := pictureKey(units)
				groups[key] = append(groups[key], strings.TrimPrefix(v.path, a.bucket.path+"/"))
			}
			for i := range pending {
				p := &pending[i]
				if p.full || !containsUnits(units, p.units) {
					continue
				}
				if len(p.units) == len(units) {
					p.full = true
				} else {
					p.part = true
				}
			}
		}
		for _, paths := range groups {
			if len(paths) > 1 && len(paths) <= 12 {
				sort.Strings(paths)
				aligned = append(aligned, paths)
			}
		}
		for _, p := range pending {
			if p.full {
				proof.Full++
				proof.FullBytes += p.private
			} else if p.part {
				proof.Fragments++
				proof.FragmentBytes += p.private
			}
		}
	}
	if len(stamps) > 0 {
		if ctx.Err() != nil || !w.g.trackOpened(w.g.e.Home) || w.g.workBusy[pathKey(a.bucket.path)] {
			s.watch = true
			return
		}
		for p, mark := range stamps {
			st, ok := w.standalone(p)
			if !ok || taskStamp(&st) != mark {
				s.watch = true
				return
			}
		}
	}
	if !w.stop() {
		if proof.Total > 0 {
			s.MediaProof = proof
		}
		sort.Slice(aligned, func(i, j int) bool { return aligned[i][0] < aligned[j][0] })
		s.SamePicture = aligned[:min(8, len(aligned))]
	}
}

// Hash the ordered elementary units with their lengths. This deliberately
// says nothing about audio, timecode, metadata, container or display timing.
func pictureKey(units []workUnit) [32]byte {
	h := sha256.New()
	var buf [8]byte
	for _, u := range units {
		binary.BigEndian.PutUint64(buf[:], uint64(u.size))
		h.Write(buf[:])
		h.Write(u.digest[:])
	}
	return [32]byte(h.Sum(nil))
}
