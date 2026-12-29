package forage

import (
	"fmt"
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
	activeWindow  = time.Hour // short activity guard for duplicate and staged-file checks
)

// Size floors. A variable so tests can use small files.
var lim = struct{ snack, appCache, logs, tool, media, mediaChild, deps, dir, installer, idleSort int64 }{
	snack: 50 * mb, appCache: 200 * mb, logs: 20 * mb, tool: 300 * mb, media: 300 * mb,
	mediaChild: 100 * mb, deps: 20 * mb, dir: mb, installer: mb, idleSort: 128 * mb,
}

type finder struct {
	env               *Env
	now               time.Time
	budget            time.Duration
	mu                sync.Mutex
	found             []Candidate
	notes             []string
	mcache            map[string]Measure
	mcacheM           sync.Mutex
	projects          map[string][]string
	duplicateReserved []string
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
	if !f.eligible(p) {
		return Measure{}
	}
	m := f.env.measurePath(p, time.Now().Add(f.budget), skip)
	if skip == nil {
		f.mcacheM.Lock()
		f.mcache[p] = m
		f.mcacheM.Unlock()
	}
	return m
}

func (f *finder) eligible(p string) bool {
	if !f.env.insideHome(p) || f.env.isProtected(p) || !plainPath(p, false) {
		return false
	}
	fi, err := os.Lstat(p)
	if err != nil || fi.Mode()&os.ModeSymlink != 0 {
		return false
	}
	return true
}

func (f *finder) add(tier Tier, kind, title, reason string, paths []string, bytes int64, exact bool, newest time.Time) {
	f.offer(Candidate{Tier: tier, Kind: kind, Title: title, Reason: reason, Paths: paths, Bytes: bytes, Exact: exact, Newest: newest})
}

func (f *finder) offer(c Candidate) {
	if !c.Exact || len(c.Paths) == 0 {
		return
	}
	sort.Strings(c.Paths)
	var lower bool
	if c.Kind == KindDeps {
		project := filepath.Dir(c.Paths[0])
		if why := f.env.activityRisk(project, true, idleProject*24*time.Hour); why != "" {
			f.note("%s %s，先保留", short(project, f.env.Home), why)
			return
		}
	}
	for _, p := range c.Paths {
		m := f.measure(p, nil)
		if !m.Complete || m.Unsafe != "" {
			return
		}
		if why := f.env.repoRisk(m); why != "" {
			f.note("%s %s，先保留", short(p, f.env.Home), why)
			return
		}
		hide, demote := f.env.choices.decision(m.Print, c.Tier)
		if hide {
			return
		}
		lower = lower || demote
		c.Prints = append(c.Prints, m.Print)
	}
	if lower {
		c.Tier = TierMaybe
		c.Reason = "你之前保留过这里的文件。" + c.Reason
	}
	c.Selected = c.Tier != TierMaybe
	if c.Kind == KindDuplicate && !validDuplicateGroup(c) {
		return
	}
	f.mu.Lock()
	f.found = append(f.found, c)
	f.mu.Unlock()
}

func (f *finder) readDir(dir string) []os.DirEntry {
	if !f.env.canList(dir) {
		return nil
	}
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
	{".cache/go-build", "Go 编译缓存"},
	{"Library/Caches/pip", "pip 缓存"},
	{"Library/Caches/pypoetry", "Poetry 缓存"},
	{"Library/Caches/CocoaPods", "CocoaPods 缓存"},
	{"Library/Caches/electron-builder", "electron-builder 缓存"},
	{"Library/Caches/*-updater", "应用更新文件"},
	{"Library/Caches/*.ShipIt", "应用更新文件"},
	{"Library/Developer/CoreSimulator/Caches", "iOS 模拟器缓存"},
	{".npm/_cacache", "npm 缓存"},
	{".cache/uv", "uv 缓存"},
	{".cache/pip", "pip 缓存"},
	{".cargo/registry/cache", "Cargo 下载缓存"},
	{".bun/install/cache", "Bun 缓存"},
}

// Caches that are not safe to treat as disposable even though they live in
// Library/Caches.
var cacheDeny = regexp.MustCompile(`(?i)^(com\.apple\.|cloudkit|familycircle|com\.anthropic\.|com\.dustkeeper)`)

