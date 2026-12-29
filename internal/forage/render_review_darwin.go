package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/csv"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"image/jpeg"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

// A timeline is evidence of use, never evidence that a frame is redundant.
// The extra pass is opt-in from the local goal panel only. It never evaluates
// a script, expands a path found in a log, or follows a URL.
type renderIndex struct {
	ctx      context.Context
	stamp    int64
	g        *goalScan
	logs     map[string]*usageArea
	cuts     map[string]bool
	blocked  map[*usageArea]bool
	groups   []*renderShot
	review   RenderReview
	read     int64
	recent   recentUseMap
	captures *captureIndex // nil for every trim and occupancy scan
}
type renderShot struct {
	index *renderIndex
	RenderGroup
	area, dir string
	folder    compilerEntry
	evidence  []renderWitness
	frames    []reviewFrame
}
type reviewFrame struct {
	compilerEntry
	unused bool
	stat   unix.Stat_t
	digest [32]byte
}
type renderWitness struct {
	path string
	stat unix.Stat_t
}
type renderTimeline struct {
	byClip    map[string]map[int]bool
	witnesses []renderWitness
	hash      [32]byte
}
type renderLog struct {
	Clip          string `json:"clip"`
	Width, Height int
	Count         int
}

func reviewWorkspace(e *Env, budget time.Duration) (*WorkspaceReview, error) {
	idx := renderIndex{ctx: context.Background(), recent: recentUseMap{}, captures: newCaptureIndex()}
	usage, err := inspectUsage(e, budget, &idx)
	if err != nil {
		return nil, err
	}
	idx.observeScratch(usage.ScannedAt)
	return &WorkspaceReview{Usage: usage, Renders: idx.review, Recent: idx.recent.rows(), Captures: idx.captures.review}, nil
}
func (i *renderIndex) begin(s *usageWalk) {
	if i.stamp == 0 {
		i.stamp = s.out.ScannedAt.Unix()
	}
	i.g = &s.g
	i.logs = make(map[string]*usageArea)
	i.cuts = make(map[string]bool)
	i.blocked = make(map[*usageArea]bool)
	i.review = RenderReview{Groups: []RenderGroup{}, Breakdown: map[string]int64{}, Expires: time.Unix(i.stamp, 0).Add(renderLifetime)}
	if i.g.readPauses() != nil {
		i.review.Limited = true
	}
	i.g.cutoff = s.out.ScannedAt.Add(-goalMinAge).UnixNano()
}

func (i *renderIndex) note(a *usageArea, dir, name string, st unix.Stat_t) {
	// Birth and modification describe recent writing. ctime can also change
	// when APFS clone bookkeeping or an unrelated directory entry changes.
	// It is still pinned on every individual file in the manifest.
	if max(st.Btim.Nano(), st.Mtim.Nano()) > i.g.cutoff {
		i.blocked[a] = true
	}
	if i.captures != nil {
		i.captures.note(a, dir, name, st)
	}
	if name != "log.json" && name != "cadence.csv" {
		return
	}
	if len(i.logs)+len(i.cuts) >= 4096 {
		i.review.Limited = true
		return
	}
	if name == "log.json" {
		i.logs[dir] = a
	} else {
		i.cuts[dir] = true
	}
}
func (i *renderIndex) ready() bool {
	return !i.review.Limited && i.ctx.Err() == nil && time.Now().Before(i.g.deadline) && i.read < 32<<30
}
func (i *renderIndex) idle(area string) bool {
	if i.g.workBusy[pathKey(area)] {
		return false
	}
	if _, real := i.g.e.Sys.(realSystem); !real {
		busy, known := i.g.e.Sys.Open(area, true)
		return known && !busy
	}
	return i.g.blocked != nil
}
func (i *renderIndex) inspect(s *usageWalk) {
	if s.out.Limited || !i.ready() {
		i.review.Limited = true
		return
	}
	dirs := sortedNames(i.logs)
	docs := i.g.e.rel("Documents")
	timelines := map[string]*renderTimeline{}
	root, err := fsops.OpenRoot(i.g.e.Home)
	if err != nil {
		i.review.Limited = true
		return
	}
	defer root.Close()
	for n, dir := range dirs {
		if !i.ready() {
			i.review.Limited = true
			return
		}
		if n%10 == 0 {
			i.g.e.inspectionProgress("renderReview", n, len(dirs))
		}
		a := i.logs[dir]
		if a.Folder == "" {
			continue
		}
		area := filepath.Join(docs, a.Folder)
		cut := filepath.Dir(dir)
		if !i.cuts[cut] {
			switch strings.ToLower(filepath.Base(cut)) {
			case "rushes", "plates", "frames", "renders":
				cut = filepath.Dir(cut)
			default:
				continue
			}
		}
		if !i.cuts[cut] || !contains(area, cut) || !renderLocation(a.Folder, dir, docs) {
			continue
		}
		if i.blocked[a] || !i.idle(area) {
			continue
		}
		timeline, exists := timelines[cut]
		if !exists {
			timeline = i.timeline(cut)
			timelines[cut] = timeline
		}
		if timeline == nil || len(timeline.byClip[filepath.Base(dir)]) == 0 {
			continue
		}
		i.review.Logged++
		shot := i.shot(root, area, dir, cut, timeline)
		if shot != nil {
			i.groups = append(i.groups, shot)
		}
	}
	if i.captures != nil {
		i.inspectCaptures()
	}
}
func renderLocation(area, dir, docs string) bool {
	return reviewLocation(area, dir, docs, false)
}

