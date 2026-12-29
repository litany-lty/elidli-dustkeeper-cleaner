package forage

import (
	"context"
	"errors"
	"regexp"
	"strconv"
	"time"
)

// TwinConsent is specific to the foreground, irreversible action. A snack,
// care, work or ordinary digest authorization never authorizes this operation.
const TwinConsent = "permanently-delete-staged-duplicates-keep-original"

const (
	twinLifetime = 15 * time.Minute
	twinLimit    = 128
	twinMaxFiles = 32 // each group is rechecked while all its endpoints are pinned
)

type TwinChoice struct {
	Reverified bool     `json:"reverified"`
	ID         string   `json:"id"`
	Keep       string   `json:"keep"`
	Originals  []string `json:"originals"`
	Bytes      int64    `json:"bytes"`
	Days       int      `json:"days"`
}

type TwinHold struct {
	Reason string `json:"reason"`
	Count  int    `json:"count"`
}

type TwinPlan struct {
	Held     []TwinHold   `json:"held"`
	ReadOnly bool         `json:"read_only"`
	Started  int64        `json:"started"`
	Expires  int64        `json:"expires"`
	Limited  bool         `json:"limited"`
	Choices  []TwinChoice `json:"choices"`
}

type TwinReceipt struct {
	Groups     int    `json:"groups"`
	Files      int    `json:"files"`
	Bytes      int64  `json:"bytes"`
	FreeChange *int64 `json:"free_change,omitempty"`
	Skipped    int    `json:"skipped"`
	Reason     string `json:"reason"`
}

var (
	twinID         = regexp.MustCompile(`^tw1\.([1-9][0-9]{9})\.[0-9a-f]{32}\.[0-9a-f]{64}$`)
	errTwinInput   = errors.New("请在同一轮有效预览中选择重复下载，并确认永久删除所选暂存副本、保留原件。")
	errTwinLedger  = errors.New("暂存记录不完整、发生变化或上次操作中断。请先核对暂存记录。")
	errTwinChanged = errors.New("保留件、暂存副本、占用或保护设置发生变化，已停止。请重新核对。")
	errTwinBusy    = errors.New("文件刚被打开、仍在使用或无法确认占用，已停止。")
	errTwinSpace   = errors.New("无法确认剩余空间，或可用空间不足以安全保存暂存记录，已停止。")
	errTwinStop    = errors.New("已取消或超过复核时间，未处理余项。")
)

func twinStamp(ids []string, now int64) (int64, string, bool) {
	if len(ids) == 0 || len(ids) > twinLimit {
		return 0, "", false
	}
	var prefix string
	var at int64
	seen := map[string]bool{}
	for _, id := range ids {
		if len(id) != 112 || !twinID.MatchString(id) || seen[id] {
			return 0, "", false
		}
		round := id[:len(id)-64]
		if prefix == "" {
			prefix = round
			at, _ = strconv.ParseInt(id[4:14], 10, 64)
		}
		if round != prefix || now < at || now-at >= int64(twinLifetime/time.Second) {
			return 0, "", false
		}
		seen[id] = true
	}
	return at, prefix, true
}

func validTwinRequest(ctx context.Context, e *Env, budget time.Duration) bool {
	return ctx != nil && e != nil && e.Now != nil && e.Sys != nil && e.step == nil &&
		budget > 0 && budget <= 10*time.Minute && e.compilerBase() != ""
}

// PlanTwins does not reconcile, acquire a mutation lock, remember a grant,
// stage anything, or change an existing keep decision.
func PlanTwins(ctx context.Context, env *Env, budget time.Duration) (*TwinPlan, error) {
	if !validTwinRequest(ctx, env, budget) {
		return nil, errTwinInput
	}
	return planTwins(ctx, env, budget)
}

// ApplyTwins accepts only a finite, explicit subset. All paths come from
// the guarded ledger, never from the caller or a read-only verdict.
func ApplyTwins(ctx context.Context, env *Env, ids []string, consent string, budget time.Duration) (*TwinReceipt, error) {
	if consent != TwinConsent || len(ids) == 0 || len(ids) > twinLimit || !validTwinRequest(ctx, env, budget) {
		return nil, errTwinInput
	}
	ids = append([]string(nil), ids...)
	at, prefix, ok := twinStamp(ids, env.Now().Unix())
	if !ok {
		return nil, errTwinInput
	}
	return applyTwins(ctx, env, ids, at, prefix, budget)
}
