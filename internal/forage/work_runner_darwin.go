package forage

import (
	"encoding/base64"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

// Only an observation of npm's own _npx layout. No package manager, network,
// lockfile URL, script, or native tool is executed. No cleanup selector.
var runnerFolder = regexp.MustCompile(`^[a-f0-9]{16}$`)
var runnerPackage = regexp.MustCompile(`^node_modules/(@[a-z0-9_-][a-z0-9_.-]*/)?[a-z0-9_-][a-z0-9_.-]*$`)

type runnerSpec struct {
	Name, Version, Resolved, Integrity string
	Link, HasInstallScript             bool
	Dependencies, Scripts              map[string]string
}

func (r *workRun) inspectRunners() {
	dir := r.e.rel(".npm/_npx")
	list, ok := r.names(dir, 128)
	if !ok {
		return
	}
	seen := 0
	for _, name := range list {
		if !runnerFolder.MatchString(name) {
			continue
		}
		if r.stop() || seen >= 24 {
			r.report.Limited = true
			return
		}
		seen++
		path := filepath.Join(dir, name)
		if !r.directory(path) || protectedBy(r.e.userAvoid, path, true) {
			continue
		}
		names, ok := r.names(path, 8)
		if !ok || !slices.Equal(names, []string{"node_modules", "package-lock.json", "package.json"}) {
			continue
		}
		o := r.usage(path, "runner", 28000)
		o.State = "incomplete"
		if r.idle(path) && o.Complete {
			o.State = r.runnerState(path)
		} else if !r.idle(path) {
			o.State = "active"
		}
		r.observe(o)
	}
}
func (r *workRun) runnerState(dir string) string {
	var lock struct {
		LockfileVersion int
		Packages        map[string]runnerSpec
	}
	var root runnerSpec
	v := r.newGroup("runner", dir, dir)
	if !r.anchorDirs(v, dir) || !r.idle(dir) {
		return "active"
	}
	read := func(name string, value any) bool {
		return r.anchor(v, name, false) && strictjson.Unmarshal(r.small(name, 2<<20), value, strictjson.Options{MaxDepth: 24, MaxBytes: 2 << 20}) == nil
	}
	if !read(filepath.Join(dir, "package-lock.json"), &lock) || lock.LockfileVersion != 3 || len(lock.Packages) < 2 ||
		!read(filepath.Join(dir, "package.json"), &root) || len(root.Scripts) > 0 || len(root.Dependencies) == 0 ||
		!maps.Equal(root.Dependencies, lock.Packages[""].Dependencies) {
		return "incomplete"
	}
	for key := range root.Dependencies {
		if _, ok := lock.Packages["node_modules/"+key]; !ok {
			return "incomplete"
		}
	}
	for _, spec := range lock.Packages {
		if spec.HasInstallScript {
			return "native"
		}
	}
	if len(lock.Packages) > 65 {
		return "incomplete"
	}
	source := false
	for name, spec := range lock.Packages {
		if name == "" {
			continue
		}
		if !runnerPackage.MatchString(name) || spec.Link || spec.Version == "" {
			return "incomplete"
		}
		pkg := strings.TrimPrefix(name, "node_modules/")
		prefix := "https://registry.npmjs.org/" + pkg + "/-/"
		uri := strings.TrimPrefix(spec.Resolved, prefix)
		hash, e := base64.StdEncoding.Strict().DecodeString(strings.TrimPrefix(spec.Integrity, "sha512-"))
		if !strings.HasPrefix(spec.Resolved, prefix) || strings.ContainsAny(uri, "/?#%\\") || !strings.HasSuffix(uri, ".tgz") ||
			!strings.HasPrefix(spec.Integrity, "sha512-") || e != nil || len(hash) != 64 {
			return "incomplete"
		}
		var metadata runnerSpec
		if !read(filepath.Join(dir, name, "package.json"), &metadata) || metadata.Name != pkg || metadata.Version != spec.Version {
			return "incomplete"
		}
		for _, event := range []string{"preinstall", "install", "postinstall"} {
			if _, ok := metadata.Scripts[event]; ok {
				return "native"
			}
		}
		source = true
	}
	if !source {
		return "incomplete"
	}
	base := filepath.Join(dir, "node_modules")
	left := 4096
	var inspect func(string, int) string
	inspect = func(d string, depth int) string {
		if depth > 12 || r.stop() || !r.anchorDirs(v, d) {
			return "incomplete"
		}
		items, ok := r.names(d, 1024)
		if !ok {
			return "incomplete"
		}
		for _, n := range items {
			left--
			if left < 0 || r.stop() {
				return "incomplete"
			}
			p := filepath.Join(d, n)
			var st unix.Stat_t
			if unix.Lstat(p, &st) != nil || !r.allowed(p, st) {
				return "incomplete"
			}
			switch st.Mode & unix.S_IFMT {
			case unix.S_IFLNK:
				to, err := os.Readlink(p)
				if err != nil || d != filepath.Join(base, ".bin") || filepath.IsAbs(to) {
					return "incomplete"
				}
				target := filepath.Join(d, to)
				rel, e := filepath.Rel(base, target)
				if e != nil || !filepath.IsLocal(rel) || !plainPath(target, false) || unix.Lstat(target, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG {
					return "incomplete"
				}
			case unix.S_IFDIR:
				if d == base && !strings.HasPrefix(n, "@") && n != ".bin" {
					if _, ok := lock.Packages["node_modules/"+n]; !ok {
						return "incomplete"
					}
				}
				if state := inspect(p, depth+1); state != "download" {
					return state
				}
			case unix.S_IFREG:
				switch strings.ToLower(filepath.Ext(n)) {
				case ".node", ".dylib", ".so", ".a", ".o", ".exe", ".db", ".sqlite", ".wasm", ".bin", ".gguf", ".safetensors":
					return "native"
				}
				if st.Nlink != 1 {
					return "incomplete"
				}
			default:
				return "incomplete"
			}
		}
		return "download"
	}
	if state := inspect(base, 0); state != "download" {
		return state
	}
	if !v.stable() || !r.idle(dir) {
		return "incomplete"
	}
	return "download"
}
