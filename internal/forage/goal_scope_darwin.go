package forage

import (
	"errors"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	goalFolderVisits = 120000
	goalFolderFiles  = 8192
	goalFolderBytes  = 8 << 30
	goalFolderLarge  = 16 << 20
	goalFolderRows   = 128
)

// A picked directory is not a project layout. Keep its inventory out of
// goalScan.files and never call gather, match, choices or the ticket issuer.
type goalFolderScan struct {
	reader *goalScan
	folder string
	root   unix.Stat_t
	items  []goalFolderItem
}

type goalFolderItem struct {
	path     string
	stat     unix.Stat_t
	category string
	hash     [32]byte
	verified bool
}

func goalFolderComponent(name string) bool {
	if !goalComponent(name) || !legacyProjectName(name) || frameFolder.MatchString(name) {
		return false
	}
	lower := strings.ToLower(name)
	if hasAnyPrefix(lower, "one drive", "googledrive", "box drive", "baidunetdisk", "百度网盘", "阿里云盘", "坚果云") {
		return false
	}
	switch lower {
	case "applications", "venv", "venv_linux", "site-packages", "python_embeded", "custom_nodes", "extensions":
		return false
	}
	switch filepath.Ext(lower) {
	case ".download", ".partial", ".sparsebundle", ".pvm", ".xcarchive", ".appex", ".plugin":
		return false
	}
	return true
}

// Reject broad selectors before enumerating anything. Check each ancestor
// from the home down so even a valid leaf cannot bypass a protected parent.
func (s *goalFolderScan) allowed(initial bool) bool {
	e, dir := s.reader.e, s.folder
	if !e.insideHome(dir) || !plainPath(e.Home, false) || protectedBy(e.userAvoid, dir, false) ||
		!e.eligibleFolder(e.Home, s.reader.dev) || contains(e.rel("Public"), dir) {
		return false
	}
	switch pathKey(dir[len(e.Home)+1:]) {
	case "documents", "pictures", "music", "desktop", "downloads", "movies", "documents/chatgpt", "documents/codex":
		return false
	}
	p := e.Home
	for _, name := range strings.Split(dir[len(e.Home)+1:], "/") {
		if !goalFolderComponent(name) {
			return false
		}
		p = filepath.Join(p, name)
		if !e.eligibleFolder(p, s.reader.dev) {
			return false
		}
	}
	var st unix.Stat_t
	if !e.creatorFolder(dir) || unix.Lstat(dir, &st) != nil || st.Mode&0500 != 0500 {
		return false
	}
	if initial {
		s.root = st
	}
	return st.Ino == s.root.Ino && st.Dev == s.root.Dev && st.Ctim == s.root.Ctim
}

func inspectGoalFolder(env *Env, folder string, budget time.Duration) (*GoalFolderReport, error) {
	deadline := time.Now().Add(budget)
	e := *env
	folder = e.homePath(folder)
	if !e.insideHome(folder) {
		return nil, errCreatorFolder
	}
	dev, err := e.inspectedVolume()
	if err != nil {
		return nil, err
	}
	if goalInterrupted(&e) {
		return nil, errors.New("上次共享尚未结束或需要核对，请稍后再检查")
	}
	// Leave time to recheck the returned paths even when content comparison
	// uses its whole allowance. The original deadline still bounds the scan.
	compareUntil := deadline.Add(-min(budget/10, 12*time.Second))
	p := &GoalPlan{Scope: []GoalScopeReason{}}
	g := &goalScan{e: &e, dev: dev, plan: p, deadline: compareUntil, cutoff: e.Now().UnixNano(), blocked: map[string]bool{}}
	s := goalFolderScan{reader: g, folder: folder}
	if !s.allowed(true) {
		return nil, errors.New("请选择个人目录下具体的本地工作文件夹，避开云盘、资料库、版本库、受保护位置和链接")
	}

	// Re-read protection and the ledger before opening content and before
	// returning paths. A changed selection or guard invalidates this inquiry.
	sort.Strings(e.userAvoid)
	unchanged := func() bool {
		check := *env
		if check.fromDisk && check.loadConfig() != nil || check.goalGuard() != nil {
			return false
		}
		// A protected symlink can change its destination without changing
		// the text of the configuration. Compare effective exclusions as well.
		sort.Strings(check.userAvoid)
		return slices.Equal(check.userAvoid, e.userAvoid) && reflect.DeepEqual(check.Config, e.Config) && reflect.DeepEqual(check.choices, e.choices) &&
			!goalInterrupted(&check) && s.allowed(false)
	}
	changed := errors.New("工作文件夹或保护设置已经变化，请重新选择后再查")
	e.inspectionProgress("goalWalk", 0, 0)
	s.walk(folder, s.root, 0)
	if !unchanged() {
		return nil, changed
	}
	s.compare()
	g.deadline = deadline
	e.inspectionProgress("goalFinish", 0, 0)
	if !unchanged() {
		return nil, changed
	}
	report := s.report()
	if !s.stillCurrent(report.Files) || !unchanged() {
		return nil, changed
	}
	return report, nil
}

