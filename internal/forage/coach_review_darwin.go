package forage

import (
	"context"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// A dedicated foreground pass over the same authenticated roots as the
// metadata inventory. Only exported work media, previews and installation
// files enter comparisons. Never traverse the assistant's conversations,
// credentials, backups, cloud folders, IDE state or caches from this route.
func reviewRoot(root string) bool {
	switch root {
	case coachVisuals, ".workbuddy/workspace", ".minimax", "Documents", "WorkBuddy", "IdeaProjects":
		return true
	}
	return false
}
func reviewChild(q *coachQueue, parent coachDir, d *coachDir, name string) bool {
	if q.base == ".minimax" {
		if d.depth == 1 && strings.EqualFold(name, "bunny") && name != "bunny" {
			return false
		}
		if parent.rel == ".minimax/bunny" {
			return name == "spaces"
		}
		if d.depth == 1 {
			switch name {
			case "bunny", "workspace", "workspaces", "work", "spaces", "scratch", "artifacts", "projects":
			default:
				return false
			}
		}
	}
	n := strings.ToLower(name)
	if strings.HasPrefix(n, ".") || originPrivate.MatchString(name) || protectedArtifactPart(name) {
		return false
	}
	switch n {
	case "public", "applications", "private", "auth", "sessions", "chats", "profiles", "keychains", "keys", "secrets", "node_modules", "__pycache__", "pods", "vendor", "lib", "plugins", "extensions", "local history", "appdata", "tempstate", "log", "backups", "trash", "final", "finished", "master", "original", "upload", "published", "source", "cache", "caches", "credentials", "brave-browser", "chrome", "chromium", "profile", "users", "user data", "library", "databases", "venv", "venvs", "env", "envs", "dist", "artifacts-final", "mobile-updates", "history", "finals", "deliverables", "成果", "交付", "成片", "终稿", "定稿", "母版", "原图":
		return false
	}
	return !strings.HasSuffix(n, ".app") && !strings.Contains(n, ".app.")
}

type coachSample struct {
	file   volumeFile
	bucket *coachBucket
	role   string
	series string
	number int
}
type coachCollector struct {
	out     *CoachReview
	folder  string
	files   []*coachSample
	sources map[*coachBucket]*volumeBucket
	budget  int
	last    time.Time
}

var coachSequence = regexp.MustCompile(`(?i)^(.*?)([0-9]{3,8})\.(png|jpg|jpeg|webp|tiff|exr|tga|heic)$`)

const coachMinCompare = 256 << 10
const coachMaxReview = 60000
const coachReviewRows = 80
const coachReviewExamples = 3

func (c *coachCollector) accept(d coachDir, v volumeEntry) {
	b := d.row
	if b == nil || b.ino == 0 || (b.Kind != "workspace" && b.Kind != "frames" && b.Kind != "build") ||
		v.links != 1 || v.flags != 0 || !v.certain || v.private != 0 && v.private != v.alloc ||
		v.logical < 64<<10 || v.logical > 4<<30 || v.alloc <= 0 || v.alloc < v.logical || v.alloc-v.logical >= 65536 ||
		!originSafe(v.name) || !reviewLeaf(v.name) || !v.generation.valid() {
		return
	}
	ext := strings.ToLower(filepath.Ext(v.name))
	role, key := "", ""
	num := 0
	switch ext {
	case ".png", ".jpeg", ".jpg", ".webp", ".tiff", ".exr", ".tga", ".heic":
		if v.private > 0 || v.logical >= coachMinCompare {
			if m := coachSequence.FindStringSubmatch(v.name); m != nil {
				role = "series"
				key = d.rel + "/" + m[1] + "#" + strconv.Itoa(len(m[2])) + ext
				num, _ = strconv.Atoi(m[2])
			}
		}
	case ".apk", ".aab", ".dmg", ".ipa", ".msi":
		role = "package"
	case ".mp4", ".m4v", ".mov", ".webm", ".mkv", ".wav", ".flac", ".mp3", ".aac", ".gif", ".zip", ".html":
	default:
		return
	}
	if v.logical < coachMinCompare && role != "series" {
		return
	}
	// Reserve slots and path memory for large files discovered later in
	// other workspaces; a directory of thumbnails must not monopolise the pass.
	used := len(d.rel) + 1 + len(v.name) + len(key)
	if len(c.files) >= coachMaxReview || c.budget < used ||
		(v.logical < 8<<20 && (len(c.files) >= coachMaxReview-6000 || c.budget-used < 2<<20)) {
		c.out.Limited = true
		return
	}
	a := c.sources[b]
	if a == nil {
		kind := "work"
		if b.Kind == "build" {
			kind = "build"
		}
		a = &volumeBucket{VolumeRow: VolumeRow{Area: "home", Folder: b.Folder, Kind: kind}}
		c.sources[b] = a
	}
	if !volumeMayCompare(a, "/"+d.rel, v.name) {
		return
	}
	s := &coachSample{file: volumeFile{v, a, d.rel + "/" + v.name}, bucket: b, role: role, series: key, number: num}
	if min(v.change, v.mod, v.birth, v.access) <= 0 || max(v.change, v.birth, v.mod) > min(c.out.Started, 9_000_000_000) || v.access > c.out.Started {
		return
	}
	c.files = append(c.files, s)
	c.budget -= len(s.file.path) + len(key)
}

func reviewLeaf(name string) bool {
	return !strings.ContainsAny(name, "@\\:") && !strings.Contains(strings.ToLower(name), "antigravity") &&
		!strings.Contains(strings.ToLower(name), "application-local.") && !strings.HasPrefix(name, "~")
}

func (s *coachSample) stable(w *volumeWalk) bool {
	v := s.file
	var st unix.Stat_t
	if w.stop() || w.open[pathKey(v.path)] || s.bucket.ino == 0 || s.bucket.changing ||
		unix.Lstat(v.path, &st) != nil || !v.match(st, w.dev) || st.Mode&07111 != 0 ||
		st.Mode&0022 != 0 || !plainPath(v.path, false) || w.reserved[st.Ino] || protectedBy(w.e.userAvoid, v.path, true) {
		return false
	}
	if _, real := w.e.Sys.(realSystem); !real {
		if busy, known := w.e.Sys.Open(v.path, false); busy || !known {
			return false
		}
	}
	return true
}
func (c *coachCollector) progress(w *volumeWalk, n, total int) {
	if now := time.Now(); now.After(c.last) {
		w.e.inspectionProgress("volumeCompare", n, total)
		c.last = now.Add(time.Second)
	}
}

// A size match alone is insufficient. Sample all three regions, then read the
// entire file and recheck both ends against the closing activity snapshot.
// No persistent index, content hash or per-path command leaves this function.
type coachProofSet = []*coachSample

func (c *coachCollector) compare(w *volumeWalk) []coachProofSet {
	var rows coachProofSet
	for _, s := range c.files {
		if s.file.e.logical >= coachMinCompare && s.bucket.ino != 0 {
			rows = append(rows, s)
		}
	}
	survey := contentSurvey[*coachSample]{
		source:   func(s *coachSample) volumeFile { return s.file },
		eligible: func(s *coachSample) bool { return s.stable(w) },
		limited:  &c.out.Limited, compared: &c.out.Compared,
		progress: func(i, n int) { c.progress(w, i, n) },
	}
	return survey.collect(w, rows)
}

// Each exclusive allocation can occupy only one row. Equal groups keep
// a reference (prefer an already shared copy), then charge the extra
// private files only. A matched endpoint is never also a sequence hint.
func (c *coachCollector) finish(w *volumeWalk, scanner *coachWalk, matches []coachProofSet) {
	type key struct {
		b            *coachBucket
		kind, folder string
	}
	table := map[key]*CoachCluster{}
	hidden := map[*coachSample]bool{}
	valid := map[*coachBucket]bool{}
	checked := func(s *coachSample) bool {
		if w.stop() {
			c.out.Limited = true
			return false
		}
		b := s.bucket
		ok, had := valid[b]
		if !had {
			path := w.e.rel(b.Folder)
			after, err := scanner.verify(b.Folder, b.ino)
			ok = err == nil && b.ino != 0 && after.Ctim == b.stamp && !b.changing && !w.open[pathKey(path)]
			if ok {
				if _, real := w.e.Sys.(realSystem); !real {
					busy, known := w.e.Sys.Open(path, true)
					ok = known && !busy
				}
			}
			valid[b] = ok
		}
		if !ok || !s.stable(w) {
			c.out.Limited = true
			return false
		}
		return true
	}
	rel := func(s *coachSample) string { return strings.TrimPrefix(s.file.path, w.e.Home+"/") }
	// On a user-selected project, let each actual subfolder speak for
	// itself. Keep the parent identity, exclusions and proof unchanged.
	directory := func(s *coachSample) string {
		if c.folder != "" {
			return filepath.Dir(rel(s))
		}
		return s.bucket.Folder
	}
	charge := func(s *coachSample, kind string, ref *coachSample) {
		peer := ""
		if ref != nil {
			peer = rel(ref)
		}
		b, v := s.bucket, s.file.e
		parent := directory(s)
		if len(parent) > 768 {
			c.out.Limited = true
			return
		}
		label := b.Label
		if parent != b.Folder {
			label = filepath.Base(filepath.Dir(parent)) + " · " + filepath.Base(parent)
		}
		k := key{b, kind, parent}
		row := table[k]
		if row == nil {
			row = &CoachCluster{Kind: kind, Folder: parent, Label: label, Days: 100000, Unchanged: 100000, Pairs: []CoachExample{}}
			table[k] = row
		}
		row.Private += v.private
		row.Files++
		row.Unchanged = min(row.Unchanged, int((c.out.Started-max(v.mod, v.birth))/86400))
		if s.role == "series" || ref != nil && ref.role == "series" {
			row.Numbered++
		}
		row.Days = min(row.Days, int(v.idleDays(c.out.Started)))
		if ref != nil {
			// Either endpoint may still be active. Only the extra copy
			// contributes to physical allocation and recent write bytes.
			row.Days = min(row.Days, int(ref.file.e.idleDays(c.out.Started)))
		}
		if max(v.birth, v.mod) > c.out.Started-86400 {
			row.Recent += v.private
		}
		example := CoachExample{rel(s), peer, v.private}
		before := func(a, b CoachExample) bool { return a.Bytes > b.Bytes || a.Bytes == b.Bytes && a.File < b.File }
		if len(row.Pairs) < coachReviewExamples || before(example, row.Pairs[len(row.Pairs)-1]) {
			row.Pairs = append(row.Pairs, example)
			sort.Slice(row.Pairs, func(i, j int) bool { return before(row.Pairs[i], row.Pairs[j]) })
			if len(row.Pairs) > coachReviewExamples {
				row.Pairs = row.Pairs[:coachReviewExamples]
			}
		}
	}
	for _, files := range matches {
		if w.stop() {
			c.out.Limited = true
			break
		}
		sort.Slice(files, func(i, j int) bool {
			a, b := files[i].file, files[j].file
			if a.e.private != b.e.private {
				return a.e.private < b.e.private
			}
			if a.e.birth != b.e.birth {
				return a.e.birth < b.e.birth
			}
			return a.path < b.path
		})
		good := true
		for _, s := range files {
			hidden[s] = true
			if !checked(s) {
				good = false
			}
		}
		if !good {
			continue
		}
		for _, s := range files[1:] {
			if s.file.e.private > 0 {
				charge(s, "copies", files[0])
			}
		}
	}
	// A related series can contain irreplaceable frames. Require a run of
	// consecutive numbers; neither names nor an old timestamp imply deletion.
	sequences := map[string]coachProofSet{}
	packages := map[string]coachProofSet{}
	for _, s := range c.files {
		if hidden[s] || s.file.e.private == 0 {
			continue
		}
		switch s.role {
		case "series":
			sequences[s.series] = append(sequences[s.series], s)
		case "package":
			p := directory(s)
			packages[p] = append(packages[p], s)
		}
	}
	// Prefer larger, high-impact runs when there is little time left.
	var runs []coachProofSet
	for _, g := range sequences {
		if len(g) < 8 {
			continue
		}
		sort.Slice(g, func(i, j int) bool { return g[i].number < g[j].number })
		for i := 0; i < len(g); {
			j := i + 1
			for j < len(g) && g[j].number == g[j-1].number+1 {
				j++
			}
			if j-i >= 8 {
				runs = append(runs, g[i:j])
			}
			i = j
		}
	}
	for _, p := range packages {
		if len(p) >= 2 {
			runs = append(runs, p)
		}
	}
	type batch struct {
		bytes int64
		files coachProofSet
	}
	sorted := make([]batch, 0, len(runs))
	for _, run := range runs {
		var n int64
		for _, s := range run {
			n += s.file.e.private
		}
		if n >= 8<<20 {
			sorted = append(sorted, batch{n, run})
		}
	}
	sort.Slice(sorted, func(i, j int) bool {
		a, b := sorted[i], sorted[j]
		return a.bytes > b.bytes || a.bytes == b.bytes && a.files[0].file.path < b.files[0].file.path
	})
	for _, run := range sorted {
		if w.stop() {
			c.out.Limited = true
			break
		}
		ok := true
		for _, s := range run.files {
			if !checked(s) {
				ok = false
				break
			}
		}
		if !ok {
			continue
		}
		for _, s := range run.files {
			charge(s, s.role, nil)
		}
	}
	for _, g := range table {
		if g.Files == 0 || g.Days < 0 || g.Private <= 0 || len(g.Pairs) == 0 || g.Private > 1<<60 {
			continue
		}
		c.out.Groups = append(c.out.Groups, *g)
	}
	sort.Slice(c.out.Groups, func(i, j int) bool {
		a, b := c.out.Groups[i], c.out.Groups[j]
		if (a.Kind == "copies") != (b.Kind == "copies") {
			return a.Kind == "copies"
		}
		if a.Private != b.Private {
			return a.Private > b.Private
		}
		if a.Kind != b.Kind {
			return a.Kind < b.Kind
		}
		return a.Folder < b.Folder
	})
	// Offer distinct ways forward first, then the remaining matches.
	// Never let one large photo run occupy every position.
	c.out.Groups = coachDiverse(c.out.Groups)
	if len(c.out.Groups) > coachReviewRows {
		c.out.Limited = true
		c.out.Groups = c.out.Groups[:coachReviewRows]
	}
}

func reviewLocalPath(folder string) bool {
	if !filepath.IsLocal(folder) || filepath.Clean(folder) != folder || folder == "." || len(folder) > 768 {
		return false
	}
	for _, part := range strings.Split(folder, "/") {
		if !reviewChild(&coachQueue{}, coachDir{}, &coachDir{}, part) || !coachFolder(part) {
			return false
		}
	}
	return true
}

func coachReview(ctx context.Context, e *Env, budget time.Duration, folder string) (*CoachReview, error) {
	start := time.Now()
	deadline := start.Add(budget)
	scan, guard := newCoachWalk(ctx, e, deadline)
	if scan == nil {
		return nil, errCoachReview
	}
	// The picker can only narrow the scope, and has to survive the same
	// local-root and ancestor checks as the folder preview. No root is saved.
	if folder != "" {
		if !reviewLocalPath(folder) {
			return nil, errCoachReview
		}
		picked := goalFolderScan{reader: &goalScan{e: scan.env, dev: scan.dev}, folder: scan.env.rel(folder)}
		if !picked.allowed(true) || goalInterrupted(scan.env) {
			return nil, errCoachReview
		}
		prior := guard
		guard = func() error {
			if prior() != nil || !picked.allowed(false) || goalInterrupted(scan.env) {
				return errCoachReview
			}
			return nil
		}
	}
	out := &CoachReview{ReadOnly: true, Started: scan.now, Groups: []CoachCluster{}}
	temp := scan.source
	temp.guard = guard
	c := &coachCollector{out: out, folder: folder, sources: map[*coachBucket]*volumeBucket{}, budget: 18 << 20}
	scan.review = c
	scan.until = start.Add(budget * 55 / 100)
	if !temp.handles() {
		return nil, errCoachReview
	}
	if !scan.scan(guard) {
		return nil, errCoachReview
	}
	out.Visited = scan.visited
	out.Limited = out.Limited || scan.limited
	for _, s := range c.files {
		s.file.path = scan.env.Home + "/" + s.file.path
		s.file.a.path = scan.env.Home + "/" + s.file.a.Folder
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if guard() != nil {
		return nil, errCoachReview
	}
	temp.until = deadline.Add(-min(budget/6, 10*time.Second))
	proofs := c.compare(temp)
	out.Limited = out.Limited || temp.out.Limited
	temp.until = deadline
	scan.env.inspectionProgress("volumeFinish", 0, 0)
	if temp.err != nil || guard() != nil || !temp.handles() {
		return nil, errCoachReview
	}
	out.ActivityKnown = true
	c.finish(temp, scan, proofs)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if temp.err != nil || guard() != nil {
		return nil, errCoachReview
	}
	out.Finished = scan.env.Now().Unix()
	if out.Finished < out.Started || out.Finished-out.Started > 153 {
		return nil, errCoachReview
	}
	return out, nil
}

func coachDiverse(groups []CoachCluster) []CoachCluster {
	first := make([]CoachCluster, 0, len(groups))
	later := make([]CoachCluster, 0, len(groups))
	shown := map[string]bool{}
	for _, r := range groups {
		if shown[r.Kind] {
			later = append(later, r)
			continue
		}
		shown[r.Kind] = true
		first = append(first, r)
	}
	return append(first, later...)
}
