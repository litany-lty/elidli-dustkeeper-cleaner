package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Verdict is explanatory only. EvidenceBytes is the part independently
// compared, never reclaimable space. It cannot be used as a cleanup ID.
type StoredVerdict struct {
	Kind          string `json:"kind"`
	Label         string `json:"label"`
	Note          string `json:"note"`
	EvidenceBytes int64  `json:"evidence_bytes"`
}

func verdict(kind, label, note string, n int64) *StoredVerdict {
	return &StoredVerdict{kind, label, note, n}
}

func (e *Env) storedVerdict(r *StoredAdvice, v Entry, out *SpaceReview, deadline time.Time) *StoredVerdict {
	reason := r.Reason
	if !r.inspected || time.Now().After(deadline) || !v.DigestPaused || v.Pending != "" || len(v.Bites) == 0 {
		return verdict("keep", "未完整核实", reason, 0)
	}
	if v.Kind == KindDuplicate && v.KeepPath != "" && e.insideHome(v.KeepPath) && !e.isProtected(v.KeepPath) &&
		plainPath(filepath.Dir(v.KeepPath), false) && locallyAvailable(filepath.Dir(v.KeepPath)) {
		if _, err := os.Lstat(v.KeepPath); os.IsNotExist(err) {
			return verdict("missing", "原保留件已不在原处", "已核对原目录，记录中的保留件缺失。这组暂存可能是最后的副本，优先保护。", 0)
		}
	}
	if r.Changed {
		if a := r.updateEvidence; a != nil && a.Kind == "check" {
			return verdict("check", a.Label, a.Note+"旧账本有异常，保留整组。", 0)
		}
		return verdict("check", "状态有变化，优先保护", reason, 0)
	}
	if a := r.Archive; a != nil && a.Bytes > 0 {
		if a.Protected {
			return verdict("protected", "按你的选择保留", a.Basis+"之前已跳过或保护，本轮不建议处理。", a.Bytes)
		}
		return verdict("rebuild", "仅部分缓存可重建", a.Basis+"仅核实这部分，其他文件留在原处。", a.Bytes)
	}
	if r.Kind == "rebuilt_cache" {
		return verdict("rebuild", "已有重新生成的缓存", reason, r.Bytes)
	}
	if r.Kind == "installed_version" {
		return verdict("installed", "版本一致，仍可用于重装", reason, 0)
	}
	if r.updateEvidence != nil && r.update != nil {
		a := *r.updateEvidence
		if v.Bites[0].Print.Tree == "" {
			a.Note += "旧账本缺少完整指纹，不能自动清理。"
		}
		return &a
	}
	if r.Kind == "verified_copy" && r.Judgment != nil {
		j := r.Judgment
		switch j.Kind {
		case "shared":
			return verdict("shared", j.Label, j.Note, j.SharedBytes)
		case "copy_stable":
			if j.Days >= 7 && j.SharedBytes == 0 && v.Note == "" && e.stableDropCopy(v, r.Reference, deadline) {
				return verdict("redundant", "同目录重复下载", fmt.Sprintf("已逐字节核对，原目录有独立保留件。%d 件的命名符合重复下载，至少 %d 天未变化。", len(v.Bites), j.Days), r.Bytes)
			}
		}
		return verdict("equivalent", "当前内容相同，保留原用途", j.Note, r.Bytes)
	}
	b := v.Bites[0]
	if len(v.Bites) == 1 && !b.Gone && r.Path == b.Stored {
		if v.Kind == "temp_dir" || v.Kind == "dated_dir" {
			if ev := e.nestedKeeper(b, out, deadline); ev != nil {
				return ev
			}
		}
		if v.Kind == KindDeps {
			if n, msg := e.materialEvidence(b, minDeadline(deadline, 4*time.Second)); n > 0 && msg != "" {
				return verdict("matched_parts", "原环境已有相同组件", msg, n)
			}
		}
	}
	if j := r.Judgment; j != nil {
		label := j.Label
		if j.Kind == "dependency_match" {
			label = "依赖清单吻合，离线重装未证实"
		}
		return verdict("keep", label, j.Note, 0)
	}
	return verdict("keep", "保留原件", reason, 0)
}

