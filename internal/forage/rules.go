package forage

import (
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	mb = int64(1) << 20
	gb = int64(1) << 30
)

// Idle thresholds, in days.
const (
	idleInstaller = 3
	idleReport    = 14
	idleDated     = 14
	idleProject   = 30
	idleTool      = 45
	idleMedia     = 60
	activeWindow  = time.Hour // a snack touched this recently is in use
)

// Size floors. A variable so tests can use small files.
var lim = struct{ snack, appCache, logs, tool, media, mediaChild, deps, dir, installer int64 }{
	snack: 50 * mb, appCache: 200 * mb, logs: 20 * mb, tool: 300 * mb, media: 300 * mb,
	mediaChild: 100 * mb, deps: 20 * mb, dir: mb, installer: mb,
}

type finder struct {
	env     *Env
	now     time.Time
	budget  time.Duration
	mu      sync.Mutex
	found   []Candidate
	notes   []string
	mcache  map[string]Measure
	mcacheM sync.Mutex
}

func (f *finder) note(format string, a ...any) {
	f.mu.Lock()
	f.notes = append(f.notes, fmt.Sprintf(format, a...))
	f.mu.Unlock()
}

func (f *finder) days(t time.Time) int {
	if t.IsZero() {
		return 0
	}
	return int(f.now.Sub(t).Hours() / 24)
}

func (f *finder) measure(p string, skip func(string, fs.DirEntry) bool) Measure {
	if skip == nil {
		f.mcacheM.Lock()
		if m, ok := f.mcache[p]; ok {
			f.mcacheM.Unlock()
			return m
		}
		f.mcacheM.Unlock()
	}
	m := measure(p, time.Now().Add(f.budget), skip)
	if skip == nil {
		f.mcacheM.Lock()
		f.mcache[p] = m
		f.mcacheM.Unlock()
	}
	return m
}

func (f *finder) eligible(p string) bool {
	if !f.env.insideHome(p) || f.env.isProtected(p) {
		return false
	}
	fi, err := os.Lstat(p)
	if err != nil || fi.Mode()&os.ModeSymlink != 0 {
		return false
	}
	return true
}

func (f *finder) add(tier Tier, kind, title, reason string, paths []string, bytes int64, exact bool, newest time.Time) {
	var ok []string
	var prints []Fingerprint
	for _, p := range paths {
		if !f.eligible(p) {
			continue
		}
		fp, err := fingerprint(p)
		if err != nil {
			continue
		}
		ok = append(ok, p)
		prints = append(prints, fp)
	}
	if len(ok) == 0 {
		return
	}
	sort.Strings(ok)
	h := sha1.Sum([]byte(kind + "\x00" + strings.Join(ok, "\x00")))
	c := Candidate{
		ID: hex.EncodeToString(h[:])[:10], Tier: tier, Kind: kind, Title: title, Reason: reason,
		Paths: ok, Bytes: bytes, Exact: exact, Newest: newest, Prints: prints,
		Selected: tier != TierMaybe,
	}
	f.mu.Lock()
	f.found = append(f.found, c)
	f.mu.Unlock()
}

func readDir(dir string) []os.DirEntry {
	es, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	return es
}

func short(p, home string) string {
	if p == home {
		return "~"
	}
	if r, err := filepath.Rel(home, p); err == nil && !strings.HasPrefix(r, "..") {
		return "~/" + r
	}
	return p
}

// ---------------------------------------------------------------- snacks

type snackSpec struct{ glob, label string }