// Ordinary project layouts extend only read-only shot classification. Keep
// the frame-loss path confined to its two pre-existing workspace layouts.
func captureLocation(area, dir, docs string) bool {
	return reviewLocation(area, dir, docs, true)
}
func reviewLocation(area, dir, docs string, local bool) bool {
	path, err := filepath.Rel(docs, dir)
	if err != nil || !filepath.IsLocal(path) || len(path) > 900 || !strings.HasPrefix(path, area+"/") {
		return false
	}
	parts := strings.Split(path, "/")
	n := 3
	if parts[0] == "Codex" {
		n = 4
	} else if parts[0] != "ChatGPT" {
		if !local || !goalComponent(parts[0]) || volumeIgnore(parts[0]) || protectedArtifactPart(parts[0]) || !backupName(parts[0]) || strings.EqualFold(parts[0], "Antigravity") || strings.EqualFold(parts[0], "Codex") || strings.EqualFold(parts[0], "ChatGPT") {
			return false
		}
		n = 2
	}
	if len(parts) < n+2 || parts[n-1] != "work" {
		return false
	}
	for _, p := range parts[n:] {
		if !goalComponent(p) {
			return false
		}
		l := strings.ToLower(p)
		if containsAny(l, "outputs", "deliver", "final", "locked", "approved", "protect", "master", "picturelock", "4k", "uhd", "keep", "highres", "存档", "交付", "保留", "定稿", "备份", "原始", "成品", "终版") {
			return false
		}
	}
	return true
}
func (i *renderIndex) finish(s *usageWalk) {
	if i.captures != nil {
		defer i.finishCaptures(s)
	}
	if !s.out.ActivityKnown || s.out.Limited || len(s.out.Rows) > 512 || !i.ready() || !i.g.e.Now().Before(i.review.Expires) {
		i.review.Limited = true
		i.groups = nil
		return
	}
	sort.Slice(i.groups, func(a, b int) bool {
		x, y := i.groups[a], i.groups[b]
		return largerFirst(x.Bytes, y.Bytes, x.Folder, y.Folder)
	})
	var keep []*renderShot
	for _, shot := range i.groups {
		if !i.idle(shot.area) || !shot.live() {
			continue
		}
		if len(keep) >= maxRenderGroups {
			i.review.Limited = true
			i.groups = nil
			i.review.Groups = []RenderGroup{}
			return
		}
		i.review.Groups = append(i.review.Groups, shot.RenderGroup)
		keep = append(keep, shot)
	}
	i.groups = keep
	for _, group := range keep {
		i.review.Held = max(0, i.review.Held-group.Bytes)
	}
}

