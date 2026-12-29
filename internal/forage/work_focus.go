package forage

import (
	"fmt"
	"path"
	"sort"
	"strings"
)

// WorkFocus is a local reading aid, never a selection. Bytes is the private
// allocation of ONE observed subset, not reclaimable space. Days measures
// the directory's last observed activity, not the age of a particular file.
type WorkFocus struct {
	Folder string `json:"folder"`
	Label  string `json:"label"`
	Reason string `json:"reason"`
	Cost   string `json:"cost"`
	Bytes  int64  `json:"bytes"`
	Days   int    `json:"days"`
}

func focusPathKey(p string) string {
	return strings.TrimPrefix(pathKey(p), "~/documents/")
}

func focusStamp(a TaskArea) int64 {
	return max(a.Written, a.Changed, a.Access, a.LatestTurn, a.Delivery)
}

func workFocuses(report *TaskReview) []WorkFocus {
	if report == nil || !report.ReadOnly || !report.ActivityKnown || report.Limited || report.OriginLimited || report.Stale ||
		report.IndexAt <= 0 || report.IndexAt > report.ScannedAt || report.ScannedAt-report.IndexAt > 7*trialDay {
		return nil
	}
	cutoff := report.ScannedAt - 7*trialDay
	folders, outputs := map[string]int{}, map[string]int{}
	busy := map[string]bool{}
	batches := map[int]int{}
	for _, hint := range report.PossibleTrials {
		folders[focusPathKey(hint.Folder)]++
	}
	// Include held rows in collision checks. A different run in the same
	// project may have resumed, or point to the very same handoff.
	for _, a := range report.Rows {
		key := focusPathKey(a.Folder)
		folders[key]++
		if a.Batch > 0 {
			batches[a.Batch]++
		}
		for _, p := range trialOutputKeys(a) {
			outputs[focusPathKey(p)]++
		}
		stamp := focusStamp(a)
		resumed := (a.Continued || a.Stopped || a.State == "continued") && (stamp <= 0 || stamp > cutoff)
		if a.Open || a.Paused || a.SiblingActive || a.Updated || a.State == "busy" || resumed ||
			max(a.Written, a.LatestTurn, a.Delivery) > cutoff {
			busy[path.Dir(key)] = true
		}
	}
	type ranked struct {
		WorkFocus
		matched bool
	}
	var choices []ranked
	for _, a := range report.Rows {
		key := focusPathKey(a.Folder)
		if folders[key] != 1 || busy[path.Dir(key)] || batches[a.Batch] > 1 || focusStamp(a) > cutoff ||
			a.Delivery > report.IndexAt || !focusArea(a) || !focusHandoff(a, outputs) {
			continue
		}
		f := focusSubset(report, a)
		if f.Bytes <= 0 || f.Bytes >= a.Exclusive {
			continue
		}
		f.Folder = a.Folder
		f.Days = int((report.ScannedAt - focusStamp(a)) / trialDay)
		if a.Delivery == 0 {
			f.Reason += "尚未核实交付。"
		} else if a.Study.Package == nil {
			f.Reason += "已核到同轮成果。"
		}
		choices = append(choices, ranked{f, a.Study.Package != nil || a.Study.MediaProof != nil})
	}
	sort.Slice(choices, func(i, j int) bool {
		a, b := choices[i], choices[j]
		if a.matched != b.matched {
			return a.matched
		}
		if a.Bytes != b.Bytes {
			return a.Bytes > b.Bytes
		}
		if a.Days != b.Days {
			return a.Days > b.Days
		}
		return a.Folder < b.Folder
	})
	var result []WorkFocus
	for _, c := range choices[:min(len(choices), 5)] {
		result = append(result, c.WorkFocus)
	}
	return result
}

