package forage

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/assess"
)

const diskIdle = 72 * time.Hour

type diskTarget struct {
	path, title, reason string
	format              cacheFormat
}

func cacheBranch(rel string) bool {
	for _, browser := range codeBrowserRoots {
		if browser.path == rel || strings.HasPrefix(browser.path, rel+"/") {
			return true
		}
		if rest, ok := strings.CutPrefix(rel, browser.path+"/"); ok && chromeProfile.MatchString(rest) {
			return true
		}
	}
	switch rel {
	case "Library/Caches/Google", "Library/Caches/Google/Chrome", "Library/Caches/Homebrew", ".cache/cycles":
		return true
	}
	profile, ok := strings.CutPrefix(rel, "Library/Caches/Google/Chrome/")
	return ok && chromeProfile.MatchString(profile)
}

func describeCache(p, rel string) diskTarget {
	t := diskTarget{path: p, format: cacheFormatFor(rel), title: filepath.Base(p), reason: unknownStoreReason}
	switch {
	case t.format != "":
		t.title = string(t.format)
		if name := codeBrowser(rel); name != "" {
			t.title = name + " " + filepath.Base(filepath.Dir(p)) + " · " + t.title
		} else if strings.HasPrefix(rel, "Library/Caches/Google/Chrome/") {
			t.title = "Chrome " + filepath.Base(filepath.Dir(p)) + " · " + t.title
		}
	case rel == ".m2/repository":
		t.title = "Maven 本地仓库"
	case rel == "go/pkg/mod":
		t.title = "Go 模块仓库"
	case rel == ".gradle/wrapper/dists":
		t.title = "Gradle 发行包"
	case rel == ".cargo/registry/src":
		t.title = "Cargo 包源码"
	case rel == ".npm/_npx":
		t.title, t.reason = "npx 工具与依赖", "可能包含本地修改、正在使用的工具或项目依赖。"
	case rel == "Library/Caches/JetBrains":
		t.title, t.reason = "JetBrains 开发环境", "可能包含本地历史、插件、索引和离线模型。"
	case rel == ".cache/node":
		t.title, t.reason = "Node 工具缓存", "可能含正在使用的包管理器版本。"
	case strings.HasSuffix(rel, ".ShipIt") || strings.HasSuffix(rel, "-updater") || rel == "Library/Caches/com.google.antigravity":
		t.title, t.reason = strings.TrimSuffix(t.title, ".ShipIt")+" 更新文件", "可能正在下载或等待安装，请先在对应应用中核对。"
	case rel == "Library/pnpm/store" || rel == ".cache/uv" || rel == ".bun/install/cache":
		t.reason = "包仓库可能与项目或虚拟环境共享文件。"
	case rel == "Library/Developer/Xcode/DerivedData":
		t.title, t.reason = "Xcode 构建目录", "可能包含项目源码副本、索引和调试数据。"
	}
	if why := cacheReviewReason(rel); why != "" {
		t.reason = why
	}
	return t
}

// Only descend into named cache layouts. Review targets are disjoint from
// actionable targets, and never become a source of paths for Release.
func (e *Env) diskTargets(deadline time.Time) []diskTarget {
	home, err := fingerprint(e.Home)
	if err != nil {
		return nil
	}
	onHomeVolume := func(p string) bool {
		fp, err := fingerprint(p)
		return err == nil && fp.Device == home.Device
	}
	var targets []diskTarget
	add := func(rel string) {
		p := e.rel(rel)
		if !e.isProtected(p) && plainPath(p, false) && onHomeVolume(p) {
			targets = append(targets, describeCache(p, rel))
		}
	}
	var visit func(string)
	visit = func(rel string) {
		dir := e.rel(rel)
		if time.Now().After(deadline) || !e.canList(dir) || !onHomeVolume(dir) {
			return
		}
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		for _, entry := range entries {
			if time.Now().After(deadline) {
				return
			}
			name := entry.Name()
			child := filepath.Join(rel, name)
			if entry.Type()&os.ModeSymlink != 0 || strings.EqualFold(child, ".cache/codex-runtimes") ||
				rel == "Library/Caches" && cacheDeny.MatchString(name) && name != "com.apple.python" {
				continue
			}
			if entry.IsDir() && cacheBranch(child) {
				visit(child)
				continue
			}
			if entry.IsDir() || entry.Type().IsRegular() {
				add(child)
			}
		}
	}
	for _, root := range []string{"Library/Caches", ".cache", ".npm"} {
		visit(root)
	}
	for _, rel := range []string{".m2/repository", "go/pkg/mod", ".gradle/wrapper/dists", ".cargo/registry/src", ".cargo/registry/cache", ".gradle/caches", ".bun/install/cache", "Library/pnpm/store", "Library/Developer/Xcode/DerivedData", "Library/Developer/CoreSimulator/Caches"} {
		add(rel)
	}
	sort.SliceStable(targets, func(i, j int) bool {
		return targets[i].format != "" && targets[j].format == ""
	})
	return targets
}

