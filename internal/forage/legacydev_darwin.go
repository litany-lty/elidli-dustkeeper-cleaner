package forage

import (
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

func legacyLocalVolume(path string) bool {
	var st unix.Statfs_t
	return unix.Statfs(path, &st) == nil && st.Flags&unix.MNT_LOCAL != 0
}

func legacyLocalStat(info os.FileInfo) bool {
	flags := info.Sys().(*syscall.Stat_t).Flags
	return flags&(unix.UF_IMMUTABLE|unix.UF_APPEND|unix.SF_IMMUTABLE|unix.SF_APPEND|0x40000000) == 0
}