// Only the bounded display set needs this last check. In particular, a file
// used as the counterpart of a later row could have changed during review.
func (s *goalFolderScan) stillCurrent(rows []GoalFinding) bool {
	needed := make(map[string]bool, len(rows)*2)
	for _, r := range rows {
		needed[r.Path] = true
		if r.Counterpart != "" {
			needed[r.Counterpart] = true
		}
	}
	for i := range s.items {
		v := &s.items[i]
		if needed[v.path] {
			if !s.live(v) {
				return false
			}
			delete(needed, v.path)
		}
	}
	return len(needed) == 0
}

func (s *goalFolderScan) full() bool {
	g := s.reader
	switch {
	case g.stopped():
		return true
	case g.plan.Visited >= goalFolderVisits:
		g.plan.limitOnce("visit_limit", "本轮已查看 12 万个目录项，可选更小的文件夹继续查。")
	case len(s.items) >= goalFolderFiles:
		g.plan.limitOnce("file_limit", "待核实文件已达 8192 份，可选更小的文件夹继续查。")
	default:
		return false
	}
	return true
}

func (s *goalFolderScan) walk(dir string, want unix.Stat_t, depth int) {
	g, p := s.reader, s.reader.plan
	start := len(s.items)
	pass := workspacePass{want: &want, selected: true, stopped: s.full, discard: func() { s.items = s.items[:start] }}
	for item := range g.workspace(dir, depth, pass) {
		path, name, st := item.path, item.name, item.stat
		if st.Mode&unix.S_IFMT == unix.S_IFDIR {
			if !goalFolderComponent(name) {
				p.noteScope("directory_guard", "已跳过受保护或不适合比对的目录。", 1)
				continue
			}
			s.walk(path, st, depth+1)
			continue
		}
		if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Size < goalMinSize {
			continue
		}
		category := largeCategory(name)
		switch category {
		case "视频", "音频", "图片与设计", "渲染与中间文件", "工程与模型", "压缩包", "AI 模型", "网页与交互作品":
		default:
			if goalKind(name, false) == "" {
				p.noteScope("file_type", "只查受支持的影音、图像、工程、模型、归档和网页文件。", 1)
				continue
			}
			category = "渲染与中间文件"
		}
		if st.Size > goalFolderBytes {
			p.noteScope("file_size", "单个文件大于 8 GiB，未纳入本轮比对。", 1)
			continue
		}
		if !goalRegular(st, g.dev, g.cutoff) || !sortComplete(path) || protectedBy(g.e.userAvoid, path, true) {
			p.noteScope("file_guard", "已略过硬链接、下载中的文件或状态无法核实的文件。", 1)
			continue
		}
		s.items = append(s.items, goalFolderItem{path: path, stat: st, category: category})
	}
}

func (s *goalFolderScan) live(v *goalFolderItem) bool {
	// The no-follow APFS attribute probe checks the inode and confirms that
	// this object is not a File Provider placeholder before any content read.
	return s.reader.e.goalAncestors(&goalFile{path: v.path, stat: v.stat}) &&
		goalLive(v.path, v.stat, true) && goalLocalFolder(v.path, v.stat.Ino) && sortComplete(v.path)
}

