package forage

import (
	"fmt"
	"os"
	"strings"
)

// Hold just the first task subfolder in memory. No conversation identifier,
// path, file name or content is added to the report by these counters.
type scratchSlice struct {
	bytes, latest int64
	mixed         bool
}

func (w *volumeWalk) noteScratch(a *volumeBucket, base string, v volumeEntry) {
	if a.Area != "home" || a.Folder != ".codex/visualizations" || base == a.path {
		return
	}
	rel, ok := strings.CutPrefix(base, a.path+"/")
	if !ok {
		return
	}
	parts := strings.SplitN(rel, "/", 6)
	if len(parts) < 5 || len(parts[0]) != 4 || len(parts[1]) != 2 || len(parts[2]) != 2 {
		return
	}
	root := a.path + "/" + strings.Join(parts[:5], "/")
	if a.scratchGroups == nil {
		a.scratchGroups = map[string]*scratchSlice{}
	}
	group := a.scratchGroups[root]
	if group == nil {
		if w.scratchCount >= 8192 {
			return
		}
		w.scratchCount++
		group = &scratchSlice{}
		a.scratchGroups[root] = group
	}
	group.bytes += v.private
	group.latest = max(group.latest, v.birth, v.mod, v.change, v.access)
	if min(v.birth, v.mod, v.change, v.access) <= 0 || v.uid != uint32(os.Getuid()) || v.flags != 0 {
		group.mixed = true
	}
}
func (w *volumeWalk) finishScratch() {
	for _, a := range w.buckets {
		if len(a.scratchGroups) == 0 {
			continue
		}
		var hot, quiet int64
		var n int
		for root, g := range a.scratchGroups {
			if g.bytes == 0 {
				continue
			}
			if w.open[pathKey(root)] {
				hot += g.bytes
				continue
			}
			if !g.mixed && g.latest > 0 && w.now-g.latest >= 72*3600 && !protectedBy(w.e.userAvoid, root, true) {
				n++
				quiet += g.bytes
			}
		}
		a.Detail = fmt.Sprintf("任务子目录中，盘点时有文件打开的部分占 %.2f GiB。另有 %d 处已统计的文件至少 72 小时未见读写或变更，共 %.2f GiB。任务可能仍需接续，先确认交付与回放，保留模型、工程和模拟器数据。", float64(hot)/(1<<30), n, float64(quiet)/(1<<30))
	}
}