func focusArea(a TaskArea) bool {
	s := a.Study
	if s == nil || a.Open || a.Paused || a.Updated || a.SiblingActive || a.Cited || a.Stopped || a.Continued ||
		a.Partial || a.Ambiguous || a.Incomplete || a.Web || a.Layout != "" || !trialFolder(a.Folder) ||
		a.Files < 2 || a.Exclusive <= 0 || min(a.Written, a.Changed, a.Access) <= 0 || a.Written > a.Changed ||
		min(a.LatestTurn, a.Delivery) < 0 || s.Policy != "edit" || s.LinkedOutput || s.CaptureReview ||
		s.Finished != 0 || s.HandledBytes != 0 || s.Anchors != 0 || s.Ref != "" || len(s.Modes) != 0 {
		return false
	}

	// TaskArea describes overlapping aspects of the same files. Only
	// WorkStudy is disjoint. Subtraction also rejects corrupt, overflowing
	// totals without constructing an inflated sum.
	left, files := a.Exclusive, a.Files
	for _, n := range []int64{s.Checks, s.Trials, s.Sequences, s.Tracks, s.Masters, s.Editable, s.Builds, s.Other, s.Stills, s.Footage} {
		if n < 0 || n > left {
			return false
		}
		left -= n
		if n > 0 {
			files--
		}
	}
	if left != 0 || files < 0 || s.Groups < 0 || s.Groups > a.Files/3 || s.Checks > 0 && (s.Groups == 0 || s.Groups > (files+1)/3) {
		return false
	}
	left = a.Exclusive
	for _, n := range []int64{a.Frames, a.Media, a.Sources, a.Derived} {
		if n < 0 || n > left {
			return false
		}
		left -= n
	}
	return s.Builds <= a.Derived && s.Sequences <= a.Frames && s.Tracks <= a.Media &&
		a.Trials >= 0 && a.Masters >= 0 && a.Trials <= a.Media-a.Masters
}

// A complete local inventory may be described without claiming delivery.
// Reject inconsistent receipts and all generic or unknown protection holds.
func focusHandoff(a TaskArea, outputs map[string]int) bool {
	s := a.Study
	if a.Delivery == 0 {
		return a.State == "unknown" && !a.Related && !a.ReviewFirst && !a.Touched && a.LatestTurn == 0 &&
			a.Results == 0 && a.Batch == 0 && a.Example == "" && a.Output == "" && len(s.AllExamples) == 0 &&
			!s.ProjectOutput && s.Guard == "未核实交付，只提供建议" && (s.OutputEvidence == "" || s.OutputEvidence == "同名产出")
	}
	switch s.Guard {
	case "没有可单独复核的试片", "尚未核到唯一的独立成果", "没有可独立暂存的范围", "":
	default:
		return false
	}
	state := "quiet"
	if a.Changed > a.Delivery {
		state = "verify"
	} else if a.Access > a.Delivery {
		state = "access"
	}
	if !a.Related || !a.ReviewFirst || a.State != state || a.Touched != (a.Access > a.Delivery) || a.Written > a.Delivery ||
		a.LatestTurn != a.Delivery || a.Batch <= 0 || a.Results < 1 || a.Results > 8 || a.Results != len(s.AllExamples) ||
		a.Output == "" || a.Output != path.Base(a.Example) {
		return false
	}
	root := path.Dir(path.Dir(a.Folder)) + "/outputs/"
	seen := false
	for _, p := range s.AllExamples {
		if !strings.HasPrefix(p, root) || path.Clean(p) != p || strings.Contains(p, "/.") ||
			strings.ContainsAny(p, "\\:\x00\r\n") || outputs[focusPathKey(p)] != 1 {
			return false
		}
		if p == a.Example {
			if seen {
				return false
			}
			seen = true
		}
	}
	return seen
}

