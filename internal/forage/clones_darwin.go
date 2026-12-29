package forage

import (
	"fmt"
	"os"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Use macOS's own clone and private-size attributes. Equal names or sizes
// are not evidence of sharing. Only coalesce fully shared data streams on
// the home volume, and only within the files displayed by this inventory.
func annotateClones(items []DiskItem, deadline time.Time) {
	const (
		privateSize     = 0x00000008 // ATTR_CMNEXT_PRIVATESIZE
		cloneID         = 0x00000100 // ATTR_CMNEXT_CLONEID
		extFlags        = 0x00000200 // ATTR_CMNEXT_EXT_FLAGS
		sharesAllBlocks = 0x40       // EF_SHARES_ALL_BLOCKS
	)
	req := unix.Attrlist{
		Bitmapcount: unix.ATTR_BIT_MAP_COUNT,
		Commonattr:  unix.ATTR_CMN_RETURNED_ATTRS | unix.ATTR_CMN_FILEID,
		Forkattr:    privateSize | cloneID | extFlags,
	}
	for i := range items {
		item := &items[i]
		if time.Now().After(deadline) {
			return
		}
		if !plainPath(item.Path, false) {
			continue
		}
		info, err := os.Lstat(item.Path)
		if err != nil || !info.Mode().IsRegular() || diskBytes(info) != item.Bytes {
			continue
		}
		path, err := unix.BytePtrFromString(item.Path)
		if err != nil {
			continue
		}
		// Attribute order from sys/attr.h. The length and returned bitmaps
		// consume 24 bytes, followed by four aligned 64-bit fields.
		var data struct {
			Size     uint32
			Returned [5]uint32
			Inode    uint64
			Private  int64
			Clone    uint64
			Flags    uint64
		}
		_, _, errno := unix.Syscall6(unix.SYS_GETATTRLIST, uintptr(unsafe.Pointer(path)),
			uintptr(unsafe.Pointer(&req)), uintptr(unsafe.Pointer(&data)), unsafe.Sizeof(data),
			unix.FSOPT_ATTR_CMN_EXTENDED|unix.FSOPT_NOFOLLOW, 0)
		if errno != 0 || uintptr(data.Size) != unsafe.Sizeof(data) || data.Returned[0]&unix.ATTR_CMN_FILEID == 0 ||
			data.Returned[4] != req.Forkattr || data.Inode != filePrint(item.Path, info).Inode || data.Private < 0 || data.Private >= item.Bytes {
			continue
		}
		if data.Flags&sharesAllBlocks != 0 && data.Clone != 0 && data.Private == 0 {
			item.CloneGroup = fmt.Sprintf("%x", data.Clone)
			item.Reason = "APFS 已共享全部数据块，单独删除这份文件预计无法释放空间。"
		} else {
			item.Reason = "系统报告独占 " + HumanBytes(data.Private) + "，其余空间可能由副本或快照共享。"
		}
	}
}
