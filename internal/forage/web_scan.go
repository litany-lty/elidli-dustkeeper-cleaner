package forage

import (
	"crypto/sha256"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"dustkeeper/internal/fsops"
)

// Only a bounded batch of the largest old entries in each app is proposed.
// Larger caches are drained over multiple independent reviews. No folder,
// index, sparse stream, sibling or unindexed file becomes a deletion target.
const webBatchLimit = 8192
const webGlobalLimit = 49152
const webMinBatch = 1 << 20

type WebSurvey struct {
	Observed     []CareChoice `json:"observed,omitempty"`
	BusyApps     []string     `json:"busy_apps,omitempty"`
	Files        int          `json:"files"`
	Apps         int          `json:"apps"`
	Bytes        int64        `json:"bytes"`
	EligibleAuto int64        `json:"eligible_auto"`
	Busy         int          `json:"busy"`
	Recent       int          `json:"recent"`
	Unverified   int          `json:"unverified"`
	Limited      bool         `json:"limited"`
}
type webItem struct {
	file  compilerEntry
	used  time.Time
	stamp string
}
type webSet struct {
	script                       *scriptIdentity
	revision                     string
	loc                          webLocation
	dir, marker, index, indexDir compilerEntry
	items                        []webItem
	recent, unknown              int
	more                         bool
	id                           string
	bytes                        int64
}

func webFolder(d *fsops.Dir, rel string, dev uint64) (compilerEntry, bool) {
	id, tok, err := d.Stat()
	if err != nil || id.Kind != "directory" || id.Device != dev || tok.UID != uint32(os.Getuid()) || tok.Mode&0022 != 0 {
		return compilerEntry{}, false
	}
	return compilerEntry{name: rel, id: id, token: tok}, true
}

func webSame(d *fsops.Dir, f compilerEntry) bool {
	id, tok, blocked, err := d.StatEntryWithBlocked(f.name)
	return err == nil && !blocked && f.matches(id, tok)
}

func (s *webSet) stable(d, sub *fsops.Dir) bool {
	id, tok, err := d.Stat()
	return err == nil && s.dir.matches(id, tok) && webSame(d, s.marker) && webSame(d, s.indexDir) && webSame(sub, s.index)
}

func (s *webSet) seal(at time.Time) {
	h := sha256.New()
	fmt.Fprintf(h, "web-v1/%q/%d/%d/%v/%d/%v/%d/%v", s.loc.path, s.dir.id.Device, s.dir.id.Inode, s.dir.token, s.marker.id.Inode, s.marker.token, s.index.id.Inode, s.index.token)
	if s.script != nil {
		fmt.Fprint(h, s.script.digest)
	}
	s.bytes = 0
	for _, x := range s.items {
		fmt.Fprint(h, x.stamp)
		s.bytes += x.file.bytes
	}
	m := Measure{Complete: true, Bytes: s.bytes, Print: Fingerprint{Path: s.loc.path, Device: s.dir.id.Device, Inode: s.dir.id.Inode, ChangeNS: s.dir.token.CTimeNS, Tree: fmt.Sprintf("%x", h.Sum(nil))}}
	s.revision = m.Print.Tree
	s.id = "w." + releaseID(at, m)
}
func webStamp(loc webLocation, dir, f compilerEntry, last time.Time) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("web-file-1/%q/%d/%d/%q/%d/%v/%d/%d", loc.path, dir.id.Device, dir.id.Inode, f.name, f.id.Inode, f.token, f.bytes, last.UnixNano()))))
}
func (s *webSet) selected(names map[string]bool, at time.Time) *webSet {
	dst := *s
	dst.items = nil
	for _, f := range s.items {
		if names[f.stamp] {
			dst.items = append(dst.items, f)
		}
	}
	dst.seal(at)
	return &dst
}

