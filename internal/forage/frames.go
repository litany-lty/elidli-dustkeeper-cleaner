package forage

import (
	"crypto/sha256"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

const (
	kindFrames    = "render_frames"
	codexWork     = "Documents/Codex"
	jubaopenWork  = "Library/Application Support/jubaopen/projects"
	animationWork = "Documents/dongmanmake/renders"
)

// FrameSet represents one directory, never the enclosing project. Nearby
// videos are leads for a visual comparison, not proof of a backup.
type FrameSet struct {
	Source  string       `json:"source"`
	Project string       `json:"project"`
	Folder  string       `json:"folder"`
	Count   int          `json:"count"`
	Newest  time.Time    `json:"newest"`
	Samples []string     `json:"samples"`
	Videos  []FrameVideo `json:"videos"`
}

type FrameVideo struct {
	Path   string `json:"path"`
	Ticket string `json:"ticket,omitempty"`
}

var (
	frameFolder = regexp.MustCompile(`(?i)^(?:(?:render|preview|rough|test|final)[_-])?frames(?:[-_][a-z0-9]+)*$`)
	frameImage  = regexp.MustCompile(`(?i)^((?:frame|f|render)?[-_]?)([0-9]{3,9})\.(png|jpe?g|webp|exr|tiff?)$`)
)

type renderProject struct {
	source string
	name   string
	root   string
}

// Both inventory and explicit staging use this same scope. In particular
// outputs, project assets, dependencies and archived deliverables stay out.
func frameProject(env *Env, dir string) (renderProject, bool) {
	if !env.insideHome(dir) || !utf8.ValidString(dir) || !frameFolder.MatchString(filepath.Base(dir)) ||
		protectedBy(env.userAvoid, dir, true) || !plainPath(dir, true) {
		return renderProject{}, false
	}
	rel, _ := filepath.Rel(env.Home, dir)
	for _, root := range []string{codexWork, jubaopenWork, animationWork} {
		suffix, ok := strings.CutPrefix(rel, root+"/")
		if !ok {
			continue
		}
		parts := strings.Split(suffix, "/")
		for _, name := range parts {
			if !projectDirectory(name) {
				return renderProject{}, false
			}
		}
		switch root {
		case codexWork:
			if len(parts) < 4 || len(parts) > 9 || !visibleForReview(parts[0], true, true) || parts[2] != "work" {
				return renderProject{}, false
			}
			name, base := parts[1], env.rel(root, parts[0], parts[1], "work")
			if len(parts) > 4 {
				name, base = parts[3], filepath.Join(base, parts[3])
			}
			return renderProject{"Codex", name, base}, true
		case jubaopenWork:
			if len(parts) < 6 || len(parts) > 11 || parts[1] != "runs" || parts[3] != "work" {
				return renderProject{}, false
			}
			return renderProject{"聚宝盆", parts[4], env.rel(root, parts[0], "runs", parts[2], "work", parts[4])}, true
		case animationWork:
			if len(parts) < 2 || len(parts) > 7 {
				return renderProject{}, false
			}
			return renderProject{"动漫制作", parts[0], env.rel(root, parts[0])}, true
		}
	}
	return renderProject{}, false
}

func projectDirectory(name string) bool {
	switch strings.ToLower(name) {
	case "assets", "originals", "source", "sources", "masters", "models", "src", "原画", "素材", "母版", "成片", "备份":
		return false
	}
	return visibleForReview(name, false, true)
}

func inspectFrameFolders(env *Env, deadline time.Time, device uint64) ([]DiskItem, []string) {
	var items []DiskItem
	var notes []string
	at := env.Now()
	for _, root := range []string{jubaopenWork, animationWork, codexWork} {
		base := env.rel(root)
		if protectedBy(env.userAvoid, base, false) || !plainPath(base, false) {
			continue
		}
		partial := false
		err := filepath.WalkDir(base, func(p string, d fs.DirEntry, err error) error {
			if time.Now().After(deadline) {
				return os.ErrDeadlineExceeded
			}
			if err != nil {
				partial = true
				return nil
			}
			if !d.IsDir() || p == base {
				return nil
			}
			if !utf8.ValidString(p) || !projectDirectory(d.Name()) || protectedBy(env.userAvoid, p, false) {
				return fs.SkipDir
			}
			rel := p[len(base)+1:]
			depth := strings.Count(rel, "/")
			switch root {
			case codexWork:
				if depth > 8 || depth <= 2 && !visibleForReview(rel, true, true) {
					return fs.SkipDir
				}
			case jubaopenWork:
				if depth > 10 || depth == 1 && d.Name() != "runs" || depth == 3 && d.Name() != "work" {
					return fs.SkipDir
				}
			case animationWork:
				if depth > 6 {
					return fs.SkipDir
				}
			}
			info, err := d.Info()
			if err != nil {
				partial = true
				return fs.SkipDir
			}
			if uint64(info.Sys().(*syscall.Stat_t).Dev) != device {
				return fs.SkipDir
			}
			if !frameFolder.MatchString(d.Name()) {
				return nil
			}
			project, ok := frameProject(env, p)
			if !ok {
				return fs.SkipDir
			}
			item, _, err := inspectSequence(env, project, p, device, at, deadline)
			if err != nil {
				partial = true
			}
			if item.Frames != nil {
				items = append(items, item)
			}
			return fs.SkipDir
		})
		if err != nil {
			notes = append(notes, "渲染工程检查超时，仅显示已核对的目录。")
			break
		}
		if partial {
			notes = append(notes, root+" 部分帧目录无法完整读取。")
		}
	}
	return items, notes
}

type sequenceImage struct {
	path  string
	index int
}

// Enumerate regular files only. A mixed, discontinuous or active directory
// can be reviewed, but can never receive a staging ticket.
func inspectSequence(env *Env, project renderProject, dir string, device uint64, at, deadline time.Time) (DiskItem, Measure, error) {
	files, err := os.ReadDir(dir)
	if err != nil || len(files) < 12 {
		return DiskItem{}, Measure{}, err
	}
	var images []sequenceImage
	var bytes int64
	var newest time.Time
	pattern := ""
	mixed := false
	for _, file := range files {
		if time.Now().After(deadline) {
			return DiskItem{}, Measure{}, os.ErrDeadlineExceeded
		}
		match := frameImage.FindStringSubmatch(file.Name())
		if match == nil || !file.Type().IsRegular() {
			mixed = true
			continue
		}
		info, err := file.Info()
		if err != nil {
			return DiskItem{}, Measure{}, err
		}
		st := info.Sys().(*syscall.Stat_t)
		if !info.Mode().IsRegular() || info.Size() == 0 || st.Nlink != 1 || fileDevice(st.Dev) != device {
			mixed = true
			continue
		}
		key := match[1] + "." + match[3]
		if pattern != "" && key != pattern {
			mixed = true
		}
		pattern = key
		n, _ := strconv.Atoi(match[2])
		images = append(images, sequenceImage{filepath.Join(dir, file.Name()), n})
		bytes += diskBytes(info)
		if info.ModTime().After(newest) {
			newest = info.ModTime()
		}
	}
	if len(images) < 12 || bytes < min(lim.snack, 16*mb) {
		return DiskItem{}, Measure{}, nil
	}
	sort.SliceStable(images, func(i, j int) bool { return images[i].index < images[j].index })
	continuous := images[0].index <= 1
	for i := 1; i < len(images); i++ {
		if images[i].index != images[i-1].index+1 {
			continuous = false
		}
	}
	rel, _ := filepath.Rel(project.root, dir)
	frames := &FrameSet{
		Project: project.name, Source: project.source, Folder: rel, Count: len(images), Newest: newest,
		Samples: []string{images[0].path, images[len(images)/2].path, images[len(images)-1].path},
		Videos:  []FrameVideo{},
	}
	item := DiskItem{Group: "sequence", Frames: frames, Path: dir, Title: project.name + " · " + rel, Bytes: bytes, Exact: true}
	videos := nearbyVideos(env, dir, project.root, device, deadline)
	var m Measure
	switch {
	case mixed:
		item.Reason = "目录里还有其他内容，仅统计识别出的帧。"
	case !continuous:
		item.Reason = "帧号有缺口、重复或从中途开始。"
	case at.Sub(newest) < diskIdle:
		item.Reason = "最近 3 天写入过，可能仍在渲染。"
	case len(videos) == 0:
		item.Reason = "附近没有找到可核对的视频。"
	default:
		m = measure(dir, deadline, nil)
		switch {
		case !m.Complete || m.Links || m.HasUserState || m.Unsafe != "" || m.Files != len(images) || m.Bytes != bytes || m.Print.Device != device:
			item.Reason = "无法完整核对帧目录。"
		case at.Sub(m.NewestChange) < diskIdle || at.Sub(m.Newest) < diskIdle:
			item.Reason = "最近 3 天改动过，先保留。"
		default:
			if hide, lower := env.choices.decision(m.Print, TierSnack); hide || lower {
				item.Reason = "你之前保留或恢复过这组帧。"
			}
		}
	}
	for _, video := range videos {
		v := FrameVideo{Path: video.Path}
		if item.Reason == "" {
			v.Ticket = frameTicket(at, m, video)
		}
		frames.Videos = append(frames.Videos, v)
	}
	if item.Reason == "" {
		item.Reason = "有同项目视频，暂存前请核对画面和版本。"
	}
	return item, m, nil
}

func nearbyVideos(env *Env, dir, project string, device uint64, deadline time.Time) []Fingerprint {
	var found []Fingerprint
	seen := map[string]bool{}
	parent := filepath.Dir(dir)
	for _, folder := range []string{parent, filepath.Dir(parent), filepath.Join(project, "out"), project} {
		if seen[folder] || !contains(project, folder) || protectedBy(env.userAvoid, folder, false) || !plainPath(folder, false) {
			continue
		}
		seen[folder] = true
		entries, _ := os.ReadDir(folder)
		for _, file := range entries {
			if time.Now().After(deadline) {
				return nil
			}
			if strings.HasPrefix(file.Name(), ".") || !file.Type().IsRegular() {
				continue
			}
			switch strings.ToLower(filepath.Ext(file.Name())) {
			case ".mp4", ".mov", ".m4v":
			default:
				continue
			}
			path := filepath.Join(folder, file.Name())
			if !utf8.ValidString(path) || protectedBy(env.userAvoid, path, false) {
				continue
			}
			info, err := file.Info()
			if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 {
				continue
			}
			fp := filePrint(path, info)
			if fp.Device == device {
				found = append(found, fp)
			}
		}
	}
	// A shot-level clip beats a much larger full-length edit upstairs.
	rank := func(path string) int {
		if filepath.Dir(path) == parent {
			return 2
		}
		shot := filepath.Base(parent)
		if strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)) == shot {
			return 1
		}
		return 0
	}
	sort.SliceStable(found, func(i, j int) bool {
		a, b := rank(found[i].Path), rank(found[j].Path)
		if a != b {
			return a > b
		}
		return found[i].Size > found[j].Size
	})
	return found[:min(len(found), 20)]
}

func videoIdentity(video Fingerprint) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("%s\x00%d:%d:%d:%d:%d", video.Path, video.Device, video.Inode, video.ModTime.UnixNano(), video.ChangeNS, video.Size))))
}

func frameTicket(at time.Time, m Measure, video Fingerprint) string {
	// The prefix keeps these out of Release. Bind the whole tree and the
	// chosen video to one short-lived, stateless review.
	m.Print.Tree += ":" + videoIdentity(video)
	return "frames-" + releaseID(at, m)
}
