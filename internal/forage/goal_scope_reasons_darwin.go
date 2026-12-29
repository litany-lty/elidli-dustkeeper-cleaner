package forage

import (
	"sort"
	"strings"
)

// Keep exclusions distinct from interruptions. A protected project is
// intentionally outside the scan and does not consume a retry budget.
func (p *GoalPlan) noteScope(code, reason string, count int) {
	for i := range p.Scope {
		if p.Scope[i].Code == code {
			p.Scope[i].Count += count
			return
		}
	}
	p.Scope = append(p.Scope, GoalScopeReason{code, reason, count})
}

func (p *GoalPlan) limit(code, reason string, count int) {
	p.Limited = true
	p.noteScope(code, reason, count)
}

// A deadline or ceiling can be observed repeatedly while unwinding a walk.
// Report a single event, not an invented count of unvisited directories.
func (p *GoalPlan) limitOnce(code, reason string) {
	for _, v := range p.Scope {
		if v.Code == code {
			return
		}
	}
	p.limit(code, reason, 1)
}

// The compact view shows the first reason. Put actual interruptions ahead
// of ordinary exclusions, regardless of directory enumeration order.
func (p *GoalPlan) orderScope() {
	rank := func(code string) int {
		switch code {
		case "time_limit", "visit_limit", "read_limit", "file_limit", "documents_guard":
			return 0
		case "active_work", "protected", "directory_guard", "excluded", "not_local", "file_type", "file_size", "file_guard", "busy":
			return 3
		}
		if strings.HasPrefix(code, "overview_") {
			return 2
		}
		return 1
	}
	sort.SliceStable(p.Scope, func(i, j int) bool {
		a, b := p.Scope[i], p.Scope[j]
		if rank(a.Code) != rank(b.Code) {
			return rank(a.Code) < rank(b.Code)
		}
		if a.Count != b.Count {
			return a.Count > b.Count
		}
		return a.Code < b.Code
	})
}

// Overview and sharing have independent coverage. Only use fixed labels,
// never relay paths or raw errors from a different inventory to the UI.
func (p *GoalPlan) explainScope(r *DiskReport) {
	for _, note := range r.Notes {
		switch {
		case strings.Contains(note, "网页缓存"):
			continue
		case strings.Contains(note, "超时"), strings.Contains(note, "限定时间"):
			p.noteScope("overview_time", "概览的检查时间已到，部分目录只统计了已读到的内容。", 1)
		case strings.Contains(note, "最大的 250"):
			p.noteScope("overview_limit", "概览的大文件清单只显示占用最大的 250 份。", 1)
		case strings.Contains(note, "暂存记录"):
			p.noteScope("overview_changed", "概览期间保护设置、暂存记录或有效期有变化，请重新检查。", 1)
		case strings.Contains(note, "模型引用"):
			p.noteScope("overview_creator", "概览未查完部分创作目录、模型引用或副本。", 1)
		default:
			p.noteScope("overview_access", "概览中有目录未能完整读取。", 1)
		}
	}
	for _, v := range r.Items {
		if !v.Exact && (v.Origin != "" || v.Group == "sequence" && v.Frames != nil) {
			p.noteScope("overview_estimate", "概览中有项目只核实了部分占用。", 1)
		}
	}
}