func (e *Env) inspectWeb(loc webLocation, at, deadline time.Time) (*webSet, error) {
	if time.Now().After(deadline) || e.webProtected(loc.app) || !plainPath(loc.path, false) {
		return nil, errCareChanged
	}
	rel, err := filepath.Rel(e.Home, loc.path)
	if err != nil || !filepath.IsLocal(rel) {
		return nil, errCareChanged
	}
	root, err := fsops.OpenRoot(e.Home)
	if err != nil {
		return nil, errCareChanged
	}
	defer root.Close()
	var script *scriptIdentity
	if !loc.http {
		script = e.scriptIdentityFor(root, loc, at)
		if script == nil {
			return nil, errCareChanged
		}
	} else if e.profileScripts {
		return nil, errCareChanged
	}
	d, err := root.OpenDir([]byte(rel))
	if err != nil {
		return nil, errCareChanged
	}
	defer d.Close()
	sub, err := root.OpenDir([]byte(filepath.Join(rel, "index-dir")))
	if err != nil {
		return nil, errCareChanged
	}
	defer sub.Close()
	dir, ok := webFolder(d, rel, root.Dev())
	if !ok {
		return nil, errCareChanged
	}
	child, ok := webFolder(sub, "index-dir", root.Dev())
	if !ok {
		return nil, errCareChanged
	}
	marker, index, records, ok := webIndexFiles(d, sub, root.Dev(), at)
	if !ok {
		return nil, errCareChanged
	}
	s := &webSet{loc: loc, dir: dir, indexDir: child, marker: marker, index: index, script: script}
	if script != nil {
		script.bind(s)
	}
	list, err := d.Readdir(webMaxRecords*2 + 8)
	if err != nil && err != io.EOF || len(list) >= webMaxRecords*2+8 {
		return nil, errCareChanged
	}
	type pick struct {
		name  string
		id    uint64
		value webIndexEntry
	}
	candidates := make([]pick, 0, len(records))
	paired := map[string]bool{}
	for _, de := range list {
		name := de.Name()
		if name == "index" || name == "index-dir" || name == ".DS_Store" {
			continue
		}
		// A second stream of *any* type makes the group ineligible, including
		// a symlink, a directory, or alternate casing on macOS.
		lower := strings.ToLower(name)
		if simplePayload.MatchString(lower) && (!strings.HasSuffix(lower, "_0") || name != lower) {
			paired[lower[:16]] = true
			continue
		}
		// Mixed or downloaded files are never examined as cache data.
		if !simplePayload.MatchString(name) || !de.Type().IsRegular() {
			s.unknown++
			continue
		}
		id, err := strconv.ParseUint(name[:16], 16, 64)
		item, ok := records[id]
		if err != nil || !ok || item.used.IsZero() || item.size <= 0 {
			s.unknown++
			continue
		}
		if at.Sub(item.used) < webIdle {
			s.recent++
			continue
		}
		candidates = append(candidates, pick{name, id, item})
	}
	slices.SortFunc(candidates, func(a, b pick) int {
		if a.value.size > b.value.size {
			return -1
		}
		if a.value.size < b.value.size {
			return 1
		}
		return strings.Compare(a.name, b.name)
	})
	for _, p := range candidates {
		if time.Now().After(deadline) {
			return nil, errCareChanged
		}
		if len(s.items) >= webBatchLimit {
			s.more = true
			break
		}
		if paired[p.name[:16]] {
			s.unknown++
			continue
		}
		f, ok := webFile(d, p.name, 512<<20, root.Dev())
		if !ok || f.token.Size > p.value.size {
			s.unknown++
			continue
		}
		latest := time.Unix(0, max(f.token.MTimeNS, f.token.CTimeNS))
		if latest.Before(p.value.used) {
			latest = p.value.used
		}
		if at.Sub(latest) < webIdle {
			s.recent++
			continue
		}
		if !webRead(d, &f, func(r io.ReaderAt) bool {
			if loc.http {
				return validWebPayload(r, f.token.Size, p.id, true)
			}
			return validJavaScriptPayload(r, f.token.Size, p.id, p.value)
		}) {
			s.unknown++
			continue
		}
		stamp := webStamp(loc, dir, f, latest)
		// Keep existing read-only observation membership independent of app
		// changes. Automatic clocks and every release ticket bind the proof.
		if s.script != nil && (e.profileScripts || e.watchConsent() != "") {
			stamp = fmt.Sprintf("%x", sha256.Sum256([]byte(s.script.digest+stamp)))
		}
		s.items = append(s.items, webItem{f, latest, stamp})
	}
	if !s.stable(d, sub) || !e.webIdentityCurrent(s) || time.Now().After(deadline) {
		return nil, errCareChanged
	}
	s.seal(at)
	return s, nil
}

