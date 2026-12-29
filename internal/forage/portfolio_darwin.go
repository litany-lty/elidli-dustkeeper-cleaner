package forage

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// Per-file roles are mutually exclusive even if a master is also called
// "preview". Keep evidence of protected inputs in zero-private APFS clones.
var checkShot = regexp.MustCompile(`(?i)^(?:step|stop|cue|p|view|screenshot|check|watch|turn|look|probe|compare|测试|对照|复核)[-_]?[0-9]{1,6}(?:\.[0-9]+)?\.(?:png|jpg|jpeg|webp)$`)
var checkDir = regexp.MustCompile(`(?i)^(?:checks?|previews?|review|proxies|playblasts?|test[-_]?renders?|proofs?|contact[-_]?sheets?|screenshots?|对照|预览|试渲|验收图|小样|复核)(?:[-_]?[0-9]+)?$`)
var trialFile = regexp.MustCompile(`(?i)^(?:preview|review|proxy|roughcut|test[-_]?render|playblast|draft|试片|试渲|低清|预览|小样|粗剪)(?:[-_ ]?(?:v?[0-9]+|review|small|low|test|preview|预览|试片))*\.(?:mp4|mov|webm|m4v|gif|png|jpeg|jpg|webp)$`)
var smallStudy = regexp.MustCompile(`(?i)^(?:test[-_]?render|playblast|render[-_]?test|proxy[-_]?test|preview[-_]?test|smoke[-_]?test|试渲|预演测试|预览测试)(?:[-_.]?[0-9]+)?$`)
var cleanPart = regexp.MustCompile(`(?i)(?:^|/)(?:[^/]*(?:backup|archive|original|source|version|checkpoint|watermark|master|final|clean|release|publish|export|reference|keep|archive|母版|保留|原始|工程|源文件|净版|备份|交付|存档|验收版|成片)[^/]*|raw|src|reference|input|art|artwork|素材|assets|history|models|dist|outputs?)(?:/|$)`)
var standaloneResult = regexp.MustCompile(`(?i)\.(?:mp4|m4v|mov|webm|wav|m4a|jpg|jpeg|webp|png|gif|pdf)$`)

type shotMeta struct {
	pics, poses int
	errors      bool
}
type gallery struct {
	count int
	bytes int64
}
type dishPart struct {
	path    string
	private int64
}
type workSketch struct {
	runs          map[string]shotMeta
	videoFiles    []workVideo
	videoLimit    bool
	verifiedCopy  bool
	verifiedFiles []dishPart
	witnesses     map[string]string
	WorkStudy
	digest                                                    [32]byte
	gallery                                                   map[string]*gallery
	parts                                                     []dishPart
	hasCore, hasMaster, unsafe, notTrial, huge, missingOutput bool
	noSubsets, watch                                          bool
	evidence, evidenceKey                                     string
	protected                                                 map[string]bool
	outputKeys                                                []string
	galleries                                                 map[string]bool
	standaloneCount                                           int
	cleanParts                                                int
}