func (s *renderShot) live() bool {
	for _, w := range s.evidence {
		if !goalLive(w.path, w.stat, true) {
			return false
		}
	}
	return true
}
func (i *renderIndex) allowed(p string, st unix.Stat_t) bool {
	e := i.g.e
	if st.Dev != i.g.dev || st.Uid != uint32(os.Getuid()) || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Mode&07777 != 0644 && st.Mode&07777 != 0600 && st.Mode&07777 != 0640 || st.Nlink != 1 || st.Flags != 0 || st.Size <= 0 || min(st.Btim.Nano(), st.Mtim.Nano()) <= 0 ||
		max(st.Btim.Nano(), st.Mtim.Nano()) > i.g.cutoff || e.goalReserved(st) || protectedBy(e.userAvoid, p, true) || i.g.blocked[pathKey(p)] {
		return false
	}
	if _, hold := i.g.pauses[pauseKey(&goalFile{stat: st})]; hold {
		return false
	}
	if _, real := e.Sys.(realSystem); !real {
		if busy, known := e.Sys.Open(p, false); busy || !known {
			return false
		}
	}
	return true
}
func (i *renderIndex) readWitness(path string, limit int64) ([]byte, renderWitness, bool) {
	var st unix.Stat_t
	if !i.ready() || unix.Lstat(path, &st) != nil || st.Size > limit || !i.allowed(path, st) || !i.g.e.goalAncestors(&goalFile{path: path, stat: st}) {
		return nil, renderWitness{}, false
	}
	fd, err := unix.Open(path, goalRead, 0)
	if err != nil {
		return nil, renderWitness{}, false
	}
	file := os.NewFile(uintptr(fd), "render-evidence")
	defer file.Close()
	var got unix.Stat_t
	if unix.Fstat(fd, &got) != nil || !goalSame(st, got) || st.Ctim != got.Ctim {
		return nil, renderWitness{}, false
	}
	if _, ok := goalAttributes(fd, st.Ino); !ok {
		return nil, renderWitness{}, false
	}
	data, err := io.ReadAll(io.LimitReader(file, st.Size+1))
	i.read += int64(len(data))
	if err != nil || int64(len(data)) != st.Size || !goalLive(path, st, true) {
		return nil, renderWitness{}, false
	}
	return data, renderWitness{path, st}, true
}

// Strict, ordered, zero-based output timeline. The third column is the
// source frame. Repeated frames count as a single referenced source.
func parseCadence(raw []byte) map[string]map[int]bool {
	r := csv.NewReader(bytes.NewReader(raw))
	r.FieldsPerRecord = 6
	out := map[string]map[int]bool{}
	for n := 0; n <= 60000; n++ {
		row, err := r.Read()
		if err == io.EOF && n >= 12 {
			return out
		}
		if err != nil || row[0] != strconv.Itoa(n) || !goalComponent(row[1]) || len(row[1]) > 100 {
			return nil
		}
		k, err := strconv.Atoi(row[2])
		if err != nil || k < 0 || k > 9999 || row[2] != strconv.Itoa(k) {
			return nil
		}
		for _, v := range row[3:] {
			x, err := strconv.ParseFloat(v, 64)
			if err != nil || math.IsNaN(x) || math.IsInf(x, 0) {
				return nil
			}
		}
		if out[row[1]] == nil {
			out[row[1]] = map[int]bool{}
		}
		out[row[1]][k] = true
	}
	return nil
}

func (i *renderIndex) timeline(cut string) *renderTimeline {
	data, c, ok := i.readWitness(filepath.Join(cut, "cadence.csv"), 4<<20)
	if !ok {
		return nil
	}
	rows := parseCadence(data)
	if rows == nil {
		return nil
	}
	// Require a separate editing artifact in the same directory.
	for _, name := range []string{"剪辑表.json", "cut.py", "story.py"} {
		path := filepath.Join(cut, name)
		if _, err := os.Lstat(path); os.IsNotExist(err) {
			continue
		}
		raw, w, ok := i.readWitness(path, 2<<20)
		if !ok {
			return nil
		}
		if name == "剪辑表.json" {
			if !json.Valid(raw) || !bytes.HasPrefix(bytes.TrimSpace(raw), []byte("[")) {
				return nil
			}
		} else if !bytes.Contains(raw, []byte("jpg")) && !bytes.Contains(raw, []byte("timeline")) {
			return nil
		}
		h := sha256.New()
		h.Write(data)
		h.Write(raw)
		return &renderTimeline{rows, []renderWitness{c, w}, [32]byte(h.Sum(nil))}
	}
	return nil
}
func parseCapture(data []byte, name string) (renderLog, bool) {
	bad := renderLog{}
	opts := strictjson.Options{MaxDepth: 24, MaxBytes: 4 << 20}
	var meta map[string]json.RawMessage
	if strictjson.Unmarshal(data, &meta, opts) != nil {
		return bad, false
	}
	var clip, sha string
	var fps int
	var size []int
	var frames []json.RawMessage
	if json.Unmarshal(meta["clip"], &clip) != nil || clip != name || json.Unmarshal(meta["fps"], &fps) != nil || fps < 12 || fps > 120 ||
		json.Unmarshal(meta["size"], &size) != nil || len(size) != 2 || size[0] < 320 || size[1] < 180 || size[0] > 1920 || size[1] > 1080 ||
		json.Unmarshal(meta["sha256"], &sha) != nil || len(sha) != 64 || json.Unmarshal(meta["frames"], &frames) != nil || len(frames) < 12 || len(frames) > 10000 {
		return bad, false
	}
	if _, err := hex.DecodeString(sha); err != nil {
		return bad, false
	}
	for _, frame := range frames {
		if len(frame) < 5 || frame[0] != '{' {
			return bad, false
		}
	}
	return renderLog{clip, size[0], size[1], len(frames)}, true
}