var snackCaches = []snackSpec{
	{"Library/Caches/JetBrains", "JetBrains IDE 缓存"},
	{"Library/Caches/Google", "Chrome 浏览器缓存"},
	{"Library/Caches/Homebrew", "Homebrew 下载缓存"},
	{"Library/Caches/pnpm", "pnpm 缓存"},
	{"Library/pnpm/store", "pnpm 包仓库"},
	{"Library/Caches/Yarn", "Yarn 缓存"},
	{"Library/Caches/go-build", "Go 编译缓存"},
	{"Library/Caches/pip", "pip 缓存"},
	{"Library/Caches/pypoetry", "Poetry 缓存"},
	{"Library/Caches/CocoaPods", "CocoaPods 缓存"},
	{"Library/Caches/electron-builder", "electron-builder 缓存"},
	{"Library/Caches/*-updater", "软件更新器下载的旧安装包"},
	{"Library/Caches/*.ShipIt", "软件更新器下载的旧安装包"},
	{"Library/Developer/Xcode/DerivedData", "Xcode 编译产物"},
	{"Library/Developer/CoreSimulator/Caches", "iOS 模拟器缓存"},
	{".npm/_cacache", "npm 缓存"},
	{".cache/uv", "uv 缓存"},
	{".cache/pip", "pip 缓存"},
	{".gradle/caches", "Gradle 缓存"},
	{".cargo/registry/cache", "Cargo 下载缓存"},
	{".bun/install/cache", "Bun 缓存"},
}

// Caches that are not safe to treat as disposable even though they live in
// Library/Caches.
var cacheDeny = regexp.MustCompile(`(?i)^(com\.apple\.|cloudkit|familycircle|com\.anthropic\.|com\.dustkeeper)`)

func (f *finder) snack(p, label string) {
	if !f.eligible(p) {
		return
	}
	m := f.measure(p, nil)
	if m.Bytes < lim.snack {
		return
	}
	if f.now.Sub(m.Newest) < activeWindow {
		f.note("%s 正在被使用（1 小时内有写入），这次先不吃", short(p, f.env.Home))
		return
	}
	f.add(TierSnack, KindCache, label, label+"。删掉后对应软件需要时会自动重新生成。", []string{p}, m.Bytes, m.Complete, m.Newest)
}

func (f *finder) ruleSnacks() {
	seen := map[string]bool{}
	for _, s := range snackCaches {
		matches, _ := filepath.Glob(f.env.rel(s.glob))
		for _, p := range matches {
			seen[p] = true
			f.snack(p, s.label)
		}
	}
	caches := f.env.rel("Library", "Caches")
	for _, e := range readDir(caches) {
		p := filepath.Join(caches, e.Name())
		if seen[p] || !e.IsDir() || cacheDeny.MatchString(e.Name()) {
			continue
		}
		m := f.measure(p, nil)
		if m.Bytes < lim.appCache {
			continue
		}
		f.snack(p, e.Name()+" 的应用缓存")
	}
	// Old logs: any Library/Logs entry nobody has written to for 14 days.
	logs := f.env.rel("Library", "Logs")
	var paths []string
	var total int64
	var newest time.Time
	for _, e := range readDir(logs) {
		p := filepath.Join(logs, e.Name())
		m := f.measure(p, nil)
		if !m.Complete || f.days(m.Newest) < idleReport {
			continue
		}
		paths = append(paths, p)
		total += m.Bytes
		if m.Newest.After(newest) {
			newest = m.Newest
		}
	}
	if total >= lim.logs {
		f.add(TierSnack, KindLogs, "旧日志", fmt.Sprintf("%d 个日志文件夹 14 天以上没更新，只在排查旧问题时才有用。", len(paths)), paths, total, true, newest)
	}
}

// ---------------------------------------------------------------- meals

var installerExt = map[string]bool{".dmg": true, ".pkg": true, ".mpkg": true}

// isInstaller: Mac installers anywhere in Downloads/Desktop; Windows .exe/.msi
// only as top-level downloads (inside an unzipped folder they are usually
// the program itself, not an installer).
func isInstaller(name string, isDir, topLevel bool) bool {
	l := strings.ToLower(name)
	if isDir {
		return strings.HasSuffix(l, ".app") && (strings.Contains(l, "installer") || strings.Contains(l, "安装") || strings.HasPrefix(l, "install "))
	}
	if strings.HasSuffix(l, ".pkg.zip") || strings.HasSuffix(l, ".dmg.zip") {
		return true
	}
	ext := filepath.Ext(l)
	return installerExt[ext] || (topLevel && (ext == ".exe" || ext == ".msi"))
}

func (f *finder) userDropDirs() []string {
	return []string{f.env.rel("Downloads"), f.env.rel("Desktop")}
}

