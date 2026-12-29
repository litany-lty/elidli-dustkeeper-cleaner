package forage

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// StoredReview is a transient observation only. Never update a fingerprint,
// reconcile a pending operation, or grant permission to delete from a review.
type StoredReview struct {
	copyProof           *copyProof
	unsafeState, legacy bool
	Message             string `json:"message"`
	Changed             bool   `json:"changed"`
	Matched             bool   `json:"matched"`
}

// Keep the exact witnesses of a successful comparison in memory only.
// A new stat taken after hashing must never replace the original witness.
type copyProof struct {
	keeper Fingerprint
	stored []Fingerprint
	absent []string
}

func copyUnchanged(fp Fingerprint, deadline time.Time) bool {
	if time.Now().After(deadline) || !plainPath(fp.Path, false) || !locallyAvailable(fp.Path) {
		return false
	}
	if fp.IsDir {
		// A rewrite below the root need not update the directory timestamp.
		m := measure(fp.Path, deadline, nil)
		return m.Complete && fp.Tree != "" && m.Print.matches(fp)
	}
	if _, err := os.Lstat(fp.Path + ".aria2"); !os.IsNotExist(err) {
		return false
	}
	fp.Tree = ""
	return unchangedLocal(fp)
}

func (p *copyProof) current(deadline time.Time) bool {
	if p == nil || len(p.stored) == 0 {
		return false
	}
	for _, fp := range p.stored {
		if !copyUnchanged(fp, deadline) {
			return false
		}
	}
	for _, path := range p.absent {
		if time.Now().After(deadline) || !plainPath(path, true) {
			return false
		}
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			return false
		}
	}
	return copyUnchanged(p.keeper, deadline)
}

func ReviewStored(env *Env, id, reference string, budget time.Duration) (StoredReview, error) {
	if id == "" || budget <= 0 {
		return StoredReview{}, errors.New("请选择一项暂存记录")
	}
	e := *env
	if err := e.loadProtection(); err != nil {
		return StoredReview{}, err
	}
	l, err := loadLedger(&e)
	if err != nil {
		return StoredReview{}, err
	}
	for _, entry := range l.Entries {
		if entry.ID != id || entry.State != StateInStomach {
			continue
		}
		if entry.Pending != "" {
			return StoredReview{}, errors.New("这次暂存尚未完成，请保留")
		}
		pass := reviewPass{Env: &e, deadline: time.Now().Add(budget)}
		return pass.inspectStored(entry, reference), nil
	}
	return StoredReview{}, errors.New("暂存记录已变化，请刷新")
}

