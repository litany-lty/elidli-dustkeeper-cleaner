package forage

import (
	"context"
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
	"time"
)

// Render, work and sharing selections have different scopes but the same
// canonical envelope: version, issuance time, optional scope fields and
// an unpadded 32-byte digest. Validate the entire batch before using any ID.
type selectionFormat struct {
	version              string
	count, width, fields int
	lifetime             time.Duration
}

func selectionBytes(s string, n int) bool {
	data, err := base64.RawURLEncoding.Strict().DecodeString(s)
	return err == nil && len(data) == n && base64.RawURLEncoding.EncodeToString(data) == s
}

func (f selectionFormat) parse(ids []string, now time.Time) (int64, [][]string) {
	if len(ids) == 0 || len(ids) > f.count {
		return 0, nil
	}
	var stamp int64
	seen := map[string]bool{}
	rows := make([][]string, 0, len(ids))
	for _, id := range ids {
		if len(id) > f.width || seen[id] {
			return 0, nil
		}
		p := strings.Split(id, ".")
		if len(p) != f.fields || p[0] != f.version || !selectionBytes(p[len(p)-1], 32) {
			return 0, nil
		}
		t, err := strconv.ParseInt(p[1], 10, 64)
		if err != nil || t <= 0 || p[1] != strconv.FormatInt(t, 10) || t > now.Unix() || now.Unix()-t >= int64(f.lifetime/time.Second) || stamp != 0 && t != stamp {
			return 0, nil
		}
		stamp = t
		seen[id] = true
		rows = append(rows, p)
	}
	return stamp, rows
}

type goalID struct {
	raw, a, b string
	hash      [32]byte
}

func parseGoalIDs(ids []string, now time.Time) ([]goalID, int64, error) {
	bad := errors.New("只接受同一轮未过期的工作副本编号，请重新深查")
	stamp, batch := (selectionFormat{"G1", GoalBatch, 136, 5, goalLifetime}).parse(ids, now)
	if batch == nil {
		return nil, 0, bad
	}
	rows := make([]goalID, 0, len(ids))
	selected := map[string]bool{}
	for i, parts := range batch {
		if !selectionBytes(parts[2], 20) || !selectionBytes(parts[3], 20) || parts[2] == parts[3] || selected[parts[2]] {
			return nil, 0, bad
		}
		selected[parts[2]] = true
		data, _ := base64.RawURLEncoding.DecodeString(parts[4])
		rows = append(rows, goalID{ids[i], parts[2], parts[3], [32]byte(data)})
	}
	for _, row := range rows {
		if selected[row.b] {
			return nil, 0, bad
		}
	}
	return rows, stamp, nil
}

