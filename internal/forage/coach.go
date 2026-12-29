package forage

import (
	"context"
	"errors"
	"time"
)

type CoachReport struct {
	ReadOnly  bool          `json:"read_only"`
	ScannedAt int64         `json:"scanned_at"`
	Limited   bool          `json:"limited"`
	Sources   []CoachSource `json:"sources"`
}

func InspectCoach(ctx context.Context, env *Env, budget time.Duration) (*CoachReport, error) {
	if env == nil || budget <= 0 || budget > 30*time.Second {
		return nil, errors.New("快速查看只读，最多检查 30 秒")
	}
	at := env.Now()
	rows, limited := coachSources(ctx, env, time.Now().Add(budget))
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if rows == nil {
		rows = []CoachSource{}
	}
	return &CoachReport{true, at.Unix(), limited, rows}, nil
}

// CoachSource is a local navigation hint. There is intentionally no action
// token in this record. Recent and Cold are subsets of Bytes, not savings.
type CoachSource struct {
	Kind    string `json:"kind"`
	Label   string `json:"label"`
	Folder  string `json:"folder"`
	Reason  string `json:"reason"`
	Cost    string `json:"cost"`
	Bytes   int64  `json:"bytes"`
	Recent  int64  `json:"recent"`
	Cold    int64  `json:"cold"`
	Files   int    `json:"files"`
	Limited bool   `json:"limited"`
	// Local comparisons only. These are not capabilities or exact savings.
	Identity string           `json:"identity"`
	Formats  map[string]int64 `json:"formats"`
	Changing bool             `json:"changing"`
}
