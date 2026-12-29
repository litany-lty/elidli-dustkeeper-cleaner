package forage

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

// Group small frames before applying the per-file cutoff. Individual large
// images in these groups must not inflate the total a second time.
func renderItems(env *Env, deadline time.Time) *DiskReport {
	home, err := fingerprint(env.Home)
	if err != nil {
		return &DiskReport{Notes: []string{"无法读取主目录，已跳过渲染工程检查。"}}
	}
	// Both walks have the same deadline. A slow frame comparison must not
	// starve the workspace and large-file inventory.
	frames := make(chan *DiskReport, 1)
	go func() {
		items, notes := inspectFrameFolders(env, deadline, home.Device)
		frames <- &DiskReport{Items: items, Notes: notes}
	}()
	files, recent, more := largeFiles(env, deadline, 128*mb)
	report := <-frames
	report.RecentWork = recent
	report.Notes = append(report.Notes, more...)
	dirs := map[string]bool{}
	for _, group := range report.Items {
		dirs[group.Path] = true
	}
	for _, item := range files {
		if dirs[filepath.Dir(item.Path)] && frameImage.MatchString(item.Title) {
			continue
		}
		report.Items = append(report.Items, item)
	}
	return report
}

func largeFiles(env *Env, deadline time.Time, minimum int64) ([]DiskItem, []WorkActivity, []string) {
	return largeInventory(env, deadline, minimum, false)
}

func largeInventory(env *Env, deadline time.Time, minimum int64, sorting bool) ([]DiskItem, []WorkActivity, []string) {
	return collectInventory(env, deadline, minimum, sorting, nil)
}

// A manual action reuses the same visibility rules. It never accepts paths
// from the UI and never spends its budget probing unrelated Spotlight entries.
func collectInventory(env *Env, deadline time.Time, minimum int64, sorting bool, wanted map[string]bool) ([]DiskItem, []WorkActivity, []string) {
	home, err := os.Stat(env.Home)
	if err != nil {
		return nil, nil, []string{"无法读取主目录，已跳过大文件检查。"}
	}
	device := home.Sys().(*syscall.Stat_t).Dev
	var items []DiskItem
	var notes []string
	recent := workInventory{}
	now := env.Now()
	for _, name := range []string{chatWork, codexWork, "Downloads", "Desktop", "Movies"} {
		root := env.rel(name)
		codex := name == codexWork
		avoid := env.avoid
		workspace := codex || name == chatWork
		if workspace && (sorting || wanted != nil) {
			continue
		}
		if workspace {
			avoid = env.userAvoid
		}
		if protectedBy(avoid, root, false) || !plainPath(root, true) {
			continue
		}
		unreadable := false
		err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
			if time.Now().After(deadline) {
				return os.ErrDeadlineExceeded
			}
			if err != nil {
				if !errors.Is(err, fs.ErrNotExist) {
					unreadable = true
				}
				return nil
			}
			if entry.Type()&fs.ModeSymlink != 0 || !utf8.ValidString(path) {
				return nil
			}
			if path != root {
				rel := path[len(root)+1:]
				visible := visibleForReview(rel, codex, entry.IsDir())
				if name == chatWork {
					visible = visibleChatWork(rel, entry.IsDir())
				}
				if !visible || protectedBy(avoid, path, false) {
					if entry.IsDir() {
						return fs.SkipDir
					}
					return nil
				}
			}
			if wanted != nil && !entry.IsDir() && !wanted[pathID(path)] {
				return nil
			}
			info, err := entry.Info()
			if err != nil {
				unreadable = true
				if entry.IsDir() {
					return fs.SkipDir
				}
				return nil
			}
			st := info.Sys().(*syscall.Stat_t)
			if entry.IsDir() {
				if st.Dev != device {
					return fs.SkipDir
				}
				return nil
			}
			if !info.Mode().IsRegular() || st.Dev != device || st.Nlink != 1 {
				return nil
			}
			if workspace {
				recent.record(root, path, info, codex, now)
			}
			if diskBytes(info) < minimum {
				return nil
			}
			if sorting && env.sortKind(path) == "" {
				return nil
			}
			item := DiskItem{Title: entry.Name(), Path: path, Bytes: diskBytes(info), Exact: true, Group: "review"}
			if env.isProtected(path) {
				item.ReviewOnly = true
			}
			fresh := now.Sub(info.ModTime()) < 2*time.Hour
			switch {
			case strings.EqualFold(filepath.Ext(path), ".rgba"):
				item.Group, item.Reason = rawFrameReview(path, avoid, fresh)
			case fresh:
				item.Reason = "两小时内有写入，可能仍在生成或下载。"
			case workspace:
				item.Reason = "项目工作文件，可能是源素材或阶段成果。请先核对用途。"
			case isInstaller(entry.Name(), false, filepath.Dir(path) == root):
				item.Reason = "安装包。请先确认软件已安装，并检查是否需要保留离线副本。"
			default:
				item.Reason = "个人文件，需由你确认是否还在使用。"
			}
			if !sorting && !workspace {
				fp := filePrint(path, info)
				item.inventory = &fp
			}
			items = append(items, item)
			return nil
		})
		if unreadable {
			notes = append(notes, name+" 部分目录无法读取，已跳过。")
		}
		if errors.Is(err, os.ErrDeadlineExceeded) {
			notes = append(notes, "大文件与近期变动检查超时，仅列出已核对的文件。")
			break
		}
	}
	const limit = 250
	if len(items) > limit {
		sort.Slice(items, func(i, j int) bool { return items[i].Bytes > items[j].Bytes })
		items = items[:limit]
		notes = append(notes, "仅显示占用最大的 250 个文件。")
	}
	if !sorting && wanted == nil {
		annotateClones(items, deadline)
		describeLargeFiles(env, items, deadline)
	}
	return items, recent.ranked(), notes
}

