package forage

import (
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

// One Go output can have more than one incoming action reference. Keep
// those in the same removal unit even when stored in different buckets.
type goMember struct {
	bucket int
	file   compilerEntry
}
type goUnit struct {
	output  goMember
	actions []goMember
}

func (m *compilerManifest) goUnits(root *fsops.Root, deadline time.Time) ([]goUnit, error) {
	sets := map[string]*goUnit{}
	remaining := 0
	for i := 1; i < len(m.dirs); i++ {
		dir := m.dirs[i]
		for _, f := range dir.files {
			remaining++
			if len(f.name) != 66 {
				return nil, errCompilerChanged
			}
			if strings.HasSuffix(f.name, "-d") {
				if _, ok := sets[f.name[:64]]; ok {
					return nil, errCompilerChanged
				}
				sets[f.name[:64]] = &goUnit{output: goMember{i, f}}
			}
		}
	}
	for i := 1; i < len(m.dirs); i++ {
		dir := m.dirs[i]
		if len(dir.files) == 0 {
			continue
		}
		d, err := root.OpenDir([]byte(dir.name))
		if err != nil {
			return nil, errCompilerChanged
		}
		for _, f := range dir.files {
			if strings.HasSuffix(f.name, "-d") {
				continue
			}
			if !strings.HasSuffix(f.name, "-a") {
				d.Close()
				return nil, errCompilerChanged
			}
			fd, err := f.pin(d, deadline)
			if err != nil {
				d.Close()
				return nil, err
			}
			var data [175]byte
			n, err := unix.Pread(fd, data[:], 0)
			unix.Close(fd)
			match := goAction.FindSubmatch(data[:])
			if err != nil || n != len(data) || match == nil || string(match[1]) != f.name[:64] {
				d.Close()
				return nil, errCompilerChanged
			}
			unit := sets[string(match[2])]
			if unit == nil || len(unit.actions) >= 128 {
				d.Close()
				return nil, errCompilerChanged
			}
			unit.actions = append(unit.actions, goMember{i, f})
		}
		d.Close()
	}
	units := make([]goUnit, 0, len(sets))
	for _, u := range sets {
		if len(u.actions) == 0 {
			return nil, errCompilerChanged
		}
		remaining -= 1 + len(u.actions)
		units = append(units, *u)
	}
	if remaining != 0 || len(units) < 2 {
		return nil, errCompilerChanged
	}
	sort.Slice(units, func(i, j int) bool {
		a, b := units[i].output.file, units[j].output.file
		if a.bytes != b.bytes {
			return a.bytes < b.bytes
		}
		return a.name < b.name
	})
	return units, nil
}

func (m *compilerManifest) clearGo(root *fsops.Root, deadline time.Time) (int64, error) {
	units, err := m.goUnits(root, deadline)
	if err != nil {
		return 0, err
	}
	var total int64
	left := make([]int, len(m.dirs))
	for i, d := range m.dirs {
		left[i] = len(d.files)
	}
	one := func(member goMember) error {
		index := member.bucket
		dir := m.dirs[index]
		if left[index] <= 0 {
			return errCompilerChanged
		}
		dir.files = []compilerEntry{member.file}
		left[index]--
		var continuation *compilerDirectory
		if left[index] > 0 {
			continuation = &m.dirs[index]
		}
		n, err := m.clearSlice(root, dir, deadline, continuation)
		total += n
		return err
	}
	for _, unit := range units {
		if err := m.step.before(); err != nil {
			return total, err
		}
		// Remove references first. A race can leave an orphaned output but
		// must never leave a live index pointing to a removed output.
		for _, a := range unit.actions {
			if err := one(a); err != nil {
				return total, err
			}
		}
		if err := one(unit.output); err != nil {
			return total, err
		}
	}
	for _, f := range m.dirs[0].files {
		if err := m.step.before(); err != nil {
			return total, err
		}
		if err := one(goMember{0, f}); err != nil {
			return total, err
		}
	}
	return total, nil
}
