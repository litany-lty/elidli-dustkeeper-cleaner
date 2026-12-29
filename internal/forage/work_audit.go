package forage

import (
	"context"
	"errors"
	"time"
)

// Measurements do not contain paths, tickets, or selectable byte counts.
// Shared and linked are disjoint. Outside counts are subsets, never additive.
type WorkObservation struct {
	Kind          string `json:"kind"`
	State         string `json:"state"`
	Files         int    `json:"files"`
	Complete      bool   `json:"complete"`
	Allocated     int64  `json:"allocated"`
	Private       int64  `json:"private"`
	Shared        int64  `json:"shared"`
	Linked        int64  `json:"linked"`
	OutsideClones int64  `json:"outside_clones"`
	InsidePrivate int64  `json:"inside_private"`
	OutsideLinks  int64  `json:"outside_links"`
	Unknown       int64  `json:"unknown"`
}

// Only foreground review can issue selections. Background care has no such IDs.
type WorkAudit struct {
	Observations []WorkObservation `json:"observations,omitempty"`
	Started      time.Time         `json:"started_at"`
	Expires      time.Time         `json:"expires_at"`
	Free         int64             `json:"free_bytes"`
	Tracks       []TrackRecord     `json:"tracks,omitempty"`
	Choices      []WorkChoice      `json:"choices"`
	Holds        []WorkHold        `json:"holds"`
	Visited      int               `json:"visited"`
	Limited      bool              `json:"limited"`
	Blocked      string            `json:"blocked,omitempty"`
}
type WorkMember struct {
	Name  string `json:"name"`
	Bytes int64  `json:"private_bytes"`
}
type WorkChoice struct {
	Manifest string       `json:"manifest,omitempty"`
	Members  []WorkMember `json:"members,omitempty"`
	ID       string       `json:"id"`
	Kind     string       `json:"kind"`
	Folder   string       `json:"folder"` // relative to the current user's home directory
	Evidence string       `json:"evidence"`
	Retain   string       `json:"retain"`
	Files    int          `json:"files"`
	Days     int          `json:"days"`
	Bytes    int64        `json:"private_bytes"`
}
type WorkHold struct {
	Kind   string `json:"kind"`
	Reason string `json:"reason"`
	Count  int    `json:"count"`
}
type WorkReceipt struct {
	Kind      string   `json:"kind"`
	Before    int64    `json:"before_bytes"`
	After     *int64   `json:"after_bytes"`
	Target    int64    `json:"target_bytes"`
	Deleted   int64    `json:"deleted_bytes"`
	Files     int      `json:"files"`
	Completed []string `json:"completed"`
	Remaining int      `json:"remaining"`
	Reason    string   `json:"reason"`
}

const workLifetime = 15 * time.Minute
const workMaxSelections = 128

var errWorkChanged = errors.New("依据、占用或保护设置有变化，已停手。请重新核实。")
var errWorkInput = errors.New("只接受同一轮、同一类、未过期的选择和相应风险确认。")

// Require the consequence, not a generic --yes. No path, model-generated
// expression, shell command or inferred 'all' selection is accepted.
func ValidWorkConsent(kind, consent string) bool {
	switch kind {
	case "stream":
		return consent == "depend-on-retained-mp4"
	case "packed":
		return consent == "keep-library-and-restore-copy"
	case "clang":
		return consent == "rebuild-clangd-index"
	case "rustobj":
		return consent == "retain-compiled-archive"
	case "rust":
		return consent == "rebuild-index"
	case "updater":
		return consent == "remove-redundant-copy"
	case "rollback":
		return consent == "lose-portable-rollback"
	}
	return false
}
func AuditWork(ctx context.Context, e *Env, budget time.Duration) (*WorkAudit, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute {
		return nil, errWorkInput
	}
	return auditWork(ctx, e, budget)
}
func ClearWork(ctx context.Context, e *Env, kind, consent string, ids []string, target int64, budget time.Duration) (*WorkReceipt, error) {
	if e == nil || ctx == nil || !ValidWorkConsent(kind, consent) || len(ids) == 0 || len(ids) > workMaxSelections || target <= 0 || budget <= 0 || budget > 10*time.Minute {
		return nil, errWorkInput
	}
	if e.compilerBase() == "" {
		return nil, errors.New("只能在当前本机账户和标准数据目录中确认清理。")
	}
	return clearWork(ctx, e, kind, ids, target, budget, freeSpace)
}
