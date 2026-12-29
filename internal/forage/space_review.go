package forage

import (
	"context"
	"errors"
	"reflect"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/assess"
)

// Advice has no candidate or release identifier. The entry ID only joins
// this ephemeral observation to the existing stomach view.
type StoredAdvice struct {
	Depth          *Depth         `json:"depth,omitempty"`
	Verdict        *StoredVerdict `json:"verdict,omitempty"`
	updateEvidence *StoredVerdict
	observedBuild  *updateBuild
	Archive        *ArchiveAdvice `json:"archive,omitempty"`
	Judgment       *Judgment      `json:"judgment,omitempty"`
	inspected      bool
	update         *Judgment
	Details        []ReviewEvidence `json:"details,omitempty"`
	Title          string           `json:"title"`
	Path           string           `json:"path"`
	checked        Fingerprint
	copyProof      *copyProof
	EntryID        string `json:"entry_id"`
	Kind           string `json:"kind"`
	Bytes          int64  `json:"bytes"`
	Reason         string `json:"reason"`
	Reference      string `json:"reference,omitempty"`
	Changed        bool   `json:"changed"`
}

// A temporary folder may contain both a disposable cache and irreplaceable
// work. Its allocated bytes include the reviewed children.
type WorkspaceAdvice struct {
	Path     string `json:"path"`
	Bytes    int64  `json:"bytes"`
	Exact    bool   `json:"exact"`
	Reason   string `json:"reason"`
	Included int64  `json:"included"`
}

type SpaceReview struct {
	Workspaces     []WorkspaceAdvice `json:"workspaces"`
	ScannedAt      time.Time         `json:"scanned_at"`
	Stored         []StoredAdvice    `json:"stored"`
	Temporary      []ReviewEvidence  `json:"temporary"`
	StoredBytes    int64             `json:"stored_bytes"`
	PriorityBytes  int64             `json:"priority_bytes"`
	TemporaryBytes int64             `json:"temporary_bytes"`
	Limited        bool              `json:"limited"`
	Notes          []string          `json:"notes"`
}

func (e *Env) reviewOpen(ctx context.Context) assess.OpenObservation {
	if _, real := e.Sys.(realSystem); !real {
		return assess.OpenObservation{Coverage: "visible_processes_only"}
	}
	return assess.ProbeOpenFiles(ctx, e.stomachDir(), visibleHandlesUnder(e.stomachDir()))
}

func (e *Env) reviewBusy(b Bite, obs assess.OpenObservation) bool {
	if _, real := e.Sys.(realSystem); !real {
		busy, known := e.Sys.Open(b.Stored, b.Print.IsDir)
		return busy || !known
	}
	if obs.Coverage != "visible_processes_only" {
		return true
	}
	for path := range obs.Paths {
		if path == b.Stored || strings.HasPrefix(path, b.Stored+"/") {
			return true
		}
	}
	return false
}

// The data directory itself is always protected from regular scanning.
// Still honor every additional exclusion supplied by the owner.
func (e *Env) excludedStored(p string) bool {
	roots := e.userAvoid
	if len(roots) > 0 && roots[0] == pathKey(e.DataDir) {
		roots = roots[1:]
	}
	return protectedBy(roots, p, true)
}

// ReviewSpace is a manual, read-only query. It does not acquire the mutation
// lock, reconcile, publish menu choices, start a tick or change preferences.
func (e *Env) inspectionProgress(stage string, done, total int) {
	if e.InspectionProgress != nil {
		e.InspectionProgress(stage, done, total)
	}
}

