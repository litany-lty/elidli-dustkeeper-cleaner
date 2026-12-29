package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"sort"
	"syscall"
	"time"
)

// ReviewEvidence is advisory only. It never carries a release or staging ID.
type ReviewEvidence struct {
	recentAt   time.Time
	manualOnly bool
	Judgment   *Judgment `json:"judgment,omitempty"`
	Kind       string    `json:"kind"`
	Path       string    `json:"path"`
	Bytes      int64     `json:"bytes"`
	Reference  string    `json:"reference,omitempty"`
	Reason     string    `json:"reason"`
}

type DiskItem struct {
	Origin      string          `json:"origin,omitempty"`
	RefCount    int             `json:"ref_count,omitempty"`
	Mentioned   bool            `json:"mentioned,omitempty"`
	Duplicate   int             `json:"duplicate_group,omitempty"`
	FileCount   int             `json:"file_count,omitempty"`
	Composition *CacheBreakdown `json:"composition,omitempty"`
	inventory   *Fingerprint
	StageID     string           `json:"stage_id,omitempty"`
	Category    string           `json:"category,omitempty"`
	Usage       string           `json:"usage,omitempty"`
	Activity    string           `json:"activity,omitempty"`
	IdleDays    int              `json:"idle_days,omitempty"`
	Evidence    []ReviewEvidence `json:"evidence,omitempty"`
	ReviewPaths []string         `json:"review_paths,omitempty"`
	ReviewOnly  bool             `json:"review_only,omitempty"`
	ID          string           `json:"id"`
	Title       string           `json:"title"`
	Path        string           `json:"path"`
	Bytes       int64            `json:"bytes"`
	Exact       bool             `json:"exact"`
	Reason      string           `json:"reason"`
	Actionable  bool             `json:"actionable"`
	Group       string           `json:"group"`
	CloneGroup  string           `json:"clone_group,omitempty"`
	Frames      *FrameSet        `json:"frames,omitempty"`
}

type DiskReport struct {
	ModelsChecked bool `json:"models_checked,omitempty"`
	compilerOnly  bool
	Web           *WebSurvey     `json:"web,omitempty"`
	RecentWork    []WorkActivity `json:"recent_work,omitempty"`
	ScannedAt     time.Time      `json:"scanned_at"`
	FreeBytes     int64          `json:"free_bytes"`
	TotalBytes    int64          `json:"total_bytes"`
	Items         []DiskItem     `json:"items"`
	Notes         []string       `json:"notes"`
}

// Disk does not create a data directory, take a write lock, repair a ledger,
// update a menu or run any scheduled task. Release independently rechecks
// every selected object under the normal mutation lock.
func Disk(env *Env, budget time.Duration) (*DiskReport, error) {
	return diskReport(env, budget, false)
}

// Overview shares the validated web selection with PlanCare without invoking
// the much deeper stomach analysis. Only ApplyCare understands web tickets.
func Overview(env *Env, budget time.Duration) (*DiskReport, error) {
	return diskReport(env, budget, true)
}

