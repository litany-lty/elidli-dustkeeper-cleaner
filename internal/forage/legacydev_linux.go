package forage

import (
	"golang.org/x/sys/unix"
	"os"
)

// Only review known local filesystems. Real process / app discovery is
// disabled outside the native macOS home.
func legacyLocalVolume(path string) bool {
	var st unix.Statfs_t
	if unix.Statfs(path, &st) != nil {
		return false
	}
	switch uint64(st.Type) {
	case unix.EXT4_SUPER_MAGIC, unix.TMPFS_MAGIC, unix.BTRFS_SUPER_MAGIC, unix.OVERLAYFS_SUPER_MAGIC, unix.XFS_SUPER_MAGIC:
		return true
	}
	return false
}
func legacyLocalStat(info os.FileInfo) bool { return true }
