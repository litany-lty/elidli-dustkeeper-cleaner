package forage

import (
	"path/filepath"
	"sort"
	"time"

	"dustkeeper/internal/assess"
)

// The same probe serves the manual review, update observation and the
// final GPU check. Only the manual query runs the cross-entry analysis.
type reviewPass struct {
	*Env
	deadline time.Time
	opens    assess.OpenObservation
	exports  exportIndex
}

func (e *Env) reviewOne(v Entry, obs assess.OpenObservation, idx exportIndex, deadline time.Time) StoredAdvice {
	pass := reviewPass{e, deadline, obs, idx}
	return pass.observe(v)
}

func (e *Env) reviewable(id string, b Bite) bool {
	return !b.Gone && b.PendingTo == "" && b.RestoredTo == "" &&
		!e.excludedStored(b.Stored) && !e.isProtected(b.Orig) && e.validBite(id, b)
}

func (p *reviewPass) observe(v Entry) StoredAdvice {
	r := StoredAdvice{EntryID: v.ID, Kind: "keep", Bytes: v.Bytes, Reason: "缺少足够证据，建议保留。"}
	if time.Now().After(p.deadline) {
		r.Reason = "本轮时间不足，未完成核对。"
		return r
	}
	if v.Pending != "" || !v.DigestPaused || v.SnackMarker != "" || v.Bytes <= 0 {
		r.Reason = "有未完成操作或已有暂存计划，本次不纳入。"
		return r
	}
	b, media := mediaBite(v)
	single := len(v.Bites) == 1
	if single {
		b = v.Bites[0]
	}
	gpu := single && v.Kind == "fed" && filepath.Base(filepath.Dir(b.Orig)) == "org.blenderfoundation.blender" && p.blenderCachePath(b.Orig)
	installer := single && (v.Kind == "fed" || v.Kind == KindInstaller) && installerVersion.MatchString(filepath.Base(b.Orig))
	cache := single && (v.Kind == KindCache || v.Kind == kindDiskCache || v.Kind == KindDeps || v.Kind == KindInstaller)
	if !gpu && !installer && !media && !cache && v.Kind != KindDuplicate {
		// Opaque groups are eligible for metadata only. Never promote
		// one of their children to a reference for the whole group.
		r.inspected = single && p.reviewable(v.ID, b) && !p.reviewBusy(b, p.opens) && b.Bytes == v.Bytes
		switch v.Kind {
		case "ai_report", "old_version":
			r.Reason = "可能含独立报告、代码或旧版资料，缺少完整保留件。"
		case "dated_dir", "temp_dir":
			r.Reason = "目录可能含成果或原始资料，不能按名称或日期判断。"
		}
		return r
	}

	seen := map[string]bool{}
	var sum int64
	for _, item := range v.Bites {
		if item.Gone {
			continue
		}
		if seen[item.Stored] || !p.reviewable(v.ID, item) {
			r.Reason = "路径受保护或暂存状态不完整，已保留。"
			r.Changed = true
			return r
		}
		if p.reviewBusy(item, p.opens) {
			r.Reason = "有进程占用或无法确认占用状态，已保留。"
			return r
		}
		seen[item.Stored] = true
		sum += item.Bytes
	}
	if sum != v.Bytes {
		r.Reason = "暂存账本占用不一致，已保留。"
		r.Changed = true
		return r
	}

	r.inspected = true
	issue := v.Note != "" && b.Print.Tree != ""
	switch {
	case cache && !installer && !media && !gpu:
		p.inspectLayout(v, b, &r)
		if issue {
			r.Reason += " 该组曾有状态异常，继续保留。"
			r.Changed = true
			r.Details = nil
		}
	case issue:
		r.Reason = "记录含有待解决的问题，需先单独核对。"
		r.Changed = true
	case gpu || installer:
		check := p.inspectStored(v, "")
		switch {
		case check.Changed || check.unsafeState || check.legacy:
			r.Reason = check.Message
			r.Changed = check.Changed
			if gpu && check.Changed && filepath.Base(b.Orig) == "com.apple.metal" {
				if why := explainMetalChange(v, b, p.deadline); why != "" {
					r.Reason = why
					if detail, parts := metalDetail(v, b, p.deadline); detail != "" {
						r.Reason = detail
						r.Details = parts
					}
				}
			}
		case gpu:
			r.Reason = "未能确认缓存格式、重建情况或闲置时间，请保留。"
			if p.rebuiltGPU(b, p.deadline) {
				r.Kind = "rebuilt_cache"
				r.Reason = "旧缓存指纹一致，原位置已重新生成同类 GPU 编译缓存，未发现旧目录被占用。"
				r.Reference = b.Orig
			}
		default:
			r.Reason = "没有确认安装包格式和本机已装版本相符，建议保留。"
			if app, why := p.installedProduct(b, p.deadline); app != "" {
				r.Kind = "installed_version"
				r.Reference = app
				r.Reason = why
			}
		}
	default:
		p.compareCopies(v, &r)
	}
	return r
}

