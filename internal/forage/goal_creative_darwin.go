package forage

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	goalScene   = "三维工作副本"
	goalOffline = "离线包副本"
	goalLight   = "光照工作副本"
)

func creativeExt(ext string) bool {
	switch ext {
	case ".blend", ".glb", ".zip", ".exr":
		return true
	}
	return false
}
func (f *goalFile) manualCopy(b *goalFile) bool {
	return f.kind == goalArray || f.reportPage() || creativeExt(f.ext) || f.ext == ".wav" && !b.output || f.stat.Size < goalMinSize || f.looseReview()
}

// Expand the content comparison only to direct work/outputs siblings in
// ordinary local project directories. Never infer a project from a given
// folder name or traverse a repository, cloud placeholder or symlink.
func (g *goalScan) localProjects() {
	g.visitLocalProjects(func(project string) { g.walk(project, project, 0, 0, false, false, nil) })
}

// The task inventory and the copy comparison discover the same local projects.
// A direct Documents child requires both sibling directories and all normal guards.
func (g *goalScan) visitLocalProjects(visit func(string)) {
	docs := g.e.rel("Documents")
	d, err := (directoryScope{dev: g.dev}).read(docs, nil, 2048)
	if err != nil {
		if err == unix.E2BIG {
			g.plan.limitOnce("local_projects", "文稿顶层目录过多，未扩展本机项目范围。")
		}
		return
	}
	defer d.Close()
	for _, name := range d.names {
		if g.stopped() {
			return
		}
		if !goalComponent(name) || volumeIgnore(name) || protectedArtifactPart(name) || !backupName(name) || strings.EqualFold(name, "Codex") || strings.EqualFold(name, "ChatGPT") || strings.EqualFold(name, "Antigravity") {
			continue
		}
		project := filepath.Join(docs, name)
		if protectedBy(g.e.userAvoid, project, false) {
			continue
		}
		st, err := d.member(name)
		if err != nil || st.Mode&unix.S_IFMT != unix.S_IFDIR || st.Flags != 0 || !g.e.eligibleFolder(project, g.dev) {
			continue
		}
		if !g.e.eligibleFolder(filepath.Join(project, "work"), g.dev) || !g.e.eligibleFolder(filepath.Join(project, "outputs"), g.dev) {
			continue
		}
		visit(project)
	}
}
func (g *goalScan) creativeType(fd int, ext string, size int64) string {
	if !creativeExt(ext) || size < 512<<10 || size > 2<<30 || g.stopped() {
		return ""
	}
	var header [64]byte
	n, err := unix.Pread(fd, header[:], 0)
	g.plan.Read += int64(max(n, 0))
	if err != nil || n != len(header) {
		return ""
	}
	switch ext {
	case ".blend":
		if bytes.HasPrefix(header[:], []byte("BLENDER")) {
			return goalScene
		}
		// Blender writes seekable zstd frames. Require the Blender literal
		// in the first frame as well as a consistent bounded seek table.
		if bytes.Equal(header[:4], []byte{0x28, 0xb5, 0x2f, 0xfd}) && bytes.Contains(header[9:32], []byte("BLENDER")) {
			var end [9]byte
			var seek [8]byte
			le := binary.LittleEndian
			n, err := unix.Pread(fd, end[:], size-9)
			g.plan.Read += int64(max(n, 0))
			if err != nil || n != 9 || le.Uint32(end[5:]) != 0x8f92eab1 || end[4]&0x7f != 0 {
				return ""
			}
			count := int64(le.Uint32(end[:4]))
			length := count*int64(8+(end[4]>>7)*4) + 9
			if count == 0 || length > size-80 || length > 8<<20 {
				return ""
			}
			n, err = unix.Pread(fd, seek[:], size-length-8)
			g.plan.Read += int64(max(n, 0))
			if err == nil && n == 8 && le.Uint32(seek[:4]) == 0x184d2a5e && int64(le.Uint32(seek[4:])) == length {
				return goalScene
			}
		}
	case ".glb":
		if string(header[:4]) == "glTF" && binary.LittleEndian.Uint32(header[4:]) == 2 && int64(binary.LittleEndian.Uint32(header[8:])) == size && string(header[16:20]) == "JSON" && int64(binary.LittleEndian.Uint32(header[12:])) < size-20 {
			return goalScene
		}
	case ".exr":
		if bytes.Equal(header[:4], []byte{0x76, 0x2f, 0x31, 0x01}) && header[4] == 2 && header[5]&0x18 == 0 && header[6] == 0 && header[7] == 0 {
			return goalLight
		}
	case ".zip":
		if string(header[:4]) == "PK\x03\x04" && g.offlineData(fd, size) {
			return goalOffline
		}
	}
	return ""
}
func (g *goalScan) offlineData(fd int, size int64) bool {
	if size > 768<<20 || g.plan.Read > goalMaxRead-4<<20 {
		return false
	}
	archive, _, ok := boundedZIP(goalSampleFD{fd, &g.plan.Read}, size, 8192, 2<<20)
	if !ok || len(archive.File) < 2 {
		return false
	}
	seen := map[string]bool{}
	page, assets := false, false
	var total uint64
	for _, member := range archive.File {
		name := strings.TrimSuffix(member.Name, "/")
		k := pathKey(name)
		if len(name) > 2048 || !filepath.IsLocal(name) || filepath.Clean(name) != name || seen[k] || strings.ContainsRune(name, '\\') || member.Flags&1 != 0 || member.Method != zip.Store && member.Method != zip.Deflate || member.UncompressedSize64 > 1<<30 || member.CompressedSize64 > uint64(size) {
			return false
		}
		seen[k] = true
		for _, part := range strings.Split(name, "/") {
			if strings.HasPrefix(part, ".") || !backupName(part) || volumeIgnore(part) {
				return false
			}
		}
		if member.Mode().IsDir() {
			continue
		}
		if !member.Mode().IsRegular() {
			return false
		}
		total += member.UncompressedSize64
		if total > 2<<30 {
			return false
		}
		switch strings.ToLower(filepath.Ext(name)) {
		case ".html", ".htm":
			page = true
		case ".png", ".jpg", ".jpeg", ".webp", ".glb", ".js", ".css", ".svg", ".mp3", ".ogg", ".woff", ".woff2":
			assets = true
		case ".json", ".geojson", ".md", ".txt", ".wasm":
		default:
			return false
		}
	}
	return page && assets
}

