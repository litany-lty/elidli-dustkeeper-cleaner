package forage

import (
	"crypto/sha256"
	"golang.org/x/sys/unix"
	"os"
	"sort"
	"strings"
	"time"
)

type volumeFile struct {
	e    volumeEntry
	a    *volumeBucket
	path string
}

// Only an explicit local content review can opt in to this pass. Never hash
// conversation stores, settings, installed software trees, databases or keys.
func volumeMayCompare(a *volumeBucket, base, name string) bool {
	if a.Area != "home" || a.Folder == "" {
		return false
	}
	switch a.Kind {
	case "work", "frames", "delivery", "deliveries", "build", "project", "scratch", "downloads":
	default:
		return false
	}
	if a.Kind == "scratch" && a.Folder != ".codex/visualizations" {
		return false
	}
	switch volumeFormat(name) {
	case "image", "media", "model", "installer", "compiled", "archive", "source", "disk":
	default:
		if !volumeWeb(a, base, name) {
			return false
		}
	}
	p := strings.ToLower(base + "/" + name)
	return !containsAny(p, "/.git/", "/.hg/", "/.svn/", "/.local/", "/.config/", "/.secret", "/.ssh/", "/private/", "/secrets", "/secret/", "/secret.", "/auth", "/tokens", "/credential", "/cookies", "/database", "/backup", "/vault/", "/sessions/", "/connections/", "/keychains", "/certificates", "/key.", "password", "keychain", "wallet", "keystore", ".app/", ".app.bak/", ".app.previous/", "/node_modules/", "/venv/", "/.venv/", "/application-local.")
}
func (v volumeFile) match(st unix.Stat_t, dev int32) bool {
	return st.Dev == dev && st.Mode&unix.S_IFMT == unix.S_IFREG && st.Ino == v.e.inode && st.Uid == uint32(os.Getuid()) && st.Nlink == 1 && st.Flags == 0 && st.Size == v.e.logical && st.Blocks*512 == v.e.alloc && st.Ctim.Sec == v.e.change && st.Mtim.Sec == v.e.mod && st.Btim.Sec == v.e.birth && v.e.generation.valid() && generationOf(st) == v.e.generation
}
func (v volumeFile) stable(w *volumeWalk) bool {
	var st unix.Stat_t
	return !w.stop() && unix.Lstat(v.path, &st) == nil && v.match(st, w.dev) && plainPath(v.path, false)
}

// Keep one accounting rule for pinned content reads. The caller owns
// the descriptor and revalidates the observed version after the last byte.
// A zero sample width requests a complete, sequential digest.
type contentRead struct {
	fd     int
	size   int64
	buf    []byte
	used   *int64
	stop   func() bool
	header func([]byte) bool
}

func (r contentRead) digest(sample int, middle bool) ([32]byte, bool) {
	var none [32]byte
	if len(r.buf) == 0 || sample < 0 || sample > len(r.buf) || r.size < int64(sample) {
		return none, false
	}
	sum := sha256.New()
	read := func(off int64, n int) bool {
		if r.stop() || off < 0 || int64(n) > r.size-off {
			return false
		}
		m, err := unix.Pread(r.fd, r.buf[:n], off)
		*r.used += int64(max(m, 0))
		if m != n || err != nil || off == 0 && r.header != nil && !r.header(r.buf[:n]) {
			return false
		}
		sum.Write(r.buf[:n])
		return true
	}
	if sample > 0 {
		if !read(0, sample) || middle && !read(r.size/2, sample) || !read(r.size-int64(sample), sample) {
			return none, false
		}
	} else {
		for off := int64(0); off < r.size; {
			n := min(r.size-off, int64(len(r.buf)))
			if !read(off, int(n)) {
				return none, false
			}
			off += n
		}
	}
	sum.Sum(none[:0])
	return none, true
}

// Caller has independently checked the discovery scope and size threshold.
func (w *volumeWalk) hashObserved(v volumeFile, full bool, buf []byte) ([32]byte, bool) {
	var none [32]byte
	if w.stop() || v.e.logical < 32768 || len(buf) < 32768 || w.open[pathKey(v.path)] || w.reserved[v.e.inode] || protectedBy(w.e.userAvoid, v.path, true) {
		return none, false
	}
	want := int64(3 * 32768)
	if full {
		want = v.e.logical
	}
	if want > 64<<30-w.read {
		w.out.CompareLimited = true
		return none, false
	}
	fd, err := unix.Open(v.path, goalRead, 0)
	if err != nil {
		return none, false
	}
	defer unix.Close(fd)
	var st, after unix.Stat_t
	if unix.Fstat(fd, &st) != nil || !v.match(st, w.dev) {
		return none, false
	}
	if len(w.pauses) > 0 && w.pauses[pauseKey(&goalFile{stat: st})] > 0 {
		return none, false
	}
	if a, ok := goalAttributes(fd, st.Ino); !ok || a.private != v.e.private {
		return none, false
	}
	_, _ = unix.FcntlInt(uintptr(fd), unix.F_NOCACHE, 1)
	r := contentRead{fd, v.e.logical, buf, &w.read, w.stop, func(b []byte) bool { return volumeWebHeader(v.e.name, b) }}
	sample := 32768
	if full {
		sample = 0
	}
	digest, ok := r.digest(sample, true)
	if !ok {
		return none, false
	}
	if unix.Fstat(fd, &after) != nil || !v.match(after, w.dev) || st.Ctim != after.Ctim || st.Mtim != after.Mtim || !v.stable(w) {
		return none, false
	}
	return digest, true
}