func (report *DiskReport) inspectCaches(e *Env, deadline time.Time) {
	links := make(map[fileKey]bool)
	for _, target := range e.diskTargets(deadline) {
		if time.Now().After(deadline) {
			break
		}
		if e.isProtected(target.path) || !plainPath(target.path, false) {
			continue
		}
		m := measureTree(target.path, deadline, nil, target.format, links, report.ScannedAt)
		if m.Bytes < lim.snack {
			continue
		}
		item := DiskItem{Title: target.title, Path: target.path, Group: "review", Reason: target.reason, Bytes: m.Bytes, Exact: m.Complete}
		if target.format == "" {
			item.Reason, item.Composition = cacheDescription(target, m)
		} else if !m.Complete {
			item.Reason = "仅统计了可读取的部分。"
		} else if target.format != "" {
			if why := e.cacheRisk(target.path, m, report.ScannedAt, deadline); why != "" {
				item.Reason = why
			} else {
				item.Group = "cache"
				item.Actionable = true
				item.ID = releaseID(report.ScannedAt, m)
				item.Reason = fmt.Sprintf("至少 %d 天没有改动，当前未发现占用。下次使用时会重新生成或下载。", int(diskIdle.Hours()/24))
			}
		}
		// Failed cache checks and mixed stores must never become
		// moveable just because the byte count was complete.
		item.ReviewOnly = !item.Actionable
		report.Items = append(report.Items, item)
	}
	if time.Now().After(deadline) {
		report.Notes = append(report.Notes, "部分缓存未在限定时间内完成盘点。")
	}
}

// For additional browsers require the independent on-disk index for
// every present code store. This complements the full-tree payload check.
// No profile databases, extension data, offline pages or HTTP stores.
func browserCodeIndex(p string) bool {
	anyStore := false
	for _, store := range []string{"js", "wasm"} {
		base := filepath.Join(p, store)
		info, err := os.Lstat(base)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil || !info.IsDir() || !plainPath(base, false) {
			return false
		}
		one, two := filepath.Join(base, "index"), filepath.Join(base, "index-dir", "the-real-index")
		if !plainPath(filepath.Dir(two), false) {
			return false
		}
		for _, filename := range []string{one, two} {
			fi, err := os.Lstat(filename)
			if err != nil || !fi.Mode().IsRegular() || fi.Size() < 8 {
				return false
			}
		}
		anyStore = true
	}
	return anyStore
}
func (e *Env) cacheRisk(p string, m Measure, now, deadline time.Time) string {
	rel, err := filepath.Rel(e.Home, p)
	if err != nil || !e.insideHome(p) || cacheFormatFor(rel) == "" || e.isProtected(p) || !plainPath(p, false) {
		return "位置已变化或受保护。"
	}
	if !m.Complete || !m.Print.IsDir || m.Print.Path != p || m.Files == 0 || m.Bytes < lim.snack || time.Now().After(deadline) {
		return "无法完整核对缓存。"
	}
	if home, err := fingerprint(e.Home); err != nil || home.Device != m.Print.Device {
		return "缓存与主目录位于不同磁盘。"
	}
	if m.otherOwner {
		return "含其他用户的文件，保留整组缓存。"
	}
	if m.Unsafe != "" || m.HasUserState || m.UnknownContent {
		return "含有设置、用户数据或无法确认用途的文件。"
	}
	if m.Links {
		return "含有链接，可能与其他位置共享文件。"
	}
	if codeBrowser(rel) != "" && !browserCodeIndex(p) {
		return "没有核实全部浏览器代码索引，先保留。"
	}
	if len(m.Repos) > 0 || e.inCheckout(p) {
		return "与项目仓库有关，需手动核对。"
	}
	if hide, lower := e.choices.decision(m.Print, TierSnack); hide || lower {
		return "你之前保留或恢复过这里的文件。"
	}
	lastChange := m.lastChange()
	if now.Sub(lastChange) < diskIdle {
		return "最近 3 天内有改动。若未再使用，可在 " + lastChange.Add(diskIdle).Local().Format("01-02 15:04") + " 后重试。"
	}
	if form := cacheFormatFor(rel); (form == goBuild || form == cyclesKernels) && !e.verifiedCache(p, p, m, deadline) {
		return "未能核实编译缓存的格式和内容，建议保留。"
	}
	if _, real := e.Sys.(realSystem); !real {
		return e.activityRisk(p, true, diskIdle)
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	last := assess.ProbeLastUsed(ctx, p, nil)
	if last.Status == "observed" && now.Sub(last.At) < diskIdle {
		return "最近 3 天内打开过。若未再使用，可在 " + last.At.Add(diskIdle).Local().Format("01-02 15:04") + " 后重试。"
	}
	open := assess.ProbeOpenUnder(ctx, p, nil)
	if open.VisibleMatches > 0 {
		return "有程序正在使用。关闭对应应用后可重新盘点。"
	}
	if ctx.Err() != nil || open.Coverage != "visible_processes_only" {
		return "暂时无法确认程序占用状态。"
	}
	return ""
}
