package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"sort"
	"syscall"
	"time"
)

type DiskItem struct {
	ID         string    `json:"id"`
	Title      string    `json:"title"`
	Path       string    `json:"path"`
	Bytes      int64     `json:"bytes"`
	Exact      bool      `json:"exact"`
	Reason     string    `json:"reason"`
	Actionable bool      `json:"actionable"`
	Group      string    `json:"group"`
	CloneGroup string    `json:"clone_group,omitempty"`
	Frames     *FrameSet `json:"frames,omitempty"`
}

type DiskReport struct {
	RecentWork []WorkActivity `json:"recent_work,omitempty"`
	ScannedAt  time.Time      `json:"scanned_at"`
	FreeBytes  int64          `json:"free_bytes"`
	TotalBytes int64          `json:"total_bytes"`
	Items      []DiskItem     `json:"items"`
	Notes      []string       `json:"notes"`
}

// Disk does not create a data directory, take a write lock, repair a ledger,
// update a menu or run any scheduled task. Release independently rechecks
// every selected object under the normal mutation lock.
func Disk(env *Env, budget time.Duration) (*DiskReport, error) {
	if budget <= 0 {
		return nil, errors.New("盘点时间需要大于零")
	}
	e := *env
	if e.fromDisk {
		if err := e.loadConfig(); err != nil {
			return nil, err
		}
	}
	if err := e.loadProtection(); err != nil {
		return nil, err
	}
	ledger, err := loadLedger(&e)
	if err != nil {
		return nil, err
	}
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
	report.inspectCaches(&e, deadline)
	reviewFiles := <-reviews
	report.RecentWork = reviewFiles.RecentWork
	for _, review := range []*DiskReport{reviewFiles, <-blender} {
		report.Items = append(report.Items, review.Items...)
		report.Notes = append(report.Notes, review.Notes...)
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
	sort.SliceStable(report.Items, func(i, j int) bool {
		a, b := report.Items[i], report.Items[j]
		if a.Actionable != b.Actionable {
			return a.Actionable
		}
		if a.Bytes != b.Bytes {
			return a.Bytes > b.Bytes
		}
		return a.Path < b.Path
	})
	return report, nil
}