func (f *finder) ruleInstallers() {
	for _, root := range f.userDropDirs() {
		f.walkShallow(root, 2, func(p string, e os.DirEntry) bool {
			top := filepath.Dir(p) == root
			if !isInstaller(e.Name(), e.IsDir(), top) {
				return e.IsDir() && !strings.HasSuffix(e.Name(), ".app")
			}
			m := f.measure(p, nil)
			age := f.days(m.Newest)
			if age < idleInstaller || m.Bytes < lim.installer {
				return false
			}
			why := fmt.Sprintf("安装包，放了 %d 天。软件装好后安装包就用不上了，要重装可以再下载。", age)
			if ext := strings.ToLower(filepath.Ext(e.Name())); ext == ".exe" || ext == ".msi" {
				why = fmt.Sprintf("Windows 的安装包或程序，在这台 Mac 上运行不了，放了 %d 天。", age)
			}
			f.add(TierMeal, KindInstaller, e.Name(), why, []string{p}, m.Bytes, m.Complete, m.Newest)
			return false
		})
	}
}

var crashDump = regexp.MustCompile(`(?i)(\.hprof$|^java_error_in_.*\.log$|^hs_err_pid\d+\.log$|\.dmp$|^core\.\d+$)`)

func (f *finder) ruleCrashDumps() {
	dirs := append([]string{f.env.Home}, f.userDropDirs()...)
	for _, d := range dirs {
		for _, e := range readDir(d) {
			if e.IsDir() || !crashDump.MatchString(e.Name()) {
				continue
			}
			p := filepath.Join(d, e.Name())
			m := f.measure(p, nil)
			if f.days(m.Newest) < 1 {
				continue
			}
			f.add(TierMeal, KindCrashDump, e.Name(),
				fmt.Sprintf("程序崩溃时留下的内存转储（%d 天前），只在排查那次崩溃时有用。", f.days(m.Newest)),
				[]string{p}, m.Bytes, true, m.Newest)
		}
	}
}

// ----- duplicates

var dupSuffix = []*regexp.Regexp{
	regexp.MustCompile(`\s*\(\d+\)$`),
	regexp.MustCompile(`\s+\d{1,2}$`),
	regexp.MustCompile(`(?i)\s*(copy|副本|拷贝)(\s*\d+)?$`),
}

func dupKey(name string, isDir bool) (key, base string) {
	ext := ""
	stem := name
	if !isDir {
		ext = filepath.Ext(name)
		stem = strings.TrimSuffix(name, ext)
	}
	for changed := true; changed; {
		changed = false
		for _, re := range dupSuffix {
			if s := re.ReplaceAllString(stem, ""); s != stem && s != "" {
				stem, changed = s, true
			}
		}
	}
	kind := "f"
	if isDir {
		kind = "d"
	}
	return kind + ":" + strings.ToLower(stem+ext), stem + ext
}

// contentSig identifies content: equal sigs mean equal bytes (files) or equal
// file list with equal sizes and hashes of small files (folders).
func (f *finder) contentSig(p string) (string, bool) {
	fi, err := os.Lstat(p)
	if err != nil {
		return "", false
	}
	h := sha256.New()
	if !fi.IsDir() {
		if !hashFile(h, p, fi.Size()) {
			return "", false
		}
		return fmt.Sprintf("f%d:%x", fi.Size(), h.Sum(nil)), true
	}
	deadline := time.Now().Add(f.budget)
	type ent struct {
		rel  string
		size int64
	}
	var list []ent
	complete := true
	_ = filepath.WalkDir(p, func(q string, d fs.DirEntry, err error) error {
		if err != nil {
			complete = false
			return fs.SkipAll
		}
		if time.Now().After(deadline) || len(list) > 50000 {
			complete = false
			return fs.SkipAll
		}
		if d.IsDir() {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			complete = false
			return fs.SkipAll
		}
		r, _ := filepath.Rel(p, q)
		list = append(list, ent{r, info.Size()})
		return nil
	})
	if !complete {
		return "", false
	}
	sort.Slice(list, func(i, j int) bool { return list[i].rel < list[j].rel })
	for _, e := range list {
		fmt.Fprintf(h, "%s\x00%d\x00", e.rel, e.size)
		if e.size <= 4*mb {
			if !hashFile(h, filepath.Join(p, e.rel), e.size) {
				return "", false
			}
		}
	}
	return fmt.Sprintf("d%d:%x", len(list), h.Sum(nil)), true
}

