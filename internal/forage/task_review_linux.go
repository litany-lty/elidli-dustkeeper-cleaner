package forage

import (
	"context"
	"errors"
	"time"
)

func inspectTasks(context.Context, *Env, time.Duration, bool, bool, bool) (*TaskReview, error) {
	return nil, errors.New("按任务核对暂需 macOS 本机 APFS 工作目录。")
}

func previewWorkDish(context.Context, *Env, string, string, time.Duration) (*WorkDish, error) {
	return nil, errDish
}
func storeWorkDish(context.Context, *Env, string, string, time.Duration) (*WorkStored, error) {
	return nil, errDish
}
func (e *Env) reviewDishRelease(x *Entry) func(int) bool { return nil }
func (e *Env) heldWorkDish(entry *Entry, b *Bite) bool   { return false }
