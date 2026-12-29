package forage

import (
	"context"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"math"
)

// Read the same APFS mount identity and available blocks as DiskReading.
// No readings, cache paths or measurements from a caller are trusted.
func GuardRenewable(ctx context.Context, e *Env, q GuardRequest, connected func() bool) (*GuardReceipt, error) {
	dev, err := goalVolume(e)
	if err != nil {
		return nil, err
	}
	missing := errors.New("本轮守护已断开或数据卷已变化")
	if connected == nil || !connected() {
		return nil, missing
	}
	read := func() (guardReading, error) {
		var fs unix.Statfs_t
		if !connected() {
			return guardReading{}, missing
		}
		if unix.Statfs(e.Home, &fs) != nil || fs.Flags&unix.MNT_LOCAL == 0 ||
			unix.ByteSliceToString(fs.Fstypename[:]) != "apfs" || fs.Bsize == 0 ||
			fs.Blocks > math.MaxInt64/uint64(fs.Bsize) || fs.Bavail > fs.Blocks ||
			fs.Fsid.Val == [2]int32{} {
			return guardReading{}, missing
		}
		return guardReading{fmt.Sprintf("%d.%d", fs.Fsid.Val[0], fs.Fsid.Val[1]),
			int64(fs.Blocks) * int64(fs.Bsize), int64(fs.Bavail) * int64(fs.Bsize)}, nil
	}
	local := func(path string) bool {
		var st unix.Stat_t
		return unix.Lstat(path, &st) == nil && st.Dev == dev && st.Mode&unix.S_IFMT == unix.S_IFDIR
	}
	return runGuard(ctx, e, q, read, local)
}
