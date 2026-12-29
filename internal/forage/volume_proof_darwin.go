package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

var volumePartPattern = regexp.MustCompile("(?i)^[a-f0-9]{48}[.]dat$")

var volumeNodeVersion = regexp.MustCompile("^v[0-9]{1,6}[.][0-9]{1,6}[.][0-9]{1,6}$")
var volumeVersionPin = regexp.MustCompile("^v?[0-9]{1,6}([.][0-9]{1,6}){0,2}$")

// Fixed numeric project selectors only, never shell commands, package scripts,
// account files, environment variables or the content of an untrusted version.
func (w *volumeWalk) versionPins() map[string]int {
	totals := make(map[string]int)
	for _, f := range w.versionFiles {
		if w.stop() {
			break
		}
		if !f.stable(w) {
			continue
		}
		key := strings.TrimSpace(string(w.small(f.path, 48)))
		if volumeVersionPin.MatchString(key) && f.stable(w) {
			totals[strings.TrimPrefix(key, "v")]++
		}
	}
	return totals
}

func volumeDataPart(name string) bool { return volumePartPattern.MatchString(name) }
func (w *volumeWalk) details() {
	rows := make([]*volumeBucket, 0, len(w.buckets))
	for _, a := range w.buckets {
		if a.Private > 0 {
			rows = append(rows, a)
		}
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].Private > rows[j].Private })
	var pins map[string]int
	for _, a := range rows {
		if w.stop() {
			return
		}
		switch a.Kind {
		case "software":
			if strings.HasPrefix(a.Folder, ".nvm/versions/node/") {
				a.Detail = "保留项目指定的版本和全局命令。旧版本需要先验证替代环境，不能只看时间。"
				if w.out.Compared && w.out.ActivityKnown {
					if pins == nil {
						pins = w.versionPins()
					}
					v := strings.TrimPrefix(filepath.Base(a.Folder), "v")
					count := 0
					for key, n := range pins {
						if v == key || strings.HasPrefix(v, key+".") {
							count += n
						}
					}
					if count > 0 {
						a.Detail = fmt.Sprintf("有 %d 份项目版本声明匹配此 Node.js 环境。保留该版本和全局命令。", count)
					} else {
						a.Detail = "本次未见匹配的数字版本声明。脚本、版本别名或全局命令仍可能依赖它，先验证替代环境。"
					}
				}
			} else if strings.HasPrefix(a.Folder, ".rustup/toolchains/") {
				a.Detail = "Rust 工具链。稳定版、固定版本与 nightly 可能分别被指定，先查项目配置与目标平台。"
			}
		case "parts":
			meta := filepath.Join(filepath.Dir(a.path), "meta")
			if a.parts >= 8 && a.filesAreParts() && a.Quarter == a.Private && !a.Partial && w.indexPair(meta) && !w.open[pathKey(filepath.Dir(a.path))] && w.out.ActivityKnown {
				a.Evidence = "indexedParts"
				a.Detail = fmt.Sprintf("%d 份分片的命名与配套索引特征吻合，至少 90 天未见新读写。先核实原应用的下载任务和离线内容。", a.parts)
			} else {
				a.Detail = "只有目录名或部分分片证据。索引、使用情况及离线用途需从原应用确认。"
			}
		case "derived":
			switch {
			case strings.HasPrefix(a.Folder, "Library/Caches/JetBrains/"):
				a.Detail = "开发工具的索引或缓存，重建需要时间。请从应用清理，保留本地历史、插件和工具组件。"
			case strings.HasPrefix(a.Folder, ".gradle/"):
				a.Detail = "Gradle 构建缓存。等构建结束并确认可离线重建，保留依赖仓库和发版件。"
			case strings.EqualFold(filepath.Base(a.path), "incremental"):
				a.Detail = "增量编译目录。先确认编译任务已结束、工具链可用，保留可交付程序。"
			default:
				a.Detail = "疑似编译中间文件。可能含原生依赖或定制构建输出，需要先验证重建。"
			}
		case "deps":
			a.Detail = "依赖目录可能含手工改动。先核实锁文件、安装来源及重建结果。"
			if w.out.Compared && w.out.ActivityKnown && a.Private >= 16<<20 {
				if d := w.lockDetail(a); d != "" {
					a.Detail = d
				}
			}
		case "build":
			if a.archives >= 3 {
				a.Evidence = "packages"
				a.Detail = fmt.Sprintf("这里有 %d 个 ZIP 包。请核对已验收版本、回退件和重复打包。", a.archives)
			}
		case "delivery":
			if a.installed >= 2 {
				a.Detail = fmt.Sprintf("有 %d 份安卓安装包。发布、回退和设备测试可能都依赖这里，按版本分别保留。", a.installed)
			}
		case "update":
			a.Detail = "可能含待安装版本、未完成的下载或回退副本，需与当前应用核对。"
			if w.out.Compared && w.out.ActivityKnown {
				if d := w.updateDetail(a); d != "" {
					a.Detail = d
					if strings.HasPrefix(d, volumeUpdatePair+volumeUpdateInstalled) || d == volumeUpdateInstalled {
						a.Evidence = "matchesInstallation"
					} else {
						a.Evidence = "checkUpdate"
					}
				}
			}
		}
	}
}
func (a *volumeBucket) filesAreParts() bool { return a.parts == a.Files }
func (w *volumeWalk) indexPair(root string) bool {
	if !plainPath(root, false) || protectedBy(w.e.userAvoid, root, true) {
		return false
	}
	for _, n := range []string{"newmyself.dat", "report.dat"} {
		p := filepath.Join(root, n)
		st, err := os.Lstat(p)
		if err != nil || !st.Mode().IsRegular() || st.Size() < 1 || st.Size() > 1<<20 || !strings.HasPrefix(p, root+"/") {
			return false
		}
	}
	return true
}