var numberedLight = regexp.MustCompile(`(?i)[0-9]{3,}\.exr$`)

func (f *goalFile) looseReview() bool {
	return f.kind == "内嵌网页副本"
}
func (g *goalScan) wave(f *goalFile) bool {
	fd := f.open(false)
	if fd < 0 {
		return false
	}
	defer unix.Close(fd)
	var head [12]byte
	n, err := unix.Pread(fd, head[:], 0)
	g.plan.Read += int64(max(n, 0))
	return n == 12 && err == nil && string(head[:4]) == "RIFF" && string(head[8:]) == "WAVE" && int64(binary.LittleEndian.Uint32(head[4:]))+8 == f.stat.Size && f.check(fd, true)
}
func (g *goalScan) creativeReason(a, b *goalFile, at time.Time) string {
	wave := a.ext == ".wav" && !b.output
	extra := creativeExt(a.ext) || a.stat.Size < goalMinSize || a.looseReview()
	if !wave && !extra {
		return ""
	}
	if wave && (!g.wave(a) || !g.wave(b)) {
		return "raw"
	}
	if a.output || !artifactPath(a) || (!b.output && !artifactPath(b)) {
		return "role"
	}
	if a.looseReview() && (!b.output || !g.artifactFormat(a) || !g.artifactFormat(b)) {
		return "format"
	}
	if a.ext == ".exr" && (numberedLight.MatchString(a.path) || numberedLight.MatchString(b.path)) {
		return "sequence"
	}
	if (wave || a.ext == ".zip" || !b.output && creativeExt(a.ext)) && filepath.Base(a.path) != filepath.Base(b.path) {
		return "role"
	}
	cut := at.Add(-7 * 24 * time.Hour).UnixNano()
	if !arrayCold(a.stat, cut) || !arrayCold(b.stat, cut) {
		return "quiet"
	}
	return ""
}
