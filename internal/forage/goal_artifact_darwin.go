package forage

import (
	"bytes"
	"encoding/base64"
	"io"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"

	"golang.org/x/sys/unix"
)

// These formats can enter a foreground copy-on-write review only. They do
// not enter a cache, staging or automatic-deletion rule.
func reportDirectory(path string) bool {
	switch strings.ToLower(filepath.Base(filepath.Dir(path))) {
	case "成品", "对照", "展示", "comparisons", "showcase", "finished", "deliverables":
		return true
	}
	return false
}

func insideReportDirectory(rel string) bool {
	for dir := filepath.Dir(rel); dir != "." && dir != "/"; dir = filepath.Dir(dir) {
		if reportDirectory(filepath.Join(dir, "file.html")) {
			return true
		}
	}
	return false
}

func protectedArtifactPart(part string) bool {
	part = strings.ToLower(part)
	if containsAny(part, "原始", "原件", "原图", "原画", "源文件", "母版", "备份", "存档", "训练集", "交付", "数据集", "历史版本", "恢复点", "快照", "权重", "模型", "检查点", "backup", "checkpoint", "safetensors") {
		return true
	}
	for _, token := range strings.FieldsFunc(part, func(r rune) bool { return !unicode.IsLetter(r) }) {
		switch token {
		case "outputs", "release", "releases", "weights", "weight", "ckpt", "inputs", "input", "dataset", "datasets", "training", "train", "vault", "archives", "archive", "history", "snapshots", "snapshot", "model", "models", "before", "private", "restore", "restored", "version", "versions", "original", "originals", "raw", "source", "sources", "master", "masters", "lora", "loras", "optimizer", "embedding", "embeddings":
			return true
		}
	}
	return false
}

func artifactKind(rel string, size int64, output bool) string {
	if output || size < goalMinSize {
		return ""
	}
	switch strings.ToLower(filepath.Ext(rel)) {
	case ".html":
		if size <= 512<<20 && reportDirectory(rel) {
			return "离线预览"
		}
	case ".npy", ".npz":
		if size <= 64<<20 && filepath.Dir(rel) != "." {
			return goalArray
		}
	}
	return ""
}

func (f *goalFile) reportPage() bool {
	return !f.output && f.ext == ".html" && reportDirectory(f.path)
}

func artifactPath(f *goalFile) bool {
	root := goalWorkArea(f)
	if root == "" {
		return false
	}
	work := filepath.Join(f.project, "work")
	rel, err := filepath.Rel(work, f.path)
	if err != nil || !filepath.IsLocal(rel) {
		return false
	}
	for _, name := range strings.Split(rel, "/") {
		if !goalComponent(name) {
			return false
		}
		if protectedArtifactPart(name) {
			return false
		}
	}
	return true
}

// Format checks are only vetoes. Both files have to pass the identity,
// policy, full digest, final byte comparison and live-handle guards as well.
type goalSampleFD struct {
	fd   int
	read *int64
}

func (r goalSampleFD) ReadAt(b []byte, at int64) (int, error) {
	n, err := unix.Pread(r.fd, b, at)
	*r.read += int64(max(n, 0))
	if n < 0 {
		return 0, err
	}
	if err == nil && n != len(b) {
		err = io.ErrUnexpectedEOF
	}
	return n, err
}

var embeddedAsset = regexp.MustCompile(`(?i)(?:\b(?:src|poster)\s*=\s*['"]|"[a-z0-9_-]{1,64}"\s*:\s*")data:(image/png|image/jpeg|image/webp|model/gltf-binary);base64,([a-z0-9+/]{64})`)

