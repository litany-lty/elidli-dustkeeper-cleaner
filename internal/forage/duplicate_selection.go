package forage

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// The display set and fingerprint set must describe exactly the same
// distinct, disjoint members, even on a case-insensitive volume.
func validDuplicateGroup(c Candidate) bool {
	if c.KeepPrint == nil {
		return len(c.DuplicateFiles) == 0 && !c.KeepLocked // menu predating per-file review
	}
	if c.KeepPrint.Path != c.KeepPath || len(c.DuplicateFiles) != len(c.Paths)+1 {
		return false
	}
	members := map[string]string{}
	for _, file := range c.DuplicateFiles {
		key := pathKey(file.Path)
		if file.Bytes < 0 || !filepath.IsAbs(file.Path) || filepath.Clean(file.Path) != file.Path || members[key] != "" {
			return false
		}
		members[key] = file.Path
	}
	for _, fp := range append([]Fingerprint{*c.KeepPrint}, c.Prints...) {
		key := pathKey(fp.Path)
		if fp.Path == "" || members[key] != fp.Path || fp.Tree == "" || fp.Inode == 0 {
			return false
		}
		for dir := filepath.Dir(key); dir != "/"; dir = filepath.Dir(dir) {
			if members[dir] != "" {
				return false
			}
		}
	}
	for i, p := range c.Paths {
		if c.Prints[i].Path != p || p == c.KeepPath {
			return false
		}
		delete(members, pathKey(p))
	}
	return len(members) == 1
}

// Keep the menu ID as the one-use authorization for the entire group.
// None of the paths supplied by the caller can introduce a new member.
func selectDuplicates(c Candidate, choice DuplicateChoice, home string) (Candidate, error) {
	invalid := errors.New("请从当前重复组选择一份保留件和至少一份不同的副本")
	if c.Kind != KindDuplicate || c.KeepPrint == nil || len(choice.Paths) == 0 || c.KeepLocked && choice.KeepPath != c.KeepPath {
		return Candidate{}, invalid
	}
	prints := map[string]Fingerprint{c.KeepPath: *c.KeepPrint}
	for i, p := range c.Paths {
		prints[p] = c.Prints[i]
	}
	keep, ok := prints[choice.KeepPath]
	if !ok {
		return Candidate{}, invalid
	}
	selected := map[string]bool{}
	c.Paths, c.Prints = nil, nil
	for _, p := range choice.Paths {
		fp, ok := prints[p]
		if !ok || selected[p] || overlaps(p, keep.Path) {
			return Candidate{}, invalid
		}
		selected[p] = true
		c.Paths = append(c.Paths, fp.Path)
		c.Prints = append(c.Prints, fp)
	}
	c.KeepPath, c.KeepPrint = keep.Path, &keep
	c.Bytes = selectedDuplicateBytes(c.DuplicateFiles, selected)
	c.describeDuplicates(home, slices.ContainsFunc(c.DuplicateFiles, func(file DuplicateFile) bool { return file.CloneGroup != "" }))
	return c, nil
}

// A clone group still represented by ANY unselected file is retained,
// even when that file is not the nominated keeper.
func selectedDuplicateBytes(files []DuplicateFile, selected map[string]bool) int64 {
	counted := map[string]bool{}
	for _, file := range files {
		if !selected[file.Path] && file.CloneGroup != "" {
			counted[file.CloneGroup] = true
		}
	}
	var bytes int64
	for _, file := range files {
		if !selected[file.Path] || counted[file.CloneGroup] {
			continue
		}
		bytes += file.Bytes
		if file.CloneGroup != "" {
			counted[file.CloneGroup] = true
		}
	}
	return bytes
}

// Only the original top-level folder groups and shallow ordinary files
// from Desktop/Downloads can be reconsidered. Check parent markers again:
// a file's fingerprint does not change when a project is initialized.
func (env *Env) duplicateLocation(fp Fingerprint) bool {
	p := fp.Path
	if !env.insideHome(p) || env.isProtected(p) || !plainPath(p, false) ||
		!duplicateNameOK(filepath.Base(p), fp.IsDir) || env.inCheckout(p) || !locallyAvailable(p) {
		return false
	}
	if _, err := os.Lstat(p + ".aria2"); !os.IsNotExist(err) {
		return false
	}
	parts := strings.Split(p[len(env.Home)+1:], "/")
	if len(parts) < 2 || len(parts) > duplicateDepth+2 || (parts[0] != "Desktop" && parts[0] != "Downloads") {
		return false
	}
	if fp.IsDir {
		return len(parts) == 2 && !env.duplicateProject(p)
	}
	if len(parts) > 2 && fp.Size < renamedDuplicateMin {
		return false
	}
	dir := env.rel(parts[0])
	for _, part := range parts[1 : len(parts)-1] {
		dir = filepath.Join(dir, part)
		if !projectDirectory(part) || !duplicateNameOK(part, true) || !locallyAvailable(dir) || env.duplicateProject(dir) {
			return false
		}
	}
	return true
}

// Selected members go through checkStillFood before the first move. Bind
// the rest of the group to the same snapshot as well, including a former
// keeper which was neither chosen nor nominated as the new keeper.
func (env *Env) retainedDuplicateRisk(original, selected Candidate) string {
	if original.KeepPrint == nil {
		return "" // Legacy menus still require full content verification.
	}
	moving := map[string]bool{}
	for _, p := range selected.Paths {
		moving[p] = true
	}
	for _, fp := range append([]Fingerprint{*original.KeepPrint}, original.Prints...) {
		if moving[fp.Path] {
			continue
		}
		if !env.duplicateLocation(fp) || env.choices.Paths[fp.Path].LastID == original.ID {
			return "重复组中的位置已变化或受保护，请重新扫描"
		}
		m := env.measurePath(fp.Path, time.Now().Add(15*time.Second), nil)
		if !m.Complete || !fp.matches(m.Print) || m.Links || m.Unsafe != "" || m.HasUserState || len(m.Repos) > 0 {
			return "保留件或未选副本已变化，请重新扫描"
		}
		if why := env.activityRisk(fp.Path, fp.IsDir, activeWindow); why != "" {
			return why
		}
	}
	return ""
}
