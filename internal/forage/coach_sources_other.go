//go:build !darwin

package forage

import (
	"context"
	"time"
)

func coachSources(context.Context, *Env, time.Time) ([]CoachSource, bool) { return nil, true }

func coachReview(context.Context, *Env, time.Duration, string) (*CoachReview, error) {
	return nil, errCoachReview
}