// Coverage can overlap every descriptive bucket. Never add evidence types
// together or turn failed checks into weaker name-based recommendations.
func focusSubset(r *TaskReview, a TaskArea) WorkFocus {
	s := a.Study
	var best WorkFocus
	if z := s.Package; z != nil {
		if !r.Packages || z.Skipped || z.Complete || z.Compared != a.Files || z.Matched <= 0 || z.Matched >= a.Files ||
			z.Bytes <= 0 || z.Bytes >= a.Exclusive {
			return WorkFocus{}
		}
		source := "同名压缩包"
		if a.Delivery > 0 {
			archives := 0
			for _, p := range s.AllExamples {
				if strings.EqualFold(path.Ext(p), ".zip") {
					archives++
				}
			}
			if !s.ProjectOutput || archives != 1 {
				return WorkFocus{}
			}
			source = "交付包或同轮独立成果"
		} else if s.OutputEvidence != "同名产出" {
			return WorkFocus{}
		}
		best = WorkFocus{Bytes: z.Bytes, Label: "内容相同的副本",
			Reason: fmt.Sprintf("%d 份工作文件中，有 %d 份与%s中的内容逐字节一致。", a.Files, z.Matched, source),
			Cost:   "先核对工程依赖的路径。保留工程、母版、压缩包和未匹配的文件。"}
	}
	if m := s.MediaProof; m != nil {
		if !r.TracksChecked || m.Limited || m.Total <= 0 || m.Total >= a.Files || m.Full <= 0 || m.Full > m.Total ||
			m.Fragments < 0 || m.Fragments > m.Total-m.Full || m.FullBytes <= 0 || m.FullBytes > s.Tracks ||
			m.FragmentBytes < 0 || m.FragmentBytes > s.Tracks-m.FullBytes || (m.Fragments == 0) != (m.FragmentBytes == 0) {
			return WorkFocus{}
		}
		if m.FullBytes > best.Bytes {
			best = WorkFocus{Bytes: m.FullBytes, Label: "整轨匹配的编码流",
				Reason: fmt.Sprintf("%d 条 H.264 中，有 %d 条与同目录 MP4 的完整视频轨逐单元一致。", m.Total, m.Full),
				Cost:   "分段匹配未计入。保留 MP4 和原工程，视频轨一致也未必能还原原始码流。"}
		}
	}
	if best.Bytes > 0 {
		return best
	}

	if s.Editable == 0 && s.Masters == 0 {
		return WorkFocus{}
	}
	switch max(s.Checks, s.Trials, s.Builds) {
	case 0:
		return WorkFocus{}
	case s.Checks:
		return WorkFocus{Bytes: s.Checks, Label: "成组对照图",
			Reason: fmt.Sprintf("按文件名识别到 %d 组编号对照图，每组至少 3 张。", s.Groups),
			Cost:   "逐组核对用途。保留原工程、母版和验收记录，重跑的画面可能不同。"}
	case s.Trials:
		// A "preview" parent directory can also contain original frames.
		// If the two frame counts diverge, we cannot isolate those here.
		if a.Frames != s.Sequences {
			return WorkFocus{}
		}
		f := WorkFocus{Bytes: s.Trials, Label: "疑似预览材料",
			Reason: "按文件名和媒体类型识别出预览画面，工程和母版另计。",
			Cost:   "先核对工程是否仍引用这些画面。可能是仅存的版本，保留原工程和素材。"}
		switch {
		case a.Media == 0:
			f.Label = "疑似预览图"
			f.Reason = "只计带预览或试制标记的图像，未计工程和序列帧。"
			f.Cost = "检查工程和演示页面的图片引用。保留素材和原图，以免改版时缺图。"
		case a.Trials == a.Media && a.Trials == s.Trials && s.Tracks == 0 && s.Footage == 0 && s.Masters == 0:
			f.Label = "疑似试片"
			f.Reason = "影音文件名带有预览或试片标记，只计预览材料。"
			f.Cost = "先核对剪辑是否还引用这些试片。试片可能是仅存版本，保留原工程和素材。"
		}
		return f
	default:
		return WorkFocus{Bytes: s.Builds, Label: "编译产物或日志",
			Reason: "按文件类型识别出编译中间文件或运行日志，工程和母版另计。",
			Cost:   "先核对能否重建、是否还在排错。保留原工程，旧日志可能无法重现。"}
	}
}
