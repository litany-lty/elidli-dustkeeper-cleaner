package forage

import (
	"errors"
	"os"
	"strings"
	"syscall"
	"time"
)

const kindDiskFile = "disk_file"

// The inventory is metadata-only. Bind its inode, timestamps, logical and
// allocated sizes, then measure again under the lock before passing to serve.
func diskFileID(at time.Time, fp Fingerprint, bytes int64) string {
	fp.Tree = ""
	return "f." + releaseID(at, Measure{Print: fp, Bytes: bytes})
}

func (e *Env) diskFileHold(fp Fingerprint, info os.FileInfo) string {
	p := fp.Path
	if largeCategory(p) == "AI 模型" || creatorModelBin(p) || isCreatorProject(p) {
		return "模型与创作目录只供盘点，保留原位。"
	}
	if !info.Mode().IsRegular() || !fp.matches(filePrint(p, info)) || info.Sys().(*syscall.Stat_t).Nlink != 1 {
		return "文件已变动或有其他硬链接。"
	}
	if e.isProtected(p) || e.inCheckout(p) || !locallyAvailable(p) {
		return "项目、受保护位置或云端文件，仅供查看。"
	}
	if hide, lower := e.choices.decision(fp, TierSnack); hide || lower || reservedMember(e.choices.restored, fp) {
		return "你之前选择保留或恢复过这个文件。"
	}
	if largeCategory(p) == "未完成下载" || !sortComplete(p) {
		return "检测到下载或续传标记，等待完成。"
	}
	if e.Now().Sub(mostRecent(info)) < 2*time.Hour {
		return "两小时内有写入、读取或时间异常，先留在原处。"
	}
	return ""
}

func (e *Env) checkDiskFile(c Candidate, m Measure) string {
	fp := m.Print
	fp.Tree = ""
	info, err := os.Lstat(fp.Path)
	if err != nil || m.otherOwner || m.Links || m.HasUserState || m.Print.IsDir || releaseExpired(strings.TrimPrefix(c.ID, "f."), e.Now()) {
		return "已过期或无法确认文件身份，请重新扫描"
	}
	if why := e.diskFileHold(fp, info); why != "" {
		return why
	}
	if why := e.activityRisk(fp.Path, false, 2*time.Hour); why != "" {
		return why
	}
	// LastUsed and Open may take time. Do not use a previous identity after either.
	info, err = os.Lstat(fp.Path)
	if err != nil || releaseExpired(strings.TrimPrefix(c.ID, "f."), e.Now()) {
		return "盘点已过期或文件已变化"
	}
	return e.diskFileHold(fp, info)
}

// Restrict manual Blender staging to the known system roots, including
// at execution time. Keep "fed" so prior archive observations still work.
func (e *Env) blenderHold(m Measure, now time.Time) string {
	if !m.Complete || m.Unsafe != "" || m.otherOwner || m.Links || m.HasUserState || len(m.Repos) > 0 || !m.Print.IsDir || m.Files == 0 || m.Bytes < lim.snack || e.isProtected(m.Print.Path) {
		return "无法排除链接、项目数据或受保护的内容，仅查看占用。"
	}
	if hide, demote := e.choices.decision(m.Print, TierSnack); hide || demote {
		return "已恢复或选择保留，暂不处理。"
	}
	if now.Sub(m.lastChange()) < diskIdle {
		return "最近 3 天有渲染活动，建议保留。"
	}
	return ""
}

func (e *Env) checkBlenderStage(id string, m Measure) string {
	token := strings.TrimPrefix(id, "b.")
	at, _, err := releaseTime(token)
	if err != nil || releaseExpired(token, e.Now()) || !e.blenderCachePath(m.Print.Path) || releaseID(at, m) != token {
		return "缓存已变化或选择已过期"
	}
	if why := e.blenderHold(m, e.Now()); why != "" {
		return why
	}
	return e.activityRisk(m.Print.Path, true, diskIdle)
}

// StageDisk accepts a single snapshot, never arbitrary paths or a web group.
// Every resulting entry starts paused and can be restored. No digest follows.
func StageDisk(env *Env, ids []string) (*EatResult, error) {
	return stageDisk(env, ids, 128*mb)
}

func stageDisk(env *Env, ids []string, minimum int64) (*EatResult, error) {
	b, ok := selectDisk(ids, "hfb", 512, env.Now())
	if !ok {
		return nil, errors.New("请在同一次盘点中选择可暂存的文件，结果有效期为 15 分钟")
	}
	unlock, err := env.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	ledger, _, err := env.reviewLedger(errors.New("请先在胃里检查未完成的操作"))
	if err != nil {
		return nil, err
	}
	deadline := time.Now().Add(45 * time.Second)
	sources := env.resolveDisk(b, ledger, deadline, minimum)
	var chosen []Candidate
	var skips []Skip
	for _, ticket := range b.rows {
		if c, ok := env.stageChoice(ticket, sources[ticket.original.key], deadline); ok {
			chosen = append(chosen, c)
		} else {
			skips = append(skips, Skip{ID: ticket.id, Title: "已选项目", Why: "文件已变化、受到保护或未能核对，请重新扫描"})
		}
	}
	if len(chosen) == 0 {
		return &EatResult{Eaten: []Entry{}, Skipped: skips}, nil
	}
	return serve(env, nil, chosen, skips)
}

func (e *Env) stageChoice(t diskTicket, source diskSource, deadline time.Time) (Candidate, bool) {
	if t.id[0] == 'h' {
		m, why := e.selectedCache(source.cache, t.original, deadline)
		if why != "" {
			return Candidate{}, false
		}
		return cacheCandidate(source.cache, m, t.id[2:], "你选择暂存的闲置缓存，自动消化已暂停"), true
	}
	v := source.file
	if v.ReviewOnly || v.inventory == nil {
		return Candidate{}, false
	}
	c := Candidate{ID: t.id, Title: v.Title, Paths: []string{v.Path}, Bytes: v.Bytes, Exact: true}
	if t.id[0] == 'b' {
		if !v.Exact || "b."+releaseID(t.at, Measure{Print: *v.inventory, Bytes: v.Bytes}) != t.id {
			return Candidate{}, false
		}
		c.Tier, c.Kind, c.Reason = TierMeal, "fed", "你在盘点中选择暂存的 Blender 缓存"
		c.Prints, c.Newest = []Fingerprint{*v.inventory}, v.inventory.ModTime
	} else {
		m := e.measurePath(v.Path, deadline, nil)
		if !m.Complete || m.Print.IsDir || diskFileID(t.at, *v.inventory, v.Bytes) != t.id || diskFileID(t.at, m.Print, m.Bytes) != t.id {
			return Candidate{}, false
		}
		c.Tier, c.Kind, c.Reason = TierMaybe, kindDiskFile, "你在磁盘盘点中选择暂存，自动消化已暂停"
		c.Prints, c.Newest = []Fingerprint{m.Print}, m.Newest
	}
	return c, true
}
