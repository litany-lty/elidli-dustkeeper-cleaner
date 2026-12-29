package forage

import (
	"errors"
	"time"
)

// Counts describe observed limits or skipped entries. They cannot estimate
// the number or size of files inside a directory we did not enter.
type GoalScopeReason struct {
	Code   string `json:"code"`
	Reason string `json:"reason"`
	Count  int    `json:"count"`
}

// GoalFolderReport is deliberately separate from GoalPlan. A matching
// counterpart is evidence only. Neither file is a keeper or a selection.
type GoalFolderReport struct {
	Folder   string            `json:"folder"`
	Files    []GoalFinding     `json:"files"`
	Visited  int               `json:"visited"`
	Compared int               `json:"compared"`
	Read     int64             `json:"read_bytes"`
	Matched  int               `json:"matched"`
	Limited  bool              `json:"limited"`
	Scope    []GoalScopeReason `json:"scope"`
}

// InspectGoalFolder checks only the one explicitly selected local directory.
// It never updates the default scan, a preference, a menu or a journal.
func InspectGoalFolder(env *Env, folder string, budget time.Duration) (*GoalFolderReport, error) {
	if budget <= 0 || budget > 10*time.Minute {
		return nil, errors.New("深查时间需要在十分钟以内")
	}
	if env == nil || env.Now == nil || env.Home == "" || folder == "" {
		return nil, errCreatorFolder
	}
	return inspectGoalFolder(env, folder, budget)
}
