package forage

import (
	"context"
	"golang.org/x/sys/unix"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unsafe"
)

// These figures describe a group, never a transaction. A clone with a
// remaining ref outside this group cannot be reclaimed by removing this group.
// Absence of a ref is not proof that a snapshot has released the data.
type workExtent struct {
	id, clone            uint64
	bytes, size, private int64
	links, refs          uint32
	all, known           bool
}

func readWorkExtent(fd int, s unix.Stat_t) (a workExtent) {
	a = workExtent{id: s.Ino, bytes: s.Blocks * 512, size: s.Size, links: uint32(s.Nlink)}
	if a.bytes <= 0 || a.links == 0 || s.Mode&unix.S_IFMT != unix.S_IFREG {
		return
	}
	// sys/attr.h. Extended common attributes use the fork bitmap. The
	// final clone reference count is a packed uint32, not an inode link count.
	req := unix.Attrlist{Bitmapcount: unix.ATTR_BIT_MAP_COUNT, Commonattr: unix.ATTR_CMN_RETURNED_ATTRS | unix.ATTR_CMN_FILEID, Forkattr: 0x8 | 0x100 | 0x200 | 0x1000}
	var b struct {
		Length       uint32
		Mask         [5]uint32
		ID           uint64
		Private      int64
		Clone, Flags uint64
		References   uint32
	}
	_, _, err := unix.Syscall6(unix.SYS_FGETATTRLIST, uintptr(fd), uintptr(unsafe.Pointer(&req)), uintptr(unsafe.Pointer(&b)), unsafe.Sizeof(b), unix.FSOPT_ATTR_CMN_EXTENDED, 0)
	if err != 0 || b.Length != 60 || b.Mask != [5]uint32{req.Commonattr, 0, 0, 0, req.Forkattr} || b.ID != s.Ino || b.Private < 0 || b.Private > a.bytes || b.Flags&0x3c != 0 || b.Clone == 0 || b.References == 0 || b.Flags&0x40 != 0 && b.Private > 0 {
		return
	}
	a.clone, a.refs, a.private, a.all, a.known = b.Clone, b.References, b.Private, b.Flags&0x40 != 0, true
	return
}

type usageEntry struct {
	e    workExtent
	seen uint32
}
type usageTally map[uint64]usageEntry

func (t usageTally) add(a workExtent) bool {
	if a.bytes < 0 || a.bytes > 1<<50 || a.id == 0 || a.links == 0 {
		return false
	}
	row := t[a.id]
	if row.seen > 0 && row.e != a {
		return false
	}
	row.e = a
	row.seen++
	if row.seen > a.links {
		return false
	}
	t[a.id] = row
	return true
}
func (t usageTally) result(kind string, complete bool) WorkObservation {
	o := WorkObservation{Kind: kind, Complete: complete, Files: len(t)}
	type cluster struct {
		first workExtent
		count uint32
		bad   bool
	}
	sets := map[uint64]cluster{}
	for _, r := range t {
		a := r.e
		if a.clone == 0 {
			continue
		}
		b := sets[a.clone]
		if b.count == 0 {
			b.first = a
		}
		b.bad = b.bad || !a.known || !a.all || a.private != 0 || a.size != b.first.size || a.bytes != b.first.bytes || a.refs != b.first.refs
		b.count++
		sets[a.clone] = b
	}
	for _, r := range t {
		a := r.e
		if a.bytes > 1<<52-o.Allocated {
			return WorkObservation{Kind: kind}
		}
		o.Allocated += a.bytes
		b := sets[a.clone]
		switch {
		case a.links > 1:
			o.Linked += a.bytes
			if complete && a.links > r.seen {
				o.OutsideLinks += a.bytes
			} else if complete && a.links == r.seen && a.known && a.private > 0 && !a.all {
				o.InsidePrivate += a.private
			}
		case !a.known:
			o.Unknown += a.bytes
		case a.all:
			o.Shared += a.bytes
			if complete && !b.bad && b.count < a.refs {
				o.OutsideClones += a.bytes
			}
		default:
			o.Private += a.private
			o.Unknown += a.bytes - a.private
		}
	}
	return o
}

