package forage

import (
	"encoding/binary"
	"errors"
	"iter"
	"os"
	"runtime"
	"strings"
	"unicode"
	"unicode/utf8"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Darwin packs the returned attribute bitmap first. Invalid attributes are
// padded, except that directory entries omit all file-only fields. Never
// treat an unknown layout or a partial return as an exclusive allocation.
const (
	vmCommon    = unix.ATTR_CMN_RETURNED_ATTRS | unix.ATTR_CMN_NAME | unix.ATTR_CMN_DEVID | unix.ATTR_CMN_OBJTYPE | unix.ATTR_CMN_CRTIME | unix.ATTR_CMN_MODTIME | unix.ATTR_CMN_CHGTIME | unix.ATTR_CMN_ACCTIME | unix.ATTR_CMN_OWNERID | unix.ATTR_CMN_FLAGS | unix.ATTR_CMN_FILEID
	vmFile      = unix.ATTR_FILE_LINKCOUNT | unix.ATTR_FILE_TOTALSIZE | unix.ATTR_FILE_ALLOCSIZE
	vmExtra     = 0x8 | 0x100 | 0x200 // PRIVATESIZE, CLONEID, EXT_FLAGS
	vmRegular   = 1
	vmDirectory = 2
)

// Directory enumeration and subsequent reads use the same APFS generation.
// Keep the nanoseconds as well as the seconds used for age calculations.
// A same-size replacement within a single second invalidates a comparison.
type fileGeneration struct {
	birth, mod, change int64
}

func (g fileGeneration) valid() bool {
	return min(g.birth, g.mod, g.change) >= 0 && max(g.birth, g.mod, g.change) < 1e9
}

func generationOf(s unix.Stat_t) fileGeneration {
	return fileGeneration{s.Btim.Nsec, s.Mtim.Nsec, s.Ctim.Nsec}
}

type volumeEntry struct {
	generation                 fileGeneration
	name                       string
	inode                      uint64
	uid, flags, kind, links    uint32
	dev                        int32
	birth, mod, change, access int64
	alloc, private, logical    int64
	certain                    bool
}

func volumeBulk(fd int, buf []byte) (int, error) {
	if len(buf) < 1024 {
		return 0, unix.EINVAL
	}
	a := unix.Attrlist{Bitmapcount: unix.ATTR_BIT_MAP_COUNT, Commonattr: vmCommon, Fileattr: vmFile, Forkattr: vmExtra}
	n, _, err := unix.Syscall6(unix.SYS_GETATTRLISTBULK, uintptr(fd), uintptr(unsafe.Pointer(&a)), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), unix.FSOPT_ATTR_CMN_EXTENDED|0x08, 0)
	runtime.KeepAlive(a)
	runtime.KeepAlive(buf)
	if err != 0 {
		return 0, err
	}
	if n > uintptr(len(buf)/24) {
		return 0, unix.EINVAL
	}
	return int(n), nil
}

// A directory owns its descriptor until the last consumer finishes. A bad
// length terminates the stream. A missing attribute invalidates only its row.
// Stop is polled between pages, so a round-robin reader can resume the same
// descriptor without counting a partial page twice.
type observedDirectory struct {
	fd  int
	st  unix.Stat_t
	err error
}

func (d observedDirectory) current() bool { return d.err == nil && d.sameGeneration() }

func (d observedDirectory) sameGeneration() bool {
	var now unix.Stat_t
	return unix.Fstat(d.fd, &now) == nil && d.st.Ctim == now.Ctim &&
		d.st.Dev == now.Dev && d.st.Ino == now.Ino
}

func (d *observedDirectory) records(buf []byte, stop func() bool) iter.Seq2[volumeEntry, bool] {
	return func(yield func(volumeEntry, bool) bool) {
		for !stop() {
			count, err := volumeBulk(d.fd, buf)
			if err != nil || count == 0 {
				d.err = err
				return
			}
			data := buf
			for range count {
				if len(data) < 24 {
					d.err = unix.EINVAL
					return
				}
				n := int(binary.LittleEndian.Uint32(data))
				if n < 24 || n > len(data) {
					d.err = unix.EINVAL
					return
				}
				if !yield(volumeParse(data[:n])) {
					return
				}
				data = data[n:]
			}
		}
		d.err = unix.ECANCELED
	}
}

