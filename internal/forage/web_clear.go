package forage

import (
	"errors"
	"path/filepath"
	"slices"
	"time"

	"dustkeeper/internal/fsops"
)

var errWebBusy = errors.New("应用正在使用数据，或无法确认占用。请先退出对应应用后再检查")

// No user-supplied filename or history path reaches this function. The
// source was just rebuilt under lock from the active grant’s fixed roots. Both the reference index and the anchor must survive.
func (e *Env) finishWeb(s *webSet, deadline time.Time, grant string, l *Ledger, check func() error) (removed int64, issue error) {
	if s == nil || len(s.items) == 0 || len(s.items) > webBatchLimit || s.bytes <= 0 || !careReady(l) || time.Now().After(deadline) {
		return 0, errCareChanged
	}
	if !slices.Contains(e.webLocations(deadline), s.loc) {
		return 0, errCareChanged
	}
	auto := grant != ""
	if e.profileScripts && (!auto || e.watchConsent() != grant || s.loc.http) {
		return 0, errCareChanged
	}
	var witnesses []Fingerprint
	for p := filepath.Dir(s.loc.path); ; p = filepath.Dir(p) {
		if !contains(s.loc.app, p) {
			return 0, errCareChanged
		}
		fp, err := fingerprint(p)
		if err != nil || !fp.IsDir {
			return 0, errCareChanged
		}
		witnesses = append(witnesses, fp)
		if p == s.loc.app {
			break
		}
	}
	valid := func() bool {
		for _, want := range witnesses {
			fp, err := fingerprint(want.Path)
			if err != nil || !fp.matches(want) {
				return false
			}
		}
		return (!auto || e.watchConsent() == grant) && e.webIdentityCurrent(s)
	}
	paths := []string{e.configPath(), e.preferencesPath(), e.ledgerPath(), e.webObservationPath()}
	if auto {
		paths = append(paths, e.webHistoryPath())
	}
	guard := e.changeGuard(paths, deadline, valid)
	if guard() != nil || e.webProtected(s.loc.app) {
		return 0, errCareChanged
	}
	root, err := fsops.OpenRoot(e.Home)
	if err != nil {
		return 0, errCareChanged
	}
	defer root.Close()
	files := make([]compilerEntry, len(s.items))
	for i, x := range s.items {
		if auto && e.Now().Sub(x.used) < webAutoIdle {
			return 0, errCareChanged
		}
		files[i] = x.file
	}
	pre := compilerManifest{dirs: []compilerDirectory{{compilerEntry: s.dir, files: files}}}
	if err := pre.preflight(root, deadline); err != nil {
		return 0, errCareChanged
	}
	// No handles in the app are held by the preflight during this probe.
	if e.webBusy(s.loc, e.webOpen(deadline)) {
		return 0, errWebBusy
	}
	if err := check(); err != nil {
		return 0, err
	}
	// The application can start, be replaced or turn into a checkout
	// while the system is listing handles. Repeat the eligibility and
	// every file check before any rename, including later batch members.
	if guard() != nil || !slices.Contains(e.webLocations(deadline), s.loc) || pre.preflight(root, deadline) != nil {
		return 0, errCareChanged
	}
	if e.webBusy(s.loc, e.webOpen(deadline)) {
		return 0, errWebBusy
	}
	if guard() != nil || check() != nil {
		return 0, errCareChanged
	}
	d, err := root.OpenDir([]byte(s.dir.name))
	if err != nil {
		return 0, errCareChanged
	}
	defer d.Close()
	sub, err := root.OpenDir([]byte(filepath.Join(s.dir.name, "index-dir")))
	if err != nil {
		return 0, errCareChanged
	}
	defer sub.Close()
	if e.step != nil {
		e.step.total = len(files)
	}
	var count int
	pass := removalPass{d, s.dir, deadline, errCareChanged}
	defer func() {
		if removed > 0 {
			if err := fsops.DurableDir(d); err != nil && issue == nil {
				issue = err
			}
			kind := "web_cache"
			if e.profileScripts {
				kind = "profile_scripts"
			}
			appendLog(e, kind, map[string]any{"automatic": auto, "files": count, "remaining": len(files) - count, "bytes": removed, "complete": issue == nil && removed == s.bytes})
		}
	}()
	for i, f := range files {
		if i > 0 && i%16 == 0 {
			if err := check(); err != nil {
				return removed, err
			}
		}
		committed, err := pass.remove(f, -1, func(folder compilerEntry, tmp string) error {
			if tmp != "" {
				if guard() != nil {
					return errCareChanged
				}
				if !e.webPinIdle(s.loc, tmp, f, deadline) {
					return errWebBusy
				}
			}
			if err := e.step.before(); err != nil {
				return err
			}
			// Reopen from home after every slow probe. Only the pinned
			// directory is ever used for renaming or unlinking.
			named, err := root.OpenDir([]byte(folder.name))
			if err != nil {
				return errCareChanged
			}
			id, tok, err := named.Stat()
			named.Close()
			current := *s
			current.dir = folder
			if err != nil || !folder.matches(id, tok) || !current.stable(d, sub) || guard() != nil {
				return errCareChanged
			}
			return nil
		})
		if committed {
			count++
			e.step.counted()
			removed += f.bytes
		}
		if err != nil {
			return removed, err
		}
	}
	return removed, nil
}