func (e *Env) scanWeb(at, deadline time.Time) ([]*webSet, WebSurvey) {
	var survey WebSurvey
	locations := e.webLocations(deadline)
	if len(locations) == 0 {
		return nil, survey
	}
	obs := e.webOpen(deadline)
	if obs.Coverage != "visible_processes_only" {
		survey.Limited = true
		return nil, survey
	}
	var sets []*webSet
	apps, busy := map[string]bool{}, map[string]bool{}
	slices.SortFunc(locations, func(a, b webLocation) int { return strings.Compare(a.path, b.path) })
	for _, loc := range locations {
		if time.Now().After(deadline) || survey.Files >= webGlobalLimit || len(sets) >= 96 {
			survey.Limited = true
			break
		}
		if e.webBusy(loc, obs) {
			busy[loc.app] = true
			continue
		}
		s, err := e.inspectWeb(loc, at, deadline)
		if err != nil {
			survey.Unverified++
			continue
		}
		survey.Recent += s.recent
		survey.Unverified += s.unknown
		if s.bytes < webMinBatch {
			continue
		}
		if len(s.items) > webGlobalLimit-survey.Files {
			survey.Limited = true
			continue
		}
		survey.Limited = survey.Limited || s.more
		survey.Files += len(s.items)
		survey.Bytes += s.bytes
		sets = append(sets, s)
		apps[loc.app] = true
	}
	survey.Limited = survey.Limited || time.Now().After(deadline)
	survey.Apps = len(apps)
	survey.Busy = len(busy)
	for p := range busy {
		survey.BusyApps = append(survey.BusyApps, filepath.Base(p))
	}
	slices.Sort(survey.BusyApps)
	return sets, survey
}

// Only a fresh selector for the unobserved remainder may be used to apply
// a plan. A protection selector for the watch list cannot authorize removal.
func (s *webSet) notObserved(members map[string]bool, at time.Time) *webSet {
	if len(members) == 0 {
		return s
	}
	keep := map[string]bool{}
	for _, x := range s.items {
		// Before the stronger automatic identity was introduced, a hold
		// used the unchanged file stamp. Never release that existing hold.
		if members[x.stamp] || s.script != nil && members[webStamp(s.loc, s.dir, x.file, x.used)] {
			continue
		}
		keep[x.stamp] = true
	}
	if len(keep) == len(s.items) {
		return s
	}
	return s.selected(keep, at)
}

// This selector replaces the full group. It is never added to its size.
// Reconstruct the same set at the original scan time during verification.
type WebSubset struct {
	ID       string `json:"id"`
	Revision string `json:"revision"`
	Idle     int    `json:"idle_days"`
	Files    int    `json:"files"`
	Bytes    int64  `json:"bytes"`
}

func (s *webSet) mature(at time.Time) (*webSet, int) {
	keep := map[string]bool{}
	age := time.Duration(1<<63 - 1)
	for _, x := range s.items {
		if idle := at.Sub(x.used); idle >= webAutoIdle {
			keep[x.stamp] = true
			age = min(age, idle)
		}
	}
	if len(keep) == len(s.items) {
		return s, int(age / archiveDay)
	}
	return s.selected(keep, at), int(age / archiveDay)
}

func (e *Env) webPlan(at, deadline time.Time) ([]CareChoice, WebSurvey) {
	sets, stats := e.scanWeb(at, deadline)
	var out []CareChoice
	members, err := e.webObservationMembers()
	if err != nil {
		return nil, WebSurvey{Limited: true}
	}
	for _, full := range sets {
		s := full.notObserved(members, at)
		if s.bytes < full.bytes {
			stats.Observed = append(stats.Observed, CareChoice{ID: "o." + full.id[2:], Title: full.loc.title, Path: full.loc.path, Kind: "web_observed", Bytes: full.bytes - s.bytes, Reason: "仅观察，已从清理方案中排除。", Impact: "observe"})
		}
		if s.bytes < webMinBatch {
			continue
		}
		// The inventory includes watched files. The longer idle threshold
		// applies only to files still in this proposal, never to the hold.
		age := time.Duration(1<<63 - 1)
		for _, x := range s.items {
			idle := at.Sub(x.used)
			if idle >= webAutoIdle {
				stats.EligibleAuto += x.file.bytes
			}
			age = min(age, idle)
		}
		line := fmt.Sprintf("仅处理 %d 个已核验的缓存文件，最近使用和改动都在 %d 天前或更早。保留索引、设置和其他数据。", len(s.items), int(age/archiveDay))
		impact := "local"
		if s.loc.http {
			impact = "network"
		}
		var subset *WebSubset
		if age < webAutoIdle {
			if older, days := s.mature(at); older.bytes >= webMinBatch && older.bytes < s.bytes {
				subset = &WebSubset{older.id, older.revision, days, len(older.items), older.bytes}
			}
		}
		out = append(out, CareChoice{Mature: subset, Revision: s.revision, IdleDays: int(age / archiveDay), Files: len(s.items), ID: s.id, Title: s.loc.title, Path: s.loc.path, Kind: "web_cache", Bytes: s.bytes, Reason: line, Impact: impact})
	}
	return out, stats
}
