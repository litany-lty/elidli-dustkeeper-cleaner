package forage

import (
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"dustkeeper/internal/domain"
	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

const metalIndex = "archiveUsage.db"

type metalNode struct {
	token domain.ChangeToken
	inode uint64
	bytes int64 // allocated file blocks only, never directory sizes
}

// reviewOne has already checked owner exclusions on both complete trees.
// Use descriptor-relative no-follow metadata only. Never read the archives.
func metalInventory(path string, device uint64, deadline time.Time) map[string]metalNode {
	if time.Now().After(deadline) || !plainPath(path, false) {
		return nil
	}
	root, err := fsops.OpenRoot(filepath.Dir(path))
	if err != nil {
		return nil
	}
	defer root.Close()
	if root.Dev() != device {
		return nil
	}
	parent, err := root.OpenDir(nil)
	if err != nil {
		return nil
	}
	defer parent.Close()

	nodes := map[string]metalNode{}
	uid := uint32(os.Getuid())
	var walk func(*fsops.Dir, string, string, int) bool
	walk = func(parent *fsops.Dir, name, rel string, depth int) bool {
		if time.Now().After(deadline) || len(nodes) >= 8192 {
			return false
		}
		id, tok, blocked, err := parent.StatEntryWithBlocked(name)
		if err != nil || blocked || tok.UID != uid || id.Device != device || tok.Mode&0400 == 0 {
			return false
		}
		node := metalNode{token: tok, inode: id.Inode}
		if depth == 2 {
			if id.Kind != "regular" || tok.NLink != 1 || tok.Size <= 0 {
				return false
			}
			if filepath.Dir(rel) == metalIndex {
				if name != "data.mdb" && name != "lock.mdb" {
					return false
				}
			} else if !metalFile.MatchString(name) {
				return false
			}
			var st unix.Stat_t
			if unix.Fstatat(parent.DirFD(), name, &st, unix.AT_SYMLINK_NOFOLLOW) != nil ||
				fileDevice(st.Dev) != device || uint64(st.Ino) != id.Inode || st.Size != tok.Size ||
				st.Ctim.Nano() != tok.CTimeNS || st.Blocks <= 0 || st.Blocks > (1<<63-1)/512 {
				return false
			}
			node.bytes = st.Blocks * 512
			nodes[rel] = node
			return true
		}
		if id.Kind != "directory" || tok.Mode&0100 == 0 || depth == 1 && name != metalIndex && !metalSlot.MatchString(name) {
			return false
		}
		nodes[rel] = node
		d, err := root.OpenDir([]byte(filepath.Join(filepath.Base(path), rel)))
		if err != nil {
			return false
		}
		defer d.Close()
		check, current, err := d.Stat()
		if err != nil || !id.Equal(check) || current != tok {
			return false
		}
		entries, err := d.Readdir(8193 - len(nodes))
		if err != nil && err != io.EOF || len(entries) == 0 || len(entries)+len(nodes) > 8192 {
			return false
		}
		for _, entry := range entries {
			if !walk(d, entry.Name(), filepath.Join(rel, entry.Name()), depth+1) {
				return false
			}
		}
		check, current, err = d.Stat()
		return err == nil && id.Equal(check) && current == tok
	}
	if !walk(parent, filepath.Base(path), "", 0) {
		return nil
	}
	// Reject partial pairs, an incomplete usage index, or a single file family.
	types := map[string]bool{}
	for rel, n := range nodes {
		if n.bytes == 0 {
			continue
		}
		if filepath.Dir(rel) == metalIndex {
			if nodes[metalIndex+"/data.mdb"].bytes == 0 || nodes[metalIndex+"/lock.mdb"].bytes == 0 {
				return nil
			}
			continue
		}
		base := strings.TrimSuffix(rel, filepath.Ext(rel))
		if nodes[base+".list"].bytes == 0 || nodes[base+".data"].bytes == 0 {
			return nil
		}
		types[metalFile.FindStringSubmatch(filepath.Base(rel))[1]] = true
	}
	if len(types) != 2 || time.Now().After(deadline) {
		return nil
	}
	return nodes
}

// metalDetail only explains a held, changed Blender entry. Matching names
// and lengths cannot show that a pair has the same payload or is a backup.
func metalDetail(v Entry, b Bite, deadline time.Time) (string, []ReviewEvidence) {
	if b.Print.Tree == "" || b.Print.Path != b.Orig || !b.Print.IsDir || b.Print.Inode == 0 || v.EatenAt.IsZero() ||
		b.Gone || b.PendingTo != "" || b.RestoredTo != "" || b.Bytes <= 0 || b.Bytes != v.Bytes || overlaps(b.Stored, b.Orig) ||
		filepath.Base(b.Orig) != "com.apple.metal" || filepath.Base(filepath.Dir(b.Orig)) != "org.blenderfoundation.blender" {
		return "", nil
	}
	old := metalInventory(b.Stored, b.Print.Device, deadline)
	if old == nil || old[""].inode != b.Print.Inode {
		return "", nil
	}
	fresh := metalInventory(b.Orig, b.Print.Device, deadline)
	if fresh == nil || fresh[""].inode == b.Print.Inode {
		return "", nil
	}
	var oldPairs, newPairs, shared, different, changedIndex, changedData, changedList int
	for rel := range fresh {
		if filepath.Ext(rel) == ".data" {
			newPairs++
		}
	}
	var details []ReviewEvidence
	remaining := b.Bytes
	var changedBytes int64
	groups := map[string]int64{}
	counts := map[string]int{}
	for _, rel := range slices.Sorted(maps.Keys(old)) {
		node := old[rel]
		if node.bytes == 0 {
			continue
		}
		if node.bytes > remaining || time.Now().After(deadline) {
			return "", nil
		}
		remaining -= node.bytes
		dir := filepath.Dir(rel)
		if base, ok := strings.CutSuffix(rel, ".data"); ok {
			oldPairs++
			if other, exists := fresh[rel]; exists {
				shared++
				if other.token.Size != node.token.Size || fresh[base+".list"].token.Size != old[base+".list"].token.Size {
					different++
				}
			}
		}
		if !time.Unix(0, node.token.CTimeNS).After(v.EatenAt) {
			groups[dir] += node.bytes
			counts[dir]++
			continue
		}
		changedBytes += node.bytes
		var label string
		switch {
		case dir == metalIndex:
			label = "使用索引"
			changedIndex++
		case filepath.Ext(rel) == ".list":
			label = "编译清单"
			changedList++
		default:
			label = "编译数据"
			changedData++
		}
		when := "修改时间未晚于暂存"
		if time.Unix(0, node.token.MTimeNS).After(v.EatenAt) {
			when = "修改时间也晚于暂存"
		}
		details = append(details, ReviewEvidence{Kind: "metal_changed", Path: filepath.Join(b.Stored, rel), Bytes: node.bytes,
			Reason: label + "的状态时间晚于暂存，" + when + "。"})
	}
	if remaining != 0 || len(details) == 0 ||
		!maps.Equal(fresh, metalInventory(b.Orig, b.Print.Device, deadline)) ||
		!maps.Equal(old, metalInventory(b.Stored, b.Print.Device, deadline)) {
		return "", nil
	}
	for _, dir := range slices.Sorted(maps.Keys(groups)) {
		kind, label := "metal_pairs", "编译数据和清单中的"
		if dir == metalIndex {
			kind, label = "metal_index", "使用索引中的"
		}
		details = append(details, ReviewEvidence{Kind: kind, Path: filepath.Join(b.Stored, dir), Bytes: groups[dir],
			Reason: fmt.Sprintf("仅计%s %d 个状态时间未晚于暂存的文件。", label, counts[dir])})
	}
	if time.Now().After(deadline) {
		return "", nil
	}
	why := fmt.Sprintf("暂存后状态时间有变化的文件包括编译数据 %d 个、编译清单 %d 个、使用索引 %d 个，合计 %s。"+
		"暂存目录与原位置的 Metal 目录分别有 %d 对和 %d 对编译文件，相对路径相同的有 %d 对，其中 %d 对长度不同。"+
		"未比对内容，无法确认原件未变或已有相同副本，保留整组。",
		changedData, changedList, changedIndex, displaySize(changedBytes), oldPairs, newPairs, shared, different)
	return why, details
}