// Both the immediate review and the volume map prove full contents
// under the same byte ceiling. Their candidate sets and reporting stay
// separate. Neither pass can produce an execution selector.
type contentSurvey[T any] struct {
	source   func(T) volumeFile
	eligible func(T) bool
	limited  *bool
	progress func(int, int)
	compared *int
}

func (p contentSurvey[T]) collect(w *volumeWalk, rows []T) [][]T {
	bySize := map[int64][]T{}
	for _, row := range rows {
		v := p.source(row)
		bySize[v.e.logical] = append(bySize[v.e.logical], row)
	}
	sizes := duplicateSizes(bySize, func(t T) bool { return p.source(t).e.private > 0 })
	buf := make([]byte, 1<<20)
	var verified [][]T
	for index, n := range sizes {
		if w.stop() || w.read >= 64<<30 {
			*p.limited = true
			break
		}
		if index%32 == 0 {
			p.progress(index, len(sizes))
			if w.guard() != nil {
				w.err = errVolumeMap
				return nil
			}
		}
		matches := equalContents(bySize[n], nil, func(t T, full bool) ([32]byte, bool) {
			if p.compared != nil {
				p.progress(index, len(sizes))
			}
			if w.stop() || !p.eligible(t) {
				*p.limited = true
				return [32]byte{}, false
			}
			hash, ok := w.hashObserved(p.source(t), full, buf)
			if !ok {
				*p.limited = true
			} else if full && p.compared != nil {
				*p.compared++
			}
			return hash, ok
		})
		for _, set := range matches {
			verified = append(verified, set.files)
		}
	}
	// The closing event is a freshness boundary even with no matching
	// lengths. Final evidence checks must run after observers see it.
	p.progress(len(sizes), len(sizes))
	return verified
}

func (w *volumeWalk) compareContent() {
	survey := contentSurvey[volumeFile]{
		source:   func(v volumeFile) volumeFile { return v },
		eligible: func(v volumeFile) bool { return volumeHasSize(v.a, v.e, w.now) },
		limited:  &w.out.CompareLimited,
		progress: func(i, n int) { w.e.inspectionProgress("volumeCompare", i, n) },
	}
	w.verified = survey.collect(w, w.candidates)
}

// Make final checks against the closing activity snapshot.
func (w *volumeWalk) finishMatches() {
	// Never promote a match to a deletion. Charge at most N-1 exclusive
	// portions and assign each to just one row. Byte equality is not proof
	// that a release or backup is dispensable.
	reviews := w.workReasons()
	for index, vs := range w.verified {
		if w.stop() {
			w.out.CompareLimited = true
			break
		}
		valid := true
		for _, v := range vs {
			if !v.stable(w) {
				valid = false
				break
			}
		}
		if !valid {
			w.out.CompareLimited = true
			continue
		}
		sort.Slice(vs, func(i, j int) bool {
			if vs[i].e.private == vs[j].e.private {
				return vs[i].path < vs[j].path
			}
			return vs[i].e.private < vs[j].e.private
		})
		var amount int64
		for _, v := range vs[1:] {
			v.a.Overlap += v.e.private
			v.a.Repeated.add(v.e.idleDays(w.now), v.e.private)
			amount += v.e.private
		}
		if amount > 0 {
			w.out.MatchGroups++
			w.out.Overlap += amount
			reason := w.copyReason(vs)
			if reason == "work" {
				reason = reviews[index]
				if reason == "" {
					reason = "context"
				}
			}
			sample := VolumeMatch{Bytes: vs[0].e.logical, Count: len(vs), Overlap: amount, Reason: reason}
			for i, v := range vs[:min(len(vs), 256)] {
				p := strings.TrimPrefix(v.path, w.e.Home+"/")
				if i < 6 {
					sample.Paths = append(sample.Paths, p)
				} else {
					sample.More = append(sample.More, p)
				}
			}
			w.out.Matches = append(w.out.Matches, sample)
		}
	}
	sort.Slice(w.out.Matches, func(i, j int) bool {
		left, right := w.out.Matches[i], w.out.Matches[j]
		if left.Overlap != right.Overlap {
			return left.Overlap > right.Overlap
		}
		return left.Paths[0] < right.Paths[0]
	})
	// Bound the number of names as well as groups. The measurement
	// covers all verified groups even if the visible list is truncated.
	budget := 8 << 20
	for i, m := range w.out.Matches {
		for _, p := range m.Paths {
			budget -= len(p) + 4
		}
		for _, p := range m.More {
			budget -= len(p) + 4
		}
		if i >= 4096 || budget < 0 {
			w.out.LocationLimit = true
			w.out.Matches = w.out.Matches[:i]
			break
		}
		if m.Count > len(m.Paths)+len(m.More) {
			w.out.LocationLimit = true
		}
	}
	w.verified = nil
	if w.read > 0 && time.Now().After(w.until) {
		w.out.CompareLimited = true
	}

}