// hashFile hashes the whole file up to 256 MiB, otherwise head+tail+size.
func hashFile(h io.Writer, p string, size int64) bool {
	fh, err := os.Open(p)
	if err != nil {
		return false
	}
	defer fh.Close()
	if size <= 256*mb {
		_, err = io.Copy(h, fh)
		return err == nil
	}
	if _, err := io.CopyN(h, fh, 16*mb); err != nil {
		return false
	}
	if _, err := fh.Seek(-16*mb, io.SeekEnd); err != nil {
		return false
	}
	_, err = io.Copy(h, fh)
	return err == nil
}

func (f *finder) ruleDuplicates() {
	for _, d := range f.userDropDirs() {
		groups := map[string][]os.DirEntry{}
		bases := map[string]string{}
		for _, e := range readDir(d) {
			if strings.HasPrefix(e.Name(), ".") {
				continue
			}
			k, b := dupKey(e.Name(), e.IsDir())
			groups[k] = append(groups[k], e)
			bases[k] = b
		}
		for k, members := range groups {
			if len(members) < 2 {
				continue
			}
			bySig := map[string][]string{}
			for _, e := range members {
				p := filepath.Join(d, e.Name())
				if sig, ok := f.contentSig(p); ok {
					bySig[sig] = append(bySig[sig], p)
				}
			}
			for _, same := range bySig {
				if len(same) < 2 {
					continue
				}
				// Keep the one with the original name, else the shortest name.
				sort.Slice(same, func(i, j int) bool {
					a, b := filepath.Base(same[i]), filepath.Base(same[j])
					if (a == bases[k]) != (b == bases[k]) {
						return a == bases[k]
					}
					if len(a) != len(b) {
						return len(a) < len(b)
					}
					return a < b
				})
				keep, dups := same[0], same[1:]
				var total int64
				var newest time.Time
				var fresh bool
				for _, p := range dups {
					m := f.measure(p, nil)
					total += m.Bytes
					if m.Newest.After(newest) {
						newest = m.Newest
					}
					if f.days(m.Newest) < 1 {
						fresh = true
					}
				}
				if fresh {
					continue
				}
				f.add(TierMeal, KindDuplicate, fmt.Sprintf("「%s」的 %d 个重复副本", filepath.Base(keep), len(dups)),
					fmt.Sprintf("和「%s」内容完全一样。保留它，其余是重复下载或复制出来的。", filepath.Base(keep)),
					dups, total, true, newest)
			}
		}
	}
}

// ----- AI leftovers: reports, test files, old versions

var aiReport = regexp.MustCompile(`(?i)((^|[_\-. ])(report|analysis|round\d*|optimi[sz]ation|fix(es|_complete)?|verification|troubleshooting|handover|acceptance|closeout|execution|evolution)([_\-. ]|$))`)
var aiReportExt = map[string]bool{".md": true, ".html": true, ".htm": true, ".txt": true, ".log": true, ".json": true, ".csv": true}
var aiScratch = regexp.MustCompile(`(?i)^((test|tmp|temp|scratch|debug|output_test)([_\-.].*)?\.(html?|py|js|ts|md|txt|json|pdf|png)|ocr_page\d+\.png|page\d+_test\.png)$`)

