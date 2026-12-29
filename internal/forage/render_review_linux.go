package forage

import (
	"context"
	"time"
)

func reviewWorkspace(*Env, time.Duration) (*WorkspaceReview, error) { return nil, errNoAPFS }
func trimRenders(context.Context, *Env, []string, int64, time.Duration, func(string) (int64, error)) (*RenderReceipt, error) {
	return nil, errNoAPFS
}
