package forage

import (
	"cmp"
	"errors"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// The agent receives aggregates only. Never embed a DiskItem, source text,
// query, note, path, ticket or system error in these public values.
type AssistReport struct {
	ReadOnly      bool   `json:"read_only"`
	Scope         string `json:"scope"`
	Matched       int    `json:"matched"`
	Bytes         int64  `json:"bytes"`
	SharedRepeats int    `json:"shared_repeats"`
	Limited       bool   `json:"limited"`
	Skipped       int    `json:"skipped"` // inventory warnings, not a count of inaccessible files
	Incomplete    int    `json:"incomplete"`
	WebSkipped    struct {
		BusyApps   int `json:"busy_apps"`
		Recent     int `json:"recent"`
		Unverified int `json:"unverified"`
		Observed   int `json:"observed_groups"`
	} `json:"web_skipped"`
	Groups   []AssistGroup `json:"groups"`
	NextStep string        `json:"next_step"`
}

type AssistGroup struct {
	Category string `json:"category"`
	Dish     string `json:"dish"`
	Activity string `json:"activity"`
	Decision string `json:"decision"`
	Count    int    `json:"count"`
	Bytes    int64  `json:"bytes"`
	Exact    bool   `json:"exact"`
}

func AssistScopes() []string {
	return []string{"all", "cache", "large", "cold", "projects", "frames", "review", "models", "duplicates", "creative", "videos", "renderCaches", "savings", "legacy"}
}

var ErrAssistInput = errors.New("只支持一个 --json 和可选的 --query 关键词、--scope 范围、--budget 时长（两分钟内）。不接受路径或操作参数。")
var errAssistUnavailable = errors.New("只读盘点未完成。请在本机「智能扫描」核对权限和设置后重试。")

// Assist never accepts a path or a custom data directory. Each request reads
// the current protection settings and inventory, even in a long-lived session.
func Assist(scope, query string, budget time.Duration) (*AssistReport, error) {
	terms, ok := assistTerms(query)
	if !ok || !slices.Contains(AssistScopes(), scope) || budget <= 0 || budget > 2*time.Minute {
		return nil, ErrAssistInput
	}
	env, err := NewEnv("")
	if err != nil {
		return nil, errAssistUnavailable
	}
	if scope == "legacy" {
		if query != "" {
			return nil, ErrAssistInput
		}
		p, err := ReviewLegacyDev(env, budget)
		if err != nil {
			return nil, errAssistUnavailable
		}
		return assistLegacy(p), nil
	}
	if scope == "savings" {
		if query != "" {
			return nil, ErrAssistInput
		}
		p, err := PlanGoal(env, budget)
		if err != nil {
			return nil, errAssistUnavailable
		}
		return assistSavings(p), nil
	}
	r, err := CreatorOverview(env, budget, "", scope == "duplicates")
	if err != nil {
		return nil, errAssistUnavailable
	}
	return assistSummary(r, env.Home, scope, terms), nil
}

// Only closed-vocabulary aggregates cross the agent boundary. In
// particular a selector, access error, work label or file path never does.
func assistSavings(p *GoalPlan) *AssistReport {
	r := &AssistReport{ReadOnly: true, Scope: "savings", Groups: []AssistGroup{}, Limited: p.Limited || p.Blocked != "" || p.OverviewLimited,
		NextStep: "估计的是可避免的重复占用，不是已释放空间。请用户在鲸鱼娘的目标模式中逐项核对，确认后才会共享工作副本。"}
	if p.Blocked != "" || p.Pending {
		r.Skipped = 1
		r.Limited = true
		r.NextStep = "需要本人在本机确认检查范围或处理上次中断，未改动文件。"
		return r
	}
	for _, item := range []struct{ kind, dish string }{{"离线预览", "三层三明治"}, {"影音副本", "焦糖爆米花"}, {"图像副本", "草莓蛋糕"}, {goalArray, "三文鱼握寿司"}, {"三维工作副本", "三文鱼握寿司"}, {"光照工作副本", "草莓蛋糕"}, {"离线包副本", "三层三明治"}, {"内嵌网页副本", "三层三明治"}} {
		group := AssistGroup{Category: item.kind, Dish: item.dish, Activity: "unknown", Decision: "review", Exact: false}
		for _, c := range p.Choices {
			if c.Kind == item.kind && c.Bytes > 0 {
				group.Count++
				group.Bytes += c.Bytes
			}
		}
		if group.Count > 0 {
			r.Groups = append(r.Groups, group)
			r.Bytes += group.Bytes
			r.Matched += group.Count
		}
	}
	return r
}

func assistFold(s string) string {
	return strings.ToLower(norm.NFKC.String(s))
}

// Plain keywords only, matched literally with AND. Normalization precedes
// validation so full-width separators and flag-shaped tokens are rejected.
func assistTerms(s string) ([]string, bool) {
	if s == "" {
		return nil, true
	}
	if len(s) > 384 || !utf8.ValidString(s) || utf8.RuneCountInString(s) > 96 {
		return nil, false
	}
	s = assistFold(s)
	for _, r := range s {
		if !unicode.IsLetter(r) && !unicode.IsDigit(r) && !unicode.IsMark(r) && !strings.ContainsRune(" ._-+#()", r) {
			return nil, false
		}
	}
	terms := strings.Fields(s)
	if len(terms) == 0 || len(terms) > 8 {
		return nil, false
	}
	for _, word := range terms {
		if strings.HasPrefix(word, "-") || strings.Contains(word, "..") || strings.Trim(word, "._+#()") == "" {
			return nil, false
		}
	}
	return terms, true
}

func assistMatches(v DiskItem, home string, group AssistGroup, terms []string) bool {
	if len(terms) == 0 {
		return true
	}
	// Search the local relative location, never the account name, original
	// invocation or any of the executable selectors embedded in the report.
	location := filepath.Base(v.Path)
	if rel, err := filepath.Rel(home, v.Path); err == nil && filepath.IsLocal(rel) {
		location = rel
	}
	fields := []string{v.Title, location, v.Origin, v.Category, v.Usage, v.Reason, group.Category, group.Dish}
	if v.Composition != nil {
		fields = append(fields, v.Composition.Main)
	}
	if group.Activity == "quiet" || group.Activity == "cold" {
		fields = append(fields, "闲置")
	}
	if group.Activity == "unknown" {
		fields = append(fields, "未知")
	}
	for i, s := range fields {
		fields[i] = assistFold(s)
	}
	for _, term := range terms {
		if !slices.ContainsFunc(fields, func(s string) bool { return strings.Contains(s, term) }) {
			return false
		}
	}
	return true
}

// Mirror the inventory filters. Exclude the stomach and the separate recent
// work totals, which would double-count rows. No executable ID survives here.
func assistCache(v DiskItem) bool {
	if !v.Exact || !v.Actionable || v.Bytes <= 0 || v.ID == "" || strings.Contains(v.ID, ",") {
		return false
	}
	return v.Group == "cache" && !v.ReviewOnly && v.StageID == "h."+v.ID ||
		v.Group == "web_cache" && v.StageID == "" && strings.HasPrefix(v.ID, "w.") && len(v.ID) > 2
}

func assistIncludes(scope string, v DiskItem) bool {
	if v.Group == "stomach" {
		return false
	}
	frames := v.Group == "proof" || v.Group == "render" || v.Group == "render_cache"
	sequence := v.Group == "sequence" && v.Frames != nil
	switch scope {
	case "all":
		return true
	case "cache":
		return assistCache(v)
	case "large":
		return v.Category != ""
	case "cold":
		return v.Activity == "cold" || v.Activity == "quiet"
	case "models":
		return v.isModel()
	case "duplicates":
		return v.isModel() && v.Duplicate != 0
	case "creative":
		return v.Origin != "" || sequence
	case "videos":
		return v.Category == "视频"
	case "renderCaches":
		return v.Group == "render_cache" || v.Group == "cache" && (strings.Contains(v.Title, "Cycles") || strings.Contains(v.Title, "渲染"))
	case "projects":
		return sequence
	case "frames":
		return frames
	case "review":
		return v.Category == "" && !frames && !sequence && !assistCache(v)
	}
	return false
}

func assistGroup(v DiskItem) AssistGroup {
	category, dish := assistLabels(v)
	g := AssistGroup{Category: category, Dish: dish, Activity: "unreported", Decision: "keep", Exact: true}
	switch v.Activity {
	case "recent", "quiet", "cold", "unknown":
		g.Activity = v.Activity
	default:
		if v.Activity != "" || v.Category != "" {
			g.Activity = "unknown"
		} else if v.Composition != nil && v.Composition.Recent > 0 {
			g.Activity = "recent"
		}
	}
	// "review" invites a human to look at the item, never to act on a
	// selection by this client. Foods are decoration, not evidence.
	if !v.Exact || v.Bytes <= 0 || v.CloneGroup != "" || g.Activity == "recent" || g.Activity == "unknown" {
		return g
	}
	if assistCache(v) {
		g.Decision = "review"
	} else if !v.ReviewOnly && v.Group == "review" && strings.HasPrefix(v.StageID, "f.") &&
		(g.Activity == "cold" || g.Activity == "quiet") && v.Category == category {
		switch category {
		case "其他大文件", "类型待确认", "未完成下载", "二进制数据":
		default:
			g.Decision = "review"
		}
	}
	return g
}

func assistSummary(r *DiskReport, home, scope string, terms []string) *AssistReport {
	out := &AssistReport{ReadOnly: true, Scope: scope, Groups: []AssistGroup{}, Skipped: len(r.Notes), Limited: len(r.Notes) > 0}
	if w := r.Web; w != nil {
		out.WebSkipped.BusyApps = w.Busy
		out.WebSkipped.Recent = w.Recent
		out.WebSkipped.Unverified = w.Unverified
		out.WebSkipped.Observed = len(w.Observed)
		out.Limited = out.Limited || w.Limited || w.Unverified > 0
	}
	// Clones count once per visible group and once across the report.
	type groupClone struct {
		index int
		clone string
	}
	index := map[AssistGroup]int{}
	seen := map[string]bool{}
	byGroup := map[groupClone]bool{}
	for _, v := range r.Items {
		if !assistIncludes(scope, v) {
			continue
		}
		g := assistGroup(v)
		if !assistMatches(v, home, g, terms) {
			continue
		}
		i, ok := index[g]
		if !ok {
			i = len(out.Groups)
			index[g] = i
			out.Groups = append(out.Groups, g)
		}
		row := &out.Groups[i]
		row.Count++
		out.Matched++
		if !v.Exact {
			row.Exact = false
			out.Incomplete++
			out.Limited = true
		}
		if v.CloneGroup == "" || !seen[v.CloneGroup] {
			out.Bytes += v.Bytes
		} else {
			out.SharedRepeats++
		}
		key := groupClone{i, v.CloneGroup}
		if v.CloneGroup == "" || !byGroup[key] {
			row.Bytes += v.Bytes
		}
		if v.CloneGroup != "" {
			seen[v.CloneGroup], byGroup[key] = true, true
		}
	}
	slices.SortFunc(out.Groups, func(a, b AssistGroup) int {
		return cmp.Or(cmp.Compare(b.Bytes, a.Bytes), cmp.Compare(a.Category, b.Category), cmp.Compare(a.Dish, b.Dish), cmp.Compare(a.Activity, b.Activity), cmp.Compare(a.Decision, b.Decision))
	})
	view := map[string]string{"all": "全部", "cache": "可清缓存", "large": "大文件", "frames": "渲染帧", "cold": "闲置文件", "projects": "工程", "review": "其他文件", "models": "AI 模型", "duplicates": "重复模型", "creative": "创作工作区", "videos": "视频", "renderCaches": "渲染缓存"}[scope]
	out.NextStep = "请用户在鲸鱼娘里输入「整理 " + view + "」查看本机清单，可在后面追加关键词。核对后由用户选择、确认。占用不代表可释放空间。"
	if out.Matched == 0 {
		out.NextStep = "本次盘点范围内没有匹配项。可更换关键词或在本机「智能扫描」查看范围。"
	}
	if out.Limited {
		out.NextStep = "部分项目未能核对，先保留。" + out.NextStep
	}
	if out.SharedRepeats > 0 {
		out.NextStep += "已识别的共享数据在总计中只算一次，各组可能重叠。"
	}
	return out
}

func assistLegacy(p *LegacyDevReport) *AssistReport {
	r := &AssistReport{ReadOnly: true, Scope: "legacy", Groups: []AssistGroup{}, Limited: p.Partial, Skipped: p.Skipped, NextStep: "在本机资源体检里复核运行包和插件。仅列占用，不代表可清理量。"}
	for _, typ := range []struct{ kind, dish string }{{"runtime_jar", "千层卷"}, {"ide_plugin", "夹心饼"}} {
		g := AssistGroup{Category: typ.kind, Dish: typ.dish, Decision: "review", Activity: "cold"}
		for _, i := range p.Items {
			if i.Kind == typ.kind && i.Bytes > 0 {
				g.Count++
				g.Bytes += i.Bytes
			}
		}
		if g.Count > 0 {
			r.Matched += g.Count
			r.Bytes += g.Bytes
			r.Groups = append(r.Groups, g)
		}
	}
	return r
}
