package forage

import (
	"fmt"
	"path"
	"regexp"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

// CoachTrial is a local reading aid. Bytes describes the observed material,
// Files counts the containing directory. Neither is a recovery estimate.
// Deliberately omit work refs, modes, output paths and action selectors.
type CoachTrial struct {
	Folder string `json:"folder"`
	Label  string `json:"label"`
	Reason string `json:"reason"`
	Cost   string `json:"cost"`
	Bytes  int64  `json:"bytes"`
	Files  int    `json:"files"`
}

const trialDay = 86400

// Names can corroborate evidence from the inventory, never establish it.
// Keep this independent of both the producer's name and the host filesystem.
var trialCue = regexp.MustCompile(`(?i)(?:^|[^a-z])(?:tests?|smoketest|checks?|reviews?|probes?|playblast|testrender|trials?|scratch|repro|sandbox|previews?|prototypes?|experiments?)(?:[^a-z]|$)|试验|测试|小样|试渲|试片|预览|复核|对照|预演`)
var trialReserved = regexp.MustCompile(`(?i)(?:^|[^a-z])(?:` +
	`systems?|library|applications?|containers?|private|bin|usr|opt|var|etc|volumes|users|caches?|app|pkg|git|xcodeproj|xcworkspace|` +
	`secrets?|keys?|credentials?|passwords?|cookies|auth|oauth|sessions?|chats?|profiles?|messages?|accounts?|tokens?|configs?|cloudstorage|icloud|dropbox|onedrive|antigravity|` +
	`backups?|archives?|sources?|src|assets?|originals?|inputs?|raw|masters?|final|keepers?|keep|release|publish|exports?|outputs?|deliver(?:y|ies|ables?)|references?|checkpoints?|history|models?|dist` +
	`)(?:[^a-z]|$)|保留|原件|原始|原画|原图|原片|源文件|源代码|素材|工程|母版|交付|定稿|终版|成片|发布|备份|存档|恢复点|密钥|账号|凭据|密码|隐私|会话|聊天`)

func trialFolder(folder string) bool {
	if !utf8.ValidString(folder) || len(folder) > 2600 || strings.ContainsAny(folder, "\\:") ||
		strings.IndexFunc(folder, func(r rune) bool { return unicode.IsControl(r) || unicode.Is(unicode.Cf, r) }) >= 0 {
		return false
	}
	parts := strings.Split(strings.TrimPrefix(folder, "~/"), "/")
	if len(parts) < 3 || parts[len(parts)-2] != "work" {
		return false
	}
	for _, p := range parts {
		if p == "" || strings.HasPrefix(p, "~") || strings.TrimSpace(p) != p || !projectDirectory(p) || trialReserved.MatchString(p) {
			return false
		}
	}
	return true
}

func coachTrials(report *TaskReview) []CoachTrial {
	if report == nil || !report.ReadOnly || !report.ActivityKnown || report.Limited || report.OriginLimited || report.Stale ||
		report.ScannedAt <= 0 || report.IndexAt < 0 || report.IndexAt > report.ScannedAt || report.IndexAt > 0 && report.ScannedAt-report.IndexAt > 7*trialDay {
		return nil
	}
	// Count even the rows we cannot present. A protected sibling may share an
	// output or a turn with a superficially quiet row.
	batches := make(map[int]int)
	folders := make(map[string]int)
	outputs := make(map[string]int)
	busy := make(map[string]bool)
	for _, a := range report.Rows {
		key := pathKey(a.Folder)
		folders[key]++
		if a.Batch > 0 {
			batches[a.Batch]++
		}
		if a.Open || a.Paused || a.SiblingActive || a.Continued || a.Updated || a.Stopped || a.State == "busy" {
			busy[path.Dir(key)] = true
		}
		for _, k := range trialOutputKeys(a) {
			outputs[k]++
		}
	}
	type ranked struct {
		CoachTrial
		priority int
	}
	var shortlist []ranked
	for _, a := range report.Rows {
		key := pathKey(a.Folder)
		if folders[key] != 1 || batches[a.Batch] > 1 || busy[path.Dir(key)] || a.Delivery > report.IndexAt {
			continue
		}
		shared := false
		for _, k := range trialOutputKeys(a) {
			shared = shared || outputs[k] > 1
		}
		if shared {
			continue
		}
		if hint, priority := trialHint(a, report.ScannedAt); priority > 0 {
			shortlist = append(shortlist, ranked{hint, priority})
		}
	}
	sort.Slice(shortlist, func(i, j int) bool {
		a, b := shortlist[i], shortlist[j]
		if a.priority != b.priority {
			return a.priority > b.priority
		}
		return largerFirst(a.Bytes, b.Bytes, a.Folder, b.Folder)
	})
	var result []CoachTrial
	seen := make(map[string]bool)
	for _, t := range shortlist {
		// Avoid filling the list with variations of a single unverified run.
		if t.priority == 1 {
			project := path.Dir(pathKey(t.Folder))
			if seen[project] {
				continue
			}
			seen[project] = true
		}
		result = append(result, t.CoachTrial)
		if len(result) == 5 {
			break
		}
	}
	return result
}

func trialOutputKeys(a TaskArea) []string {
	var keys []string
	if a.Example != "" {
		keys = append(keys, pathKey(a.Example))
	}
	if a.Study != nil {
		for _, output := range a.Study.AllExamples {
			if output != "" && (a.Example == "" || pathKey(output) != keys[0]) {
				keys = append(keys, pathKey(output))
			}
		}
	}
	return keys
}

func trialHint(a TaskArea, now int64) (CoachTrial, int) {
	s := a.Study
	if s == nil || a.Open || a.Paused || a.SiblingActive || a.Partial || a.Incomplete || a.Updated || a.Continued ||
		a.Stopped || a.Ambiguous || a.Cited || a.Touched || a.Layout != "" || !trialFolder(a.Folder) ||
		a.Files <= 0 || a.Exclusive <= 0 || a.Masters != 0 || s.Masters != 0 || s.Anchors != 0 || s.Tracks != 0 ||
		s.ProjectOutput || s.LinkedOutput || s.Finished != 0 || s.HandledBytes != 0 || s.Package != nil ||
		min(a.Written, a.Changed, a.Access) <= 0 || min(a.Delivery, a.LatestTurn) < 0 {
		return CoachTrial{}, 0
	}
	days := (now - max(a.Written, a.Changed, a.Access, a.LatestTurn, a.Delivery)) / trialDay
	if days < 7 {
		return CoachTrial{}, 0
	}
	hint := func(label, reason, cost string, size int64) CoachTrial {
		return CoachTrial{Folder: a.Folder, Label: label, Bytes: size, Files: a.Files,
			Reason: fmt.Sprintf("%s，近 %d 天未见活动。", reason, days), Cost: cost}
	}

	// Delivery must be separate from the work tree. With no delivery, require
	// a fully unassociated work area. A stopped or unfinished task never fits.
	delivered := a.Delivery > 0
	if delivered {
		root := path.Dir(path.Dir(a.Folder))
		if !a.Related || !a.ReviewFirst || a.State != "quiet" || a.Batch <= 0 || a.Results != 1 ||
			a.Output == "" || a.Output != path.Base(a.Example) || path.Clean(a.Example) != a.Example ||
			!strings.HasPrefix(a.Example, root+"/outputs/") || max(a.Written, a.Changed, a.Access, a.LatestTurn) > a.Delivery ||
			s.Guard != "" || len(s.AllExamples) > 1 || len(s.AllExamples) == 1 && s.AllExamples[0] != a.Example {
			return CoachTrial{}, 0
		}
	} else if a.State != "unknown" || a.Related || a.Batch != 0 || a.Results != 0 || a.Output != "" || a.Example != "" ||
		a.LatestTurn != 0 || a.ReviewFirst || len(s.AllExamples) > 0 || s.Guard != "未核实交付，只提供建议" {
		return CoachTrial{}, 0
	}

	// The scanner requires repeated, numbered screenshot sets with matching
	// pose records. Even then we cannot count just the superseded screenshots.
	if s.CaptureReview && delivered && a.Web && strings.HasSuffix(strings.ToLower(a.Output), ".html") &&
		s.Policy == "edit" && s.Groups >= 2 && a.Files >= 18 && s.Checks > 0 && s.Checks <= a.Exclusive {
		return hint("旧测试截图", "发现多轮截图和对应的测试记录，另有网页成果",
			"只复核旧截图。保留工程、引用和最后一轮。重跑的画面可能有差异。", s.Checks), 3
	}
	if s.CaptureReview || a.Web || a.Sources != 0 || s.Editable != 0 || s.Footage != 0 || s.Stills != 0 || s.Other != 0 ||
		s.Checks < 0 || s.Trials < 0 || s.Groups < 0 || s.Checks > 0 && (s.Groups == 0 || s.Groups > a.Files/3) {
		return CoachTrial{}, 0
	}
	pure := s.Sequences == 0 && s.Builds == 0 && a.Derived == 0 && s.Trials <= a.Exclusive && s.Checks == a.Exclusive-s.Trials
	if pure && (s.Policy == "retire" || s.Policy == "final") {
		reason := "工作目录里是试片或对照图，另有单独交付的成果"
		if !delivered {
			if s.OutputEvidence != "同名产出" || days < 14 {
				return CoachTrial{}, 0
			}
			reason = "试片旁有同名产出，尚未核实交付"
		}
		if s.Policy == "retire" && days >= 14 {
			return hint("疑似一次性试验", reason, "保留成果。若还要复用这次试验，先确认能否重做。", a.Exclusive), 4
		}
		return hint("旧测试材料", reason, "保留成果。改版时可能还需要这些中间画面。", a.Exclusive), 3
	}

	// Some workspaces have no receipt. In that case the scanner's reason
	// also vetoes protected *zero-allocation* clones absent from byte counts.
	if delivered || s.Policy != "edit" || s.Reason != "缺少可核对的任务交付" || s.OutputEvidence != "" ||
		a.Files < 3 || a.Files > 256 || !trialCue.MatchString(path.Base(a.Folder)) {
		return CoachTrial{}, 0
	}
	switch {
	case pure:
		return hint("疑似试验小样", "目录名提示测试用途，独占空间都来自试片或对照图",
			"未核到独立成果。请先确认这些画面是否还要复用。", a.Exclusive), 1
	case s.Sequences == a.Exclusive && a.Frames == a.Exclusive && a.Files >= 4 &&
		s.Builds == 0 && a.Derived == 0 && s.Checks == 0 && s.Trials == 0:
		return hint("疑似测试帧", "目录名提示测试或复核用途，独占空间都来自序列帧",
			"未核到独立成品。可能是仅存的原帧，请先确认能否重做。", s.Sequences), 1
	case s.Builds == a.Exclusive && a.Derived == a.Exclusive &&
		s.Sequences == 0 && a.Frames == 0 && s.Checks == 0 && s.Trials == 0:
		return hint("疑似测试记录", "测试目录的独占空间都来自编译产物或日志",
			"重跑需要原工程和环境，旧日志里的故障现场可能无法还原。", s.Builds), 1
	}
	return CoachTrial{}, 0
}