func (f *finder) ruleAIReports() {
	downloads := f.env.rel("Downloads")
	dirs := append([]string{f.env.Home}, f.userDropDirs()...)
	for _, d := range dirs {
		type group struct {
			paths, names []string
			total        int64
			newest       time.Time
		}
		var scratch, reports group
		for _, e := range readDir(d) {
			if e.IsDir() {
				continue
			}
			n := e.Name()
			isScratch := aiScratch.MatchString(n)
			isReport := !isScratch && aiReport.MatchString(n) && aiReportExt[strings.ToLower(filepath.Ext(n))]
			if !isScratch && !isReport {
				continue
			}
			p := filepath.Join(d, n)
			m := f.measure(p, nil)
			if f.days(m.Newest) < idleReport {
				continue
			}
			g := &scratch
			// A "report" in Downloads is often something downloaded on purpose.
			if isReport && d != downloads {
				g = &scratch
			} else if isReport {
				g = &reports
			}
			g.paths = append(g.paths, p)
			g.names = append(g.names, n)
			g.total += m.Bytes
			if m.Newest.After(g.newest) {
				g.newest = m.Newest
			}
		}
		if len(scratch.paths) > 0 {
			sort.Strings(scratch.names)
			eg := strings.Join(scratch.names[:min(3, len(scratch.names))], "、")
			f.add(TierMeal, KindAIReport, fmt.Sprintf("%d 个 AI 生成的报告和测试文件（%s）", len(scratch.paths), short(d, f.env.Home)),
				fmt.Sprintf("像 %s 这类，是 AI 干活时顺手写的报告、测试或草稿。最近的一个也 %d 天没动了。", eg, f.days(scratch.newest)),
				scratch.paths, scratch.total, true, scratch.newest)
		}
		if len(reports.paths) > 0 {
			sort.Strings(reports.names)
			eg := strings.Join(reports.names[:min(3, len(reports.names))], "、")
			f.add(TierMaybe, KindAIReport, fmt.Sprintf("%d 个报告类文件（%s）", len(reports.paths), short(d, f.env.Home)),
				fmt.Sprintf("像 %s。可能是 AI 生成的，也可能是你特意下载来看的，所以默认不吃。最近的一个 %d 天没动。", eg, f.days(reports.newest)),
				reports.paths, reports.total, true, reports.newest)
		}
		f.oldVersionsIn(d)
	}
	// Old versions also pile up one level down (e.g. Downloads/pdf/).
	for _, d := range f.userDropDirs() {
		for _, e := range readDir(d) {
			if e.IsDir() && !strings.HasPrefix(e.Name(), ".") {
				f.oldVersionsIn(filepath.Join(d, e.Name()))
			}
		}
	}
}

var versioned = regexp.MustCompile(`(?i)^(.+?)(?:[_\-]v(\d+)|[_\-](final))?\.(py|js|ts|mjs|sh|md|html|txt)$`)
var backupFile = regexp.MustCompile(`(?i)(\.(bak|orig|old)|~)$`)

func (f *finder) oldVersionsIn(d string) {
	if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
		return // version history belongs to git here
	}
	type ver struct {
		name string
		v    int
	}
	groups := map[string][]ver{}
	var backups []string
	for _, e := range readDir(d) {
		if e.IsDir() {
			continue
		}
		n := e.Name()
		if backupFile.MatchString(n) {
			backups = append(backups, n)
			continue
		}
		m := versioned.FindStringSubmatch(n)
		if m == nil {
			continue
		}
		v := 1
		if m[2] != "" {
			v, _ = strconv.Atoi(m[2])
		}
		if m[3] != "" {
			v = 1 << 20
		}
		key := strings.ToLower(m[1] + "." + m[4])
		groups[key] = append(groups[key], ver{n, v})
	}
	var paths, kept []string
	var total int64
	var newest time.Time
	consider := func(n string) {
		p := filepath.Join(d, n)
		m := f.measure(p, nil)
		if f.days(m.Newest) < idleReport {
			return
		}
		paths = append(paths, p)
		total += m.Bytes
		if m.Newest.After(newest) {
			newest = m.Newest
		}
	}
	for _, g := range groups {
		if len(g) < 2 {
			continue
		}
		hasVersion := false
		for _, x := range g {
			if x.v > 1 {
				hasVersion = true
			}
		}
		if !hasVersion {
			continue
		}
		sort.Slice(g, func(i, j int) bool { return g[i].v > g[j].v })
		kept = append(kept, g[0].name)
		for _, x := range g[1:] {
			consider(x.name)
		}
	}
	for _, n := range backups {
		consider(n)
	}
	if len(paths) == 0 {
		return
	}
	why := "这些是旧版本或备份文件"
	if len(kept) > 0 {
		sort.Strings(kept)
		why = fmt.Sprintf("已经有更新的版本（%s），这些旧版", strings.Join(kept[:min(3, len(kept))], "、"))
	}
	f.add(TierMeal, KindOldVersion, fmt.Sprintf("%d 个旧版本文件（%s）", len(paths), short(d, f.env.Home)),
		fmt.Sprintf("%s %d 天没动了。", why, f.days(newest)), paths, total, true, newest)
}

