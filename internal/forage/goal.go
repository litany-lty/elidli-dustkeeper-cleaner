package forage

// Goal mode has its own selectors. Neither a disk row, a path supplied by
// a client nor an assist/MCP result can be used as a sharing instruction.
import (
	"context"
	"errors"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const goalArray = "数值工作副本"
const GoalBatch = 768
const goalLifetime = 30 * time.Minute

type ShareChoice struct {
	ManualOnly bool   `json:"manual_only,omitempty"`
	Revision   string `json:"revision,omitempty"`
	ID         string `json:"id"`
	Path       string `json:"path"`
	Keep       string `json:"keep"`
	Project    string `json:"project"`
	Kind       string `json:"kind"`
	Bytes      int64  `json:"bytes"`
	Days       int    `json:"days"`
	Delivered  bool   `json:"delivered"`
	InOverview bool   `json:"in_overview"`
}

// FrameEvidence never carries a sharing selector or a staging ticket.
// Overlap is counted once per extra occurrence, across all reviewed sets.
type FrameEvidence struct {
	Count    int    `json:"count"`
	Nearby   int    `json:"nearby"`
	Matching int    `json:"matching"`
	Extra    int64  `json:"extra"`
	Complete bool   `json:"complete"`
	Note     string `json:"note,omitempty"`
}

type GoalFinding struct {
	Frames      *FrameEvidence `json:"frames,omitempty"`
	Usage       string         `json:"usage,omitempty"`
	Path        string         `json:"path"`
	Bytes       int64          `json:"bytes"`
	Counterpart string         `json:"counterpart,omitempty"`
	Days        int            `json:"idle_days"`
}
type GoalBucket struct {
	Files  []GoalFinding `json:"files"`
	Kind   string        `json:"kind"`
	Reason string        `json:"reason"`
	Count  int           `json:"count"`
	Bytes  int64         `json:"bytes"`
}

type GoalObservation struct {
	Code   string `json:"code"`
	Reason string `json:"reason"`
	Count  int    `json:"count"`
	Bytes  int64  `json:"bytes"`
}

type GoalPlan struct {
	Observations    []GoalObservation `json:"observations,omitempty"`
	watching        map[string]string
	Scope           []GoalScopeReason `json:"scope,omitempty"`
	CacheEstimate   int64             `json:"cache_estimate"`
	OverviewLimited bool              `json:"overview_limited"`
	Pending         bool              `json:"pending"`
	retained        map[string]string
	zipMatches      map[string]string
	frames          map[string]*FrameEvidence
	Free            int64         `json:"free_bytes"`
	Expires         time.Time     `json:"expires_at"`
	Choices         []ShareChoice `json:"choices"`
	Overview        []GoalBucket  `json:"overview"`
	OverviewBytes   int64         `json:"overview_bytes"`
	OverviewSavings int64         `json:"overview_savings"`
	Saving          int64         `json:"saving_bytes"`
	Matched         int           `json:"matched"`
	Visited         int           `json:"visited"`
	Compared        int           `json:"compared"`
	Read            int64         `json:"read_bytes"`
	Limited         bool          `json:"limited"`
	Blocked         string        `json:"blocked,omitempty"`
}

type GoalReceipt struct {
	PendingID string        `json:"pending_id,omitempty"`
	Before    int64         `json:"before_bytes"`
	After     *int64        `json:"after_bytes"`
	Target    int64         `json:"target_bytes"`
	Shared    int64         `json:"shared_bytes"`
	Done      []string      `json:"done"`
	Skipped   []ReleaseSkip `json:"skipped"`
	Stopped   int           `json:"stopped"`
	Reason    string        `json:"reason,omitempty"`
	Pending   bool          `json:"pending"`
}

// A mutually exclusive explanation of the original inventory. Do not add
// the size of an unpacked directory to the size of an included file, or
// turn an incomplete inventory, a video or a model into a cleanup ticket.
func (p *GoalPlan) explain(report *DiskReport, private func(DiskItem) int64) {
	p.OverviewBytes, p.OverviewSavings, p.Saving, p.CacheEstimate = 0, 0, 0, 0
	p.OverviewLimited = false
	seen := map[string]bool{}
	byPath := map[string]int{}
	for i, c := range p.Choices {
		p.Choices[i].InOverview = false
		byPath[c.Path] = i
		p.Saving += c.Bytes
	}
	p.Overview = []GoalBucket{}
	if report == nil {
		p.Limited = true
		return
	}
	for _, note := range report.Notes {
		if !strings.Contains(note, "网页缓存") {
			p.OverviewLimited = true
		}
	}
	byKind := map[string]*GoalBucket{}
	cacheRows := map[string]bool{}
	for _, v := range report.Items {
		if assistCache(v) && v.Origin == "" && v.CloneGroup == "" && !cacheRows[v.ID] {
			p.CacheEstimate += v.Bytes
			cacheRows[v.ID] = true
		}
		if v.Origin == "" && (v.Group != "sequence" || v.Frames == nil) {
			continue
		}
		if v.CloneGroup != "" {
			if seen[v.CloneGroup] {
				continue
			}
			seen[v.CloneGroup] = true
		}
		if !v.Exact {
			p.OverviewLimited = true
		}
		tag, why := "保留工作文件", "本次未核实到可共享的完整副本。文件很久没改动也可能仍有用。"
		idx, ok := byPath[v.Path]
		peer := p.retained[v.Path]
		switch {
		case ok && v.Exact && p.Choices[idx].Bytes == v.Bytes && v.FileCount == 0 && v.Frames == nil:
			p.Choices[idx].InOverview = true
			peer = p.Choices[idx].Keep
			p.OverviewSavings += v.Bytes
			tag, why = "可共享的工作副本", "同一项目已逐份比对。保留两个路径，确认后才共享数据。"
		case (p.watching[v.Path] == "origin" || p.watching[v.Path] == "dates") && v.FileCount == 0 && v.Frames == nil:
			tag, why = "保留两份", "共享会改变系统记录的来源或时间，没有计入可省空间。"
		case p.watching[v.Path] != "" && v.FileCount == 0 && v.Frames == nil:
			tag, why = "相同副本，暂时保留", "近期使用或工作依赖仍需核实，没有计入可省空间。"
		case peer != "" && v.FileCount == 0 && v.Frames == nil:
			tag, why = "内容相同，保留原件", "同项目有完整副本。工程、归档和来源不明的页面只列出证据，不做替换。"
		case v.Frames != nil:
			tag, why = "保留逐帧素材", "成片可能经过调色、压缩或剪辑，无法据此还原每一帧。"
		case p.zipMatches[v.Path] != "" && v.Exact && v.FileCount == 0:
			peer = p.zipMatches[v.Path]
			tag, why = "压缩包里有相同内容", "已和同目录 ZIP 中的成员逐字节比对，校验通过。项目仍可能依赖外面的文件，保留两份。"
		case v.isModel() || v.Origin == "下载中":
			tag, why = "保留模型", "模型及其分片可能被其他项目引用，不能按名称或时间删。"
		case v.FileCount > 0 || v.Composition != nil || !v.Exact:
			tag, why = "目录汇总与待核实项", "有目录汇总或读取不完整，不能按整个目录计算可省空间。"
		case v.CloneGroup != "":
			tag, why = "已经共享", "系统确认已共享数据，单独移除一份通常不腾空间。"
		default:
			n := private(v)
			if n == 0 {
				tag, why = "已经共享", "系统确认已共享数据，单独移除一份通常不腾空间。"
			} else if n > 0 && n < v.Bytes {
				tag, why = "部分共享", "仅部分数据独占，保留现状。这里显示的是清单占用。"
			} else if v.Origin == "Codex 交付目录" || v.Origin == "ChatGPT 交付目录" {
				tag, why = "保留交付件", "交付目录只作比对依据，文件保持原样。"
			} else {
				switch strings.ToLower(filepath.Ext(v.Path)) {
				case ".mp4", ".mov", ".webm", ".m4v", ".mkv":
					tag, why = "保留工作视频", "本次未核实到可共享的完整副本。预览、母版和导出文件可能只差一次剪辑。"
				case ".f32le", ".h264", ".264", ".rgba", ".yuv":
					tag, why = "保留分轨与中间帧", "可能用于重新混音、封装或编码。有成片也无法确认能还原原始数据。"
				case ".blend", ".blend1", ".glb", ".mesh", ".npz", ".npy", ".obj":
					tag, why = "保留工程与素材", "工程、几何数据与模拟结果可能是唯一版本，不按修改时间处理。"
				case ".zip", ".tar", ".apk", ".dmg", ".7z":
					tag, why = "保留归档与安装包", "解包目录可能已修改。归档与安装包保留原样，不按解包日期处理。"
				}
			}
		}
		b := byKind[tag]
		if b == nil {
			b = &GoalBucket{Kind: tag, Reason: why}
			byKind[tag] = b
		}
		usage := v.Usage
		// Multiple categories can have one parent. Each represents a
		// disjoint subtotal, not another copy of the whole directory.
		if v.FileCount > 0 && v.Category != "" {
			usage = v.Category + " · " + strconv.Itoa(v.FileCount) + " 份"
			if v.Usage != "" {
				usage += " · " + v.Usage
			}
		}
		b.Files = append(b.Files, GoalFinding{Frames: p.frames[v.Path], Path: v.Path, Bytes: v.Bytes, Counterpart: peer, Days: v.IdleDays, Usage: usage})
		b.Count++
		b.Bytes += v.Bytes
		p.OverviewBytes += v.Bytes
	}
	for _, b := range byKind {
		sort.SliceStable(b.Files, func(i, j int) bool { return b.Files[i].Bytes > b.Files[j].Bytes })
		p.Overview = append(p.Overview, *b)
	}
	sort.Slice(p.Overview, func(i, j int) bool {
		a, b := p.Overview[i], p.Overview[j]
		return largerFirst(a.Bytes, b.Bytes, a.Kind, b.Kind)
	})
}

func PlanGoal(e *Env, budget time.Duration) (*GoalPlan, error) {
	if budget <= 0 || budget > 10*time.Minute {
		return nil, errors.New("深查时间需要在十分钟以内")
	}
	return inspectGoal(e, budget)
}

// target is an absolute free-space floor. There is deliberately no
// "apply everything" or automation variant. Re-probe after each file.
func ShareGoal(ctx context.Context, e *Env, ids []string, target int64, budget time.Duration) (*GoalReceipt, error) {
	if len(ids) == 0 || len(ids) > GoalBatch || target <= 0 || budget <= 0 || budget > 10*time.Minute {
		return nil, errors.New("请选择本轮工作副本并设置可用空间目标，每次至多 768 份")
	}
	return shareGoal(ctx, e, ids, target, budget, freeSpace)
}
