package forage

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A member can explain a retained track. It cannot be a share candidate or
// keeper. Never use a member name to construct a path on the host.
func (g *goalScan) zipEvidence(report *DiskReport) map[string]string {
	found := map[string]string{}
	if report == nil || g.e.Sys == nil || g.plan.Blocked != "" || g.plan.Pending || g.stopped() {
		return found
	}
	b := goalZipBudget{g, minDeadline(g.deadline, 15*time.Second), min(goalMaxRead, g.plan.Read+(2<<30))}
	archives := map[string][]DiskItem{}
	var tracks []DiskItem
	for _, v := range report.Items {
		if !b.active() {
			return found
		}
		if v.Origin != "创作工作区" || !v.Exact || v.FileCount != 0 || v.Frames != nil || v.Composition != nil ||
			v.Actionable || v.StageID != "" || v.Bytes < goalMinSize || v.Bytes > 1<<30 {
			continue
		}
		switch strings.ToLower(filepath.Ext(v.Path)) {
		case ".zip":
			dir := filepath.Dir(v.Path)
			archives[dir] = append(archives[dir], v)
		case ".h264", ".f32le":
			tracks = append(tracks, v)
		}
	}
	attempts := 0
	for _, track := range tracks {
		for _, archive := range archives[filepath.Dir(track.Path)] {
			if attempts >= 32 || !b.active() {
				return found
			}
			attempts++
			if b.match(track, archive) {
				found[track.Path] = archive.Path
				break
			}
		}
	}
	return found
}

type goalZipBudget struct {
	g     *goalScan
	until time.Time
	limit int64
}

func (b *goalZipBudget) active() bool {
	return !b.g.stopped() && time.Now().Before(b.until) && b.g.plan.Read < b.limit
}

// Count both streams, including directory reads, mismatches and errors.
type goalZipReader struct {
	*goalZipBudget
	file *os.File
	info goalFile
}

func (r *goalZipReader) ReadAt(p []byte, off int64) (int, error) {
	if !r.active() || int64(len(p)) > r.limit-r.g.plan.Read {
		return 0, os.ErrDeadlineExceeded
	}
	n, err := r.file.ReadAt(p, off)
	r.g.plan.Read += int64(n)
	return n, err
}

func (b *goalZipBudget) open(item DiskItem) *goalZipReader {
	g := b.g
	path := item.Path
	rel, codex := strings.CutPrefix(path, g.e.rel(codexWork)+"/")
	if !codex {
		var ok bool
		if rel, ok = strings.CutPrefix(path, g.e.rel(chatWork)+"/"); !ok {
			return nil
		}
	}
	parts := strings.Split(rel, "/")
	for i, part := range parts {
		p, dir := strings.Join(parts[:i+1], "/"), i < len(parts)-1
		if !goalComponent(part) || !plainComponent(part) || codex && !visibleForReview(p, true, dir) || !codex && !visibleChatWork(p, dir) {
			return nil
		}
	}
	r := &goalZipReader{goalZipBudget: b, info: goalFile{path: path}}
	f := &r.info
	if !b.active() || protectedBy(g.e.userAvoid, path, true) || !g.clear(f) || !plainPath(path, false) ||
		unix.Lstat(path, &f.stat) != nil || !goalRegular(f.stat, g.dev, g.cutoff) ||
		f.bytes() != item.Bytes || !g.e.goalAncestors(f) || !sortComplete(path) {
		return nil
	}
	fd, err := unix.Open(path, goalRead, 0)
	if err != nil {
		return nil
	}
	r.file = os.NewFile(uintptr(fd), path)
	if !r.stable() {
		r.file.Close()
		return nil
	}
	return r
}

// Download provenance may differ. This check is read-only and deliberately
// separate from goalFile.open/check, which protect the sharing operation.
func (r *goalZipReader) stable() bool {
	f, fd := &r.info, int(r.file.Fd())
	var s unix.Stat_t
	if !r.active() || unix.Fstat(fd, &s) != nil || !goalSame(f.stat, s) || f.stat.Ctim != s.Ctim ||
		!r.g.e.goalAncestors(f) || !goalLive(f.path, f.stat, true) || !sortComplete(f.path) {
		return false
	}
	_, ok := goalAttributes(fd, s.Ino)
	return ok
}

