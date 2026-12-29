package forage

import (
	"context"
	"errors"
	"time"
)

func inspectVolume(context.Context, *Env, time.Duration, bool) (*VolumeMap, error) {
	return nil, errors.New("本机空间盘点暂需 macOS 和本地 APFS 卷。")
}