func (e *Env) knownCache(p string) bool {
	rel, err := filepath.Rel(e.Home, p)
	if err != nil || cacheDeny.MatchString(filepath.Base(p)) {
		return false
	}
	for _, spec := range snackCaches {
		if match, _ := filepath.Match(spec.glob, rel); match {
			return true
		}
	}
	return false
}

func (f *finder) snack(p, label string) {
	m := f.measure(p, nil)
	if m.Bytes < lim.snack {
		return
	}
	if !m.Print.IsDir {
		return
	}
	if why := f.env.cacheReview(p, m, f.now); why != "" {
		f.note("%s 缓存 · %s", short(p, f.env.Home), why)
		return
	}
	if f.env.autoCache(p) && !f.env.verifiedCache(p, p, m, time.Now().Add(f.budget)) {
		f.note("%s · 无法确认编译缓存的完整性，已保留", short(p, f.env.Home))
		return
	}
	if !f.env.autoCache(p) {
		if why := f.env.activityRisk(p, true, diskIdle); why != "" {
			f.note("%s 缓存 · %s", short(p, f.env.Home), why)
			return
		}
		f.add(TierMaybe, KindCache, label, "近 3 天未发现改动或占用。请先确认可以重新生成。", []string{p}, m.Bytes, true, m.Newest)
		return
	}
	// Explicitly skipped snacks stay manual even when otherwise idle.
	if hide, manual := f.env.choices.decision(m.Print, TierSnack); hide {
		return
	} else if manual {
		if f.env.activityRisk(p, true, diskIdle) == "" {
			f.add(TierMaybe, KindCache, label, "你之前保留过这里的文件。请核对后决定。", []string{p}, m.Bytes, true, m.Newest)
		}
		return
	}
	if why := f.env.cacheRisk(p, m, f.now, time.Now().Add(f.budget)); why != "" {
		f.note("%s 缓存 · %s", short(p, f.env.Home), why)
		return
	}
	f.add(TierSnack, KindCache, label, "至少 3 天没有改动，未发现占用。下次使用时会重新生成或下载。", []string{p}, m.Bytes, true, m.Newest)
}

