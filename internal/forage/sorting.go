package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

const (
	sortDownload = "sort_download"
	sortHold     = 30 * 24 * time.Hour
	sortIdle     = 90 * 24 * time.Hour
	sortGap      = 24 * time.Hour
)

// No filenames or permissions are read from the observation history. The
// current inventory, consent and consent-bound ledger must independently agree.
type SortResult struct {
	// At most three allowlisted extensions from successful operations, never paths.
	Samples  []string  `json:"samples,omitempty"`
	Checked  time.Time `json:"checked"`
	Watching int       `json:"watching"`
	Staged   int       `json:"staged"`
	Holding  int       `json:"holding"`
	Retained int       `json:"retained"`
	Cleared  int       `json:"cleared"`
	Bytes    int64     `json:"deleted_bytes"`
	Limited  bool      `json:"limited"`
}

func (r *SortResult) sample(path string) {
	if len(r.Samples) >= 3 {
		return
	}
	ext := strings.ToLower(filepath.Ext(path))
	switch ext {
	case ".zip", ".gz", ".7z", ".rar", ".pkg", ".dmg", ".xip", ".apk":
		r.Samples = append(r.Samples, ext)
	}
}

type sortHistory = trackingHistory[SortResult, time.Time]

func (r SortResult) observations() (time.Time, int) { return r.Checked, r.Watching }

func sortKey(values ...any) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("sort-v1:%#v", values))))
}
func (e *Env) sortPath() string { return filepath.Join(e.DataDir, "idle-sort.json") }
func (e *Env) sortHistory() (sortHistory, error) {
	empty := sortHistory{Scope: sortKey(e.Config.sortConsent()), Seen: map[string]time.Time{}}
	return empty.resume(e.sortPath(), e.Now(), 7*archiveDay, 250, false, errors.New("闲置观察记录异常，保留文件"), validWatchTime)
}

var packageName = regexp.MustCompile(`(?i)^[^.\x00-\x1f/][^\x00-\x1f/]{0,166}\.(pkg|dmg|xip|apk|zip|rar|7z|tar\.gz)$`)
var personalName = regexp.MustCompile(`(?i)(backup|restore|project|source|private|photos|icloud|archive[-_ ]?only|备份|原件|素材|相册|照片|项目|源码|工程|归档|合同|财务|证件|保留|不要删)`)

func (e *Env) sortKind(path string) string {
	if !e.insideHome(path) || e.isProtected(path) || e.inCheckout(path) || !plainPath(path, true) {
		return ""
	}
	name, dir := filepath.Base(path), filepath.Dir(path)
	if dir == e.rel("Downloads") && packageName.MatchString(name) && sortMember(strings.TrimSuffix(name, filepath.Ext(name))) {
		return sortDownload
	}
	// A render script and a movie cannot establish that the source frames can be recreated.
	return ""
}

func sortMarker(id string, e *Entry) string {
	if len(e.Bites) != 1 {
		return ""
	}
	b := e.Bites[0]
	return sortKey("ledger", id, e.ID, e.BatchID, e.CandidateID, e.Kind, e.ContentHash, e.EatenAt.UnixNano(), e.DigestAt.UnixNano(),
		b.Orig, b.Stored, b.Bytes, b.Print.Device, b.Print.Inode, b.Print.ChangeNS, b.Print.Size, b.Print.Tree, b.Print.ModTime.UnixNano())
}

type sortPermit struct {
	path, kind, basis, observation string
	deadline                       time.Time
	entry                          *Entry
	ref                            string
	identity                       Fingerprint
}

func (p *sortPermit) matches(entry *Entry, id string, now time.Time) bool {
	return id != "" && entry.State == StateInStomach && entry.Pending == "" && entry.DigestPaused && entry.Note == "" &&
		entry.Kind == p.kind && entry.ContentHash == p.basis && entry.Tier == TierMaybe && len(entry.Bites) == 1 && entry.Bites[0].Orig == p.path &&
		!entry.Bites[0].Gone && entry.Bites[0].RestoredTo == "" && entry.Bites[0].PendingTo == "" &&
		!entry.EatenAt.IsZero() && entry.DigestAt.Equal(entry.EatenAt.Add(sortHold)) && !now.Before(entry.DigestAt) &&
		p.kind == sortDownload && entry.SortMarker != "" && entry.SortMarker == sortMarker(id, entry)
}

