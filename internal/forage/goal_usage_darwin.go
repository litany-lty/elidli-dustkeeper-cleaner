package forage

import (
	"errors"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Looking for a large *project* is a different question from looking for a
// safe, byte-identical copy. This pass only reads metadata. All regular files
// in a task contribute to its age, even those too small for block accounting.
type usageWalk struct {
	g       goalScan
	out     *WorkspaceUsage
	renders *renderIndex
}

type usageArea struct {
	WorkspaceArea
	latest int64
	mix    [6]int64
}

func measureGoalUsage(env *Env, budget time.Duration) (*WorkspaceUsage, error) {
	return inspectUsage(env, budget, nil)
}

func inspectUsage(env *Env, budget time.Duration, renders *renderIndex) (*WorkspaceUsage, error) {
	if budget <= 0 || budget > 10*time.Minute {
		return nil, errors.New("请设置有效的检查时间")
	}
	start := time.Now()
	e := *env
	dev, err := e.inspectedVolume()
	if err != nil {
		return nil, err
	}
	report := &WorkspaceUsage{ReadOnly: true, ScannedAt: e.Now(), Rows: []WorkspaceArea{}}
	s := usageWalk{goalScan{e: &e, dev: dev, plan: &GoalPlan{}, deadline: start.Add(budget)}, report, renders}
	docs := e.rel("Documents")
	if protectedBy(e.userAvoid, docs, false) || !plainPath(docs, false) || !e.eligibleFolder(docs, dev) {
		return nil, errors.New("文稿目录受保护、同步中或不可读，未估算工作区占用")
	}
	e.inspectionProgress("goalUsage", 0, 0)
	if renders != nil {
		renders.begin(&s)
	}
	before := !s.expired() && s.g.handles()
	for _, site := range []struct {
		name  string
		depth int
	}{{chatWork, 1}, {codexWork, 2}} {
		root := e.rel(site.name)
		if _, err := os.Lstat(root); os.IsNotExist(err) {
			continue
		}
		s.walk(root, site.depth, 0, false, nil)
	}
	if !s.expired() {
		s.g.visitLocalProjects(func(project string) {
			if !s.expired() {
				s.walk(project, 0, 0, false, nil)
			}
		})
		if s.g.plan.Limited {
			s.out.Limited = true
		}
	}
	if renders != nil && before {
		renders.inspect(&s)
	}
	// Re-check open handles at both ends. A partial or unavailable sample is
	// no basis for even pre-filtering an archive comparison.
	report.ActivityKnown = before && !s.expired() && s.g.handles()
	for i := range report.Rows {
		r := &report.Rows[i]
		p := filepath.Join(docs, r.Folder)
		r.Open = s.g.workBusy[pathKey(p)]
		if _, real := e.Sys.(realSystem); !real && report.ActivityKnown {
			busy, known := e.Sys.Open(p, true)
			r.Open = r.Open || busy
			r.Partial = r.Partial || !known
		}
		r.Quiet = report.ActivityKnown && !r.Open && !r.Partial && r.Days >= 7 && r.Exclusive > 0
	}
	if renders != nil {
		renders.finish(&s)
	}
	sort.Slice(report.Rows, func(i, j int) bool {
		a, b := report.Rows[i], report.Rows[j]
		return largerFirst(a.Bytes, b.Bytes, a.Folder, b.Folder)
	})
	if len(report.Rows) > 512 {
		report.Limited = true
		report.Rows = report.Rows[:512]
	}
	return report, nil
}

func (s *usageWalk) expired() bool {
	if s.renders != nil && s.renders.ctx.Err() != nil || s.out.Visited >= 1800000 || time.Now().After(s.g.deadline) {
		s.out.Limited = true
		return true
	}
	return false
}
func (s *usageWalk) skip(a *usageArea) {
	s.out.Skipped++
	if a != nil {
		a.Partial = true
	}
}

func (a *usageArea) touch(st unix.Stat_t) {
	if a != nil {
		a.latest = max(a.latest, st.Btim.Nano(), st.Mtim.Nano(), st.Ctim.Nano())
		// Directory reads include this inventory itself. Regular files are
		// observed through metadata; a recent access vetoes a quiet label.
		if st.Mode&unix.S_IFMT == unix.S_IFREG {
			if min(st.Atim.Nano(), st.Btim.Nano(), st.Mtim.Nano(), st.Ctim.Nano()) <= 0 {
				a.Partial = true
			}
			a.latest = max(a.latest, st.Atim.Nano())
		}
	}
}

func usageKind(name string) int {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".mp4", ".m4v", ".mov", ".webm", ".mkv", ".h264", ".m4a", ".mp3", ".wav", ".aac", ".f32le", ".avi", ".flac", ".pcm":
		return 1
	case ".png", ".jpeg", ".jpg", ".webp", ".gif", ".apng", ".rgba", ".tiff", ".exr", ".tga", ".heic":
		return 2
	case ".blend", ".blend1", ".glb", ".gltf", ".obj", ".fbx", ".usd", ".usda", ".usdz", ".psd", ".aep", ".kra", ".prproj":
		return 3
	case ".zip", ".rar", ".gz", ".tar", ".xz", ".zst", ".7z", ".dmg":
		return 4
	case ".gguf", ".pth", ".safetensors", ".onnx", ".ckpt", ".pt", ".npz":
		return 5
	}
	return 0
}

// Match the directory exclusions for a manual preview while counting frame
// sequences as occupied space. Do not read frames or treat them as disposable.
func usageName(name string) bool {
	if frameFolder.MatchString(name) {
		return goalComponent(name) && legacyProjectName(name)
	}
	return goalFolderComponent(name)
}

