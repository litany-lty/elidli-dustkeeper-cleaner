package forage

import "time"

// An inventory of recognized local work layouts. It has no selectors,
// counterpart files or estimates usable by a cleanup or sharing operation.
// Exclusive bytes are a subset of Work. Neither is a free-space forecast.
type WorkspaceUsage struct {
	ReadOnly      bool            `json:"read_only"`
	ScannedAt     time.Time       `json:"scanned_at"`
	Visited       int             `json:"visited"`
	Skipped       int             `json:"skipped"`
	Limited       bool            `json:"limited"`
	ActivityKnown bool            `json:"activity_known"`
	Work          int64           `json:"work"`
	Outputs       int64           `json:"outputs"`
	Exclusive     int64           `json:"exclusive"`
	Rows          []WorkspaceArea `json:"rows"`
}

type WorkspaceArea struct {
	Folder    string `json:"folder"` // relative to Documents, never a file
	Kind      string `json:"kind"`
	Bytes     int64  `json:"bytes"`
	Exclusive int64  `json:"exclusive"`
	Days      int    `json:"days"`
	Partial   bool   `json:"partial"`
	Open      bool   `json:"open"`
	Quiet     bool   `json:"quiet"` // qualifies for a what-if comparison only
}

func MeasureGoalUsage(env *Env, budget time.Duration) (*WorkspaceUsage, error) {
	return measureGoalUsage(env, budget)
}
