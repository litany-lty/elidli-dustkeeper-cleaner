package forage

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"

	"dustkeeper/internal/assess"
)

type webLocation struct {
	app, path, title string
	http             bool
}

// The general scan continues to protect all of Application Support. This
// separate policy lists immediate app names and probes exact cache anchors
// only. It never walks profiles, storage, downloads, mail or service workers.
const webArea = "Library/Application Support"

func webAppName(s string) bool {
	if len(s) > 112 || s == "" || strings.HasPrefix(s, ".") || strings.TrimSpace(s) != s || !utf8.ValidString(s) {
		return false
	}
	if strings.Contains(strings.ToLower(s), "antigravity") || strings.HasPrefix(strings.ToLower(s), "com.apple.") {
		return false
	}
	for _, r := range s {
		if !unicode.IsLetter(r) && !unicode.IsDigit(r) && !strings.ContainsRune(" ._-()+", r) {
			return false
		}
	}
	return true
}

func webDir(p string, device uint64) bool {
	fi, err := os.Lstat(p)
	if err != nil || !fi.IsDir() || fi.Mode().Perm()&0022 != 0 || fi.Mode().Perm()&0500 != 0500 {
		return false
	}
	s := fi.Sys().(*syscall.Stat_t)
	return fileDevice(s.Dev) == device && s.Uid == uint32(os.Getuid())
}

func (e *Env) webProtected(app string) bool {
	if protectedBy(e.userAvoid, app, true) {
		return true
	}
	if hide, skip := e.choices.decision(Fingerprint{Path: app}, TierSnack); hide || skip {
		return true
	}
	for _, p := range e.Config.ProjectRoots {
		if p == "" {
			continue
		}
		if !filepath.IsAbs(p) {
			p = e.rel(strings.TrimPrefix(p, "~/"))
		}
		if overlaps(app, p) {
			return true
		}
	}
	return false
}
func (e *Env) webLocations(deadline time.Time) []webLocation {
	if _, native := e.Sys.(realSystem); native && e.compilerBase() == "" {
		return nil
	}
	if e.profileScripts {
		return e.profileLocations(deadline)
	}
	base := e.rel(webArea)
	home, err := fingerprint(e.Home)
	if err != nil || protectedBy(e.userAvoid, base, false) || !plainPath(base, false) || !webDir(base, home.Device) || e.inCheckout(base) {
		return nil
	}
	dirs, ok := apkEntries(base, 4096)
	if !ok {
		return nil
	}
	var out []webLocation
	for _, v := range dirs {
		if time.Now().After(deadline) || len(out) > 192 {
			break
		}
		if !v.IsDir() || !webAppName(v.Name()) {
			continue
		}
		app := filepath.Join(base, v.Name())
		if e.webProtected(app) || !webDir(app, home.Device) {
			continue
		}
		// Unknown projects and isolated directories merely named Cache do not qualify.
		if !webDir(filepath.Join(app, "GPUCache"), home.Device) && !webDir(filepath.Join(app, "DawnCache"), home.Device) && !webDir(filepath.Join(app, "DawnGraphiteCache"), home.Device) {
			continue
		}
		add := func(rel, label string, http bool) {
			p := filepath.Join(app, rel)
			if !plainPath(p, false) || !webDir(p, home.Device) || e.inCheckout(filepath.Join(p, "index")) {
				return
			}
			if !webDir(filepath.Join(p, "index-dir"), home.Device) || !plainPath(filepath.Join(p, "index-dir", "the-real-index"), false) {
				return
			}
			out = append(out, webLocation{app, p, v.Name() + " · " + label, http})
		}
		if webDir(filepath.Join(app, "Cache"), home.Device) {
			if webDir(filepath.Join(app, "Cache", "Cache_Data"), home.Device) {
				add("Cache/Cache_Data", "网页缓存", true)
			} else {
				add("Cache", "网页缓存", true)
			}
		}
		if webDir(filepath.Join(app, "Code Cache"), home.Device) {
			add("Code Cache/js", "脚本缓存", false)
			add("Code Cache/wasm", "WebAssembly 缓存", false)
		}
	}
	return out
}

func (e *Env) webOpen(deadline time.Time) assess.OpenObservation {
	if _, real := e.Sys.(realSystem); !real {
		return assess.OpenObservation{Coverage: "visible_processes_only"}
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	base := e.rel(webArea)
	if e.profileScripts {
		base = e.rel("Library")
	}
	return assess.ProbeOpenFiles(ctx, base, visibleHandlesUnder(base))
}
func (e *Env) webBusy(loc webLocation, obs assess.OpenObservation) bool {
	if obs.Coverage != "visible_processes_only" {
		return true
	}
	if _, real := e.Sys.(realSystem); !real {
		roots := []string{loc.app, loc.path}
		if e.profileScripts {
			roots = append(roots, e.splitSupport(loc.app))
		}
		for _, path := range roots {
			busy, known := e.Sys.Open(path, true)
			if !known || busy {
				return true
			}
		}
		return false
	}
	for p := range obs.Paths {
		if contains(loc.app, p) || e.profileScripts && contains(e.splitSupport(loc.app), p) {
			return true
		}
	}
	return false
}

// Protected web apps join the normal, user-visible “always keep” list.
// Resolve the source again under lock. Only a bounded current plan selector
// is accepted. This action can only add protection.
func ProtectWebApp(env *Env, id string) (string, error) {
	use := webProtect
	if strings.HasPrefix(id, "o.") {
		use = webProtectWatch
		id = "w." + id[2:]
	}
	b, ok := selectDisk([]string{id}, "w", 1, env.Now())
	if !ok {
		return "", errCareChanged
	}
	e := *env
	unlock, err := e.lock()
	if err != nil {
		return "", err
	}
	defer unlock()
	l, snapshot, err := e.reviewLedger(errCareChanged)
	if err != nil {
		return "", errCareChanged
	}
	deadline := time.Now().Add(25 * time.Second)
	t := b.rows[0]
	loc := e.resolveDisk(b, l, deadline, 0)[t.original.key].web
	if _, err := e.webProof(loc, t, deadline, use); err != nil || !snapshot.reviewUnchanged(l) || t.expired(e.Now()) {
		return "", errors.New("应用缓存有变化，请重新检查后再保护")
	}
	e.choices.Paths[loc.app] = choice{Count: 1, Always: true, LastID: id}
	if err := writeJSON(e.preferencesPath(), e.choices); err != nil {
		return "", err
	}
	return loc.app, nil
}