// Equal lengths select which files to read; only complete digests establish
// a counterpart. The frame reader already checks identity on both sides of
// the read and cannot issue a sharing ticket.
func (s *goalFolderScan) compare() {
	g, p := s.reader, s.reader.plan
	sort.Slice(s.items, func(i, j int) bool {
		a, b := &s.items[i], &s.items[j]
		return largerFirst(a.stat.Size, b.stat.Size, a.path, b.path)
	})
	var groups [][]goalFolderItem
	for start := 0; start < len(s.items); {
		end := start + 1
		for end < len(s.items) && s.items[end].stat.Size == s.items[start].stat.Size {
			end++
		}
		if end-start > 1 {
			groups = append(groups, s.items[start:end])
		}
		start = end
	}
	if len(groups) == 0 || g.stopped() {
		return
	}
	if !g.trackOpened(s.folder) {
		p.limitOnce("handles", "无法确认文件是否正在使用，未比对内容。")
		return
	}
	g.buf = make([]byte, 512<<10)
	for i, group := range groups {
		if g.stopped() {
			return
		}
		if i%10 == 0 {
			g.e.inspectionProgress("goalCompare", i, len(groups))
		}
		for j := range group {
			v := &group[j]
			if g.stopped() {
				return
			}
			need := v.stat.Size
			if j == 0 {
				need *= 2 // reading a single file cannot establish a match
			}
			if need > goalFolderBytes-p.Read {
				p.limit("read_limit", "本轮最多读 8 GiB，余量不足以比对部分文件。", len(group)-j)
				break
			}
			if !g.clear(&goalFile{path: v.path}) {
				p.noteScope("busy", "正在使用或使用情况不明的文件未比对。", 1)
				continue
			}
			if s.live(v) {
				v.hash, v.verified = g.frameHash(goalFrame{path: v.path, stat: v.stat}, g.deadline)
			}
			if v.verified {
				p.Compared++
			} else if !g.stopped() {
				p.limit("content_access", "部分文件已变化或未能读取完整内容。", 1)
			}
		}
	}
	g.e.inspectionProgress("goalCompare", len(groups), len(groups))
}

func (s *goalFolderScan) report() *GoalFolderReport {
	g, p := s.reader, s.reader.plan
	proofsOK := p.Compared >= 2 && !g.stopped()
	if proofsOK && !g.trackOpened(s.folder) {
		proofsOK = false
		p.limitOnce("handles", "无法复核文件使用情况，未列出同内容副本。")
	}
	// One row per extra occurrence. Primary files are visible as counterparts
	// and must not appear a second time as an independent large-file finding.
	first := map[[32]byte]int{}
	paired := make([]bool, len(s.items))
	var large []int
	rows := []GoalFinding{}
	row := func(v *goalFolderItem, peer string) GoalFinding {
		taken := time.Unix(0, max(v.stat.Mtim.Nano(), v.stat.Btim.Nano()))
		return GoalFinding{Path: v.path, Bytes: v.stat.Blocks * 512, Usage: v.category, Counterpart: peer,
			Days: max(0, int(g.e.Now().Sub(taken).Hours()/24))}
	}
	for i := range s.items {
		v := &s.items[i]
		if g.stopped() {
			break
		}
		if !v.verified && v.stat.Size < goalFolderLarge {
			continue
		}
		if !s.live(v) {
			p.limit("file_changed", "文件状态已变化，已略过相关结果。", 1)
			continue
		}
		if v.stat.Size >= goalFolderLarge {
			large = append(large, i)
		}
		if !proofsOK || !v.verified {
			continue
		}
		if !g.clear(&goalFile{path: v.path}) {
			p.noteScope("busy", "正在使用或使用情况不明的文件未比对。", 1)
			continue
		}
		if j, ok := first[v.hash]; ok {
			paired[i], paired[j] = true, true
			rows = append(rows, row(v, s.items[j].path))
		} else {
			first[v.hash] = i
		}
	}
	matched := len(rows)
	for _, i := range large {
		if !paired[i] {
			rows = append(rows, row(&s.items[i], ""))
		}
	}
	if len(rows) > goalFolderRows {
		p.limit("result_limit", "最多展示 128 项，优先列出内容相同的文件。", len(rows)-goalFolderRows)
		rows = rows[:goalFolderRows]
	}
	p.orderScope()
	return &GoalFolderReport{Folder: s.folder, Files: rows, Visited: p.Visited, Compared: p.Compared,
		Read: p.Read, Matched: matched, Limited: p.Limited, Scope: p.Scope}
}