func visibleForReview(rel string, codex, dir bool) bool {
	name := strings.ToLower(filepath.Base(rel))
	if strings.HasPrefix(name, ".") {
		return false
	}
	if dir {
		switch filepath.Ext(name) {
		case ".app", ".bundle", ".photoslibrary", ".fcpbundle", ".sparsebundle", ".framework", ".vmwarevm":
			return false
		}
		switch name {
		case "node_modules", "vendor", "__pycache__", "outputs", "backups":
			return false
		}
	}
	depth := strings.Count(rel, "/")
	if !codex {
		return depth <= 3
	}
	// Only Codex/<date>/<task>/work/... is in scope, never exported files.
	switch depth {
	case 0:
		_, err := time.Parse("2006-01-02", strings.TrimSuffix(name, "-codex"))
		return dir && err == nil
	case 1:
		return dir
	case 2:
		return dir && filepath.Base(rel) == "work"
	default:
		return depth <= 7
	}
}

func rawFrameReview(path string, avoid []string, fresh bool) (group, reason string) {
	if fresh {
		return "render", "两小时内有写入，请等渲染和画质检查结束。"
	}
	work := filepath.Dir(path)
	parent := filepath.Dir(work)
	if filepath.Base(work) == "work" && strings.HasPrefix(strings.ToLower(filepath.Base(path)), "proof") {
		for _, name := range []string{"render.py", "delivery.mp4"} {
			p := filepath.Join(parent, name)
			if protectedBy(avoid, p, false) {
				return "render", "疑似画质校验帧，重跑检查时可能需要重新渲染。"
			}
			info, err := os.Lstat(p)
			if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
				return "render", "疑似画质校验帧，重跑检查时可能需要重新渲染。"
			}
		}
		return "proof", "同版有视频和渲染脚本。再次校验画质时，可能需要重新渲染。"
	}
	return "render", "裸帧可能是素材或渲染中间文件，需在工程中确认用途。"
}
