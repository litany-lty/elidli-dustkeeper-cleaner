package forage

import (
	"context"
	"dustkeeper/internal/strictjson"
	"errors"
	"time"
)

// A separate, manual, two-step workflow. This is not part of autonomous
// cleanup, the assistant tool set, or the ordinary copy selector.
type PictureOption struct {
	Path  string `json:"path"`
	Keep  string `json:"keep"`
	Bytes int64  `json:"bytes"`
	Stamp string `json:"stamp"`
}
type PictureReport struct {
	At            int64           `json:"at"`
	Checked       int             `json:"checked"`
	NonCandidates int             `json:"not_selected"`
	Bytes         int64           `json:"exclusive_bytes"`
	Options       []PictureOption `json:"options,omitempty"`
	Confirmation  string          `json:"confirmation,omitempty"`
	Done          []int           `json:"done,omitempty"`
	Shared        int64           `json:"shared_bytes"`
	Skip          map[string]int  `json:"skips,omitempty"`
	Stop          string          `json:"stop,omitempty"`
	Pending       bool            `json:"pending"`
	Warning       string          `json:"warning"`
}

var errPicture = errors.New("相同图片的清单、授权或保护状态已变化，请重新核对。")

func ReviewPictures(ctx context.Context, e *Env, scope []byte, confirmation string, target int64, budget time.Duration) (*PictureReport, error) {
	if ctx == nil || e == nil || len(scope) == 0 || len(scope) > DeepScopeLimit || budget < time.Second || budget > 10*time.Minute ||
		(confirmation == "" && target != 0) || (confirmation != "" && (target <= 0 || len(confirmation) > 100)) {
		return nil, errPicture
	}
	var in DeepScope
	opts := strictjson.Defaults()
	opts.MaxBytes = DeepScopeLimit
	if strictjson.Unmarshal(scope, &in, opts) != nil || in.Schema != DeepSchema || len(in.Files) < 1 || len(in.Files) > 60000 || len(in.References) > 10000 {
		return nil, errPicture
	}
	return scopedPictures(ctx, e, &in, confirmation, target, budget)
}
