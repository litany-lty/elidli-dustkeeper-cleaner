package forage

import (
	"context"
	"errors"
	"regexp"
	"time"
)

// A recipe stores no media. Restoration can only create the original file
// at its old name, from a verified video in the very same task.
type TrackRecord struct {
	ID        string `json:"id"`
	Path      string `json:"path"`
	Keeper    string `json:"keeper"`
	Size      int64  `json:"size"`
	Occupied  bool   `json:"occupied"`
	Available bool   `json:"available"`
}
type TrackList struct {
	Tracks  []TrackRecord `json:"tracks"`
	Limited bool          `json:"limited"`
}

func ListTracks(ctx context.Context, e *Env, budget time.Duration) (*TrackList, error) {
	if ctx == nil || e == nil || budget <= 0 || budget > 10*time.Minute || e.compilerBase() == "" {
		return nil, errTrack
	}
	return listRecovery(ctx, e, budget)
}

type TrackReceipt struct {
	ID       string `json:"id"`
	Size     int64  `json:"size"`
	Restored bool   `json:"restored"`
	Reason   string `json:"reason"`
}

var trackID = regexp.MustCompile("^T1[.][A-Za-z0-9_-]{43}$")
var errTrack = errors.New("无法确认保留视频、恢复记录或原位置。没有覆盖任何文件。")

func RestoreTrack(ctx context.Context, e *Env, id string, budget time.Duration) (*TrackReceipt, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute || !trackID.MatchString(id) || e.compilerBase() == "" {
		return nil, errTrack
	}
	return restoreTrack(ctx, e, id, budget)
}