// ----- dated / temp / hash-suffixed folders

var datedName = regexp.MustCompile(`(?:^|[-_.])(20\d{2})-?(\d{2})-?(\d{2})(?:T\d{4,6})?(?:$|[-_.])`)
var tempName = regexp.MustCompile(`(?i)^(tmp|temp|scratch|playground|sandbox)([-_.][\w.-]*)?$`)
var hashSuffix = regexp.MustCompile(`^(.+)[-_]([0-9a-f]{7,40})$`)

func nameDate(name string) (time.Time, bool) {
	m := datedName.FindStringSubmatch(name)
	if m == nil {
		return time.Time{}, false
	}
	t, err := time.ParseInLocation("20060102", m[1]+m[2]+m[3], time.Local)
	return t, err == nil
}

func looksLikeHash(s string) bool {
	return strings.ContainsAny(s, "0123456789") && strings.ContainsAny(s, "abcdef")
}

func (f *finder) leftoverRoots() []string {
	roots := []string{f.env.Home, f.env.rel(".local", "share")}
	roots = append(roots, f.userDropDirs()...)
	roots = append(roots, f.projectRoots()...)
	return roots
}

func (f *finder) ruleLeftoverDirs() {
	seen := map[string]bool{}
	for _, root := range f.leftoverRoots() {
		for _, e := range readDir(root) {
			p := filepath.Join(root, e.Name())
			if seen[p] {
				continue
			}
			seen[p] = true
			if !e.IsDir() {
				continue // dated file names (photos, recordings) are personal more often than not
			}
			name := strings.TrimPrefix(e.Name(), ".")
			var kind, why string
			if t, ok := nameDate(name); ok && f.days(t) >= idleDated {
				kind, why = KindDatedDir, fmt.Sprintf("名字里的日期 %s 已经过去 %d 天", t.Format("2006-01-02"), f.days(t))
			} else if e.IsDir() && tempName.MatchString(name) {
				kind, why = KindTempDir, "名字看就是临时目录"
			} else if m := hashSuffix.FindStringSubmatch(name); e.IsDir() && m != nil && looksLikeHash(m[2]) {
				kind, why = KindCheckout, fmt.Sprintf("名字带提交哈希 %s，像是 AI 临时拉下来的代码副本", m[2])
			} else {
				continue
			}
			if !f.eligible(p) {
				continue
			}
			m := f.measure(p, nil)
			if !m.Complete {
				f.note("%s 太大或读不全，没法确认有没有在用，跳过", short(p, f.env.Home))
				continue
			}
			age := f.days(m.Newest)
			if age < idleDated || m.Bytes < lim.dir {
				continue
			}
			if e.IsDir() {
				if isRepo, onlyHere, reason := f.env.Sys.GitState(p); isRepo && onlyHere {
					f.note("%s %s，不吃", short(p, f.env.Home), reason)
					continue
				}
			}
			f.add(TierMeal, kind, short(p, f.env.Home), fmt.Sprintf("%s，里面最近的改动也是 %d 天前。", why, age),
				[]string{p}, m.Bytes, true, m.Newest)
		}
	}
}

// ----- dependency and build folders of stale projects

func (f *finder) projectRoots() []string {
	var out []string
	for _, r := range []string{"IdeaProjects", "workspace", "work", "WorkBuddy", "cursor_work", "projects", "code", "dev", "src", "go/src"} {
		out = append(out, f.env.rel(r))
	}
	for _, r := range f.env.Config.ProjectRoots {
		if strings.HasPrefix(r, "~/") {
			r = f.env.rel(r[2:])
		}
		if filepath.IsAbs(r) {
			out = append(out, filepath.Clean(r))
		}
	}
	return out
}

func exists(p string) bool { _, err := os.Lstat(p); return err == nil }

func anyExists(dir string, names ...string) bool {
	for _, n := range names {
		if exists(filepath.Join(dir, n)) {
			return true
		}
	}
	return false
}

