package forage

import (
	"context"
	"errors"
	"time"
)

// The occupancy API, normal care, assistant and background tick never
// receive these manual, irreversible selectors.
type WorkspaceReview struct {
	Usage    *WorkspaceUsage `json:"usage"`
	Renders  RenderReview    `json:"renders"`
	Recent   []RecentUse     `json:"recent"`
	Captures CaptureReview   `json:"captures"`
	Work     *WorkAudit      `json:"work_audit,omitempty"`
}

// RecentUse is a metadata-only observation. The window is anchored to usage.scanned_at.
// A file born in this window need not be a net addition to the volume.
type RecentUse struct {
	Area    string `json:"area"`
	Kind    string `json:"kind"`
	Files   int    `json:"files"`
	Private int64  `json:"private_bytes"`
}

type RenderReview struct {
	Groups    []RenderGroup    `json:"groups"`
	Expires   time.Time        `json:"expires_at"`
	Logged    int              `json:"logged"`
	Breakdown map[string]int64 `json:"breakdown"`
	Held      int64            `json:"held_bytes"`
	Limited   bool             `json:"limited"`
}
type RenderGroup struct {
	Folder        string `json:"folder"` // relative to Documents
	Cut           string `json:"cut"`
	Width         int    `json:"width"`
	CaptureWidth  int    `json:"capture_width"`
	CaptureHeight int    `json:"capture_height"`
	Height        int    `json:"height"`
	Days          int    `json:"days"`
	Count         int    `json:"count"`
	Total         int    `json:"total"`
	Bytes         int64  `json:"bytes"`
	Outside       int    `json:"outside"`
	OutsideBytes  int64  `json:"outside_bytes"`
	AllID         string `json:"all_id"`
	OutsideID     string `json:"outside_id"`
}
type RenderReceipt struct {
	Before    int64  `json:"before_bytes"`
	After     *int64 `json:"after_bytes"`
	Target    int64  `json:"target_bytes"`
	Deleted   int64  `json:"deleted_bytes"`
	Files     int    `json:"files"`
	Completed int    `json:"completed"`
	Remaining int    `json:"remaining"`
	Reason    string `json:"reason"`
}

const maxRenderGroups = 128
const renderLifetime = 15 * time.Minute

var errRenderChanged = errors.New("渲染记录、文件或保护条件已变，请重新核实。")

func ReviewWorkspace(e *Env, budget time.Duration) (*WorkspaceReview, error) {
	if budget <= 0 || budget > 10*time.Minute {
		return nil, errRenderChanged
	}
	until := time.Now().Add(budget)
	result, err := reviewWorkspace(e, budget)
	if err == nil && result != nil && e.nativeUser() && time.Until(until) > time.Second {
		result.Work, _ = AuditWork(context.Background(), e, min(100*time.Second, time.Until(until)))
	}
	return result, err
}
func TrimRenders(ctx context.Context, e *Env, ids []string, target int64, budget time.Duration) (*RenderReceipt, error) {
	if len(ids) == 0 || len(ids) > maxRenderGroups || target <= 0 || budget <= 0 || budget > 10*time.Minute {
		return nil, errRenderChanged
	}
	return trimRenders(ctx, e, ids, target, budget, freeSpace)
}
