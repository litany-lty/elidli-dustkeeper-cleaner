package forage

import (
	"context"
	"errors"
	"time"
)

// Session totals are deliberately unrelated to workspace byte totals.
// Never reveal names, conversation IDs, selectors or inferred topics.
type TaskScratch struct {
	Count         int   `json:"count"`
	Matched       int   `json:"matched"`
	Limited       bool  `json:"limited"`
	ActivityKnown bool  `json:"activity_known"`
	Files         int   `json:"files"`
	Bytes         int64 `json:"bytes"`
	Ended         int64 `json:"ended"`
	Answered      int   `json:"answered"`
	Linked        int64 `json:"linked"`
	Active        int64 `json:"active"`
	Unclear       int64 `json:"unclear"`
}

// TaskReview carries observations only. No row is an action ticket,
// authorization, recovery record or estimate for a target.
type TaskReview struct {
	Focuses        []WorkFocus  `json:"focuses,omitempty"`
	PossibleTrials []CoachTrial `json:"possible_trials,omitempty"`
	TracksChecked  bool         `json:"tracks_checked"`
	Packages       bool         `json:"packages"`
	OriginLimited  bool         `json:"origin_limited"`
	VideoMetadata  bool         `json:"video_metadata"`
	Scratch        *TaskScratch `json:"scratch,omitempty"`
	ReadOnly       bool         `json:"read_only"`
	ScannedAt      int64        `json:"scanned_at"`
	IndexAt        int64        `json:"index_at"`
	Threads        int          `json:"threads"`
	Stale          bool         `json:"stale"`
	Limited        bool         `json:"limited"`
	ActivityKnown  bool         `json:"activity_known"`
	Visited        int          `json:"visited"`
	Skipped        int          `json:"skipped"`
	Loose          int64        `json:"loose"`
	Rows           []TaskArea   `json:"rows"`
}

// Folder is a working directory relative to Documents. Output names just
// one example from the same turn. The association is not file provenance.
type TaskArea struct {
	Study         *WorkStudy      `json:"study,omitempty"`
	Origin        string          `json:"origin,omitempty"`
	Layout        string          `json:"layout,omitempty"`
	Comparison    *TaskComparison `json:"comparison,omitempty"`
	Folder        string          `json:"folder"`
	Output        string          `json:"output"`
	Batch         int             `json:"batch"`
	Example       string          `json:"example"`
	Web           bool            `json:"web"`
	SiblingActive bool            `json:"sibling_active"`
	Results       int             `json:"results"`
	Files         int             `json:"files"`
	Exclusive     int64           `json:"exclusive"`
	Frames        int64           `json:"frames"`
	Media         int64           `json:"media"`
	Masters       int64           `json:"masters"`
	Trials        int64           `json:"trials"`
	Sources       int64           `json:"sources"`
	Derived       int64           `json:"derived"`
	Written       int64           `json:"written"`
	LatestTurn    int64           `json:"latest_turn"`
	ReviewFirst   bool            `json:"review_first"`
	Changed       int64           `json:"changed"`
	Access        int64           `json:"access"`
	Delivery      int64           `json:"delivery"`
	State         string          `json:"state"`
	Open          bool            `json:"open"`
	Paused        bool            `json:"paused"`
	Partial       bool            `json:"partial"`
	Cited         bool            `json:"cited"`
	Continued     bool            `json:"continued"`
	Stopped       bool            `json:"stopped"`
	Ambiguous     bool            `json:"ambiguous"`
	Incomplete    bool            `json:"incomplete"`
	Updated       bool            `json:"updated"`
	Touched       bool            `json:"touched"`
	Related       bool            `json:"related"`
}

type TaskVideo struct {
	Width   int `json:"width"`
	Height  int `json:"height"`
	Samples int `json:"samples"`
}
type TaskComparison struct {
	Example TaskVideo `json:"example"`
	Master  TaskVideo `json:"master"`
}

func InspectTasks(ctx context.Context, e *Env, budget time.Duration) (*TaskReview, error) {
	return inspectTaskInventory(ctx, e, budget, false)
}
func InspectTaskVideos(ctx context.Context, e *Env, budget time.Duration) (*TaskReview, error) {
	return inspectTaskInventory(ctx, e, budget, true)
}
func InspectWorkDetails(ctx context.Context, e *Env, budget time.Duration, video, packages, tracks bool) (*TaskReview, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute {
		return nil, errDish
	}
	return inspectTasks(ctx, e, budget, video, packages, tracks)
}
func InspectWorkPackages(ctx context.Context, e *Env, budget time.Duration, video bool) (*TaskReview, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute {
		return nil, errDish
	}
	return inspectTasks(ctx, e, budget, video, true, false)
}
func inspectTaskInventory(ctx context.Context, e *Env, budget time.Duration, video bool) (*TaskReview, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute {
		return nil, errors.New("请设置有效的任务核对时间")
	}
	return inspectTasks(ctx, e, budget, video, false, false)
}