func dossierKey(s string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(s))) }
func regionKey(p string) string  { return dossierKey("region/v1\x00" + p)[:24] }
func (s *workSketch) note(a *taskDir, path, role string, v volumeEntry) {
	rel := strings.TrimPrefix(path+"/"+v.name, a.bucket.path+"/")
	b := v.private
	// Commutative over independently identified paths. A different entry is
	// never authorised by this hint: the exact tree is remeasured for staging.
	h := sha256.Sum256([]byte(fmt.Sprintf("%s\x00%d/%d/%d/%d/%d/%d", rel, v.inode, v.logical, v.mod, v.change, v.birth, b)))
	for i := 0; i < 32; i += 8 {
		binary.LittleEndian.PutUint64(s.digest[i:], binary.LittleEndian.Uint64(s.digest[i:])+binary.LittleEndian.Uint64(h[i:]))
	}
	if v.flags != 0 || v.mod <= 0 || v.change <= 0 || !v.certain || v.links != 1 || v.logical <= 0 {
		s.unsafe = true
	}
	n := strings.ToLower(v.name)
	ext := filepath.Ext(n)
	if shotRun.MatchString(filepath.Base(path)) && filepath.Dir(path) == a.bucket.path {
		if s.runs == nil {
			s.runs = map[string]shotMeta{}
		}
		if _, exists := s.runs[path]; exists || len(s.runs) < 1024 {
			g := s.runs[path]
			if shotFile.MatchString(n) {
				g.pics++
			}
			if ext == ".json" && shotFile.MatchString(strings.TrimSuffix(n, ".json")+".png") {
				g.poses++
			}
			if n == "errors.json" {
				g.errors = true
			}
			s.runs[path] = g
		}
	}
	if (ext == ".h264" || ext == ".mp4" || ext == ".mov") && v.certain && v.flags == 0 && v.links == 1 && v.logical > 0 && v.logical <= 3<<30 {
		if len(s.videoFiles) < 384 {
			s.videoFiles = append(s.videoFiles, workVideo{filepath.Join(path, v.name), ext, v.logical, v.private, v.mod})
		} else {
			s.videoLimit = true
		}
	}
	// Filename cues are descriptive. They must never make raw inputs, scenes,
	// code, configuration or a mixture of files eligible for a whole transfer.
	media := role == "media" || role == "image" || role == "frames"
	tag := ""
	if media {
		tag = taskMediaRole(rel)
	}
	risky := role == "original" || cleanPart.MatchString(rel)
	trial := media && role != "frames" && !risky && tag != "master" && trialFile.MatchString(n)
	check := media && !risky && tag != "master" && checkShot.MatchString(n)
	if role == "frames" || !trial && !check {
		s.notTrial = true
	}
	switch {
	case tag == "master":
		s.Masters += b
		s.hasMaster = true
	case risky:
		s.Editable += b
		s.hasCore = true
	case check:
		if s.gallery == nil {
			s.gallery = map[string]*gallery{}
		}
		g := s.gallery[path]
		if g == nil && len(s.gallery) < 4096 {
			g = &gallery{}
			s.gallery[path] = g
		}
		if g != nil {
			g.count++
			g.bytes += b
		} else {
			s.Other += b
			s.huge = true
		}
	case media && (trial || tag == "trial"):
		s.Trials += b
	case role == "frames":
		s.Sequences += b
	case role == "media":
		s.Footage += b
	case role == "image":
		s.Stills += b
	case ext == ".h264":
		s.Tracks += b
	case role == "log" || role == "compiled":
		s.Builds += b
	case role == "raw" || role == "source" || role == "model" || role == "document" || role == "scene" || role == "array" || role == "code" || role == "geometry" || role == "binary" || role == "web" || role == "record" || role == "original" || role == "database" || role == "package" || originCreative(n):
		s.Editable += b
		s.hasCore = true
	default:
		s.Other += b
	}
	if trial && b > 0 {
		s.cleanParts++
		if s.cleanParts > 128 {
			s.huge = true
		}
	}
	if trial && b > 0 && s.parts != nil && len(s.parts) < 129 {
		s.parts = append(s.parts, dishPart{path + "/" + v.name, b})
	}
}
func (s *workSketch) finish() {
	s.galleries = map[string]bool{}
	for path, g := range s.gallery {
		if g.count >= 3 {
			s.Checks += g.bytes
			s.galleries[path] = true
			s.Groups++
		} else {
			s.Other += g.bytes
			s.notTrial = true
		}
	}
	s.gallery = nil
}

