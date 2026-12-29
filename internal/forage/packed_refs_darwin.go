package forage

import (
	"bytes"
	"crypto/sha1"
	"encoding/binary"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// Ignore recipes never imply that a tracked path is dispensable. Only
// accept explicit whole-build exclusions plus a complete, ordinary Git
// index with no tracked build paths. No git invocation, hooks or commands.
func (r *workRun) excludedBuild(v *verifiedWork, project, base string) bool {
	git := filepath.Join(project, ".git")
	if _, err := os.Lstat(git); os.IsNotExist(err) {
		return true
	}
	if !r.anchorDirs(v, git) {
		return false
	}
	for _, marker := range []string{"index.lock", "sharedindex", "rebase-apply", "rebase-merge", "MERGE_HEAD"} {
		if _, e := os.Lstat(filepath.Join(git, marker)); !os.IsNotExist(e) {
			return false
		}
	}
	idx := filepath.Join(git, "index")
	rule := filepath.Join(project, ".gitignore")
	if !r.anchor(v, idx, false) || !r.anchor(v, rule, false) {
		return false
	}
	b := r.small(idx, 8<<20)
	rel, e := filepath.Rel(project, base)
	if e != nil || !filepath.IsLocal(rel) || !gitBuildUntracked(b, rel) {
		return false
	}
	ignored := false
	for _, ln := range strings.Split(string(r.small(rule, 1<<20)), "\n") {
		s := strings.TrimSpace(ln)
		if s == "/build/" || s == "build/" {
			ignored = true
		}
		if strings.HasPrefix(s, "!") && strings.Contains(s, "build") {
			return false
		}
	}
	return ignored
}

// A literal subdirectory outside deps is distinct from globbing an
// unknown caller-supplied directory. Only accept a single local binding.
var globBinding = regexp.MustCompile(`(?m)^[ \t]*([a-z_][a-z0-9_]*)[ \t]*=[ \t]*[a-z_][a-z0-9_]*[ \t]*/[ \t]*['"]([a-z0-9_.-]+)['"][ \t]*$`)

func packReferences(b []byte) bool {
	if bytes.IndexByte(b, 0) >= 0 {
		return true
	}
	text := strings.ToLower(string(b))
	if containsAny(text, "rcgu", "release/deps", "release\\deps") {
		return true
	}
	for _, line := range strings.Split(text, "\n") {
		if !strings.Contains(line, "*.o") {
			continue
		}
		if strings.Count(line, "*.o") == 1 && !strings.Contains(line, "deps") &&
			(strings.Contains(line, "--exclude=*.o") || strings.Contains(line, "--exclude='*.o'") || strings.Contains(line, `--exclude="*.o"`)) {
			continue
		}
		if containsAny(line, "rglob", "**", "deps", "find ") {
			return true
		}
		if strings.Contains(line, "glob('*.o')") || strings.Contains(line, `glob("*.o")`) {
			// Some toolchains enumerate only a named linker's LTO staging
			// directory. Unknown globs and dynamic directory selection veto.
			bound := false
			for _, m := range globBinding.FindAllStringSubmatch(text, 64) {
				if m[2] != "." && m[2] != ".." && m[2] != "deps" && strings.Contains(line, m[1]+".glob(") && strings.Count(text, m[1]+" =") == 1 {
					bound = true
				}
			}
			if bound && strings.Count(line, "*.o") == 1 && strings.Count(line, ".glob(") == 1 {
				continue
			}
			return true
		}
		return true
	}
	return false
}
func (r *workRun) packedReferences(v *verifiedWork, base, project string) bool {
	if !r.excludedBuild(v, project, base) {
		return false
	}
	// Bind every inspected control and its containing directory to the
	// foreground ticket. A new recipe or changed manifest invalidates it.
	left := 4096
	var walk func(string, int) bool
	walk = func(d string, depth int) bool {
		if depth > 5 || r.stop() || !r.anchorDirs(v, d) {
			return false
		}
		names, ok := r.names(d, 2048)
		if !ok {
			return false
		}
		for _, n := range names {
			left--
			if left < 0 {
				return false
			}
			lower := strings.ToLower(n)
			path := filepath.Join(d, n)
			if lower == "build" || lower == ".git" || lower == "target" || lower == "outputs" || lower == "work" || lower == "node_modules" || lower == "vendor" {
				continue
			}
			var st unix.Stat_t
			if unix.Lstat(path, &st) != nil {
				return false
			}
			switch lower {
			case ".cargo", "scripts", "tools", "cmake", "make", "build-scripts", ".github", "ci", "hooks":
				if st.Mode&unix.S_IFMT == unix.S_IFDIR {
					if !walk(path, depth+1) {
						return false
					}
					continue
				}
				if st.Mode&unix.S_IFMT == unix.S_IFLNK {
					return false
				}
			}
			if depth > 0 && st.Mode&unix.S_IFMT == unix.S_IFDIR && goalComponent(n) {
				if !walk(path, depth+1) {
					return false
				}
				continue
			}
			key := lower == "makefile" || lower == "justfile" || lower == "cmakelists.txt" || lower == "configure" || lower == "meson.build" || lower == "build.rs"
			switch filepath.Ext(lower) {
			case ".sh", ".py", ".rb", ".mk", ".cmake", ".ninja", ".pbxproj", ".xcconfig", ".toml", ".zsh", ".bash", ".fish", ".bat", ".ps1", ".command", ".filelist", ".rsp", ".xcfilelist", ".js", ".mjs", ".ts", ".yml", ".yaml":
				key = true
			}
			if !key {
				continue
			}
			if !r.anchor(v, path, false) {
				return false
			}
			source := r.small(path, 2<<20)
			if len(source) == 0 || packReferences(source) {
				return false
			}
		}
		return true
	}
	return walk(project, 0)
}

// Read the v2 directory cache, distinguishing names ending in "link"
// from a split-index extension. Reject sparse checkouts, conflict stages,
// alternate index versions, split indexes and unknown required extensions.
func gitBuildUntracked(b []byte, rel string) bool {
	if len(b) < 32 || !bytes.HasPrefix(b, []byte("DIRC\x00\x00\x00\x02")) {
		return false
	}
	end := len(b) - 20
	hash := sha1.Sum(b[:end])
	if !bytes.Equal(hash[:], b[end:]) {
		return false
	}
	count := int(binary.BigEndian.Uint32(b[8:]))
	if count > 100000 {
		return false
	}
	off := 12
	for i := 0; i < count; i++ {
		if off+62 >= end {
			return false
		}
		flags := binary.BigEndian.Uint16(b[off+60:])
		if flags&0x7000 != 0 {
			return false
		}
		name := b[off+62 : end]
		n := bytes.IndexByte(name, 0)
		if n < 1 || n >= 4095 || n != int(flags&4095) {
			return false
		}
		p := string(name[:n])
		if !filepath.IsLocal(p) || filepath.Clean(p) != p || contains(pathKey(rel), pathKey(p)) || contains(pathKey(p), pathKey(rel)) {
			return false
		}
		next := off + (62+n+8)&^7
		if next > end {
			return false
		}
		for _, zero := range b[off+62+n : next] {
			if zero != 0 {
				return false
			}
		}
		off = next
	}
	for off < end {
		if off+8 > end {
			return false
		}
		switch string(b[off : off+4]) {
		case "TREE", "REUC", "UNTR", "FSMN", "EOIE", "IEOT":
		default:
			return false
		}
		off += 8 + int(binary.BigEndian.Uint32(b[off+4:]))
	}
	return off == end
}
