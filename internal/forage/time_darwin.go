package forage

import (
	"os"
	"syscall"
	"time"
)

func birthTime(info os.FileInfo) time.Time {
	return time.Unix(0, info.Sys().(*syscall.Stat_t).Birthtimespec.Nano())
}

func changeTime(st *syscall.Stat_t) int64 { return st.Ctimespec.Nano() }

func accessTime(st *syscall.Stat_t) time.Time { return time.Unix(0, st.Atimespec.Nano()) }

// Darwin dev_t is signed. Keep its bit pattern identical to fsops and Finder.
func fileDevice(dev int32) uint64 { return uint64(uint32(dev)) }
