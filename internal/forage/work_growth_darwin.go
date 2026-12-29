package forage

import (
	"golang.org/x/sys/unix"
	"math"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

type recentUseMap map[[2]string]RecentUse

func growthKind(name string) string {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".apk", ".aab", ".apks":
		return "android"
	case ".dmg", ".pkg", ".ipa":
		return "installer"
	case ".jar", ".dylib", ".so", ".a", ".dex", ".o", ".aar", ".pcm", ".swiftmodule":
		return "build"
	}
	return []string{"", "media", "images", "source", "archives", "model"}[usageKind(name)]
}

func (m recentUseMap) add(area, name string, st unix.Stat_t, private int64, when time.Time) {
	if m == nil || private <= 0 || st.Size < 1<<20 || st.Blocks <= 0 || st.Blocks > math.MaxInt64/512 || private > st.Blocks*512 ||
		st.Btim.Nano() < when.Add(-15*time.Minute).UnixNano() || st.Btim.Nano() > when.UnixNano() || st.Mtim.Nano() > when.UnixNano() {
		return
	}
	kind := growthKind(name)
	if kind == "" {
		return
	}
	key := [2]string{area, kind}
	row := m[key]
	if private > math.MaxInt64-row.Private {
		return
	}
	row.Kind = kind
	row.Area = area
	row.Files++
	row.Private += private
	m[key] = row
}

func (m recentUseMap) rows() []RecentUse {
	rows := []RecentUse{}
	for _, r := range m {
		if r.Private >= 16<<20 {
			rows = append(rows, r)
		}
	}
	sort.Slice(rows, func(a, b int) bool {
		x, y := rows[a], rows[b]
		if x.Private != y.Private {
			return x.Private > y.Private
		}
		if x.Area != y.Area {
			return x.Area < y.Area
		}
		return x.Kind < y.Kind
	})
	return rows
}

var visualTaskName = regexp.MustCompile("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")

// Agent build outputs can grow outside Documents while we are working.
// Only visit the dated task layout, on demand. No content reads, activity
// attribution, paths, selectors, or transfer to the cache/action engines.
// The totals are lower bounds and never enter workspace or savings totals.
func (i *renderIndex) observeScratch(when time.Time) {
	if i.recent == nil || i.ctx.Err() != nil || i.g == nil {
		return
	}
	g := i.g
	base := g.e.rel(".codex/visualizations")
	allowed := func(path string) bool {
		return !protectedBy(g.e.userAvoid, path, false) && g.e.eligibleFolder(path, g.dev)
	}
	if !plainPath(base, false) || !allowed(filepath.Dir(base)) || !allowed(base) {
		return
	}
	until := minDeadline(g.deadline, 4*time.Second)
	left := 160000
	var visit func(string, int)
	visit = func(dir string, depth int) {
		if left <= 0 || depth > 11 || time.Now().After(until) || !allowed(dir) {
			return
		}
		d, err := (directoryScope{dev: g.dev, forbidMode: 0022}).read(dir, nil, 0)
		if err != nil {
			return
		}
		defer d.Close()
		stopped := func() bool { return left <= 0 || time.Now().After(until) || i.ctx.Err() != nil }
		for name := range d.entries(min(left, 256), stopped) {
			if left <= 0 || time.Now().After(until) {
				return
			}
			left--
			if depth == 0 && !visualTaskName.MatchString(name) || !goalFolderComponent(name) {
				continue
			}
			st, err := d.member(name)
			if err != nil || st.Flags != 0 {
				continue
			}
			path := filepath.Join(dir, name)
			if st.Mode&unix.S_IFMT == unix.S_IFDIR {
				switch strings.ToLower(name) {
				case "cache", "caches", "intermediates", "transforms", "tmp", "node_modules", "vendor", "__pycache__", "local", "logs", "sessions", "auth", "tokens", "keychain", "cookies", "databases":
					continue
				}
				visit(path, depth+1)
				continue
			}
			if depth < 1 || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Size < 1<<20 || st.Btim.Nano() < when.Add(-15*time.Minute).UnixNano() || growthKind(name) == "" || protectedBy(g.e.userAvoid, path, true) || g.e.goalReserved(st) {
				continue
			}
			f, err := unix.Openat(d.fd, name, unix.O_EVTONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW_ANY|unix.O_NONBLOCK, 0)
			if err != nil {
				continue
			}
			var check unix.Stat_t
			a, ok := goalAttributes(f, st.Ino)
			stable := unix.Fstat(f, &check) == nil && goalSame(st, check) && st.Ctim == check.Ctim
			unix.Close(f)
			if stable && ok && !a.shared {
				i.recent.add("scratch", name, st, a.private, when)
			}
		}
	}
	for day := 0; day < 3; day++ {
		// Restrict the scan to yesterday, today and one more day for long jobs.
		p := base
		valid := true
		for _, part := range strings.Split(when.AddDate(0, 0, -day).Format("2006/01/02"), "/") {
			p = filepath.Join(p, part)
			if !allowed(p) {
				valid = false
				break
			}
		}
		if valid {
			visit(p, 0)
		}
	}
}
