package forage

import (
	"context"
	"errors"
	"time"
)

var errNoAPFS = errors.New("共享工作副本只支持本机 APFS 磁盘，原文件未变动")

func inspectGoal(*Env, time.Duration) (*GoalPlan, error) { return nil, errNoAPFS }
func shareGoal(context.Context, *Env, []string, int64, time.Duration, func(string) (int64, error)) (*GoalReceipt, error) {
	return nil, errNoAPFS
}