func (env *reviewPass) inspectStored(entry Entry, reference string) StoredReview {
	deadline := env.deadline
	uncertain := func(s string) StoredReview { return StoredReview{Message: s, Changed: true} }
	explicit := reference != ""
	if reference == "" && entry.Kind == KindDuplicate {
		reference = entry.KeepPath
	}
	var keeper Fingerprint
	var digest string
	hashes := duplicateBudget{deadline: deadline, left: 1<<63 - 1, compareFileBytes: true}
	if reference != "" {
		// A file chosen explicitly in the open panel may be a finished video
		// under Documents. Never enumerate that directory or pass it to cleanup.
		blocked := env.isProtected(reference)
		if explicit && len(entry.Bites) == 1 && contains(env.rel("Documents"), reference) &&
			!protectedBy(env.userAvoid, reference, true) && !strings.Contains(reference, "/.") {
			if videoExport(reference) && strings.EqualFold(filepath.Ext(entry.Bites[0].Orig), filepath.Ext(reference)) {
				if info, err := os.Lstat(reference); err == nil && info.Mode().IsRegular() {
					blocked = false
				}
			}
		}
		if !filepath.IsAbs(reference) || reference != filepath.Clean(reference) || !env.insideHome(reference) || blocked || !plainPath(reference, false) || !locallyAvailable(reference) {
			return uncertain("保留件受保护、未下载或路径无法核实，请保留暂存。")
		}
		var err error
		keeper, err = fingerprint(reference)
		if err != nil {
			return uncertain("没有找到保留件，请保留暂存。")
		}
		if keeper.IsDir && (explicit || entry.Kind != KindDuplicate) {
			return uncertain("请选一个本机文件作为保留件。")
		}
		if keeper.IsDir {
			m := measure(reference, deadline, nil)
			if !m.Complete || m.Links || m.Unsafe != "" || len(m.Repos) > 0 {
				return uncertain("无法核对目录中的所有保留件，请保留。")
			}
			keeper = m.Print
		}
	}
	var verified []Fingerprint
	var absent []string
	var remount, legacy, state, recreated bool
	for _, b := range entry.Bites {
		if b.Gone {
			continue
		}
		if b.PendingTo != "" || b.RestoredTo != "" || !env.validBite(entry.ID, b) || time.Now().After(deadline) {
			return uncertain("位置或状态无法确认，请保留暂存。")
		}
		m := measure(b.Stored, deadline, nil)
		if !m.Complete || m.Unsafe != "" || m.Bytes != b.Bytes {
			return uncertain("暂存占用有变化或盘点不完整，请保留。")
		}
		if b.Print.Tree == "" || b.Print.Inode == 0 {
			legacy = true
		} else {
			want := b.Print
			if want.Device != m.Print.Device {
				remount = true
				want.Device = m.Print.Device
			}
			if want.Path != b.Orig || !want.matches(m.Print) {
				return uncertain("文件或目录指纹与暂存时不同。即使大小相同，也请保留并单独检查。")
			}
		}
		if m.Links {
			return uncertain("包含链接，可能有共享依赖或应用组件，请保留并单独检查。")
		}
		state = state || m.HasUserState || len(m.Repos) > 0
		if _, err := os.Lstat(b.Orig); err == nil {
			recreated = true
		} else if reference != "" && os.IsNotExist(err) {
			absent = append(absent, b.Orig)
		}
		verified = append(verified, m.Print)
		if reference == "" {
			continue
		}
		if keeper.sameObject(m.Print) || keeper.IsDir != m.Print.IsDir || !keeper.IsDir && keeper.Size != m.Print.Size {
			return uncertain("并非独立的同内容副本，建议保留。")
		}
		if digest == "" {
			var ok bool
			digest, ok = hashes.hash(reference)
			if !ok {
				return uncertain("无法完整读取保留件，请保留暂存。")
			}
		}
		sum, ok := hashes.hash(b.Stored)
		if !ok || sum != digest {
			return uncertain("没有确认内容一致，可能有差异或读取不完整。请保留。")
		}
	}
	if len(verified) == 0 {
		return uncertain("没有可核对的暂存文件。")
	}
	result := StoredReview{Message: "暂存指纹一致。仍需检查用途、依赖和备份。"}
	if reference != "" {
		// Recheck the identities at both ends after potentially long reads.
		result.copyProof = &copyProof{keeper: keeper, stored: verified, absent: absent}
		if !result.copyProof.current(deadline) {
			return uncertain("核对期间文件或目录发生变化，或未能完整复核，请保留。")
		}
		result.Matched = true
		result.Message = "暂存与保留件的完整内容校验一致。共享磁盘块可能影响实际释放量。"
	}
	result.unsafeState, result.legacy = state, legacy
	if legacy {
		if !result.Matched {
			result.Message = "旧记录缺少暂存指纹，无法确认原始内容，请保留。"
		} else {
			result.Message += " 旧记录缺少原始指纹。"
		}
	}
	if remount {
		result.Message += " 设备号已变化，仍按旧记录保护。"
	}
	if state {
		result.Message += " 含用户状态、更新或版本库，建议保留。"
	}
	if recreated {
		result.Message += " 原位置已有文件，恢复时请改名。"
	}
	return result
}