func (e *Env) stableDropCopy(v Entry, ref string, deadline time.Time) bool {
	folder := filepath.Dir(ref)
	if folder != e.rel("Downloads") && folder != e.rel("Desktop") || e.inCheckout(ref) || e.isProtected(ref) {
		return false
	}
	key, _ := dupKey(filepath.Base(ref), false)
	for _, b := range v.Bites {
		if b.Gone || b.Print.Tree == "" || b.Print.Inode == 0 || filepath.Dir(b.Orig) != folder || filepath.Base(b.Orig) == filepath.Base(ref) || time.Now().After(deadline) {
			return false
		}
		other, _ := dupKey(filepath.Base(b.Orig), false)
		if key != other || e.isProtected(b.Orig) || e.excludedStored(b.Stored) {
			return false
		}
		if _, err := os.Lstat(b.Orig); !os.IsNotExist(err) {
			return false
		}
		if hide, demote := e.choices.decision(b.Print, TierSnack); hide || demote {
			return false
		}
	}
	return true
}

// A folder previously left opaque may contain exactly one folder already
// independently verified elsewhere. Recompare the whole child, every name
// and every byte. Siblings or an external keeper outside Downloads disqualify it.
func (e *Env) nestedKeeper(b Bite, out *SpaceReview, deadline time.Time) *StoredVerdict {
	if b.Print.Tree == "" || e.excludedStored(b.Stored) || !plainPath(b.Stored, false) || b.Bytes > 256<<20 || time.Now().After(deadline) {
		return nil
	}
	files, ok := apkEntries(b.Stored, 2)
	if !ok || len(files) != 1 || !files[0].IsDir() || !plainComponent(files[0].Name()) {
		return nil
	}
	path := filepath.Join(b.Stored, files[0].Name())
	for _, other := range out.Stored {
		ref := other.Reference
		if other.Kind != "verified_copy" || other.Changed || !other.checked.IsDir || filepath.Dir(ref) != e.rel("Downloads") ||
			!strings.EqualFold(filepath.Base(ref), filepath.Base(path)) || e.isProtected(ref) || e.inCheckout(ref) || !plainPath(ref, false) || !locallyAvailable(ref) {
			continue
		}
		prev := measure(b.Stored, deadline, nil)
		want := b.Print
		// A volume can receive a new device number after a reboot. Only
		// adjust the ephemeral comparison, never repair the ledger here.
		want.Device = prev.Print.Device
		if want.Path != b.Orig || !prev.Complete || prev.Links || prev.HasUserState || prev.Unsafe != "" || len(prev.Repos) > 0 || prev.Files > 4096 || prev.Bytes != b.Bytes || !prev.Print.matches(want) {
			return nil
		}
		target := measure(ref, deadline, nil)
		if !target.Complete || target.Links || target.HasUserState || target.Unsafe != "" || len(target.Repos) > 0 || prev.Files != target.Files || prev.Length != target.Length {
			return nil
		}
		// Permission bits can legitimately differ after extraction. This
		// comparison is for content only and is never used by Eat or Digest.
		local, ok := apkEntries(path, 256)
		live, exists := apkEntries(ref, 256)
		if !ok || !exists || len(local) == 0 || len(local) != len(live) || len(local) != prev.Files {
			return nil
		}
		modeDiff := false
		for i, file := range local {
			n := file.Name()
			if live[i].Name() != n || !file.Type().IsRegular() || !live[i].Type().IsRegular() || !duplicateNameOK(n, false) || strings.EqualFold(n, "application-local.yml") {
				return nil
			}
			from, to := filepath.Join(path, n), filepath.Join(ref, n)
			if !locallyAvailable(from) || !locallyAvailable(to) {
				return nil
			}
			if _, same := sameLocalFile(from, to, deadline); !same {
				return nil
			}
			info, aErr := file.Info()
			info2, bErr := live[i].Info()
			if aErr != nil || bErr != nil {
				return nil
			}
			modeDiff = modeDiff || info.Mode().Perm() != info2.Mode().Perm()
		}
		a, c := measure(b.Stored, deadline, nil), measure(ref, deadline, nil)
		if !a.Complete || !c.Complete || !a.Print.matches(prev.Print) || !c.Print.matches(target.Print) {
			return nil
		}
		msg := fmt.Sprintf("唯一子目录中的 %d 个文件与下载目录里另一组的保留件内容逐一相同。", a.Files)
		if modeDiff {
			msg += "两处文件权限不同。"
		}
		return verdict("equivalent", "目录内容已有独立保留件", msg+"仍可能依赖目录权限或路径。", a.Bytes)
	}
	return nil
}
