package forage

import (
	"os"
	"syscall"
	"time"
)

func birthTime(os.FileInfo) time.Time { return time.Time{} }

func changeTime(st *syscall.Stat_t) int64 { return st.Ctim.Nano() }

func accessTime(st *syscall.Stat_t) time.Time { return time.Unix(0, st.Atim.Nano()) }

func fileDevice(dev uint64) uint64 { return dev }