// depDir reports whether dir (named name, inside project) is a regenerable
// dependency or build folder, judged by the project's own marker files.
func depDir(project, dir, name string) bool {
	switch name {
	case "node_modules", ".next", ".nuxt", ".turbo", ".parcel-cache", ".svelte-kit":
		return anyExists(project, "package.json")
	case ".venv", "venv":
		return exists(filepath.Join(dir, "pyvenv.cfg"))
	case "target":
		return anyExists(project, "Cargo.toml", "pom.xml")
	case "build":
		return anyExists(project, "build.gradle", "build.gradle.kts", "CMakeLists.txt")
	case ".gradle":
		return anyExists(project, "settings.gradle", "settings.gradle.kts", "build.gradle", "build.gradle.kts")
	}
	return false
}

func (f *finder) ruleDeps() {
	projects := map[string][]string{}
	var order []string
	roots := append(f.projectRoots(), f.userDropDirs()...)
	roots = append(roots, f.env.rel(".local", "share"))
	for _, root := range roots {
		base := strings.Count(root, string(filepath.Separator))
		_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				if d != nil && d.IsDir() {
					return fs.SkipDir
				}
				return nil
			}
			if !d.IsDir() {
				return nil
			}
			if p != root && (f.env.isProtected(p) || d.Type()&os.ModeSymlink != 0) {
				return fs.SkipDir
			}
			name := d.Name()
			parent := filepath.Dir(p)
			if depDir(parent, p, name) {
				if _, ok := projects[parent]; !ok {
					order = append(order, parent)
				}
				projects[parent] = append(projects[parent], p)
				return fs.SkipDir
			}
			if name == ".git" || name == "node_modules" || (strings.HasPrefix(name, ".") && p != root) {
				return fs.SkipDir
			}
			if strings.Count(p, string(filepath.Separator))-base >= 5 {
				return fs.SkipDir
			}
			return nil
		})
	}
	for _, proj := range order {
		deps := projects[proj]
		isDep := map[string]bool{}
		for _, d := range deps {
			isDep[d] = true
		}
		pm := f.measure(proj, func(p string, d fs.DirEntry) bool { return isDep[p] || d.Name() == ".git" })
		if !pm.Complete {
			continue
		}
		age := f.days(pm.Newest)
		if age < idleProject {
			continue
		}
		var total int64
		var newest time.Time
		exact := true
		names := map[string]bool{}
		for _, d := range deps {
			m := f.measure(d, nil)
			total += m.Bytes
			exact = exact && m.Complete
			if m.Newest.After(newest) {
				newest = m.Newest
			}
			names[filepath.Base(d)] = true
		}
		if total < lim.deps {
			continue
		}
		var list []string
		for n := range names {
			list = append(list, n)
		}
		sort.Strings(list)
		f.add(TierMeal, KindDeps, fmt.Sprintf("%s 的依赖和编译产物", short(proj, f.env.Home)),
			fmt.Sprintf("项目 %d 天没改了。%s 都能随时重新安装或编译出来，项目代码不动。", age, strings.Join(list, "、")),
			deps, total, exact, newest)
	}
}

// ---------------------------------------------------------------- maybes

func (f *finder) ruleIdleTools() {
	var dirs []string
	for _, e := range readDir(f.env.Home) {
		if e.IsDir() && strings.HasPrefix(e.Name(), ".") {
			dirs = append(dirs, filepath.Join(f.env.Home, e.Name()))
		}
	}
	for _, e := range readDir(f.env.rel(".local", "share")) {
		if e.IsDir() {
			dirs = append(dirs, f.env.rel(".local", "share", e.Name()))
		}
	}
	for _, p := range dirs {
		if !f.eligible(p) {
			continue
		}
		m := f.measure(p, nil)
		if m.Bytes < lim.tool {
			continue
		}
		if !m.Complete {
			f.note("%s（至少 %s）太大，%v 内没数完，没法确认是否闲置", short(p, f.env.Home), HumanBytes(m.Bytes), f.budget)
			continue
		}
		age := f.days(m.Newest)
		if age < idleTool {
			continue
		}
		if isRepo, onlyHere, reason := f.env.Sys.GitState(p); isRepo && onlyHere {
			f.note("%s %s，不吃", short(p, f.env.Home), reason)
			continue
		}
		f.add(TierMaybe, KindIdleTool, short(p, f.env.Home),
			fmt.Sprintf("%d 天没有任何写入，像是不再用的工具留下的。吃掉的话它的设置和记录也会一起没。", age),
			[]string{p}, m.Bytes, true, m.Newest)
	}
}