// level 2 = Codex dates, 1 = projects, 0 = work/outputs, -1 = their
// immediate children. Collapse descendants of each work subfolder once.
// Files directly in work are counted, but are never simulation choices.
func (s *usageWalk) walk(dir string, level, depth int, output bool, area *usageArea) {
	if s.expired() || depth > 22 {
		s.skip(area)
		return
	}
	e := s.g.e
	if protectedBy(e.userAvoid, dir, false) || !e.eligibleFolder(dir, s.g.dev) {
		s.skip(area)
		return
	}
	listing, err := (directoryScope{dev: s.g.dev, forbidMode: 0022}).read(dir, nil, 0)
	if err != nil {
		s.skip(area)
		return
	}
	defer listing.Close()
	if !goalLocalFolder(dir, listing.st.Ino) || e.goalReserved(listing.st) {
		s.skip(area)
		return
	}
	area.touch(listing.st)
	fd := listing.fd
	for name := range listing.entries(256, s.expired) {
		if s.expired() {
			s.skip(area)
			return
		}
		s.out.Visited++
		if s.out.Visited%25000 == 0 {
			e.inspectionProgress("goalUsage", s.out.Visited, 0)
		}
		if level == 0 && name != "work" && name != "outputs" || name == ".DS_Store" {
			continue
		}
		if level == 2 && !visibleForReview(name, true, true) {
			continue
		}
		if s.renders != nil && area != nil && (projectMarker(name) || name == ".git" || name == ".svn" || name == ".hg") {
			s.renders.blocked[area] = true
		}
		if !usageName(name) {
			s.skip(area)
			continue
		}
		st, err := listing.member(name)
		if err != nil || e.goalReserved(st) {
			s.skip(area)
			continue
		}
		path := filepath.Join(dir, name)
		switch st.Mode & unix.S_IFMT {
		case unix.S_IFDIR:
			if level == -1 && !output {
				if len(s.out.Rows) >= 8192 {
					s.out.Limited = true
					s.skip(nil)
					continue
				}
				if protectedBy(e.userAvoid, path, true) {
					s.skip(nil)
					continue
				}
				a := usageArea{}
				s.walk(path, -2, depth+1, false, &a)
				if a.Bytes == 0 {
					continue
				}
				rel, err := filepath.Rel(e.rel("Documents"), path)
				if err != nil || !filepath.IsLocal(rel) || len(rel) > 1024 {
					s.skip(nil)
					continue
				}
				a.Folder = rel
				kind := 0
				for i, n := range a.mix {
					if n > a.mix[kind] {
						kind = i
					}
				}
				a.Kind = []string{"mixed", "media", "frames", "project", "archive", "model"}[kind]
				if a.latest > 0 && a.latest <= s.out.ScannedAt.UnixNano() {
					a.Days = int(s.out.ScannedAt.Sub(time.Unix(0, a.latest)) / (24 * time.Hour))
				}
				s.out.Rows = append(s.out.Rows, a.WorkspaceArea)
			} else {
				s.walk(path, level-1, depth+1, output || level == 0 && name == "outputs", area)
			}
		case unix.S_IFREG:
			if level >= 0 {
				continue
			}
			area.touch(st)
			if s.renders != nil && area != nil && !output {
				s.renders.note(area, dir, name, st)
			}
			if st.Nlink != 1 || st.Blocks < 0 || st.Blocks > math.MaxInt64/512 || protectedBy(e.userAvoid, path, true) {
				s.skip(area)
				continue
			}
			size := st.Blocks * 512
			if size == 0 {
				continue
			}
			if output {
				if size <= math.MaxInt64-s.out.Outputs {
					s.out.Outputs += size
				} else {
					s.skip(area)
				}
				continue
			}
			if size > math.MaxInt64-s.out.Work {
				s.skip(area)
				continue
			}
			s.out.Work += size
			if area == nil {
				continue
			}
			area.Bytes += size
			area.mix[usageKind(name)] += size
			if size < 256<<10 {
				continue
			}
			// A file must still be the same local regular inode when asking APFS
			// for private size. Unknown and shared blocks never enter the what-if sum.
			f, err := unix.Openat(fd, name, unix.O_EVTONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW_ANY|unix.O_NONBLOCK, 0)
			if err != nil {
				s.skip(area)
				continue
			}
			var check unix.Stat_t
			matches := unix.Fstat(f, &check) == nil && goalSame(st, check) && st.Ctim == check.Ctim
			alloc, ok := goalAttributes(f, st.Ino)
			unix.Close(f)
			if !matches {
				s.skip(area)
				continue
			}
			if !ok || alloc.private <= 0 || alloc.private > size || alloc.shared {
				continue
			}
			if s.renders != nil {
				kind := []string{"other", "media", "images", "source", "archives", "model"}[usageKind(name)]
				if frameImage.MatchString(name) {
					kind = "frames"
					s.renders.review.Held += alloc.private
				}
				s.renders.review.Breakdown[kind] += alloc.private
				s.renders.recent.add("work", name, st, alloc.private, s.out.ScannedAt)
			}
			area.Exclusive += alloc.private
			s.out.Exclusive += alloc.private
		case unix.S_IFLNK:
			if s.renders != nil && s.renders.captures != nil {
				s.renders.noteCaptureLink(fd, dir, name, st)
			}
			s.skip(area)
		default:
			s.skip(area)
		}
	}
	if listing.err != nil {
		s.skip(area)
	}
}
