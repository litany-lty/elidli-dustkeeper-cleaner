package forage

import (
	"crypto/sha256"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Only ReviewWorkspace installs this index. It observes the already-authorized
// walk. No recursive rescan, script invocation, link traversal or log-supplied
// path ever enters the reader. There is no conversion to renderShot.
type captureIndex struct {
	review  CaptureReview
	sites   map[string]*usageArea
	visits  map[string]*captureViews
	files   map[string]renderWitness
	video   map[*usageArea]renderWitness
	pages   map[*usageArea][]renderWitness
	links   []renderWitness
	logs    map[string]captureManifest
	cuts    map[string]captureCut
	sums    map[string][32]byte
	pending []captureFinding
	until   time.Time
	visited int
}

type captureCut struct {
	shots     captureShots
	evidence  []renderWitness
	uncertain bool
}

type captureFinding struct {
	group   CaptureGroup
	area    string
	partial bool
	dirs    []renderWitness
	files   []renderWitness
}

func newCaptureIndex() *captureIndex {
	return &captureIndex{
		review: CaptureReview{Groups: []CaptureGroup{}},
		visits: map[string]*captureViews{}, sites: map[string]*usageArea{}, files: map[string]renderWitness{},
		video: map[*usageArea]renderWitness{}, pages: map[*usageArea][]renderWitness{},
		logs: map[string]captureManifest{}, cuts: map[string]captureCut{}, sums: map[string][32]byte{},
	}
}

var capturePreview = regexp.MustCompile(`(?i)(?:^|[-_ /])(?:preview|previews|diagnostic|diagnostics|proof|preflight|probe|qa|预览|诊断|校验|验收)(?:[-_ /]|$)`)

func (c *captureIndex) note(a *usageArea, dir, name string, st unix.Stat_t) {
	if len(dir) > 1024 {
		return
	}
	if len(c.files)+len(c.sites)+len(c.video)+len(c.pages) >= 8192 {
		c.review.Limited = true
		return
	}
	w := func() renderWitness { return renderWitness{filepath.Join(dir, name), st} }
	c.countViews(a, dir, name, st)
	switch name {
	case "take.json", "record.json", "cut.py", "trailer.py", "play.json":
		c.files[filepath.Join(dir, name)] = w()
		if name == "take.json" || name == "play.json" {
			c.sites[dir] = a
		}
		return
	}
	switch strings.ToLower(filepath.Ext(name)) {
	case ".mp4", ".mov", ".m4v", ".webm", ".mkv", ".avi":
		if st.Nlink == 1 && st.Size > 0 && c.video[a].path == "" {
			c.video[a] = w()
		}
	case ".html", ".htm":
		// Ambiguous pages cannot prove which build produced a recording.
		if len(c.pages[a]) < 2 {
			c.pages[a] = append(c.pages[a], w())
		}
	case ".jpg", ".jpeg", ".png":
		if c.sites[dir] != nil || !frameImage.MatchString(name) {
			return
		}
		parent := filepath.Base(filepath.Dir(dir))
		if parent == "movie" || capturePreview.MatchString(parent+"/"+filepath.Base(dir)) {
			c.sites[dir] = a
		}
	}
}

func (i *renderIndex) noteCaptureLink(fd int, dir, name string, st unix.Stat_t) {
	c := i.captures
	if len(c.links) >= 16384 {
		c.review.Limited = true
		return
	}
	p := filepath.Join(dir, name)
	if protectedBy(i.g.e.userAvoid, p, true) {
		return
	}
	// noteLink only reads the link text under a pinned descriptor. Its
	// normalized, in-scope targets are used exclusively to explain retention.
	if !i.g.noteLink(fd, dir, name, st) && max(st.Btim.Nano(), st.Ctim.Nano(), st.Mtim.Nano()) <= i.g.cutoff {
		c.review.Limited = true
	}
	c.links = append(c.links, renderWitness{p, st})
}

func (i *renderIndex) captureReady() bool {
	c := i.captures
	if !i.ready() || !time.Now().Before(c.until) || c.visited >= 60000 || i.read >= 128<<20 {
		c.review.Limited = true
		return false
	}
	return true
}

// Do not spend the legacy timeline budget or affect its byte counter. Leave
// time for the second activity probe and for rechecking the pinned witnesses.
func (i *renderIndex) inspectCaptures() {
	c := i.captures
	if len(c.sites) == 0 && len(c.visits) == 0 {
		return
	}
	probe := *i
	probe.read = 0
	c.until = minDeadline(i.g.deadline, min(12*time.Second, time.Until(i.g.deadline)/2))
	dirs := sortedNames(c.sites)
	docs := i.g.e.rel("Documents")
	for _, dir := range dirs {
		if !probe.captureReady() {
			break
		}
		if len(c.pending) >= maxCaptureGroups {
			c.review.Limited = true
			break
		}
		a := c.sites[dir]
		if a.Folder == "" || i.blocked[a] || i.logs[dir] != nil || !captureLocation(a.Folder, dir, docs) {
			continue
		}
		area := filepath.Join(docs, a.Folder)
		if !i.idle(area) {
			continue
		}
		if v, ok := probe.captureGroup(a, area, dir); ok {
			c.pending = append(c.pending, v)
		}
	}
	probe.inspectViews(docs)
}

func (i *renderIndex) finishCaptures(s *usageWalk) {
	c := i.captures
	if !s.out.ActivityKnown || s.out.Limited || i.review.Limited || !i.ready() {
		c.review.Limited = true
		return
	}
	if len(c.pending) == 0 {
		return
	}
	for _, w := range c.links {
		var st unix.Stat_t
		if !i.ready() || unix.Lstat(w.path, &st) != nil || st.Dev != w.stat.Dev || st.Ino != w.stat.Ino || st.Ctim != w.stat.Ctim || st.Mode&unix.S_IFMT != unix.S_IFLNK {
			c.review.Limited = true
			return
		}
	}
	// An active or inconclusive second probe is sticky even if a
	// subsequent Open call would already report the task as idle again.
	areas := make(map[string]WorkspaceArea, len(s.out.Rows))
	for _, row := range s.out.Rows {
		areas[filepath.Join(i.g.e.rel("Documents"), row.Folder)] = row
	}
	for _, v := range c.pending {
		if !i.ready() {
			c.review.Limited = true
			break
		}
		row, found := areas[v.area]
		if !found || row.Open || (row.Partial && !v.partial) {
			continue
		}
		if i.idle(v.area) && i.captureLive(v) {
			group := v.group
			if (c.review.Limited || row.Partial) && group.Kind == "trial" {
				group.Kind = "unknown"
				group.Reason = "本轮核对不完整，无法排除其他引用。"
			}
			c.review.Groups = append(c.review.Groups, group)
		}
	}
	if !c.review.Limited {
		c.compareViews()
	}
	sort.Slice(c.review.Groups, func(a, b int) bool {
		x, y := c.review.Groups[a], c.review.Groups[b]
		return largerFirst(x.Private, y.Private, x.Folder, y.Folder)
	})
}

func (i *renderIndex) captureLive(v captureFinding) bool {
	for _, w := range v.files {
		if !i.ready() || !goalLive(w.path, w.stat, true) || !i.allowed(w.path, w.stat) {
			return false
		}
	}
	for _, w := range v.dirs {
		var st unix.Stat_t
		if unix.Lstat(w.path, &st) != nil || st.Dev != w.stat.Dev || st.Ino != w.stat.Ino || st.Ctim != w.stat.Ctim || !i.g.e.eligibleFolder(w.path, st.Dev) {
			return false
		}
	}
	return true
}

func (i *renderIndex) captureWitness(w renderWitness, limit int64) ([]byte, bool) {
	if w.stat.Size > 128<<20-i.read {
		i.captures.review.Limited = true
		return nil, false
	}
	if !i.captureReady() || !goalLive(w.path, w.stat, true) || !i.allowed(w.path, w.stat) {
		return nil, false
	}
	data, got, ok := i.readWitness(w.path, limit)
	return data, ok && goalSame(w.stat, got.stat) && w.stat.Ctim == got.stat.Ctim
}

func (i *renderIndex) captureSource(a *usageArea, v *captureFinding, expected [32]byte) string {
	c := i.captures
	pages := c.pages[a]
	if len(pages) == 0 {
		if a.Partial {
			return "unknown"
		}
		return "missing"
	}
	if len(pages) != 1 {
		return "unknown"
	}
	w := pages[0]
	sum, ok := c.sums[w.path]
	if !ok {
		// Only an HTML file independently encountered inside this task can
		// be hashed. The JSON path is never looked up or used as a hint.
		sum, ok = i.captureDigest(w)
		if !ok {
			return "unknown"
		}
		c.sums[w.path] = sum
	}
	v.files = append(v.files, w)
	if sum == expected {
		return "same"
	}
	return "changed"
}

// Hash an independently observed local page in bounded chunks. Do not
// retain an HTML document in memory or issue an external request.
func (i *renderIndex) captureDigest(w renderWitness) ([32]byte, bool) {
	var bad [32]byte
	if !i.captureReady() || w.stat.Size > 64<<20 || w.stat.Size > 128<<20-i.read ||
		!i.allowed(w.path, w.stat) || !i.g.e.goalAncestors(&goalFile{path: w.path, stat: w.stat}) {
		return bad, false
	}
	fd, err := unix.Open(w.path, goalRead, 0)
	if err != nil {
		return bad, false
	}
	f := os.NewFile(uintptr(fd), "capture-source-hash")
	defer f.Close()
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || !goalSame(w.stat, st) || st.Ctim != w.stat.Ctim {
		return bad, false
	}
	if _, ok := goalAttributes(fd, st.Ino); !ok {
		return bad, false
	}
	if i.g.buf == nil {
		i.g.buf = make([]byte, 128<<10)
	}
	h := sha256.New()
	for left := st.Size; left > 0; {
		if !i.captureReady() {
			return bad, false
		}
		buf := i.g.buf[:min(int64(len(i.g.buf)), left)]
		n, err := io.ReadFull(f, buf)
		i.read += int64(n)
		if err != nil || n == 0 {
			return bad, false
		}
		h.Write(buf[:n])
		left -= int64(n)
	}
	if !goalLive(w.path, w.stat, true) {
		return bad, false
	}
	return [32]byte(h.Sum(nil)), true
}

func (i *renderIndex) captureEdits(root string) captureCut {
	c := i.captures
	if cuts, ok := c.cuts[root]; ok {
		return cuts
	}
	cuts := captureCut{shots: captureShots{}}
	for _, name := range []string{"cut.py", "trailer.py"} {
		path := filepath.Join(root, name)
		w, found := c.files[path]
		if !found {
			if _, err := os.Lstat(path); !os.IsNotExist(err) {
				cuts.uncertain = true
			}
			continue
		}
		raw, ok := i.captureWitness(w, captureEditLimit)
		if !ok {
			cuts.uncertain = true
			continue
		}
		cuts.evidence = append(cuts.evidence, w)
		shots := parseCaptureShots(raw)
		if shots == nil {
			cuts.uncertain = true
			continue
		}
		for tag, ranges := range shots {
			cuts.shots[tag] = append(cuts.shots[tag], ranges...)
		}
	}
	c.cuts[root] = cuts
	return cuts
}
