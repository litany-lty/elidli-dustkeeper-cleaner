package forage

import (
	"context"
	"errors"
	"regexp"
	"time"
)

type ObjectEntry struct {
	ID     string `json:"id"`
	Folder string `json:"folder"`
	Name   string `json:"name"`
	Keeper string `json:"keeper"`
	Size   int64  `json:"size"`
}
type ObjectList struct {
	Rows    []ObjectEntry `json:"rows"`
	Limited bool          `json:"limited"`
}

var errObject = errors.New("无法核实编译副本、共享保留库或恢复位置。不会覆盖已有文件。")
var objectID = regexp.MustCompile(`^O1\.[A-Za-z0-9_-]{43}$`)

func ListObjects(ctx context.Context, e *Env, budget time.Duration) (*ObjectList, error) {
	if ctx == nil || e == nil || budget <= 0 || budget > 10*time.Minute || e.compilerBase() == "" {
		return nil, errObject
	}
	return objectList(ctx, e, budget)
}
func RestoreObject(ctx context.Context, e *Env, id string, budget time.Duration) (*TrackReceipt, error) {
	if ctx == nil || e == nil || budget <= 0 || budget > 10*time.Minute || !objectID.MatchString(id) || e.compilerBase() == "" {
		return nil, errObject
	}
	return restoreObject(ctx, e, id, budget)
}