func ReviewSpace(env *Env, budget time.Duration) (*SpaceReview, error) {
	if budget <= 0 {
		return nil, errors.New("复核需要有效的时间预算")
	}
	e := *env
	if err := e.refreshProtection(); err != nil {
		return nil, err
	}
	l, err := loadLedger(&e)
	if err != nil {
		return nil, err
	}
	if !plainPath(e.stomachDir(), true) {
		return nil, errors.New("暂存目录路径不安全")
	}
	archiveHistory, _ := e.readArchives()
	snapshot := e
	e.choices.rememberRestores(l)
	out := &SpaceReview{Workspaces: []WorkspaceAdvice{}, ScannedAt: e.Now(), Stored: []StoredAdvice{}, Temporary: []ReviewEvidence{}, Notes: []string{}}
	entries := []Entry{}
	for _, v := range l.Entries {
		if v.State == StateInStomach {
			entries = append(entries, v)
			out.StoredBytes += v.Bytes
		}
	}
	sort.SliceStable(entries, func(i, j int) bool { return entries[i].Bytes > entries[j].Bytes })
	deadline := time.Now().Add(budget)
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	temp := make(chan *DiskReport, 1)
	go func() { r := &DiskReport{}; r.inspectTemporary(&e, deadline); temp <- r }()
	opens := make(chan assess.OpenObservation, 1)
	go func() { opens <- e.reviewOpen(ctx) }()
	e.inspectionProgress("index", 0, len(entries))
	idx := e.discoverExports(entries, minDeadline(deadline, 16*time.Second))
	out.Limited = idx.unavailable || idx.limited
	if idx.limited {
		out.Notes = append(out.Notes, "视频检索达到上限，未确认的项目已保留。")
	}
	if idx.indexed {
		out.Notes = append(out.Notes, "通过本机索引和常用文件夹查找同大小视频，未收录的副本可能遗漏。")
	} else if idx.expected {
		out.Notes = append(out.Notes, "本机索引未提供完整结果，仅核对常用文件夹和已有保留路径。")
	}
	obs := <-opens
	if len(entries) > 0 && obs.Coverage != "visible_processes_only" {
		out.Limited = true
		out.Notes = append(out.Notes, "占用检查未完成，暂存项目暂不推荐。")
	}
	pass := reviewPass{&e, deadline, obs, idx}
	for index, v := range entries {
		e.inspectionProgress("stored", index, len(entries))
		out.Stored = append(out.Stored, pass.assess(v, archiveHistory))
	}
	e.inspectionProgress("temporary", len(entries), len(entries))
	work := <-temp
	out.Notes = append(out.Notes, work.Notes...)
	seen := map[string]bool{}
	for _, item := range work.Items {
		if !item.ReviewOnly || item.Actionable || item.Group != "temporary" {
			continue
		}
		folder := WorkspaceAdvice{Path: item.Path, Bytes: item.Bytes, Exact: item.Exact, Reason: item.Reason}
		for _, hint := range item.Evidence {
			if hint.Bytes <= 0 || hint.Bytes > item.Bytes-folder.Included || !contains(item.Path, hint.Path) || hint.Path == item.Path || seen[hint.Path] {
				continue
			}
			seen[hint.Path] = true
			hint.Judgment = tempJudgment(hint, e.Now(), deadline)
			out.Temporary = append(out.Temporary, hint)
			out.TemporaryBytes += hint.Bytes
			folder.Included += hint.Bytes
		}
		out.Workspaces = append(out.Workspaces, folder)
	}
	sort.SliceStable(out.Workspaces, func(i, j int) bool { return out.Workspaces[i].Bytes > out.Workspaces[j].Bytes })
	pass.conclude(out, entries)
	if time.Now().After(deadline) || len(work.Notes) > 0 {
		out.Limited = true
		out.Notes = append(out.Notes, "复核受时间或读取范围限制，只统计已取得证据的部分。")
	}
	if !snapshot.reviewUnchanged(l) {
		return nil, errors.New("复核期间暂存、授权或保护设置有变化，请重新复核")
	}
	return out, nil
}

func (e *Env) reviewUnchanged(l *Ledger) bool {
	now := *e
	if now.fromDisk && now.loadConfig() != nil {
		return false
	}
	if now.loadProtection() != nil || !reflect.DeepEqual(now.Config, e.Config) || !reflect.DeepEqual(now.choices, e.choices) {
		return false
	}
	check, err := loadLedger(&now)
	return err == nil && reflect.DeepEqual(l, check)
}