func renderTicket(stamp int64, which string, proof []byte) string {
	digest := sha256.Sum256(append([]byte("render/v1/"+which+"/"+strconv.FormatInt(stamp, 10)+"/"), proof...))
	return fmt.Sprintf("R1.%d.%s", stamp, base64.RawURLEncoding.EncodeToString(digest[:]))
}

// WebGL captures may record the viewport in the log and encode the
// backing canvas. Accept this only with a separate, local resize recipe,
// one invariant capture size and a matching aspect ratio. Never interpret
// a large native master as a lower-resolution offcut.
func (i *renderIndex) resizer(area, cut string) (renderWitness, []byte, bool) {
	for p := cut; contains(area, p); p = filepath.Dir(p) {
		f := filepath.Join(p, "cut.py")
		if _, err := os.Lstat(f); os.IsNotExist(err) {
			continue
		}
		raw, w, ok := i.readWitness(f, 2<<20)
		if ok && bytes.Contains(raw, []byte("04d}.jpg")) && bytes.Contains(raw, []byte("frame.shape")) && bytes.Contains(raw, []byte("cv2.resize(frame")) {
			return w, raw, true
		}
		break
	}
	return renderWitness{}, nil, false
}
func plausibleCapture(w, h, cw, ch int) bool {
	if cw == w && ch == h {
		return true
	}
	if cw <= w || ch <= h || cw > 2304 || ch > 1296 || cw*5 > w*8 || ch*5 > h*8 {
		return false
	}
	return absPixel(cw*h-ch*w) <= max(w, h)
}
func absPixel(n int) int {
	if n < 0 {
		return -n
	}
	return n
}

func (i *renderIndex) shot(root *fsops.Root, area, dir, cut string, tl *renderTimeline) *renderShot {
	data, log, ok := i.readWitness(filepath.Join(dir, "log.json"), 4<<20)
	if !ok || log.stat.Mtim.Nano() > tl.witnesses[0].stat.Mtim.Nano() {
		return nil
	}
	clip, ok := parseCapture(data, filepath.Base(dir))
	if !ok {
		return nil
	}
	used := tl.byClip[clip.Clip]
	for k := range used {
		if k >= clip.Count {
			return nil
		}
	}
	e := i.g.e
	rel, err := filepath.Rel(e.Home, dir)
	if err != nil || !filepath.IsLocal(rel) {
		return nil
	}
	d, err := root.OpenDir([]byte(rel))
	if err != nil {
		return nil
	}
	defer d.Close()
	folder, ok := webFolder(d, rel, fileDevice(i.g.dev))
	if !ok {
		return nil
	}
	// Require the exact log and monotonically numbered set. No other entries,
	// extra extensions, hidden files, links, or alternate spellings.
	files, err := (directoryScope{dev: i.g.dev}).read(dir, nil, clip.Count+1)
	if err != nil {
		return nil
	}
	files.Close()
	all := files.names
	if len(all) != clip.Count+1 || files.st.Ino != folder.id.Inode || files.st.Ctim.Nano() != folder.token.CTimeNS {
		return nil
	}
	sort.Strings(all)
	if all[clip.Count] != "log.json" {
		return nil
	}
	s := &renderShot{index: i, area: area, dir: dir, folder: folder,
		evidence: append([]renderWitness{log}, tl.witnesses...)}
	s.Folder, _ = filepath.Rel(e.rel("Documents"), dir)
	s.Cut, _ = filepath.Rel(e.rel("Documents"), cut)
	s.Width, s.Height, s.Total = clip.Width, clip.Height, clip.Count
	proof := sha256.New()
	fmt.Fprintf(proof, "shot:%q:%q:%x:%x:%d:%d", rel, s.Cut, tl.hash, sha256.Sum256(data), folder.id.Inode, folder.token.CTimeNS)
	var latest int64
	for _, w := range s.evidence {
		latest = max(latest, w.stat.Mtim.Nano(), w.stat.Btim.Nano())
		fmt.Fprintf(proof, "|%q:%d:%d:%d", w.path, w.stat.Dev, w.stat.Ino, w.stat.Ctim.Nano())
	}
	for k := 0; k < clip.Count; k++ {
		name := fmt.Sprintf("%04d.jpg", k)
		if all[k] != name || !i.ready() {
			return nil
		}
		f, eligible, ok := i.inspectFrame(d, dir, name, clip, s)
		if k == 0 && ok && (s.CaptureWidth != s.Width || s.CaptureHeight != s.Height) {
			w, raw, found := i.resizer(area, cut)
			if !found {
				return nil
			}
			s.evidence = append(s.evidence, w)
			fmt.Fprintf(proof, "|resize:%d:%d:%x", w.stat.Ino, w.stat.Ctim.Nano(), sha256.Sum256(raw))
		}
		if !ok || f.stat.Mtim.Nano() > log.stat.Mtim.Nano() {
			return nil
		}
		latest = max(latest, f.stat.Mtim.Nano(), f.stat.Btim.Nano())
		f.unused = !used[k]
		fmt.Fprintf(proof, "|%d:%d:%d:%d:%d:%d:%d:%t:%t:%x", k, f.id.Inode, f.token.CTimeNS, f.token.MTimeNS, f.stat.Btim.Nano(), f.token.Size, f.bytes, eligible, f.unused, f.digest)
		if !eligible {
			continue
		}
		s.frames = append(s.frames, f)
		s.Count++
		s.Bytes += f.bytes
		if f.unused {
			s.Outside++
			s.OutsideBytes += f.bytes
		}
	}
	if s.Count == 0 || !s.live() {
		return nil
	}
	id, tok, err := d.Stat()
	if err != nil || !folder.matches(id, tok) || !goalSameDir(d.DirFD(), dir) {
		return nil
	}
	s.Days = int(e.Now().Sub(time.Unix(0, latest)) / (24 * time.Hour))
	sum := proof.Sum(nil)
	s.AllID = renderTicket(i.stamp, "reviewed", sum)
	if s.Outside > 0 {
		s.OutsideID = renderTicket(i.stamp, "outside", sum)
	}
	return s
}