func (b *goalZipBudget) match(track, archive DiskItem) bool {
	// onlyUs has an eight-second subprocess timeout. Leave enough time
	// to recheck open handles and identity before reporting a match.
	_, real := b.g.e.Sys.(realSystem)
	if real && time.Until(b.until) < 8200*time.Millisecond {
		return false
	}
	src := b.open(track)
	if src == nil {
		return false
	}
	defer src.file.Close()
	pack := b.open(archive)
	if pack == nil {
		return false
	}
	defer pack.file.Close()
	members := pack.index()
	var target *zip.File
	for _, m := range members {
		if int64(m.UncompressedSize64) == src.info.stat.Size && strings.EqualFold(filepath.Ext(m.Name), filepath.Ext(track.Path)) {
			if target != nil {
				return false // ambiguous member
			}
			target = m
		}
	}
	if target == nil || src.info.stat.Size+pack.info.stat.Size > b.limit-b.g.plan.Read {
		return false
	}
	buf := make([]byte, 2*256<<10)
	for _, m := range members {
		if !b.compare(m, src, m == target, buf) {
			return false
		}
	}
	if real && time.Until(b.until) < 8200*time.Millisecond {
		return false
	}
	idle, known := b.g.onlyUs([]string{track.Path, archive.Path}, []uint64{src.info.stat.Ino, pack.info.stat.Ino})
	return idle && known && src.stable() && pack.stable() && b.active()
}

// A small flat ZIP32, no split volumes, extra fields, comments, aliases,
// encryption or overlapping records. Bound the index before zip.NewReader.
func (r *goalZipReader) index() []*zip.File {
	size := r.info.stat.Size
	le := binary.LittleEndian
	z, start, ok := boundedZIP(r, size, 16, 16<<10)
	if !ok {
		return nil
	}
	var pos, expanded int64
	central := start
	seen := map[string]bool{}
	for _, m := range z.File {
		key := pathKey(m.Name)
		typ := m.ExternalAttrs >> 16 & unix.S_IFMT
		if len(m.Name) > 255 || !plainComponent(m.Name) || !goalComponent(m.Name) || seen[key] || !m.Mode().IsRegular() ||
			(typ != 0 && typ != unix.S_IFREG) || m.ExternalAttrs&0x418 != 0 || m.Flags&^0x808 != 0 || len(m.Extra) != 0 || m.Comment != "" ||
			(m.Method != zip.Store && m.Method != zip.Deflate) || m.CompressedSize64 > uint64(size) ||
			m.UncompressedSize64 > 1<<30 || m.UncompressedSize64 > 128*m.CompressedSize64 ||
			(m.Method == zip.Store && m.CompressedSize64 != m.UncompressedSize64) {
			return nil
		}
		seen[key] = true
		expanded += int64(m.UncompressedSize64)
		var record [46]byte
		if _, err := r.ReadAt(record[:], central); err != nil || le.Uint16(record[34:]) != 0 || int64(le.Uint32(record[42:])) != pos {
			return nil
		}
		central += int64(len(record) + len(m.Name))
		offset, err := m.DataOffset()
		var head [30 + 255]byte
		h := head[:30+len(m.Name)]
		if err != nil || expanded > 1<<30 || offset != pos+int64(len(h)) {
			return nil
		}
		if _, err := r.ReadAt(h, pos); err != nil || le.Uint32(h) != 0x04034b50 ||
			le.Uint16(h[6:]) != m.Flags || le.Uint16(h[8:]) != m.Method ||
			int(le.Uint16(h[26:])) != len(m.Name) || le.Uint16(h[28:]) != 0 || string(h[30:]) != m.Name {
			return nil
		}
		pos = offset + int64(m.CompressedSize64)
		fields := h[14:26]
		if m.Flags&8 != 0 {
			if !bytes.Equal(fields, make([]byte, 12)) {
				return nil
			}
			var desc [16]byte
			if _, err := r.ReadAt(desc[:], pos); err != nil {
				return nil
			}
			fields = desc[:12]
			pos += 12
			if le.Uint32(desc[:]) == 0x08074b50 {
				fields = desc[4:]
				pos += 4
			}
		}
		if pos > start || le.Uint32(fields) != m.CRC32 || le.Uint32(fields[4:]) != m.CompressedSize || le.Uint32(fields[8:]) != m.UncompressedSize {
			return nil
		}
	}
	if pos != start || central != size-22 {
		return nil
	}
	return z.File
}

func (b *goalZipBudget) compare(m *zip.File, src *goalZipReader, target bool, buf []byte) bool {
	r, err := m.Open()
	if err != nil {
		return false
	}
	defer r.Close()
	var crc uint32
	var pos int64
	chunk, original := buf[:len(buf)/2], buf[len(buf)/2:]
	for b.active() {
		n, err := r.Read(chunk)
		if err != nil && err != io.EOF || n == 0 && err == nil || pos+int64(n) > int64(m.UncompressedSize64) {
			return false
		}
		if target && n > 0 {
			if k, e := src.ReadAt(original[:n], pos); e != nil || k != n || !bytes.Equal(chunk[:n], original[:n]) {
				return false
			}
		}
		crc = crc32.Update(crc, crc32.IEEETable, chunk[:n])
		pos += int64(n)
		if err == io.EOF {
			if target {
				if k, e := src.ReadAt(original[:1], pos); k != 0 || e != io.EOF {
					return false
				}
			}
			return pos == int64(m.UncompressedSize64) && crc == m.CRC32
		}
	}
	return false
}
