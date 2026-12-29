package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// A judgment can only explain a previous read-only result. In particular,
// it is never a release ID, a consent record or a replacement fingerprint.
type Judgment struct {
	Kind        string `json:"kind"`
	Label       string `json:"label"`
	Note        string `json:"note"`
	Days        int    `json:"days"`
	SharedBytes int64  `json:"shared_bytes,omitempty"`
}

func judgment(kind, label, note string, days int) *Judgment {
	return &Judgment{Kind: kind, Label: label, Note: note, Days: days}
}

func displaySize(n int64) string {
	if n >= 1e9 {
		return fmt.Sprintf("%.2f GB", float64(n)/1e9)
	}
	if n >= 1e6 {
		return fmt.Sprintf("%.2f MB", float64(n)/1e6)
	}
	return fmt.Sprintf("%.1f KB", float64(n)/1e3)
}

func daysSince(now, stamp time.Time) int {
	if stamp.IsZero() || stamp.After(now) {
		return -1
	}
	return int(now.Sub(stamp) / (24 * time.Hour))
}

func (e *Env) copyJudgment(v Entry, result StoredAdvice, deadline time.Time) *Judgment {
	var checked []DiskItem
	var keeper Fingerprint
	sameFolder := true
	sameName := true
	legacy, dir, linked, reused := false, false, false, false
	latest := v.EatenAt
	if latest.IsZero() {
		latest = e.Now()
	}
	for _, b := range v.Bites {
		if b.Gone {
			continue
		}
		if !plainPath(b.Orig, true) || !plainPath(b.Stored, false) || e.isProtected(b.Orig) || time.Now().After(deadline) {
			return nil
		}
		s, err := os.Lstat(b.Stored)
		if err != nil || dir && !s.IsDir() {
			return nil
		}
		if _, err = os.Lstat(b.Orig); !os.IsNotExist(err) {
			reused = true
		}
		dir = dir || s.IsDir()
		if !dir && !s.Mode().IsRegular() {
			return nil
		}
		legacy = legacy || b.Print.Tree == "" || b.Print.Inode == 0
		sameFolder = sameFolder && filepath.Dir(b.Orig) == filepath.Dir(result.Reference)
		sameName = sameName && filepath.Base(b.Orig) == filepath.Base(result.Reference)
		latest = maxCompilerTime(latest, filePrint(b.Stored, s))
		checked = append(checked, DiskItem{Path: b.Stored, Bytes: b.Bytes})
	}
	info, err := os.Lstat(result.Reference)
	if err != nil || len(checked) == 0 || !plainPath(result.Reference, false) {
		return nil
	}
	keeper = filePrint(result.Reference, info)
	if !keeper.matches(result.checked) {
		return nil
	}
	if !info.IsDir() {
		linked = info.Sys().(*syscall.Stat_t).Nlink > 1
	}
	latest = maxCompilerTime(latest, keeper)
	days := daysSince(e.Now(), latest)
	var shared int64
	if !dir {
		checked = append(checked, DiskItem{Path: result.Reference, Bytes: diskBytes(info)})
		annotateClones(checked, deadline)
		ref := checked[len(checked)-1]
		for _, item := range checked[:len(checked)-1] {
			if item.CloneGroup != "" && ref.CloneGroup == item.CloneGroup {
				shared += item.Bytes
			}
		}
	}
	n := len(checked)
	if !dir {
		n--
	}
	intro := fmt.Sprintf("%d 个暂存件与保留件内容一致。", n)
	if dir {
		intro = fmt.Sprintf("%d 份目录的内容一致。", n)
		days = -1
	}
	if days >= 0 {
		intro += fmt.Sprintf("两端最近一次修改、状态变化或暂存距今 %d 天。", days)
	}
	j := judgment("copy_recent", "副本仍在观察期", "", days)
	switch {
	case shared >= result.Bytes && result.Bytes > 0:
		j.Kind, j.Label, j.Note = "shared", "已共享全部数据块", "保留件与暂存件已共享全部数据块，单删暂存预计不能腾出这些空间。"
	case legacy:
		j.Kind, j.Label, j.Note = "copy_legacy", "旧记录缺少指纹", "目前内容一致，无法证明暂存后没有变化。"
	case reused:
		j.Kind, j.Label, j.Note = "copy_replaced", "原路径已有新文件", "原位置可能已有新版本，请保留历史内容。"
	case dir || linked:
		j.Kind, j.Label, j.Note = "copy_linked", "有目录或链接依赖", "目录结构或多个链接仍可能被其他文件引用，保留。"
	case sameName && !sameFolder:
		j.Kind, j.Label, j.Note = "copy_export", "跨目录同名副本", "可能是作品交付件或备份，保留两处路径。"
	case !sameFolder:
		j.Kind, j.Label, j.Note = "copy_other", "跨目录副本", "不同位置可能各有用途，保留原路径。"
	case days >= 7:
		j.Kind, j.Label, j.Note = "copy_stable", "同目录重复件", "同一目录已有独立保留件，优先核对是否需要旧文件名。"
	default:
		j.Note = "未满 7 天或时间异常，仍可能在使用，请保留。"
	}
	j.SharedBytes = shared
	if shared > 0 && shared < result.Bytes {
		intro += "其中 " + displaySize(shared) + " 与保留件共享数据块。"
	}
	j.Note = intro + j.Note
	return j
}

