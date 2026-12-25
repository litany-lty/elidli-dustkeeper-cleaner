package forage

import (
	"os"
	"syscall"
	"time"
)

func birthTime(os.FileInfo) time.Time { return time.Time{} }

func changeTime(st *syscall.Stat_t) int64 { return st.Ctim.Nano() }