// Local folder conventions provide an independent, tool-neutral clue.
// An output matching the exact work stem is NEVER a Codex delivery or
// permission to discard work, and does not contribute to confirmed totals.
func (w *taskWalk) localEvidence(a *taskDir) {
	if a.Delivery > 0 || a.Layout != "" && a.Layout != "paired" || a.Open || a.Paused || w.stop() {
		return
	}
	stem := filepath.Base(a.bucket.path)
	if len(stem) < 3 || originPrivate.MatchString(stem) {
		return
	}
	parent := filepath.Join(filepath.Dir(filepath.Dir(a.bucket.path)), "outputs")
	if !w.folder(parent) {
		return
	}
	for _, ext := range []string{".mp4", ".mov", ".png", ".jpg", ".webp", ".pdf", ".wav", ".zip", ".html", ".glb"} {
		p := filepath.Join(parent, stem+ext)
		if !taskName(stem+ext) || protectedBy(w.g.e.userAvoid, p, false) {
			continue
		}
		if st, ok := w.standalone(p); ok && st.Mtim.Sec >= a.Written {
			a.study.OutputEvidence = "同名产出"
			a.study.evidence = p
			a.study.evidenceKey = taskStamp(&st)
			return
		}
	}
}
func (w *taskWalk) assessArea(a *taskDir) {
	if a.Origin == "" {
		a.Origin = taskOriginLabel(a.Folder)
	}
	s := &a.study
	s.finish()
	w.localEvidence(a)
	completed := w.completedScope(a)
	if !completed {
		w.comparePackage(a)
	}
	w.reviewMedia(a)
	age := w.out.ScannedAt - max(a.Written, a.Changed, a.LatestTurn, a.Delivery)
	if a.Delivery > 0 {
		for _, key := range s.outputKeys {
			if pr, ok := w.found[key]; ok {
				if stat, good := w.standalone(w.g.e.rel(pr.rel)); good {
					age = min(age, w.out.ScannedAt-max(stat.Ctim.Sec, stat.Btim.Sec, stat.Mtim.Sec))
				} else {
					s.watch = true
				}
			} else {
				s.watch = true
			}
		}
	}
	busy := s.watch || a.Open || a.Paused || a.Updated || a.Continued || a.Stopped || a.SiblingActive
	held := busy || !w.out.ActivityKnown || w.out.Limited || w.out.Stale || a.Incomplete
	one := a.Results == 1 && a.Delivery > 0 && !s.missingOutput && !s.LinkedOutput && !a.Ambiguous
	simple := one && standaloneResult.MatchString(a.Output) && !a.Web
	transient := smallStudy.MatchString(filepath.Base(a.bucket.path)) && !s.notTrial && !a.Partial && !s.unsafe && !s.huge && a.Exclusive > 0 && a.Files <= 2048 && a.Layout == "" && !a.Cited && !a.Ambiguous
	s.Policy = "edit"
	// Separate the user-facing recommendation from permission to move anything.
	// A bundle may contain both final images and an editable project. An exported
	// project is positive evidence of handoff, not a claim of file equivalence.
	if s.ProjectOutput {
		s.OutputEvidence = "另有工程或归档，仍需核对差异"
	} else if s.standaloneCount > 0 {
		s.OutputEvidence = fmt.Sprintf("核到 %d 份影音或文档成果", s.standaloneCount)
	}
	families := map[string]int{}
	hasRuns := false
	for dir, info := range s.runs {
		if info.errors && info.pics >= 4 && info.poses == info.pics && s.galleries[dir] {
			if m := shotRun.FindStringSubmatch(filepath.Base(dir)); m != nil {
				families[m[1]]++
				hasRuns = hasRuns || families[m[1]] >= 2
			}
		}
	}
	s.CaptureReview = hasRuns && !w.out.Limited && !w.out.Stale && w.out.ActivityKnown && w.idx.Partial != nil && !*w.idx.Partial && !a.Open && !a.Paused && !a.Updated && !a.Ambiguous && !s.noSubsets && !s.watch && w.out.ScannedAt-a.Written >= 7*86400 && w.out.ScannedAt-a.LatestTurn >= 7*86400 && a.Written <= a.Delivery && a.Layout == "" && one && a.Web && strings.HasSuffix(strings.ToLower(a.Output), ".html") && s.Groups >= 2 && s.Checks > 0
	presentation := a.Delivery > 0 && a.ReviewFirst && !a.Ambiguous && !a.Web && !s.LinkedOutput && !s.missingOutput && !s.hasMaster && !s.hasCore && s.standaloneCount == a.Results && a.Results >= 2 && s.Trials > 0 && s.Tracks == 0 && s.Editable < a.Exclusive/20 && w.out.ScannedAt-a.Written >= 7*86400

	fullCopy := s.verifiedCopy && !held && !a.Cited && !s.missingOutput && !s.LinkedOutput && a.ReviewFirst && a.Results == len(s.outputKeys) && a.Layout == ""
	switch {
	case a.Open:
		s.Reason = "有程序或会话正在使用"
	case a.Paused:
		s.Reason = "活动保护期内"
	case a.Continued || a.SiblingActive:
		s.Reason = "交付后仍有写入或同轮工作在继续"
	case a.Stopped || a.Updated:
		s.Reason = "任务中断，或记录更新后尚未复核"
	case a.Cited:
		s.Reason = "工作文件曾直接交付，不能用成片代替"
	case fullCopy:
		s.Policy = "final"
		s.Reason = "验证副本中的普通文件均与交付包或独立成果逐字节一致"
	case s.verifiedCopy && a.Delivery == 0:
		s.Policy = "final"
		s.Reason = "同名归档已覆盖所有工作文件，尚无交付记录，请先核实归档用途"
	case presentation && !held:
		s.Reason = "已核到多份成品，保留工程，先核试制影音"
	case s.hasMaster:
		s.Reason = "含母版、净版或高规格版本"
	case a.Web || s.LinkedOutput:
		s.Reason = "成果可能依赖本地文件或由其他任务共用"
	case s.hasCore:
		s.Reason = "含工程、数据或可编辑素材"
	case held:
		s.Reason = "记录或活动覆盖不足"
	case transient && age >= 14*86400 && simple && directTrial(a.bucket.path, w.g.e.rel("Documents", a.Example)):
		s.Policy = "retire"
		s.Reason = "独立试渲，只有测试画面和一份试片，已静置至少 14 天"
	case s.missingOutput:
		s.Reason = "同轮还有未核实的成果"
	case a.Ambiguous:
		s.Reason = "同轮涉及多个目录或会话，需分开确认"
	case simple && a.ReviewFirst && !a.Partial && !s.unsafe && !s.huge && s.Other == 0 && s.Sequences == 0 && s.Tracks == 0 && !s.notTrial && age >= 3*86400 && a.Exclusive > 0:
		s.Policy = "final"
		s.Reason = "已核到独立成果，工作区只有试片或对照图"
	case a.Delivery == 0:
		s.Reason = "缺少可核对的任务交付"
		if s.OutputEvidence != "" {
			s.Reason = "找到同名产出，尚未证实已交付"
		}
	case a.Partial || s.unsafe:
		s.Reason = "存在跳过或未核实的文件"
	case s.Sequences > 0 || s.Tracks > 0:
		s.Reason = "原帧或编码数据可能仍需重用"
	default:
		s.Reason = "没有证据表明工作素材可全部舍弃"
	}
	if s.CaptureReview {
		s.Reason = "保留工程和网页引用，可另查旧测试截图"
	}
	if s.Anchors > 0 {
		s.Policy = "edit"
		s.Reason = "保留用于恢复编码流的 MP4 和工程"
	}
	if w.localSuggestion(a, age) {
		s.Policy = "final"
		s.Reason = "同名独立产出已落盘，工作区只有试片。请先确认交付"
		if directTrial(a.bucket.path, s.evidence) && age >= 30*86400 {
			s.Policy = "retire"
			s.Reason = "独立试渲已闲置至少 30 天，仅有试片。请先确认没有复用"
		}
	}
	if s.Policy == "final" && !s.notTrial && a.Delivery > 0 {
		s.Reason = "单独交付已落盘，工作区只有试片或对照图"
	}
	switch {
	case a.Delivery == 0:
		s.Guard = "未核实交付，只提供建议"
	case fullCopy:
	case s.CaptureReview && !cleanPart.MatchString(filepath.Base(a.bucket.path)):
	case s.huge || cleanPart.MatchString(filepath.Base(a.bucket.path)):
		s.Guard = "候选过多或名称包含保留标记"
	case a.Layout != "":
		s.Guard = "按目录结构发现，仅核对可见的作品文件"
	case held || a.Cited || s.LinkedOutput || a.Web || a.Ambiguous || s.missingOutput:
		s.Guard = "有关联、活动或未核实内容，先保留"
	case (!simple && !presentation) || !a.ReviewFirst:
		s.Guard = "尚未核到唯一的独立成果"
	case age < 3*86400 && !presentation:
		s.Guard = "近 3 天有变化"
	case s.cleanParts == 0 && (s.notTrial || s.Checks == 0):
		s.Guard = "没有可单独复核的试片"
	}
	if completed {
		s.CaptureReview = false
		s.Guard = "没有新增可处理内容"
		x := w.past[a.bucket.path]
		s.Finished = len(x.Bites)
		s.HandledBytes = x.Bytes
		if x.Dish.VerifiedCopy {
			s.Policy = "final"
			s.Reason = fmt.Sprintf("已清理 %d 份验证副本，交付包和独立成果完好", s.Finished)
		} else {
			s.Policy = "edit"
			s.Reason = fmt.Sprintf("已清理 %d 份旧测试文件，保留工程和引用", s.Finished)
		}
	}
	if s.Guard == "" {
		switch {
		case fullCopy:
			s.Modes = []string{"final"}
		case s.Policy == "retire":
			s.Modes = []string{"retire", "final"}
		case s.Policy == "final":
			s.Modes = []string{"final"}
		case s.CaptureReview || s.cleanParts > 0:
			s.Modes = []string{"edit"}
		default:
			s.Guard = "没有可独立暂存的范围"
			a.Study = &s.WorkStudy
			return
		}
		s.Ref = regionKey(a.Folder) + "." + dossierKey(fmt.Sprintf("profile/v1:%s:%s:%s:%x:%d:%s:%s:%t:%t", a.Folder, a.stamp, a.outputKey, s.digest, w.idx.At, s.Policy, a.Example, a.Partial, a.Incomplete))
	}
	a.Study = &s.WorkStudy
}
func (w *taskWalk) checkSharedOutputs() {
	counts := map[string]int{}
	for _, t := range w.idx.Threads {
		for _, r := range t.Events {
			for _, k := range r.Outputs {
				counts[k]++
			}
		}
	}
	for _, a := range w.areas {
		for _, k := range a.study.outputKeys {
			if counts[k] > 1 {
				a.study.LinkedOutput = true
			}
		}
	}
}
func (w *taskWalk) standalone(p string) (st unix.Stat_t, ok bool) {
	if !plainPath(p, false) || protectedBy(w.g.e.userAvoid, p, false) || unix.Lstat(p, &st) != nil || st.Dev != w.g.dev || st.Uid != uint32(os.Getuid()) || st.Nlink != 1 || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Flags != 0 || st.Size <= 0 || w.reserved[st.Ino] || w.g.pauses[pauseKey(&goalFile{stat: st})] > 0 || w.g.workBusy[pathKey(p)] {
		return st, false
	}
	return st, true
}

// Other tools may have paired work and outputs trees but no conversation
// ledger. Require a complete metadata-only inventory before suggesting an
// outcome. The lack of independent delivery evidence remains a hard veto
// on both preview and store.
func (w *taskWalk) localSuggestion(a *taskDir, age int64) bool {
	s := &a.study
	if a.Delivery != 0 || a.Related || s.watch || s.evidence == "" || !standaloneResult.MatchString(s.evidence) || s.notTrial || s.hasCore || s.hasMaster || s.unsafe || s.huge || s.Sequences > 0 || a.Exclusive <= 0 || a.Files > 256 || age < 14*86400 || a.Access > w.out.ScannedAt-7*86400 ||
		a.Open || a.Updated || a.Paused || a.Stopped || a.Partial || a.Cited || w.out.OriginLimited || w.out.Limited || w.out.Stale || !w.out.ActivityKnown || w.focus != "" || w.stop() {
		return false
	}
	st, ok := w.standalone(s.evidence)
	if !ok || taskStamp(&st) != s.evidenceKey || max(st.Btim.Sec, st.Mtim.Sec, st.Ctim.Sec, st.Atim.Sec) > w.out.ScannedAt-7*86400 {
		return false
	}
	return safeTrialTree(w, a, nil) == nil
}