func (e *Env) sortObservation(path, kind string, deadline time.Time) string {
	if kind != sortDownload || e.sortKind(path) != kind || time.Now().After(deadline) {
		return ""
	}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0111 != 0 || info.Sys().(*syscall.Stat_t).Nlink != 1 ||
		info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || diskBytes(info) < lim.idleSort {
		return ""
	}
	if e.Now().Sub(mostRecent(info)) < sortIdle || !sortComplete(path) || !locallyAvailable(path) {
		return ""
	}
	opened, known := lastOpen(e, path, deadline)
	if !known || opened.IsZero() || e.Now().Sub(opened) < sortIdle {
		return ""
	}
	busy, visible := e.Sys.Open(path, false)
	if !visible || busy || time.Now().After(deadline) {
		return ""
	}
	// A revised Spotlight record or access time breaks continuity, even
	// when both dates are old enough in isolation.
	fp := filePrint(path, info)
	return sortKey("observation-v2", fp.Device, fp.Inode, fp.ChangeNS, fp.ModTime.UnixNano(),
		accessTime(info.Sys().(*syscall.Stat_t)).UnixNano(), known, opened.UnixNano(), "")
}

func (p *sortPermit) permits(e *Env, b *Bite) bool {
	if p.path != b.Orig || p.kind != sortDownload || b.Print.Path != p.path || b.Print.IsDir || b.Print.Tree == "" ||
		b.Bytes < lim.idleSort || e.sortKind(p.path) != p.kind || time.Now().After(p.deadline) {
		return false
	}
	if p.entry == nil {
		if p.observation == "" || e.sortObservation(p.path, p.kind, p.deadline) != p.observation {
			return false
		}
		// Reading an archive may change atime. Only read it after both
		// independent idle checks, immediately before the authorized move.
		if !sortPackage(b.Print, p.deadline) {
			return false
		}
		last, known := lastOpen(e, p.path, p.deadline)
		if !known || last.IsZero() || e.Now().Sub(last) < sortIdle {
			return false
		}
		busy, visible := e.Sys.Open(p.path, false)
		return visible && !busy && sortComplete(p.path) && time.Now().Before(p.deadline)
	}
	if !p.matches(p.entry, e.Config.sortConsent(), e.Now()) || b.Stored != p.entry.Bites[0].Stored ||
		b.Bytes != p.entry.Bites[0].Bytes || !b.Print.matches(p.entry.Bites[0].Print) ||
		e.checkStored(p.entry.ID, b) != nil || e.activityRisk(b.Stored, false, sortHold) != "" {
		return false
	}
	st, err := os.Lstat(b.Stored)
	if err != nil || st.Sys().(*syscall.Stat_t).Nlink != 1 || !sortComplete(p.path) || !sortComplete(b.Stored) {
		return false
	}
	// The initial byte comparison may update atime. The final recheck
	// uses both pinned identities plus digestBite's fresh tree check.
	if p.ref != "" {
		return p.kind == sortDownload && p.ref == b.Orig && e.activityRisk(p.ref, false, activeWindow) == "" &&
			sortComplete(p.ref) && copyUnchanged(p.identity, p.deadline)
	}
	if mostRecent(st).After(p.entry.EatenAt.Add(2 * time.Minute)) {
		return false
	}
	// A long silence is not proof of redundancy. Only a byte-identical
	// replacement at the original location can retire an uncertain download.
	f, fp, ok := localReviewFile(p.path, b.Print.Size)
	if !ok {
		return false
	}
	f.Close()
	keeper, err := os.Lstat(p.path)
	if err != nil || keeper.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || e.Now().Sub(mostRecent(keeper)) < activeWindow ||
		fp.sameObject(b.Print) || fp.Size != b.Print.Size || e.activityRisk(p.path, false, activeWindow) != "" || !sortPackage(fp, p.deadline) {
		return false
	}
	a, ok := contentHash(p.path, p.deadline)
	if !ok {
		return false
	}
	c, ok := contentHash(b.Stored, p.deadline)
	if !ok || c != a || a == "" || !copyUnchanged(fp, p.deadline) || !sortComplete(p.path) {
		return false
	}
	p.ref, p.identity = p.path, fp
	return true
}