func diskReport(env *Env, budget time.Duration, withWeb bool) (*DiskReport, error) {
	if budget <= 0 {
		return nil, errors.New("盘点时间需要大于零")
	}
	e := *env
	if err := e.refreshProtection(); err != nil {
		return nil, err
	}
	if e.creatorFolderOnce != "" && !e.creatorFolder(e.creatorFolderOnce) {
		return nil, errCreatorFolder
	}
	ledger, err := loadLedger(&e)
	if err != nil {
		return nil, err
	}
	snapshot := e
	e.choices.rememberRestores(ledger)
	var stat syscall.Statfs_t
	if err := syscall.Statfs(e.Home, &stat); err != nil {
		return nil, err
	}
	report := &DiskReport{
		ScannedAt:  e.Now(),
		FreeBytes:  int64(stat.Bavail) * int64(stat.Bsize),
		TotalBytes: int64(stat.Blocks) * int64(stat.Bsize),
		Items:      []DiskItem{},
		Notes:      []string{},
	}
	deadline := time.Now().Add(budget)
	var choices []CareChoice
	var survey WebSurvey
	webDone := make(chan struct{})
	if withWeb {
		e.inspectionProgress("inventory", 0, 0)
		go func() {
			defer close(webDone)
			choices, survey = e.webPlan(report.ScannedAt, deadline)
		}()
	}
	// Keep a long read-only review from using up the entire cache budget.
	reviews := make(chan *DiskReport, 1)
	go func() {
		reviews <- renderItems(&e, deadline)
	}()
	blender := make(chan *DiskReport, 1)
	go func() {
		r := &DiskReport{}
		r.inspectBlender(&e, deadline)
		blender <- r
	}()
	temporary := make(chan *DiskReport, 1)
	go func() {
		r := &DiskReport{}
		r.inspectTemporary(&e, deadline)
		temporary <- r
	}()
	report.inspectCaches(&e, deadline)
	if withWeb {
		e.inspectionProgress("inventoryFiles", 0, 0)
	}
	reviewFiles := <-reviews
	report.RecentWork = reviewFiles.RecentWork
	for _, review := range []*DiskReport{reviewFiles, <-blender, <-temporary} {
		report.Items = append(report.Items, review.Items...)
		report.Notes = append(report.Notes, review.Notes...)
	}
	if withWeb {
		report.inspectCreators(&e, deadline)
	}
	var count int
	var bytes int64
	for _, entry := range ledger.Entries {
		if entry.State == StateInStomach {
			count++
			bytes += entry.Bytes
		}
	}
	if count > 0 {
		report.Items = append(report.Items, DiskItem{
			Title: "鲸鱼娘暂存", Path: e.stomachDir(), Group: "stomach", Bytes: bytes, Exact: true,
			Reason: fmt.Sprintf("账本中有 %d 项暂存记录。可到胃里查看、恢复或消化。", count),
		})
	}
	for i := range report.Items {
		item := &report.Items[i]
		if item.Group != "cache" || item.ID == "" {
			item.Actionable = false
			item.ID = fmt.Sprintf("r-%x", sha256.Sum256([]byte(fmt.Sprintf("%s\x00%s\x00%d", item.Group, item.Path, i))))[:26]
		}
	}
	if withWeb {
		e.inspectionProgress("inventoryWeb", 0, 0)
		<-webDone
		report.Web = &survey
		for _, v := range choices {
			report.Items = append(report.Items, DiskItem{ID: v.ID, Title: v.Title, Path: v.Path, Group: v.Kind,
				Bytes: v.Bytes, Exact: true, ReviewOnly: true, Actionable: true, Reason: v.Reason})
		}
		if survey.Limited {
			report.Notes = append(report.Notes, "部分网页缓存未能完整核验，仅列出核对通过的文件。")
		}
		valid := careReady(ledger) && snapshot.reviewUnchanged(ledger) && !e.Now().Before(report.ScannedAt) && e.Now().Sub(report.ScannedAt) <= releaseLifetime
		if !valid && (e.compareModels || e.creatorFolderOnce != "") {
			return nil, errors.New("保护或暂存记录已变化，请重新检查")
		}
		if !valid {
			report.Notes = append(report.Notes, "暂存记录、保护设置或扫描有效期已变化，请重新扫描。")
		}
		for i := range report.Items {
			v := &report.Items[i]
			switch {
			case v.isModel() || v.Group == "creator" || v.Origin == "自选工作区":
				v.Actionable = false
				v.ReviewOnly = true
				v.StageID = ""
			case !valid:
				v.Actionable = false
				v.ReviewOnly = true
			case v.Actionable && v.Group == "cache":
				v.StageID = "h." + v.ID
			case v.inventory != nil && v.inventory.IsDir && v.Group == "render":
				v.Group = "render_cache"
				if !v.ReviewOnly && v.Exact {
					v.StageID = "b." + releaseID(report.ScannedAt, Measure{Print: *v.inventory, Bytes: v.Bytes})
				}
			case v.inventory != nil && !v.ReviewOnly && v.Exact:
				v.StageID = diskFileID(report.ScannedAt, *v.inventory, v.Bytes)
			}
		}
		e.inspectionProgress("finish", 0, 0)
	}
	sort.SliceStable(report.Items, func(i, j int) bool {
		a, b := report.Items[i], report.Items[j]
		if a.Actionable != b.Actionable {
			return a.Actionable
		}
		return largerFirst(a.Bytes, b.Bytes, a.Path, b.Path)
	})
	return report, nil
}
