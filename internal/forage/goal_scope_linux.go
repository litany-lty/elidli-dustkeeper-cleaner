package forage

import "time"

func inspectGoalFolder(*Env, string, time.Duration) (*GoalFolderReport, error) {
	return nil, errNoAPFS
}