// Bound every tree, require a normal same-device directory chain and reject
// an incomplete enumeration as proof of outside references. No content is read.
func (r *workRun) usage(root, kind string, limit int) WorkObservation {
	tally := usageTally{}
	n := 0
	var visit func(string, int) bool
	visit = func(dir string, depth int) bool {
		if depth > 18 || r.stop() || protectedBy(r.e.userAvoid, dir, false) {
			return false
		}
		d, err := (directoryScope{dev: r.dev}).read(dir, nil, 0)
		if err != nil {
			return false
		}
		defer d.Close()
		if !goalLocalFolder(dir, d.st.Ino) {
			return false
		}
		complete := true
		for name := range d.entries(256, r.stop) {
			n++
			if n > limit || r.stop() {
				return false
			}
			var s unix.Stat_t
			if unix.Fstatat(d.fd, name, &s, unix.AT_SYMLINK_NOFOLLOW) != nil || s.Dev != r.dev {
				return false
			}
			path := filepath.Join(dir, name)
			switch s.Mode & unix.S_IFMT {
			case unix.S_IFLNK:
				continue // Never traverse alias targets or count link text.
			case unix.S_IFDIR:
				if !visit(path, depth+1) {
					complete = false
				}
				if n > limit {
					return false
				}
			case unix.S_IFREG:
				if s.Uid != d.st.Uid || s.Flags&0x40000000 != 0 || s.Blocks < 0 || s.Blocks > 1<<41 || protectedBy(r.e.userAvoid, path, false) {
					complete = false
					continue
				}
				file, err := unix.Openat(d.fd, name, goalRead, 0)
				if err != nil {
					complete = false
					continue
				}
				var now unix.Stat_t
				a := readWorkExtent(file, s)
				ok := unix.Fstat(file, &now) == nil && now.Ino == s.Ino && now.Dev == s.Dev && now.Ctim == s.Ctim && now.Nlink == s.Nlink && now.Blocks == s.Blocks
				unix.Close(file)
				if !ok || !tally.add(a) {
					complete = false
				}
			default:
				complete = false
			}
		}
		return complete && d.err == nil && stableEvidence(dir, d.st)
	}
	ok := visit(root, 0)
	return tally.result(kind, ok)
}
func (r *workRun) observe(o WorkObservation) {
	if o.Files == 0 || o.Allocated == 0 {
		return
	}
	if len(r.report.Observations) >= 96 {
		r.report.Limited = true
		return
	}
	r.report.Observations = append(r.report.Observations, o)
}

var browserCloneRoot = regexp.MustCompile(`^[A-Za-z0-9.-]{1,100}\.code_sign_clone$`)

func (r *workRun) browserClones() {
	if r.only != "" || r.stop() {
		return
	}
	if _, real := r.e.Sys.(realSystem); !real {
		return
	}
	if h, err := os.UserHomeDir(); err != nil || h != r.e.Home {
		return
	}
	ctx, cancel := context.WithTimeout(r.ctx, 1500*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/getconf", "DARWIN_USER_TEMP_DIR")
	buf, err := cmd.Output()
	if err != nil || len(buf) > 512 {
		return
	}
	p := filepath.Clean(strings.TrimSpace(string(buf)))
	if strings.HasPrefix(p, "/var/folders/") {
		p = "/private" + p
	}
	if !strings.HasPrefix(p, "/private/var/folders/") || filepath.Base(p) != "T" || len(strings.Split(p, "/")) != 7 {
		return
	}
	x := filepath.Join(filepath.Dir(p), "X")
	d, err := (directoryScope{dev: r.dev, forbidMode: 0022}).read(x, nil, 256)
	if err != nil {
		return
	}
	d.Close()
	count := 0
	for _, n := range d.names {
		if !browserCloneRoot.MatchString(n) {
			continue
		}
		if count >= 4 || r.stop() {
			r.report.Limited = true
			return
		}
		count++
		o := r.usage(filepath.Join(x, n), "clones", 80000)
		o.State = "system"
		r.observe(o)
	}
}