// No-follow, current-user directories only. Shared-volume inventory uses
// its own explicit root permission and passes an already pinned descriptor.
var errExcludedDirectory = errors.New("目录不在本次检查范围内")

type directoryScope struct {
	dev            int32
	reserved, seen map[uint64]bool
	forbidMode     uint16
	forbidFlags    uint32
}

func (s directoryScope) open(path string, expected uint64) (observedDirectory, error) {
	fd, err := unix.Open(path, goalDir, 0)
	if err != nil {
		return observedDirectory{}, err
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Dev != s.dev || st.Uid != uint32(os.Getuid()) || st.Mode&unix.S_IFMT != unix.S_IFDIR ||
		st.Ino == 0 || expected != 0 && expected != st.Ino || s.reserved[st.Ino] || s.seen[st.Ino] ||
		st.Mode&s.forbidMode != 0 || st.Flags&(unix.SF_DATALESS|s.forbidFlags) != 0 {
		unix.Close(fd)
		return observedDirectory{st: st}, errExcludedDirectory
	}
	if s.seen != nil {
		s.seen[st.Ino] = true
	}
	return observedDirectory{fd: fd, st: st}, nil
}

func volumeName(s string) bool {
	if len(s) == 0 || len(s) > 768 || s == "." || s == ".." || !utf8.ValidString(s) || strings.TrimSpace(s) != s {
		return false
	}
	return strings.IndexFunc(s, func(c rune) bool { return c == '/' || c == ':' || unicode.IsControl(c) || unicode.In(c, unicode.Cf) }) < 0
}
func volumeParse(b []byte) (volumeEntry, bool) {
	var r volumeEntry
	le := binary.LittleEndian
	if len(b) < 120 || int(le.Uint32(b)) != len(b) || le.Uint32(b[4:]) != vmCommon {
		return r, false
	}
	pos := 24 + int(le.Uint32(b[24:]))
	length := int(le.Uint32(b[28:]))
	r.kind = le.Uint32(b[36:])
	end := 120
	if r.kind == vmRegular {
		end = 164
	}
	if pos < end || pos > len(b) || length < 2 || length > len(b)-pos || b[pos+length-1] != 0 {
		return r, false
	}
	r.name = string(b[pos : pos+length-1])
	if !volumeName(r.name) {
		return r, false
	}
	r.dev = int32(le.Uint32(b[32:]))
	r.generation = fileGeneration{int64(le.Uint64(b[48:])), int64(le.Uint64(b[64:])), int64(le.Uint64(b[80:]))}
	r.birth = int64(le.Uint64(b[40:]))
	r.mod = int64(le.Uint64(b[56:]))
	r.change = int64(le.Uint64(b[72:]))
	r.access = int64(le.Uint64(b[88:]))
	r.uid = le.Uint32(b[104:])
	r.flags = le.Uint32(b[108:])
	r.inode = le.Uint64(b[112:])
	if r.inode == 0 {
		return r, false
	}
	if r.kind != vmRegular {
		return r, true
	}
	if le.Uint32(b[16:]) != vmFile {
		return r, false
	}
	r.links = le.Uint32(b[120:])
	r.logical = int64(le.Uint64(b[124:]))
	r.alloc = int64(le.Uint64(b[132:]))
	if r.links < 1 || r.alloc < 0 || r.logical < 0 {
		return r, false
	}
	p := int64(le.Uint64(b[140:]))
	clone, ext := le.Uint64(b[148:]), le.Uint64(b[156:])
	r.certain = le.Uint32(b[20:]) == vmExtra && p >= 0 && p <= r.alloc && clone != 0 && ext&0x3c == 0 && !(ext&0x40 != 0 && p != 0)
	if r.certain {
		r.private = p
	}
	return r, true
}
