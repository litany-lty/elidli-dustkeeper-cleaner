package forage

import (
	"path/filepath"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
)

// A separate, revocable grant for split Chromium profiles. The default web
// policy, selection IDs, and observation-only plans never enter this scope.
// It only admits indexed, single-file compiled JavaScript records. HTTP,
// offline stores and the profile directories themselves are never targets.
func (c Config) profileConsent() string {
	return c.autoConsent(c.AutoProfiles, c.AutoProfilesConsent)
}

func (e *Env) watchConsent() string {
	if e.profileScripts {
		return e.Config.profileConsent()
	}
	return e.Config.webConsent()
}

func (e *Env) splitSupport(app string) string {
	return filepath.Join(e.rel(webArea), filepath.Base(app))
}

func (e *Env) profileLocations(deadline time.Time) []webLocation {
	cache := e.rel("Library/Caches")
	support := e.rel(webArea)
	home, err := fingerprint(e.Home)
	if !e.profileScripts || e.watchConsent() == "" || err != nil || time.Now().After(deadline) {
		return nil
	}
	dir := func(p string) bool {
		return webDir(p, home.Device) && plainPath(p, false) && locallyAvailable(p)
	}
	if !dir(cache) || !dir(support) || e.protected(cache, false) || protectedBy(e.userAvoid, support, false) || e.inCheckout(cache) || e.inCheckout(support) {
		return nil
	}
	list, ok := apkEntries(cache, 4096)
	if !ok {
		return nil
	}
	anchor, err := fsops.OpenRoot(e.Home)
	if err != nil {
		return nil
	}
	defer anchor.Close()
	var out []webLocation
	for _, entry := range list {
		if len(out) >= 128 || time.Now().After(deadline) {
			break
		}
		name := entry.Name()
		if !entry.IsDir() || !webAppName(name) || !profileAppName(name) {
			continue
		}
		app := filepath.Join(cache, name)
		def := filepath.Join(app, "Default")
		// Both a matching application in Application Support and an independent
		// GPU cache marker are necessary. Never enumerate Application Support.
		if !dir(app) || e.isProtected(app) || e.webProtected(app) || !dir(def) || e.inCheckout(def) || e.duplicateProject(app) || e.duplicateProject(def) {
			continue
		}
		paired := e.splitSupport(app)
		marker := filepath.Join(paired, "Default")
		if !dir(paired) || !dir(marker) || e.webProtected(paired) || protectedBy(e.trackReserve, paired, true) || e.inCheckout(marker) ||
			(!dir(filepath.Join(marker, "GPUCache")) && !dir(filepath.Join(marker, "DawnGraphiteCache")) && !dir(filepath.Join(marker, "DawnCache"))) {
			continue
		}
		add := func(root string) {
			if !dir(root) || e.inCheckout(root) || e.duplicateProject(root) || !dir(filepath.Join(root, "Code Cache")) {
				return
			}
			if len(out) >= 128 || time.Now().After(deadline) {
				return
			}
			path := filepath.Join(root, "Code Cache", "js")
			if !dir(path) || !dir(filepath.Join(path, "index-dir")) || e.webProtected(path) ||
				!plainPath(filepath.Join(path, "index"), false) || !plainPath(filepath.Join(path, "index-dir", "the-real-index"), false) {
				return
			}
			loc := webLocation{app, path, name + " · 脚本编译缓存", false}
			if e.scriptIdentityFor(anchor, loc, e.Now()) != nil {
				out = append(out, loc)
			}
		}
		add(def)
		parts := filepath.Join(def, "Partitions")
		if !dir(parts) || e.duplicateProject(parts) {
			continue
		}
		dirs, ok := apkEntries(parts, 128)
		if !ok {
			continue
		}
		for _, d := range dirs {
			if time.Now().After(deadline) || len(out) >= 128 {
				break
			}
			if d.IsDir() && webAppName(d.Name()) && profileAppName(d.Name()) {
				add(filepath.Join(parts, d.Name()))
			}
		}
	}
	return out
}

func profileAppName(name string) bool {
	n := strings.ToLower(name)
	// Defense in depth for well-known private/shared folder names. These are
	// never evidence that an otherwise unknown folder belongs to an app.
	return !containsAny(n, "password", "keychain", "credentials", "secret", "cookie", "session storage", "cloudstorage", "mobile documents", "mail", "message", "autofill", "dropbox", "google drive", "onedrive", "fileprovider", "service worker", "downloads", "backup", "restore", "rollbacks")
}

func MaintainProfileScripts(env *Env, budget time.Duration) (*WebResult, error) {
	if env.Config.profileConsent() == "" {
		return nil, nil
	}
	e := *env
	e.profileScripts = true
	return maintainWebScope(&e, budget)
}
