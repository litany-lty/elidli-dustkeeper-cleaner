package forage

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

func parsePlayManifest(raw []byte, name string) (captureManifest, bool) {
	type play struct {
		Shot       string
		SHA        string
		Frames, Hz int
		Samples    *int
		Errors     []json.RawMessage
	}
	var p play
	opts := strictjson.Defaults()
	opts.StrictStruct = false
	opts.IntegerOnly = false
	opts.MaxBytes = 256 << 10
	var m captureManifest
	if strictjson.Unmarshal(raw, &p, opts) != nil || p.Shot != name || p.Hz < 1 || p.Hz > 240 || len(p.SHA) != 64 || p.Frames < 3 || p.Frames > captureFrameLimit || p.Errors == nil {
		return m, false
	}
	if _, err := hex.Decode(m.sum[:], []byte(p.SHA)); err != nil {
		return m, false
	}
	m.states = map[string]int{"": p.Frames}
	if p.Samples != nil {
		if *p.Samples < 1 || *p.Samples > p.Frames {
			return captureManifest{}, false
		}
		m.states["samples"] = *p.Samples
	}
	m.interrupted = len(p.Errors) > 0
	return m, true
}

// Pair small renderer statistics with adjacent captures. Use only counts
// until the directory is eligible. This is not a JSON content search.
type captureViews struct {
	a            *usageArea
	images, logs int
}

func (c *captureIndex) countViews(a *usageArea, d, n string, s unix.Stat_t) {
	ext := strings.ToLower(filepath.Ext(n))
	if (ext != ".json" || s.Size > 8192 || s.Size < 80) && ((ext != ".png" && ext != ".jpg") || s.Size < 128<<10 || frameImage.MatchString(n)) {
		return
	}
	if !backupName(n) || !goalComponent(n) {
		return
	}
	v := c.visits[d]
	if v == nil {
		if len(c.visits) >= 8192 {
			c.review.Limited = true
			return
		}
		v = &captureViews{a: a}
		c.visits[d] = v
	}
	if ext == ".json" {
		v.logs++
	} else {
		v.images++
	}
}
func (i *renderIndex) inspectViews(docs string) {
	c := i.captures
	var dirs []string
	for dir, x := range c.visits {
		if x.images >= 5 && x.logs >= x.images && x.images <= 160 && c.sites[dir] == nil && i.logs[dir] == nil {
			dirs = append(dirs, dir)
		}
	}
	sort.Strings(dirs)
	for _, d := range dirs {
		if !i.captureReady() || len(c.pending) >= maxCaptureGroups {
			c.review.Limited = true
			break
		}
		a := c.visits[d].a
		if i.blocked[a] || a.Folder == "" || !captureLocation(a.Folder, d, docs) {
			continue
		}
		area := filepath.Join(docs, a.Folder)
		if !i.idle(area) || !i.g.e.eligibleFolder(d, i.g.dev) || protectedBy(i.g.e.userAvoid, d, true) {
			continue
		}
		if v, ok := i.inspectViewSet(a, area, d); ok {
			c.pending = append(c.pending, v)
		}
	}
}
func (i *renderIndex) inspectViewSet(a *usageArea, area, d string) (captureFinding, bool) {
	v := captureFinding{area: area, partial: a.Partial}
	var initial unix.Stat_t
	if unix.Lstat(d, &initial) != nil || !i.g.e.goalAncestors(&goalFile{path: d, stat: initial}) {
		return v, false
	}
	v.dirs = []renderWitness{{d, initial}}
	file, err := (directoryScope{dev: i.g.dev}).read(d, &initial, 511)
	if err != nil {
		return v, false
	}
	defer file.Close()
	fd, names := file.fd, file.names
	sort.Strings(names)
	set := map[string]bool{}
	for _, n := range names {
		set[n] = true
	}
	h := sha256.New()
	fmt.Fprintf(h, "%q\n", area)
	g := &v.group
	for _, n := range names {
		x := strings.ToLower(filepath.Ext(n))
		if (x != ".jpg" && x != ".png") || !goalComponent(n) || !backupName(n) || frameImage.MatchString(n) {
			continue
		}
		if !i.captureReady() {
			return v, false
		}
		i.captures.visited++
		side := n[:len(n)-len(x)] + ".json"
		if !set[side] || !backupName(side) {
			return v, false
		}
		var s unix.Stat_t
		if unix.Fstatat(fd, side, &s, unix.AT_SYMLINK_NOFOLLOW) != nil || s.Size > 8192 || s.Size < 80 {
			return v, false
		}
		w := renderWitness{filepath.Join(d, side), s}
		data, ok := i.captureWitness(w, 8192)
		if !ok {
			return v, false
		}
		var meta struct {
			Width, Height, Textures, Geometries, Programs, Calls, Triangles int
			Scene, Quality                                                  string
			Position                                                        []float64
		}
		opts := strictjson.Defaults()
		opts.MaxBytes = 8192
		opts.StrictStruct = false
		opts.IntegerOnly = false
		opts.MaxDepth = 12
		if strictjson.Unmarshal(data, &meta, opts) != nil || meta.Scene == "" || meta.Quality == "" || len(meta.Position) != 3 || min(meta.Textures, meta.Geometries, meta.Programs, meta.Calls, meta.Triangles) <= 0 {
			return v, false
		}
		width, height, img, private, ok := i.captureImage(fd, d, n)
		if !ok || width != meta.Width || height != meta.Height {
			return v, false
		}
		v.files = append(v.files, w, img)
		if i.g.referenced(&goalFile{path: img.path}) {
			g.Linked++
		}
		g.Count++
		g.Private += private
		g.written = max(g.written, img.stat.Mtim.Nano(), img.stat.Btim.Nano(), s.Mtim.Nano(), s.Btim.Nano())
		fmt.Fprintf(h, "%q:%dx%d:%q\n", n, width, height, meta.Scene)
	}
	if g.Count < 5 || g.Private == 0 || !goalSameDir(fd, d) {
		return v, false
	}
	copy(g.layout[:], h.Sum(nil))
	g.Folder, _ = filepath.Rel(i.g.e.rel("Documents"), d)
	g.ReadOnly = true
	g.Kind = "preview"
	g.Format = "views"
	g.Source = "unknown"
	g.Status = "unknown"
	g.Reason = "截图尺寸与同名场景记录一致，保留作为验收对照。"
	if g.Linked > 0 {
		g.Reason = "仍有链接使用这组截图，保留整组。"
	}
	g.Days = int(i.g.e.Now().Sub(time.Unix(0, g.written)) / (24 * time.Hour))
	return v, true
}
func (c *captureIndex) compareViews() {
	last := map[[32]byte]CaptureGroup{}
	for _, g := range c.review.Groups {
		if g.Format == "views" && g.written > last[g.layout].written {
			last[g.layout] = g
		}
	}
	for j, g := range c.review.Groups {
		if g.Format != "views" || g.Linked != 0 {
			continue
		}
		top := last[g.layout]
		if top.Folder != g.Folder && top.written > g.written {
			c.review.Groups[j].Newer = top.Folder
			c.review.Groups[j].Reason = "同一任务有更新的同名、同尺寸场景截图。画面可能不同，先对比再取舍。"
		}
	}
}