func (p *reviewPass) compareCopies(v Entry, r *StoredAdvice) {
	r.Reason = "在本次可见范围内没有找到合适的保留件，请保留。"
	if p.exports.unavailable || p.exports.limited {
		r.Reason = "本次视频检索不完整，没有确认保留件。请保留，稍后重新复核。"
	}
	for _, path := range p.copiesFor(v, p.exports) {
		if time.Now().After(p.deadline) {
			r.Reason = "未能完成内容核对。"
			return
		}
		chosen := path
		if path == v.KeepPath {
			chosen = ""
		}
		match := p.inspectStored(v, chosen)
		r.Reason = match.Message
		r.Changed = match.Changed
		if !match.Matched || match.Changed || match.unsafeState {
			continue
		}
		r.Kind = "verified_copy"
		r.Reference = path
		r.copyProof = match.copyProof
		r.Reason = "完整内容与独立保留件一致。仍需考虑路径依赖和共享磁盘块。"
		if match.legacy {
			r.Reason = "找到了与当前暂存内容一致的保留件。旧记录缺少原始指纹，仍需手动确认。"
		}
		return
	}
}

// Join a local observation to its presentation. Keep the full tree in the
// proof even though the other judgments use just the keeper's root identity.
func (p *reviewPass) assess(v Entry, history archiveHistory) StoredAdvice {
	r := p.observe(v)
	r.Title = v.Title
	for _, b := range v.Bites {
		if b.Gone || filepath.Dir(b.Stored) != filepath.Join(p.stomachDir(), v.ID) || !plainPath(b.Stored, false) {
			continue
		}
		r.Path = b.Stored
		if v.Kind == "fed" && filepath.Base(filepath.Dir(b.Orig)) == "org.blenderfoundation.blender" && p.blenderCachePath(b.Orig) {
			for _, cache := range blenderCaches {
				if filepath.Base(b.Orig) == cache.name {
					r.Title = cache.title
				}
			}
		}
		break
	}
	if r.copyProof != nil {
		r.checked = r.copyProof.keeper
		r.checked.Tree = ""
	} else if r.Kind != "keep" {
		r.checked, _ = fingerprint(r.Reference)
	}
	r.Judgment = p.judge(v, &r)
	if r.inspected && r.Kind == "keep" && len(r.Details) > 0 {
		if proof := p.proveArchive(v, p.opens, p.deadline); proof != nil {
			r.Archive = history.describe(proof, p.Now())
		}
	}
	return r
}

// Cross-entry evidence requires the complete cohort. Check the ledger
// bounds before using any subset and recheck both endpoints at publication.
func (p *reviewPass) conclude(out *SpaceReview, entries []Entry) {
	if len(out.Stored) != len(entries) {
		return
	}
	p.inspectionProgress("evidence", 0, len(entries))
	for i, v := range entries {
		r := &out.Stored[i]
		if r.EntryID != v.ID {
			continue
		}
		r.Verdict = p.storedVerdict(r, v, out, p.deadline)
		if r.Verdict.EvidenceBytes < 0 || r.Verdict.EvidenceBytes > r.Bytes {
			r.Verdict = verdict("check", "占用有变化", "证据与暂存账本不符，保留整组。", 0)
		}
	}
	p.peerEvidence(out, entries, p.deadline)
	p.inspectionProgress("depth", 0, len(entries))
	for i, v := range entries {
		r := &out.Stored[i]
		r.Depth = p.refine(v, r)
	}
	p.reviewBuildPairs(out, entries, minDeadline(p.deadline, 5*time.Second))
	sort.SliceStable(out.Temporary, func(i, j int) bool { return out.Temporary[i].Bytes > out.Temporary[j].Bytes })
	for i := range out.Stored {
		r := &out.Stored[i]
		if d := r.Depth; d != nil && (d.Bytes < 0 || d.Bytes > r.Bytes) {
			r.Depth = depth("hold", "证据与整组大小不一致，请保留。", 0)
		}
		if r.Kind == "keep" {
			continue
		}
		valid := r.Reference != "" && r.Reference == r.checked.Path
		if r.Kind == "verified_copy" {
			valid = valid && r.copyProof.current(p.deadline)
		} else {
			valid = valid && unchangedLocal(r.checked) && locallyAvailable(r.Reference)
		}
		r.copyProof = nil
		if valid {
			out.PriorityBytes += r.Bytes
			continue
		}
		r.Kind = "keep"
		r.Changed = true
		r.Judgment = nil
		r.Reference = ""
		r.checked = Fingerprint{}
		r.Reason = "复核期间文件或位置有变化，或未能完成最终核对，请保留。"
		r.Verdict = verdict("check", "需重新核对", r.Reason, 0)
		r.Depth = depth("hold", r.Reason, 0)
	}
}
