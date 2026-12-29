package forage

import (
	"context"
	"time"
)

// Without the native private-allocation proof there are no eligible files.
func planTwins(context.Context, *Env, time.Duration) (*TwinPlan, error) {
	return nil, errWorkPlatform
}
func applyTwins(context.Context, *Env, []string, int64, string, time.Duration) (*TwinReceipt, error) {
	return nil, errWorkPlatform
}