func reportHTML(data []byte) bool {
	raw := bytes.TrimSpace(bytes.TrimPrefix(data, []byte{0xef, 0xbb, 0xbf}))
	html := bytes.ToLower(raw)
	if !bytes.HasPrefix(html, []byte("<!doctype html>")) || !bytes.Contains(html, []byte("<html")) {
		return false
	}
	// Match only an actual media attribute or a JSON value in an embedded
	// script. Verify a bounded binary prefix. Never execute the document.
	for _, loc := range embeddedAsset.FindAllSubmatchIndex(raw, 8) {
		prefix := html[:loc[0]]
		if bytes.LastIndex(prefix, []byte("<!--")) > bytes.LastIndex(prefix, []byte("-->")) {
			continue
		}
		if raw[loc[0]] == '"' {
			if bytes.LastIndex(prefix, []byte("<script")) <= bytes.LastIndex(prefix, []byte("</script")) {
				continue
			}
		} else if bytes.LastIndexByte(prefix, '<') <= bytes.LastIndexByte(prefix, '>') {
			continue
		}
		buf := make([]byte, 48)
		n, err := base64.StdEncoding.Decode(buf, raw[loc[4]:loc[5]])
		if err != nil || n != len(buf) {
			continue
		}
		switch strings.ToLower(string(raw[loc[2]:loc[3]])) {
		case "image/png":
			if bytes.HasPrefix(buf, []byte("\x89PNG\r\n\x1a\n")) {
				return true
			}
		case "image/jpeg":
			if bytes.HasPrefix(buf, []byte{0xff, 0xd8, 0xff}) {
				return true
			}
		case "image/webp":
			if string(buf[:4]) == "RIFF" && string(buf[8:12]) == "WEBP" {
				return true
			}
		case "model/gltf-binary":
			if string(buf[:4]) == "glTF" {
				return true
			}
		}
	}
	return false
}

func (g *goalScan) artifactFormat(f *goalFile) bool {
	if g.stopped() {
		return false
	}
	fd := f.open(false)
	if fd < 0 {
		return false
	}
	defer unix.Close(fd)
	if f.kind == goalArray {
		// Conservative maximum for 32 local and central ZIP headers and
		// 32 small NPY headers. No payload is decoded or executed.
		const maxHeader = 32 << 10
		if g.plan.Read > goalMaxRead-maxHeader {
			return false
		}
		return goalArrayFormat(goalSampleFD{fd, &g.plan.Read}, f.stat.Size, f.ext) && f.check(fd, true)
	}
	n := min(f.stat.Size, int64(256<<10))
	if n <= 0 || g.plan.Read > goalMaxRead-n {
		return false
	}
	data := make([]byte, int(n))
	got, err := unix.Pread(fd, data, 0)
	g.plan.Read += int64(max(got, 0))
	return err == nil && got == len(data) && reportHTML(data) && f.check(fd, true)
}

func arrayCold(s unix.Stat_t, cut int64) bool {
	return min(s.Ctim.Nano(), s.Atim.Nano(), s.Mtim.Nano(), s.Btim.Nano()) > 0 && max(s.Ctim.Nano(), s.Mtim.Nano(), s.Atim.Nano(), s.Btim.Nano()) <= cut
}
func (g *goalScan) artifactReason(a, b *goalFile, scanAt time.Time) string {
	if a.kind != goalArray && !a.reportPage() && !b.reportPage() {
		return ""
	}
	if a.output || a.project == "" || a.project != b.project || a.ext != b.ext ||
		filepath.Base(a.path) != filepath.Base(b.path) || !artifactPath(a) {
		return "role"
	}
	if a.kind == goalArray {
		if b.kind != goalArray || b.output || !artifactPath(b) {
			return "role"
		}
	} else if !b.output || !a.reportPage() || a.ext != ".html" || b.kind != "离线预览" {
		return "role"
	}
	cut := scanAt.Add(-7 * 24 * time.Hour).UnixNano()
	for _, v := range []*goalFile{a, b} {
		s := v.stat
		if !arrayCold(s, cut) {
			return "quiet"
		}
	}
	// The full digest is still rechecked against both files at commit.
	if !g.artifactFormat(a) || !g.artifactFormat(b) {
		return "format"
	}
	return ""
}
