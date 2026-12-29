package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

// Metadata is context only. Never open Python sources, bytecode, RECORD,
// certificates or environment configuration and never add these to evidence.
type pythonDetail struct {
	scripts, cache int64
	versions       int
}

func (p *pythonDetail) observe(dirs [2]*fsops.Dir, item os.DirEntry, depth int) {
	n := item.Name()
	if !pythonLibName.MatchString(n) || unsafeLibName.MatchString(n) || !duplicateNameOK(n, item.IsDir()) {
		return
	}
	ext := filepath.Ext(n)
	dist := depth == 3 && item.IsDir() && strings.HasSuffix(n, ".dist-info") && strings.Contains(n, "-")
	if !dist && (!item.Type().IsRegular() || ext != ".py" && ext != ".pyc" && ext != ".pyi") {
		return
	}
	var size, allocated int64
	for i, d := range dirs {
		id, t, blocked, err := d.StatEntryWithBlocked(n)
		if err != nil || blocked || t.UID != uint32(os.Getuid()) || t.Mode&0400 == 0 || t.Mode&0002 != 0 {
			return
		}
		dev, err := d.Dev()
		if err != nil || dev != id.Device {
			return
		}
		if dist {
			if id.Kind != "directory" {
				return
			}
			continue
		}
		if id.Kind != "regular" || t.Size <= 0 || t.NLink != 1 || i == 1 && t.Size != size {
			return
		}
		if i == 0 {
			var st unix.Stat_t
			if unix.Fstatat(d.DirFD(), n, &st, unix.AT_SYMLINK_NOFOLLOW) != nil || st.Ino != id.Inode || st.Size != t.Size || st.Blocks <= 0 || st.Blocks > 1<<30 {
				return
			}
			allocated, size = st.Blocks*512, t.Size
		}
	}
	if dist {
		p.versions++
	} else if ext == ".pyc" {
		p.cache += allocated
	} else {
		p.scripts += allocated
	}
}
func (p pythonDetail) note(left int64) string {
	note := ""
	if p.versions > 0 {
		note = fmt.Sprintf("两处有 %d 个同名的包版本目录。", p.versions)
	}
	var parts []string
	if p.scripts > 0 {
		parts = append(parts, "脚本及类型声明 "+displaySize(p.scripts))
	}
	if p.cache > 0 {
		parts = append(parts, "字节码 "+displaySize(p.cache))
	}
	if len(parts) > 0 && p.scripts+p.cache <= left {
		note += "未核实部分中，" + strings.Join(parts, "、") + " 仅确认路径和大小一致。"
	}
	return note
}
