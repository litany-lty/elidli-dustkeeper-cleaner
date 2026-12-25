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
