package forage

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"time"
)

// Automatic paths share the same proof even when free space is critical.
// A location, a recognized suffix or an elapsed timer alone is insufficient.
func (e *Env) verifiedCache(origin, path string, m Measure, deadline time.Time) bool {
	rel, err := filepath.Rel(e.Home, origin)
	if err != nil || !e.insideHome(origin) || !m.Complete || m.Files == 0 || m.Print.Tree == "" || m.Print.Path != path || !m.Print.IsDir || m.Unsafe != "" || m.Links || m.otherOwner || m.HasUserState || m.UnknownContent || len(m.Repos) != 0 || time.Now().After(deadline) {
		return false
	}
	switch cacheFormatFor(rel) {
	case goBuild:
		layout, recent := readCompilerLayout(e, filepath.Dir(path), path, true, deadline)
		return (path != origin || !recent) && layout.Kind == "go_build" && layout.Bytes == m.Bytes && new(archiveProof).goOutputs(path, deadline)
	case cyclesKernels:
		return renewMetalLibraries(path, m.Files, deadline)
	case pythonBytecode:
		// measureTree with pythonBytecode has validated every pyc header.
		return true
	}
	return false
}

// Never recursively sweep a directory in an automated job. Seal the list
// before validation, then remove only these objects in reverse tree order.
// A new child survives, even if it appears during the last unlink.
func (e *Env) removeVerifiedCache(b *Bite, m Measure, g *autoGrant, l *Ledger) error {
	stop := errors.New("缓存内容、占用或授权有变化，已停止处理")
	manual := g == nil && e.step != nil
	if !manual && g == nil {
		return stop
	}
	deadline := time.Now().Add(15 * time.Second)
	root, err := os.OpenRoot(filepath.Dir(b.Stored))
	if err != nil {
		return err
	}
	defer root.Close()
	var list []Fingerprint
	err = fs.WalkDir(root.FS(), filepath.Base(b.Stored), func(path string, d fs.DirEntry, err error) error {
		if err != nil || len(list) >= 65536 || time.Now().After(deadline) {
			return stop
		}
		info, err := root.Lstat(path)
		if err != nil || (!info.Mode().IsRegular() && !info.IsDir()) {
			return stop
		}
		list = append(list, filePrint(path, info))
		return nil
	})
	if err != nil || !manual && !e.verifiedCache(b.Orig, b.Stored, m, deadline) {
		return stop
	}
	guard := e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.ledgerPath()}, deadline, func() bool {
		return (manual || g.current(e.Config)) && !e.Config.held(filepath.Base(filepath.Dir(b.Stored)))
	})
	rel, err := filepath.Rel(e.Home, b.Orig)
	if err != nil {
		return stop
	}
	if e.activityRisk(b.Stored, true, activeWindow) != "" {
		return stop
	}
	if manual {
		if err := e.step.before(); err != nil {
			return err
		}
		if e.step.verifyKeeper != nil && !e.step.verifyKeeper() {
			return errCareChanged
		}
		e.step.total = m.Files
	}
	final := measureTree(b.Stored, deadline, nil, cacheFormatFor(rel), nil)
	if !final.Complete || !m.Print.matches(final.Print) || final.Bytes != m.Bytes || !manual && !g.permits(e, l, b) || guard() != nil {
		return stop
	}
	for i := len(list) - 1; i >= 0; i-- {
		want := list[i]
		info, err := root.Lstat(want.Path)
		if err != nil || !want.sameObject(filePrint(want.Path, info)) || !want.IsDir && !want.matches(filePrint(want.Path, info)) || guard() != nil {
			return stop
		}
		if err := root.Remove(want.Path); err != nil {
			return err
		}
		if !manual && g.guard != nil && !want.IsDir {
			g.guard.partial += diskBytes(info)
		}
		if manual && !want.IsDir {
			e.step.counted()
			e.step.removedFilesBytes += diskBytes(info)
		}
	}
	return nil
}