func (f *finder) ruleSnacks() {
	seen := map[string]bool{}
	for _, s := range snackCaches {
		dir := f.env.rel(filepath.Dir(s.glob))
		if !f.env.canList(dir) {
			continue
		}
		matches := []string{f.env.rel(s.glob)}
		if strings.Contains(s.glob, "*") {
			matches = nil
			for _, d := range f.readDir(dir) {
				if match, _ := filepath.Match(filepath.Base(s.glob), d.Name()); match {
					matches = append(matches, filepath.Join(dir, d.Name()))
				}
			}
		}
		for _, p := range matches {
			if cacheDeny.MatchString(filepath.Base(p)) {
				continue
			}
			seen[p] = true
			f.snack(p, s.label)
		}
	}
	caches := f.env.rel("Library", "Caches")
	for _, e := range f.readDir(caches) {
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
	for _, rel := range reviewStores {
		f.measure(f.env.rel(rel), nil)
	}
	f.ruleOldLogs()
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

var crashDump = regexp.MustCompile(`(?i)(\.hprof$|^java_error_in_.*\.log$|^hs_err_pid\d+\.log$|\.dmp$|^core\.\d+$)`)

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

// ----- AI leftovers: reports, test files, old versions

var aiReport = regexp.MustCompile(`(?i)((^|[_\-. ])(report|analysis|round\d*|optimi[sz]ation|fix(es|_complete)?|verification|troubleshooting|handover|acceptance|closeout|execution|evolution)([_\-. ]|$))`)
var aiReportExt = map[string]bool{".md": true, ".html": true, ".htm": true, ".txt": true, ".log": true, ".json": true, ".csv": true}
var aiScratch = regexp.MustCompile(`(?i)^((test|tmp|temp|scratch|debug|output_test)([_\-.].*)?\.(html?|py|js|ts|md|txt|json|pdf|png)|ocr_page\d+\.png|page\d+_test\.png)$`)

var versioned = regexp.MustCompile(`(?i)^(.+?)(?:[_\-]v(\d+)|[_\-](final))?\.(py|js|ts|mjs|sh|md|html|txt)$`)
var backupFile = regexp.MustCompile(`(?i)(\.(bak|orig|old)|~)$`)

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

// Each root grants independent discovery scopes. Walking into a subfolder
// can only narrow them. Neither labels nor model suggestions change a tier.
type discoveryScope uint16

const (
	reports discoveryScope = 1 << iota
	versions
	transfers
	installers
	oldFiles
	namedFolders
	hiddenTools
	sharedTools
	movieFolders
)

type evidenceCatalog struct {
	*finder
	roots             map[string]discoveryScope
	recent, uncertain int
}

func (f *finder) ruleCatalog() {
	scopes := map[string]discoveryScope{
		f.env.Home:                   reports | versions | namedFolders | hiddenTools,
		f.env.rel(".local", "share"): namedFolders | sharedTools,
		f.env.rel("Movies"):          movieFolders,
	}
	for _, root := range f.userDropDirs() {
		scopes[root] |= reports | versions | namedFolders | transfers | installers | oldFiles
	}
	for _, root := range f.env.projectRoots() {
		scopes[root] |= namedFolders
	}
	catalog := evidenceCatalog{finder: f, roots: scopes}
	for _, root := range sortedNames(scopes) {
		catalog.visit(root, 0)
	}
	catalog.finishRemnants()
}

// Groups contain only paths backed by this inventory. Admission to the
// menu still goes through offer's independent identity and keeper checks.
type evidenceGroup struct {
	paths  []string
	bytes  int64
	newest time.Time
}

func (g *evidenceGroup) include(p string, m Measure) {
	g.paths = append(g.paths, p)
	g.bytes += m.Bytes
	if m.Newest.After(g.newest) {
		g.newest = m.Newest
	}
}

func (g evidenceGroup) examples() string {
	names := make([]string, 0, 3)
	for _, p := range g.paths[:min(3, len(g.paths))] {
		names = append(names, filepath.Base(p))
	}
	return strings.Join(names, "、")
}

type savedVersion struct {
	name string
	rank int
}

// A drop folder can contain a preallocated transfer. A companion may
// appear after discovery beside the file or the folder containing it.
// Use the same no-follow veto when collecting and immediately before moving.
func (e *Env) pendingDrop(path string) bool {
	downloads, desktop := e.rel("Downloads")+"/", e.rel("Desktop")+"/"
	for p := path; strings.HasPrefix(p, downloads) || strings.HasPrefix(p, desktop); p = filepath.Dir(p) {
		if _, err := os.Lstat(p + ".aria2"); !os.IsNotExist(err) {
			return true
		}
	}
	return false
}

func (c *evidenceCatalog) visit(dir string, scope discoveryScope) {
	// The same directory can also be an explicit project root. Merge only
	// identical path spellings and consume each root once, parent first.
	scope |= c.roots[dir]
	delete(c.roots, dir)
	if scope == 0 || !c.env.canList(dir) {
		return
	}
	if scope&versions != 0 && exists(filepath.Join(dir, ".git")) {
		scope &^= versions
	}
	var scratch, downloaded, older evidenceGroup
	families := map[string][]savedVersion{}
	for _, entry := range c.readDir(dir) {
		name := entry.Name()
		path := filepath.Join(dir, name)
		folder := entry.IsDir()
		visible := !strings.HasPrefix(name, ".")
		if folder {
			if scope&namedFolders != 0 && !partialName(name) {
				c.reviewFolder(path, name, false)
			}
			if scope&sharedTools != 0 || scope&hiddenTools != 0 && !visible && !splitTool[name] {
				c.reviewFolder(path, name, true)
			}
			if scope&movieFolders != 0 {
				c.movies(path)
			}
		} else {
			if scope&reports != 0 {
				c.report(path, name, &scratch, &downloaded)
			}
			if scope&versions != 0 {
				if backupFile.MatchString(name) {
					source := backupFile.ReplaceAllString(name, "")
					if source != "" && source != "." && source != ".." {
						original := filepath.Join(dir, source)
						if st, err := os.Lstat(original); err == nil && st.Mode().IsRegular() && c.eligible(original) {
							c.oldRecord(&older, path)
						}
					}
				} else if v := versioned.FindStringSubmatch(name); v != nil {
					rank := 1
					if v[2] != "" {
						rank, _ = strconv.Atoi(v[2])
					}
					if v[3] != "" {
						rank = 1 << 20
					}
					key := strings.ToLower(v[1] + "." + v[4])
					families[key] = append(families[key], savedVersion{name, rank})
				}
			}
		}
		if !visible || scope&(transfers|installers|oldFiles) == 0 {
			continue
		}
		if partialName(name) {
			if scope&transfers != 0 {
				c.remnant(kindPartial, path, name)
			}
			continue
		}
		// Version discovery below a drop root has a narrower scope.
		// Package and transfer exclusions apply separately to media.
		child := versions
		if !strings.HasSuffix(name, ".aria2") && !c.env.isProtected(path) && entry.Type()&os.ModeSymlink == 0 && !c.env.pendingDrop(path) {
			if scope&installers != 0 && isInstaller(name, folder, scope&transfers != 0) {
				c.install(path)
			} else if !strings.HasSuffix(name, ".app") {
				child |= installers
			}
			if scope&oldFiles != 0 {
				if folder && !strings.HasSuffix(name, ".app") {
					child |= oldFiles
				}
				if !folder {
					if st, err := entry.Info(); err == nil && st.Size() >= lim.media {
						m := c.measure(path, nil)
						if age, ok := c.staleUse(path, m); ok {
							c.add(TierMaybe, KindOldMedia, name, fmt.Sprintf("大文件，最近可查的修改或打开记录在 %d 天前。", age), []string{path}, m.Bytes, true, m.Newest)
						}
					}
				}
			}
		}
		if folder && scope&transfers != 0 {
			c.visit(path, child)
		}
	}
	if len(scratch.paths) > 0 {
		c.add(TierMaybe, KindAIReport, fmt.Sprintf("%d 个疑似报告和测试文件（%s）", len(scratch.paths), short(dir, c.env.Home)),
			fmt.Sprintf("名称与报告或草稿相似，例如 %s。至少 %d 天没有改动，请确认用途。", scratch.examples(), c.days(scratch.newest)),
			scratch.paths, scratch.bytes, true, scratch.newest)
	}
	if len(downloaded.paths) > 0 {
		c.add(TierMaybe, KindAIReport, fmt.Sprintf("%d 个报告类文件（%s）", len(downloaded.paths), short(dir, c.env.Home)),
			fmt.Sprintf("像 %s。至少 %d 天没有改动，请确认是否仍有用。", downloaded.examples(), c.days(downloaded.newest)),
			downloaded.paths, downloaded.bytes, true, downloaded.newest)
	}
	var kept []string
	for _, family := range families {
		if len(family) < 2 {
			continue
		}
		sort.Slice(family, func(i, j int) bool { return family[i].rank > family[j].rank })
		if family[0].rank <= 1 {
			continue
		}
		kept = append(kept, family[0].name)
		for _, v := range family[1:] {
			c.oldRecord(&older, filepath.Join(dir, v.name))
		}
	}
	if len(older.paths) > 0 {
		why := "这些是旧版本或备份文件"
		if len(kept) > 0 {
			sort.Strings(kept)
			why = fmt.Sprintf("同目录有更高版本号的文件（%s）。以下文件可能有独立改动，已", strings.Join(kept[:min(3, len(kept))], "、"))
		}
		c.add(TierMaybe, KindOldVersion, fmt.Sprintf("%d 个旧版本文件（%s）", len(older.paths), short(dir, c.env.Home)),
			fmt.Sprintf("%s %d 天没动了。", why, c.days(older.newest)), older.paths, older.bytes, true, older.newest)
	}
}

func (c *evidenceCatalog) oldRecord(group *evidenceGroup, path string) {
	m := c.measure(path, nil)
	if c.days(m.Newest) >= idleReport {
		group.include(path, m)
	}
}

func (c *evidenceCatalog) report(path, name string, scratch, downloaded *evidenceGroup) {
	if crashDump.MatchString(name) {
		m := c.measure(path, nil)
		if c.days(m.Newest) >= 1 {
			c.add(TierMeal, KindCrashDump, name, fmt.Sprintf("程序崩溃时留下的内存转储（%d 天前），只在排查那次崩溃时有用。", c.days(m.Newest)), []string{path}, m.Bytes, true, m.Newest)
		}
	}
	if aiScratch.MatchString(name) {
		c.oldRecord(scratch, path)
	} else if aiReport.MatchString(name) && aiReportExt[strings.ToLower(filepath.Ext(name))] {
		if filepath.Dir(path) == c.env.rel("Downloads") {
			scratch = downloaded
		}
		c.oldRecord(scratch, path)
	}
}

func (c *evidenceCatalog) install(path string) {
	m := c.measure(path, nil)
	age := c.days(m.Newest)
	if age < idleInstaller || m.Bytes < lim.installer {
		return
	}
	why := fmt.Sprintf("疑似安装包，%d 天未修改。请确认已安装，并保留仍需离线使用的镜像。", age)
	if ext := strings.ToLower(filepath.Ext(path)); ext == ".exe" || ext == ".msi" {
		why = fmt.Sprintf("Windows 安装包或程序，%d 天未修改。请先确认是否仍需使用。", age)
	}
	c.add(TierMeal, KindInstaller, filepath.Base(path), why, []string{path}, m.Bytes, m.Complete, m.Newest)
}

// Known stores have their own evidence requirements. An idle tool must
// never absorb one of them through the containing directory.
var splitTool = map[string]bool{".gradle": true, ".npm": true, ".cache": true, ".m2": true, ".cargo": true, ".bun": true}

func (c *evidenceCatalog) reviewFolder(path, name string, tool bool) {
	kind, why, days, minimum := KindIdleTool, "", idleTool, lim.tool
	if !tool {
		name = strings.TrimPrefix(name, ".")
		days, minimum = idleDated, lim.dir
		if t, ok := nameDate(name); ok && c.days(t) >= idleDated {
			kind, why = KindDatedDir, fmt.Sprintf("名字里的日期 %s 已经过去 %d 天", t.Format("2006-01-02"), c.days(t))
		} else if tempName.MatchString(name) {
			kind, why = KindTempDir, "目录名像临时目录"
		} else if m := hashSuffix.FindStringSubmatch(name); m != nil && looksLikeHash(m[2]) {
			kind, why = KindCheckout, fmt.Sprintf("目录名带有类似提交编号的后缀 %s", m[2])
		} else {
			return
		}
	}
	if !c.eligible(path) {
		return
	}
	m := c.measure(path, nil)
	title := short(path, c.env.Home)
	if !m.Complete {
		if !tool {
			c.note("%s 太大或读不全，没法确认有没有在用，跳过", title)
		} else if m.Bytes >= minimum {
			c.note("%s（至少 %s）有受保护或未读完的内容，已保留", title, HumanBytes(m.Bytes))
		}
		return
	}
	age := c.days(m.Newest)
	if m.Bytes < minimum || age < days || m.HasUserState || m.Links || tool && len(m.Repos) > 0 {
		return
	}
	if tool {
		why = fmt.Sprintf("%d 天没有任何写入，像是不再用的工具留下的。吃掉的话它的设置和记录也会一起没。", age)
	} else {
		why = fmt.Sprintf("%s，已有 %d 天未改动。可能含工作成果，请逐项确认。", why, age)
	}
	c.add(TierMaybe, kind, title, why, []string{path}, m.Bytes, true, m.Newest)
}

func (c *evidenceCatalog) movies(dir string) {
	if !c.eligible(dir) {
		return
	}
	m := c.measure(dir, nil)
	if !m.Complete || m.Bytes < lim.media {
		return
	}
	if age, ok := c.staleUse(dir, m); ok {
		c.add(TierMaybe, KindOldMedia, short(dir, c.env.Home), fmt.Sprintf("这个视频文件夹 %d 天没动过。", age), []string{dir}, m.Bytes, true, m.Newest)
		return
	}
	var g evidenceGroup
	oldest := -1
	for _, e := range c.readDir(dir) {
		path := filepath.Join(dir, e.Name())
		m := c.measure(path, nil)
		if m.Bytes < lim.mediaChild || !m.Complete {
			continue
		}
		if age, ok := c.staleUse(path, m); ok {
			g.include(path, m)
			if oldest < 0 || age < oldest {
				oldest = age
			}
		}
	}
	if len(g.paths) > 0 && g.bytes >= lim.media {
		c.add(TierMaybe, KindOldMedia, fmt.Sprintf("%s 里 %d 个旧视频", short(dir, c.env.Home), len(g.paths)),
			fmt.Sprintf("这些文件至少 %d 天没有可查的改动或使用记录。", oldest), g.paths, g.bytes, true, g.newest)
	}
}

// ----- dependency and build folders of stale projects

func (env *Env) projectRoots() []string {
	var out []string
	for _, r := range []string{"IdeaProjects", "workspace", "work", "WorkBuddy", "cursor_work", "projects", "code", "dev", "src", "go/src"} {
		out = append(out, env.rel(r))
	}
	for _, r := range env.Config.ProjectRoots {
		if strings.HasPrefix(r, "~/") {
			r = env.rel(r[2:])
		}
		if r != "" {
			if !filepath.IsAbs(r) {
				r = env.rel(r)
			}
			if env.insideHome(filepath.Clean(r)) {
				out = append(out, filepath.Clean(r))
			}
		}
	}
	return out
}

func exists(p string) bool { _, err := os.Lstat(p); return err == nil }

func anyExists(dir string, names ...string) bool {
	for _, n := range names {
		if fi, err := os.Lstat(filepath.Join(dir, n)); err == nil && fi.Mode().IsRegular() && fi.Size() > 0 {
			return true
		}
	}
	return false
}

// depDir reports whether dir (named name, inside project) is a regenerable
// dependency or build folder, judged by the project's own marker files.
func depDir(project, dir, name string) bool {
	switch name {
	case "node_modules":
		return anyExists(project, "package.json") && anyExists(project, "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb")
	case ".next", ".nuxt", ".turbo", ".parcel-cache", ".svelte-kit":
		return anyExists(project, "package.json")
	case ".venv", "venv":
		return anyExists(dir, "pyvenv.cfg") && anyExists(project, "requirements.txt", "poetry.lock", "uv.lock", "Pipfile.lock", "pdm.lock")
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
	roots := append(f.env.projectRoots(), f.userDropDirs()...)
	roots = append(roots, f.env.rel(".local", "share"))
	for _, root := range dedupeStrings(roots) {
		if !f.env.canList(root) {
			continue
		}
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
			if !f.env.isProtected(parent) && depDir(parent, p, name) {
				if _, ok := projects[parent]; !ok {
					order = append(order, parent)
				}
				projects[parent] = append(projects[parent], p)
				return fs.SkipDir
			}
			if name == ".git" || name == "node_modules" || partialName(name) || (strings.HasPrefix(name, ".") && p != root) {
				return fs.SkipDir
			}
			if strings.Count(p, string(filepath.Separator))-base >= 5 {
				return fs.SkipDir
			}
			return nil
		})
	}
	f.projects = projects
	for _, proj := range order {
		deps := dedupeStrings(projects[proj])
		isDep := map[string]bool{}
		var group evidenceGroup
		names := map[string]bool{}
		complete := true
		for _, d := range deps {
			isDep[d] = true
			m := f.measure(d, nil)
			group.include(d, m)
			complete = complete && m.Complete
			names[filepath.Base(d)] = true
		}
		if group.bytes < lim.deps || !complete || f.days(group.newest) < idleProject {
			continue
		}
		pm := f.measure(proj, func(p string, d fs.DirEntry) bool { return isDep[p] || d.Name() == ".git" })
		age := min(f.days(pm.Newest), f.days(group.newest))
		if !pm.Complete || age < idleProject {
			continue
		}
		list := sortedNames(names)
		f.add(TierMeal, KindDeps, fmt.Sprintf("%s 的依赖和编译产物", short(proj, f.env.Home)),
			fmt.Sprintf("项目和依赖至少 %d 天没改动。发现了对应的依赖清单或构建配置，可检查后重新安装或编译 %s。", age, strings.Join(list, "、")),
			group.paths, group.bytes, true, group.newest)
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