func MaintainSorting(env *Env, budget time.Duration) (*SortResult, error) {
	token := env.Config.sortConsent()
	if token == "" || budget <= 0 {
		return nil, nil
	}
	e := *env
	policy := maintenancePolicy{6 * time.Hour, func() bool { return e.Config.sortConsent() == token }, errors.New("存在未完成的暂存操作")}
	return maintain(&e, min(budget, 15*time.Second), policy, e.sortHistory, func(p *historyPass[SortResult, time.Time]) (*SortResult, error) {
		old, h := p.old, &p.next
		now, deadline, l := p.now, p.deadline, p.ledger
		r := &h.Last
		r.Checked = now
		occupied := map[string]bool{}
		for i := range l.Entries {
			ent := &l.Entries[i]
			if ent.State != StateInStomach {
				continue
			}
			for _, b := range ent.Bites {
				if !b.Gone {
					occupied[b.Orig] = true
				}
			}
			if !e.sorted(ent) {
				continue
			}
			permit := &sortPermit{path: ent.Bites[0].Orig, kind: ent.Kind, basis: ent.ContentHash, entry: ent, deadline: deadline}
			if now.Before(ent.DigestAt) {
				r.Holding++
				continue
			}
			// Never mark an uncertain item pending just to test eligibility.
			if !permit.matches(ent, token, now) || !permit.permits(&e, &ent.Bites[0]) {
				r.Retained++
				continue
			}
			grant := &autoGrant{id: token, sorting: permit}
			if !grant.refresh(&e, l) {
				return nil, errors.New("托管授权已更改")
			}
			d, err := digestLocked(&e, []string{ent.ID}, grant, nil)
			if err != nil {
				return nil, err
			}
			if len(d.Digested) == 1 {
				r.Cleared++
				r.sample(permit.path)
				r.Bytes += d.Bytes
			} else {
				r.Retained++
			}
		}
		files, _, notes := largeInventory(&e, deadline, lim.idleSort, true)
		r.Limited = len(notes) > 0
		for _, it := range files {
			if time.Now().After(deadline) {
				r.Limited = true
				break
			}
			kind := e.sortKind(it.Path)
			if kind == "" || occupied[it.Path] {
				continue
			}
			observation := e.sortObservation(it.Path, kind, deadline)
			if observation == "" {
				continue
			}
			m := measure(it.Path, deadline, nil)
			if !m.Complete || m.Unsafe != "" || m.Links || m.HasUserState || m.otherOwner || m.Print.IsDir || m.Print.Tree == "" || m.Bytes != it.Bytes {
				continue
			}
			if hide, lower := e.choices.decision(m.Print, TierSnack); hide || lower {
				continue
			}
			permit := &sortPermit{path: it.Path, kind: kind, deadline: deadline, observation: observation}
			reason := "已核对下载包格式，至少 90 天未见使用。到期若原位没有内容完全相同的独立替代件就保留。"
			key := sortKey(kind, it.Path, m.Print.Tree, m.Print.Inode, m.Print.ChangeNS, permit.basis, observation)
			since, seen := old.Seen[key]
			if !seen {
				since = now
			}
			h.Seen[key] = since
			if now.Sub(since) < sortGap || r.Staged >= 3 {
				continue
			}
			grant := &autoGrant{id: token, sorting: permit}
			if !grant.refresh(&e, l) {
				return nil, errors.New("托管授权已更改")
			}
			c := Candidate{ID: "sort-" + key, Kind: kind, Tier: TierMaybe, Title: it.Title, Reason: reason,
				Paths: []string{it.Path}, Prints: []Fingerprint{m.Print}, Exact: true, Bytes: m.Bytes, Newest: m.Newest, ContentHash: permit.basis}
			result, err := serveWithGrant(&e, nil, []Candidate{c}, nil, grant)
			if err != nil {
				return nil, err
			}
			delete(h.Seen, key)
			if len(result.Eaten) == 1 {
				r.Staged++
				r.sample(permit.path)
				r.Holding++
			}
		}
		r.Watching = len(h.Seen)
		if time.Now().After(deadline) {
			r.Limited = true
		}
		if err := writeJSON(e.sortPath(), h); err != nil {
			return nil, err
		}
		return r, nil
	})
}