func shareGoal(ctx context.Context, env *Env, ids []string, target int64, budget time.Duration, readFree func(string) (int64, error)) (*GoalReceipt, error) {
	rows, stamp, err := parseGoalIDs(ids, env.Now())
	if err != nil {
		return nil, err
	}
	e := *env
	if target <= 0 || budget <= 0 {
		return nil, errors.New("请重新设置空间目标")
	}
	before, err := readFree(e.Home)
	if err != nil {
		return nil, errors.New("读不到可用空间，没有处理文件")
	}
	r := &GoalReceipt{Before: before, Target: target, Done: []string{}, Skipped: []ReleaseSkip{}}
	var active *goalScan
	finish := func(reason string) (*GoalReceipt, error) {
		if active != nil && active.savePauses() != nil {
			reason += " 已保留活动中的副本，但未能保存 24 小时保护记录。下次请先核实任务是否结束。"
		}
		if active != nil && active.savePairs() != nil {
			reason += " 未能保存副本兼容记录，下次可能再次提示。"
		}
		r.Stopped = len(rows) - len(r.Done) - len(r.Skipped)
		if n, err := readFree(e.Home); err == nil {
			r.After = &n
		} else {
			reason += " 无法核实最终剩余空间，请重查"
		}
		if len(r.Done) > 0 && e.operationID != "" {
			appendLog(&e, "goal_shared", map[string]any{"exclusive_bytes": r.Shared, "completed": len(r.Done), "skipped": len(r.Skipped), "stopped": r.Stopped, "pending": r.Pending})
		}
		r.Reason = reason
		return r, nil
	}
	if goalInterrupted(&e) && !goalOtherBatch(&e) {
		r.Pending = true
		return finish(goalPending)
	}
	if before >= target {
		return finish("开始时已达标，没有处理文件")
	}
	if before < 64<<20 {
		return finish("可用空间不足 64 MB，先保留系统写入空间")
	}
	if ctx.Err() != nil {
		return finish("已停止")
	}
	dev, err := goalVolume(&e)
	if err != nil {
		return nil, err
	}
	unlock, err := e.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if err = e.goalGuard(); err != nil {
		return nil, err
	}
	if goalInterrupted(&e) {
		r.Pending = true
		return finish(goalPending)
	}
	g := goalScan{e: &e, dev: dev, plan: &GoalPlan{}, deadline: time.Now().Add(budget), cutoff: time.Unix(stamp, 0).Add(-goalMinAge).UnixNano()}
	unchanged := g.guardPolicy()
	if err := g.readPauses(); err != nil {
		return finish(err.Error())
	}
	active = &g
	records, err := e.readPairs()
	if err != nil {
		return finish(err.Error())
	}
	g.pairVeto = records
	if !g.handles() {
		return finish(goalBlocked)
	}
	g.gather()
	if g.plan.Blocked != "" {
		return finish(g.plan.Blocked)
	}
	if g.stopped() {
		return finish("复查未完成，未处理所选副本")
	}
	files := map[string]*goalFile{}
	for _, f := range g.files {
		key := f.key(stamp)
		if _, exists := files[key]; exists {
			return nil, errors.New("发现重复标识，请重新检查")
		}
		files[key] = f
	}
	var checked time.Time
	stop := e.capacity(ctx, target, 64<<20, readFree, func() error {
		if unchanged() != nil {
			return errors.New(goalPolicyChanged)
		}
		now := e.Now().Unix()
		if now < stamp || now-stamp >= int64(goalLifetime/time.Second) || time.Now().After(g.deadline) {
			return errors.New("本轮复核时间已到，请重查剩下的副本")
		}
		return nil
	}).reason
	// Distinguish a fresh activity check from a precaution inherited
	// within this batch. Never persist paths or process information.
	heldTasks := map[string]bool{}
	remember := func(a, b *goalFile) {
		g.holdPair(a, b)
		for _, f := range []*goalFile{a, b} {
			if area := goalWorkArea(f); area != "" {
				heldTasks[pathKey(area)] = true
			}
		}
	}
	for i, row := range rows {
		e.inspectionProgress("goalApply", i, len(rows))
		if reason := stop(); reason != "" {
			return finish(reason)
		}
		if time.Since(checked) > 5*time.Second {
			if !g.handles() {
				return finish(goalBlocked)
			}
			checked = time.Now()
		}
		skip := func(why string) { r.Skipped = append(r.Skipped, ReleaseSkip{ID: row.raw, Why: why}) }
		a, b := files[row.a], files[row.b]
		if !goalCompatible(a, b) || !goalPreferred(b, a) || !e.goalAncestors(a) || !e.goalAncestors(b) {
			skip("文件已变动、受保护或已共享")
			continue
		}
		if !g.clear(a) || !g.clear(b) {
			sibling := heldTasks[pathKey(goalWorkArea(a))] || heldTasks[pathKey(goalWorkArea(b))]
			remember(a, b)
			if sibling {
				skip("同一任务已有文件触发保护，一起暂停 24 小时。")
			} else {
				skip("文件或同任务目录有占用记录，或无法确认空闲。已暂停 24 小时。")
			}
			continue
		}
		outcome := g.commit(goalMatch{a, b, row.hash}, stop)
		g.notePair(a, b, outcome)
		if outcome.busy {
			remember(a, b)
		}
		if outcome.complete {
			r.Shared += a.bytes()
			r.Done = append(r.Done, row.raw)
		}
		if outcome.pending {
			r.PendingID = row.raw
			r.Pending = true
			return finish(goalPending)
		}
		if outcome.halt != "" {
			return finish(outcome.halt)
		}
		if !outcome.complete {
			skip(outcome.skip)
		}
	}
	e.inspectionProgress("goalApply", len(rows), len(rows))
	return finish("")
}