func tempJudgment(item ReviewEvidence, now, deadline time.Time) *Judgment {
	if item.Kind != "apk_copy" && item.Kind != "gradle_copy" {
		return nil
	}
	var last time.Time
	files := []DiskItem{}
	for _, p := range []string{item.Path, item.Reference} {
		info, err := os.Lstat(p)
		if err != nil || !info.Mode().IsRegular() || !plainPath(p, false) || time.Now().After(deadline) {
			return nil
		}
		files = append(files, DiskItem{Path: p, Bytes: diskBytes(info)})
		last = maxCompilerTime(last, filePrint(p, info))
	}
	annotateClones(files, deadline)
	d := daysSince(now, last)
	if files[0].CloneGroup != "" && files[0].CloneGroup == files[1].CloneGroup {
		j := judgment("shared", "已共享全部数据块", "与保留件共享数据块，单删这份预计不能释放标示空间。", d)
		j.SharedBytes = item.Bytes
		return j
	}
	if item.Kind == "gradle_copy" {
		return judgment("gradle_copy", "有相同生成包", "原项目可能仍依赖此路径，保留。", d)
	}
	if d >= 7 {
		return judgment("apk_stable", "整套副本已匹配", fmt.Sprintf("两端至少 %d 天无文件状态变化。确认无需离线安装、分发或回退前保留。", d), d)
	}
	return judgment("apk_recent", "安装包仍在观察期", "两端有近期变化或时间无法确定。成套安装文件一起保留。", d)
}

func (e *reviewPass) judge(v Entry, row *StoredAdvice) *Judgment {
	deadline := e.deadline
	days := daysSince(e.Now(), v.EatenAt)
	switch row.Kind {
	case "verified_copy":
		return e.copyJudgment(v, *row, deadline)
	case "installed_version":
		label, why := "同版本已安装", "已核对安装包结构、应用标识、版本和可执行文件。仍需保留离线重装或回退的选择。"
		if strings.HasSuffix(strings.ToLower(row.Path), ".xip") && filepath.Base(row.Reference) == "Xcode.app" {
			developer := filepath.Join(row.Reference, "Contents/Developer")
			tool := filepath.Join(developer, "usr/bin/xcodebuild")
			if st, err := os.Lstat(tool); err == nil && plainPath(tool, false) && !e.excludedStored(tool) && st.Mode().IsRegular() && st.Mode().Perm()&0111 != 0 {
				label = "开发工具已安装"
				why = "本机 Xcode 与包名版本一致，开发工具也在。旧包主要用于离线重装。仍需你决定是否保留。"
			}
		}
		return judgment("installed", label, why, days)
	case "rebuilt_cache":
		return nil
	}
	if row.Changed {
		if len(row.Details) > 0 && strings.HasPrefix(row.Details[0].Kind, "metal_") {
			return judgment("metal_changed", "已重建，旧缓存有变化", row.Reason, days)
		}
		note := row.Reason
		if row.update != nil {
			note = row.update.Note + " " + note
		}
		return judgment("changed", "状态异常，保留", note, days)
	}
	if time.Now().After(deadline) {
		return nil
	}
	if v.Kind == "ai_report" || v.Kind == "old_version" {
		return judgment("personal", "报告或历史版本", "可能含有独立修改，不能仅根据暂存时间判断。", days)
	}
	if !row.inspected {
		return nil
	}
	unproven := judgment("unproven", "证据不足", row.Reason, days)
	if len(v.Bites) != 1 {
		return unproven
	}
	b := v.Bites[0]
	var total int64
	for _, x := range row.Details {
		switch x.Kind {
		case "go_build", "browser_payload", "gradle_copy":
			total += x.Bytes
		}
	}
	if total > 0 && total <= row.Bytes {
		why := "已核实 " + displaySize(total) + " 缓存或相同生成包。"
		if row.Bytes > total {
			why += "另有 " + displaySize(row.Bytes-total) + " 未覆盖，不能整组处理。"
		}
		if b.Print.Tree == "" {
			why += "旧记录缺少暂存指纹。"
		}
		return judgment("partial", "识别到可再生成分", why+"原暂存继续暂停。", days)
	}
	if b.Gone || b.Stored != row.Path || !plainPath(b.Stored, false) {
		return nil
	}
	switch v.Kind {
	case KindDeps:
		if kind, why := e.dependencyEvidence(b, minDeadline(deadline, 4*time.Second)); why != "" {
			label := "构建环境"
			if kind == "dependency_match" {
				label = "依赖清单可对应"
			} else if kind == "dependency_gap" {
				label = "依赖清单不完整"
			}
			return judgment(kind, label, why, days)
		}
		fallthrough
	case "dated_dir", "temp_dir":
		if note := folderContents(b, deadline); note != "" {
			return judgment("mixed", "含独立文件或环境", note, days)
		}
	case KindCache, KindInstaller:
		if v.Kind == KindCache {
			if filepath.Dir(b.Orig) != e.rel("Library/Caches") {
				return unproven
			}
			if strings.HasSuffix(b.Orig, ".BundleMigration") {
				for _, name := range []string{"install-in-progress.json", "pending-update.json"} {
					if _, ok := smallRegular(filepath.Join(b.Stored, name)); ok {
						return judgment("migration", "有迁移或待更新标记", "发现安装中或待更新标记。即使本机版本更新，也不能确认迁移已完成。", days)
					}
				}
			}
		}
		if row.update != nil {
			j := *row.update
			j.Days = days
			return &j
		}
		if v.Kind == KindInstaller {
			return judgment("installer", "离线安装包", "无法同时确认包内版本、已安装版本和回退需求。暂存时间不能证明已失效。", days)
		}
	default:
		if _, ok := mediaBite(v); ok && row.Reference == "" {
			return judgment("unmatched", "未证实有副本", row.Reason, days)
		}
	}
	return unproven
}

