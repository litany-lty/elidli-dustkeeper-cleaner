package forage

import (
	"context"
	"errors"
	"time"
)

// CoachReview is evidence for a human decision. No field is a capability.
// A cluster's paths are only for local navigation. Other readers (including
// assist/MCP) receive no filenames, identifiers, or file content.
type CoachReview struct {
	ReadOnly      bool           `json:"read_only"`
	Started       int64          `json:"started"`
	Finished      int64          `json:"finished"`
	Visited       int            `json:"visited"`
	Compared      int            `json:"compared"`
	Limited       bool           `json:"limited"`
	ActivityKnown bool           `json:"activity_known"`
	Groups        []CoachCluster `json:"groups"`
}

type CoachCluster struct {
	Kind      string         `json:"kind"`
	Label     string         `json:"label"`
	Folder    string         `json:"folder"`
	Private   int64          `json:"private_bytes"`
	Files     int            `json:"files"`
	Days      int            `json:"days"`
	Unchanged int            `json:"unchanged"`
	Numbered  int            `json:"numbered"`
	Recent    int64          `json:"recent"`
	Pairs     []CoachExample `json:"examples"`
}

type CoachExample struct {
	File  string `json:"file"`
	Peer  string `json:"peer,omitempty"`
	Bytes int64  `json:"bytes"`
}

var errCoachReview = errors.New("未能确认本机文件、占用或保护设置。文件未变动，请稍后重试。")

func InspectCoachReview(ctx context.Context, e *Env, budget time.Duration) (*CoachReview, error) {
	if ctx == nil || e == nil || e.Sys == nil || e.Now == nil || budget <= 0 || budget > 150*time.Second {
		return nil, errCoachReview
	}
	return coachReview(ctx, e, budget, "")
}

// InspectCoachFolder only examines the specific local directory chosen for
// this pass. It cannot add a root to any normal or automatic scan.
func InspectCoachFolder(ctx context.Context, e *Env, budget time.Duration, rel string) (*CoachReview, error) {
	if ctx == nil || e == nil || e.Sys == nil || e.Now == nil || budget <= 0 || budget > 150*time.Second || len(rel) == 0 || len(rel) > 768 {
		return nil, errCoachReview
	}
	return coachReview(ctx, e, budget, rel)
}