// Read through pinned descriptors only. JPEG dimensions must match the log.
// Hash all images, including non-selected witnesses, so replaying an old
// selection on a changed shot cannot silently pick up new frames.
func (i *renderIndex) inspectFrame(d *fsops.Dir, dir, name string, clip renderLog, s *renderShot) (reviewFrame, bool, bool) {
	bad := reviewFrame{}
	entry, ok := webFile(d, name, 32<<20, fileDevice(i.g.dev))
	if !ok {
		return bad, false, false
	}
	p := filepath.Join(dir, name)
	fd, err := unix.Openat(d.DirFD(), name, goalRead, 0)
	if err != nil {
		return bad, false, false
	}
	file := os.NewFile(uintptr(fd), "capture-image")
	defer file.Close()
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Ino != entry.id.Inode || st.Ctim.Nano() != entry.token.CTimeNS || !i.allowed(p, st) {
		return bad, false, false
	}
	a, ok := goalAttributes(fd, st.Ino)
	_, provenance := goalProvenance(fd)
	if !ok || !provenance || st.Blocks <= 0 || st.Blocks > 1<<17 {
		return bad, false, false
	}
	entry.bytes = st.Blocks * 512
	if entry.bytes < st.Size || entry.bytes-st.Size >= 65536 {
		return bad, false, false
	}
	conf, err := jpeg.DecodeConfig(io.NewSectionReader(file, 0, min(st.Size, 1<<20)))
	if s.CaptureWidth == 0 {
		s.CaptureWidth, s.CaptureHeight = conf.Width, conf.Height
	}
	if err != nil || !plausibleCapture(clip.Width, clip.Height, conf.Width, conf.Height) || s.CaptureWidth != conf.Width || s.CaptureHeight != conf.Height {
		return bad, false, false
	}
	var end [2]byte
	if _, err = file.ReadAt(end[:], st.Size-2); err != nil || end != [2]byte{255, 217} {
		return bad, false, false
	}
	h := sha256.New()
	if i.g.buf == nil {
		i.g.buf = make([]byte, 128<<10)
	}
	n, err := io.CopyBuffer(h, io.LimitReader(file, st.Size+1), i.g.buf)
	i.read += n
	if err != nil || n != st.Size || !webSame(d, entry) || !goalLive(p, st, true) {
		return bad, false, false
	}
	// The same floor as the occupancy inventory. Never count a shared
	// extent, sparse file or a smaller unaccounted file as recovered space.
	return reviewFrame{entry, false, st, [32]byte(h.Sum(nil))}, entry.bytes >= 256<<10 && !a.shared && a.private == entry.bytes, true
}
