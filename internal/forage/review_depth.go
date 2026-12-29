package forage

import (
	"dustkeeper/internal/assess"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Depth is a second opinion about unresolved groups. Bytes is a subset
// matched by content or format; it is never added to space or release IDs.
type Depth struct {
	Kind  string `json:"kind"`
	Note  string `json:"note"`
	Bytes int64  `json:"bytes"`
}

func depth(kind, note string, n int64) *Depth { return &Depth{kind, note, n} }

// A second opinion may refine only the bytes covered by this observation.
func (p *reviewPass) refine(v Entry, r *StoredAdvice) *Depth {
	a := r.Verdict
	if a == nil || r.EntryID != v.ID || v.State != StateInStomach || v.Pending != "" || !v.DigestPaused || len(v.Bites) == 0 || v.Bytes <= 0 {
		return nil
	}
	switch a.Kind {
	case "keep", "check", "peer", "matched_parts", "equivalent", "protected", "rebuild":
	default:
		return nil
	}
	hold := depth("hold", a.Note, 0)
	if time.Now().After(p.deadline) {
		return hold
	}
	if v.Kind == "ai_report" || v.Kind == "old_version" {
		if history := p.historyFiles(v, p.opens, p.deadline); history != nil {
			return history
		}
		return hold
	}
	if !r.inspected || r.Changed {
		return hold
	}
	switch a.Kind {
	case "rebuild":
		if a.EvidenceBytes > 0 {
			return depth("renewed", "已验证其中 "+displaySize(a.EvidenceBytes)+" 可再生。"+a.Note, a.EvidenceBytes)
		}
	case "protected":
		return depth("protected", a.Note, a.EvidenceBytes)
	case "peer":
		return depth("internal", a.Note, a.EvidenceBytes)
	case "matched_parts":
		return depth("partial", a.Note, a.EvidenceBytes)
	case "equivalent":
		if d := p.ordinaryCopies(v, r, p.deadline); d != nil {
			return d
		}
		return depth("purpose", a.Note, a.EvidenceBytes)
	case "keep":
		b := v.Bites[0]
		if len(v.Bites) != 1 || r.Path != b.Stored || !p.reviewable(v.ID, b) {
			return hold
		}
		switch v.Kind {
		case KindInstaller:
			if d := p.offlineInstaller(b, minDeadline(p.deadline, 3*time.Second)); d != nil {
				return d
			}
		case KindDeps, "dated_dir":
			return depth("project", a.Note, 0)
		default:
			if _, ok := mediaBite(v); ok && r.Reference == "" {
				return depth("personal", "本机索引与常用位置没有确认独立的完整视频副本。未被索引或存放在其他位置时可能漏检，优先保留此份。", 0)
			}
		}
	}
	return hold
}

// Legacy records lack an original snapshot. Only establish present-day
// redundancy, and keep the distinction visible even after full comparison.
func (e *Env) ordinaryCopies(v Entry, row *StoredAdvice, deadline time.Time) *Depth {
	j := row.Judgment
	if v.Kind != KindDuplicate || row.Kind != "verified_copy" || j == nil || j.SharedBytes != 0 || len(v.Bites) > 32 || row.Reference == "" {
		return nil
	}
	dir := row.checked.IsDir
	if (!dir && (j.Kind != "copy_legacy" || !videoExport(row.Reference) || j.Days < 7)) || (dir && (j.Kind != "copy_linked" || v.Note != "" || v.KeepPath != row.Reference)) {
		return nil
	}
	ref := row.Reference
	parent := filepath.Dir(ref)
	if parent != e.rel("Downloads") && parent != e.rel("Desktop") || e.inCheckout(ref) || e.isProtected(ref) || !unchangedLocal(row.checked) || !locallyAvailable(ref) {
		return nil
	}
	key, _ := dupKey(filepath.Base(ref), dir)
	latest := maxCompilerTime(v.EatenAt, row.checked)
	var seen []Fingerprint
	files := 0
	if dir {
		got := measure(ref, deadline, nil)
		if !got.Complete || got.Links || got.HasUserState || got.Unsafe != "" || len(got.Repos) > 0 || got.Files < 1 || got.Files > 512 {
			return nil
		}
		files = got.Files
	}
	for _, b := range v.Bites {
		if time.Now().After(deadline) || b.Gone || filepath.Dir(b.Orig) != parent || e.isProtected(b.Orig) || e.excludedStored(b.Stored) || !plainPath(b.Orig, true) || !plainPath(b.Stored, false) {
			return nil
		}
		k, _ := dupKey(filepath.Base(b.Orig), dir)
		if k != key || filepath.Base(ref) == filepath.Base(b.Orig) {
			return nil
		}
		if _, err := os.Lstat(b.Orig); !os.IsNotExist(err) {
			return nil
		}
		fp, err := fingerprint(b.Stored)
		if err != nil || fp.sameObject(row.checked) || fp.IsDir != dir {
			return nil
		}
		if hide, demote := e.choices.decision(b.Print, TierSnack); hide || demote {
			return nil
		}
		if dir {
			m := measure(b.Stored, deadline, nil)
			want := b.Print
			want.Device = m.Print.Device
			if !m.Complete || m.Links || m.HasUserState || m.Unsafe != "" || len(m.Repos) > 0 || m.Files != files || !want.matches(m.Print) {
				return nil
			}
		} else if _, ok := sameLocalFile(b.Stored, ref, deadline); !ok {
			return nil
		}
		latest = maxCompilerTime(latest, fp)
		seen = append(seen, fp)
	}
	if daysSince(e.Now(), latest) < 7 || !unchangedLocal(row.checked) || time.Now().After(deadline) {
		return nil
	}
	for _, fp := range seen {
		if !unchangedLocal(fp) {
			return nil
		}
	}
	if dir {
		return depth("duplicate", fmt.Sprintf("同一下载位置有 %d 份带副本编号的完整目录，每份 %d 个文件均与独立保留目录一致。原路径未被复用，未见链接或版本库。可优先复核副本，保留原目录和路径记录。", len(seen), files), v.Bytes)
	}
	return depth("duplicate", fmt.Sprintf("%d 份带副本编号的视频已再次逐字节比对，同一目录的独立原件仍在，旧路径未被复用。内容冗余明确，旧账本缺少完整指纹，保留历史记录。", len(seen)), v.Bytes)
}

// For reports and personal scripts use metadata only. Distinct file sizes
// disprove equality without opening personal content.
func (e *Env) historyFiles(v Entry, obs assess.OpenObservation, deadline time.Time) *Depth {
	if v.Note != "" || len(v.Bites) > 128 || v.SnackMarker != "" {
		return nil
	}
	sizes := map[int64]bool{}
	originals := 0
	var allocated int64
	var files []Fingerprint
	for _, b := range v.Bites {
		if time.Now().After(deadline) || !e.reviewable(v.ID, b) || e.reviewBusy(b, obs) || !plainPath(b.Orig, true) || !locallyAvailable(b.Stored) {
			return nil
		}
		m := measure(b.Stored, deadline, nil)
		want := b.Print
		want.Device = m.Print.Device
		if !m.Complete || m.Links || m.Print.IsDir || m.Bytes != b.Bytes || m.Unsafe != "" || want.Path != b.Orig || !m.Print.matches(want) {
			return nil
		}
		if _, err := os.Lstat(b.Orig); err == nil {
			originals++
		} else if !os.IsNotExist(err) {
			return nil
		}
		sizes[m.Print.Size] = true
		allocated += m.Bytes
		files = append(files, m.Print)
	}
	if allocated != v.Bytes {
		return nil
	}
	for _, fp := range files {
		fp.Tree = ""
		if !unchangedLocal(fp) {
			return nil
		}
	}
	text := fmt.Sprintf("已核对 %d 个文件的暂存指纹，原路径有 %d 个文件重新出现。", len(files), originals)
	if len(sizes) == len(files) && len(files) > 1 {
		text += "每个文件长度都不同，组内没有完全相同的副本。"
	}
	return depth("personal", text+"未读取正文。无法确认外部备份，保留。", 0)
}

func simpleAppLabel(s string) string { return strings.TrimSuffix(s, ".app") }