// Report file classes, not private names or file contents. Do not follow
// symlinks or enter nested repositories, mounts or offline directories.
func folderContents(b Bite, deadline time.Time) string {
	fi, err := os.Lstat(b.Stored)
	if err != nil || !fi.IsDir() || !plainPath(b.Stored, false) {
		return ""
	}
	dev := fi.Sys().(*syscall.Stat_t).Dev
	left := 16000
	seen := map[string]bool{}
	var walk func(string, int) bool
	walk = func(path string, depth int) bool {
		if time.Now().After(deadline) || depth > 7 || left < 1 {
			return false
		}
		children, ok := apkEntries(path, min(1500, left))
		if !ok {
			return false
		}
		for _, d := range children {
			left--
			if left < 0 || time.Now().After(deadline) {
				return false
			}
			if strings.HasPrefix(d.Name(), ".") || d.Type()&os.ModeSymlink != 0 {
				continue
			}
			p := filepath.Join(path, d.Name())
			s, err := d.Info()
			if err != nil || s.Sys().(*syscall.Stat_t).Dev != dev || s.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
				continue
			}
			if s.IsDir() {
				if locallyAvailable(p) {
					walk(p, depth+1)
				}
				continue
			}
			if !s.Mode().IsRegular() {
				continue
			}
			switch strings.ToLower(filepath.Ext(d.Name())) {
			case ".kt", ".java", ".swift", ".mjs", ".py", ".go", ".patch", ".tsx", ".sh":
				seen["源码或脚本"] = true
			case ".png", ".jpg", ".mp4", ".mov", ".psd", ".blend", ".bmp":
				seen["图片或影音"] = true
			case ".sql", ".sqlite", ".db", ".csv", ".doc", ".docx", ".pdf", ".xlsx":
				seen["文档或数据"] = true
			case ".exe", ".dll", ".so", ".dylib":
				seen["程序组件"] = true
			case ".jar", ".class", ".pyc":
				seen["编译产物"] = true
			}
		}
		return true
	}
	walk(b.Stored, 0)
	var labels []string
	for _, k := range []string{"源码或脚本", "图片或影音", "文档或数据", "程序组件", "编译产物"} {
		if seen[k] {
			labels = append(labels, k)
		}
	}
	if len(labels) == 0 {
		return ""
	}
	return "目录中可见" + strings.Join(labels, "、") + "。无法确认都有可恢复的副本，保留整组。"
}
