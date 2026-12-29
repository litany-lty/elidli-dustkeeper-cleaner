package forage

import (
	"encoding/binary"
	"io"
	"regexp"
	"strings"
)

// These legacy heuristics are retained only to characterize old test samples.
// The shipping engine never uses either to authorize a move or deletion.
var proofName = regexp.MustCompile(`^proof([_-]?[0-9]{1,6})?\.rgba$`)

// Recognize a direct write to the particular file, never a mention, a
// reader, or a writer targeting a different frame. Never execute the script.
func writesProof(src, name string) bool {
	if !proofName.MatchString(name) || strings.ContainsAny(src, "\x00") ||
		strings.Contains(src, "'''") || strings.Contains(src, "\"\"\"") {
		return false
	}
	path := `(?:'work/` + regexp.QuoteMeta(name) + `'|"work/` + regexp.QuoteMeta(name) + `")`
	// Only unambiguous, top-level statements. A conditional branch, an
	// input, a log message, or a second output assignment is not evidence.
	write := regexp.MustCompile(`^(?:with\s+open\(\s*` + path + `\s*,\s*(?:mode\s*=\s*)?(?:'wb'|"wb")\s*\)\s+as\s+\w+\s*:|(?:pathlib\.)?Path\(\s*` + path + `\s*\)\.write_bytes\(\s*[^)#\s][^#;]*\))\s*$`)
	out := regexp.MustCompile(`^(?i:out|output|out_path|output_path|output_file|video_out|delivery|delivery_path)\s*=`)
	var writer, delivery bool
	for line := range strings.SplitSeq(src, "\n") {
		code, _, _ := strings.Cut(line, "#")
		if write.MatchString(code) {
			writer = true
		}
		if prefix := out.FindString(strings.TrimSpace(code)); prefix != "" {
			if !strings.HasPrefix(code, prefix) {
				return false
			}
			target := strings.TrimSpace(code[len(prefix):])
			if delivery || target != "'delivery.mp4'" && target != "\"delivery.mp4\"" {
				return false
			}
			delivery = true
		}
	}
	return writer && delivery
}

// Inspect only ISO BMFF box headers and track metadata. Bound reads and
// reject truncated, zero-length, overlapping and fragmented-only movies.
func deliveredMovie(r io.ReaderAt, size int64) bool {
	if size < mb {
		return false
	}
	budget := 4096
	read := func(off int64, b []byte) bool { n, err := r.ReadAt(b, off); return n == len(b) && err == nil }
	type box struct {
		typ        string
		start, end int64
	}
	children := func(parent box) ([]box, bool) {
		var boxes []box
		for at := parent.start; at < parent.end; {
			budget--
			var buf [8]byte
			left := parent.end - at
			if budget < 0 || left < 8 || !read(at, buf[:]) {
				return nil, false
			}
			typ := string(buf[4:8])
			length := int64(binary.BigEndian.Uint32(buf[:4]))
			header := int64(8)
			if length == 1 {
				if left < 16 || !read(at+8, buf[:]) {
					return nil, false
				}
				length = int64(binary.BigEndian.Uint64(buf[:]))
				header = 16
			}
			if length < header || length > left {
				return nil, false
			}
			boxes = append(boxes, box{typ, at + header, at + length})
			at += length
		}
		return boxes, true
	}
	root, ok := children(box{end: size})
	if !ok || len(root) < 3 || root[0].typ != "ftyp" || root[0].end-root[0].start < 8 {
		return false
	}
	var media int64
	var movie box
	for _, b := range root {
		switch b.typ {
		case "moov":
			if movie.end != 0 {
				return false
			}
			movie = b
		case "mdat":
			media += b.end - b.start
		}
	}
	if media < mb/2 || movie.end == 0 {
		return false
	}
	find := func(b box, kind string) box {
		list, ok := children(b)
		if !ok {
			return box{}
		}
		for _, sub := range list {
			if sub.typ == kind {
				return sub
			}
		}
		return box{}
	}
	tracks, ok := children(movie)
	if !ok {
		return false
	}
	for _, track := range tracks {
		if track.typ != "trak" {
			continue
		}
		mdia := find(track, "mdia")
		h := find(mdia, "hdlr")
		var handler [4]byte
		if h.end-h.start < 12 || !read(h.start+8, handler[:]) || string(handler[:]) != "vide" {
			continue
		}
		sizes := find(find(find(mdia, "minf"), "stbl"), "stsz")
		var fields [12]byte
		if sizes.end-sizes.start < 12 || !read(sizes.start, fields[:]) {
			return false
		}
		fixed, count := int64(binary.BigEndian.Uint32(fields[4:])), int64(binary.BigEndian.Uint32(fields[8:]))
		if count <= 0 || count > media {
			return false
		}
		if fixed > 0 {
			return sizes.end-sizes.start == 12 && fixed <= media/count
		}
		if count*4 != sizes.end-sizes.start-12 || count > 1<<20 {
			return false
		}
		// A table of zeros or out-of-bounds lengths cannot establish video.
		var chunk [4096]byte
		for at := sizes.start + 12; at < sizes.end; {
			data := chunk[:min(int64(len(chunk)), sizes.end-at)]
			if !read(at, data) {
				return false
			}
			at += int64(len(data))
			for len(data) > 0 {
				n := int64(binary.BigEndian.Uint32(data))
				if n == 0 || n > media {
					return false
				}
				media -= n
				data = data[4:]
			}
		}
		return true
	}
	return false
}