func (f *finder) staleUse(p string, m Measure) (int, bool) {
	age := f.days(m.Newest)
	if age < idleMedia {
		return age, false
	}
	if t, ok := f.env.Sys.LastUsed(p); ok {
		if f.days(t) < idleMedia {
			return f.days(t), false
		}
		if f.days(t) < age {
			age = f.days(t)
		}
	}
	return age, true
}

func (f *finder) ruleOldMedia() {
	for _, root := range f.userDropDirs() {
		f.walkShallow(root, 2, func(p string, e os.DirEntry) bool {
			if e.IsDir() {
				return !strings.HasSuffix(e.Name(), ".app")
			}
			fi, err := e.Info()
			if err != nil || fi.Size() < lim.media {
				return false
			}
			m := f.measure(p, nil)
			if age, stale := f.staleUse(p, m); stale {
				f.add(TierMaybe, KindOldMedia, e.Name(), fmt.Sprintf("%d 天前下载的大文件，之后没打开过。", age),
					[]string{p}, m.Bytes, true, m.Newest)
			}
			return false
		})
	}
	movies := f.env.rel("Movies")
	for _, e := range readDir(movies) {
		if !e.IsDir() {
			continue
		}
		dir := filepath.Join(movies, e.Name())
		if !f.eligible(dir) {
			continue
		}
		m := f.measure(dir, nil)
		if m.Bytes < lim.media || !m.Complete {
			continue
		}
		if age, stale := f.staleUse(dir, m); stale {
			f.add(TierMaybe, KindOldMedia, short(dir, f.env.Home), fmt.Sprintf("这个视频文件夹 %d 天没动过。", age), []string{dir}, m.Bytes, true, m.Newest)
			continue
		}
		var paths []string
		var total int64
		var newest time.Time
		var oldest = -1
		for _, c := range readDir(dir) {
			p := filepath.Join(dir, c.Name())
			cm := f.measure(p, nil)
			if cm.Bytes < lim.mediaChild || !cm.Complete {
				continue
			}
			age, stale := f.staleUse(p, cm)
			if !stale {
				continue
			}
			paths = append(paths, p)
			total += cm.Bytes
			if cm.Newest.After(newest) {
				newest = cm.Newest
			}
			if oldest < 0 || age < oldest {
				oldest = age
			}
		}
		if len(paths) > 0 && total >= lim.media {
			f.add(TierMaybe, KindOldMedia, fmt.Sprintf("%s 里 %d 个旧视频", short(dir, f.env.Home), len(paths)),
				fmt.Sprintf("这些至少 %d 天没动过，也没打开过。", oldest), paths, total, true, newest)
		}
	}
}

// walkShallow calls fn for entries up to depth levels below root; fn returns
// whether to descend into a directory.
func (f *finder) walkShallow(root string, depth int, fn func(p string, e os.DirEntry) bool) {
	if depth <= 0 {
		return
	}
	for _, e := range readDir(root) {
		if strings.HasPrefix(e.Name(), ".") {
			continue
		}
		p := filepath.Join(root, e.Name())
		if f.env.isProtected(p) || e.Type()&os.ModeSymlink != 0 {
			continue
		}
		if fn(p, e) && e.IsDir() {
			f.walkShallow(p, depth-1, fn)
		}
	}
}

// HumanBytes formats a byte count for people.
func HumanBytes(n int64) string {
	switch {
	case n >= gb:
		return fmt.Sprintf("%.1f GB", float64(n)/float64(gb))
	case n >= mb:
		return fmt.Sprintf("%.0f MB", float64(n)/float64(mb))
	case n >= 1<<10:
		return fmt.Sprintf("%.0f KB", float64(n)/1024)
	}
	return fmt.Sprintf("%d B", n)
}
