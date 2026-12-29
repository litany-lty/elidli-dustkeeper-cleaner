package forage

import (
	"context"
	"errors"
	"time"
)

func restoreTrack(context.Context, *Env, string, time.Duration) (*TrackReceipt, error) {
	return nil, errWorkPlatform
}

func (e *Env) trackProtections() []string { return nil }
func listRecovery(context.Context, *Env, time.Duration) (*TrackList, error) {
	return nil, errWorkPlatform
}

var errWorkPlatform = errors.New("此核查需要本机 APFS 支持，未处理文件。")

func auditWork(context.Context, *Env, time.Duration) (*WorkAudit, error) { return nil, errWorkPlatform }
func clearWork(context.Context, *Env, string, []string, int64, time.Duration, func(string) (int64, error)) (*WorkReceipt, error) {
	return nil, errWorkPlatform
}
