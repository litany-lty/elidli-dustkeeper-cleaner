package forage

import (
	"context"
	"errors"
	"time"
)

// VolumeMap describes occupation only. It has no operation ID, executable
// selectors or mutation endpoint. A verified match is an overlapping view of
// the same blocks. Neither measure is a promise about an APFS volume's delta.
type VolumeMap struct {
	ReadOnly       bool          `json:"read_only"`
	Started        time.Time     `json:"scanned_at"`
	Finished       time.Time     `json:"finished_at"`
	Capacity       int64         `json:"capacity"`
	StartFree      int64         `json:"start_free"`
	Free           int64         `json:"free"`
	Visited        int           `json:"visited"`
	Files          int           `json:"files"`
	Excluded       int           `json:"excluded"`
	Unreadable     int           `json:"unreadable"`
	Uncertain      int           `json:"uncertain"`
	ActivityKnown  bool          `json:"activity_known"`
	Limited        bool          `json:"limited"`
	Allocated      int64         `json:"allocated"`
	Private        int64         `json:"private_bytes"`
	NewHour        int64         `json:"new_hour"`
	NewDay         int64         `json:"new_day"`
	Week           int64         `json:"week"`
	Month          int64         `json:"month"`
	Quarter        int64         `json:"quarter"`
	Omitted        int64         `json:"omitted"`
	Compared       bool          `json:"compared"`
	CompareLimited bool          `json:"compare_limited"`
	LocationLimit  bool          `json:"location_limit,omitempty"`
	MatchGroups    int           `json:"match_groups"`
	Overlap        int64         `json:"overlap"`
	Rows           []VolumeRow   `json:"rows"`
	Matches        []VolumeMatch `json:"matches"`
}

// Only on explicit content review, keep a bounded sample of matching paths
// for Finder. No hashes or executable selectors leave the engine.
type VolumeMatch struct {
	Reason  string   `json:"reason,omitempty"`
	More    []string `json:"more,omitempty"`
	Paths   []string `json:"paths"`
	Count   int      `json:"count"`
	Bytes   int64    `json:"bytes"`
	Overlap int64    `json:"overlap"`
}

// VolumeBackup compares only regular file data. ZIP metadata and the ability to
// restore a version are not covered. Both names are immediate children of a
// build directory. The byte count is part of that row, never a cleanup credit.
type VolumeBackup struct {
	Archive string `json:"archive"`
	Bundle  string `json:"bundle"`
	Files   int    `json:"files"`
	Private int64  `json:"private_bytes"`
}

// Age groups are subsets of a single occupation inventory. Repeated
// bytes intersect these groups and never add to their sum.
type VolumeAge struct {
	Week    int64 `json:"week"`
	Month   int64 `json:"month"`
	Quarter int64 `json:"quarter"`
}
type VolumeRow struct {
	Idle            map[string]VolumeAge `json:"idle,omitempty"`
	Repeated        VolumeAge            `json:"repeated"`
	Backups         []VolumeBackup       `json:"backup_pairs,omitempty"`
	Area            string               `json:"area"`
	Folder          string               `json:"folder"`
	Kind            string               `json:"kind"`
	Detail          string               `json:"detail"`
	Mix             map[string]int64     `json:"mix"`
	Evidence        string               `json:"evidence"`
	Files           int                  `json:"files"`
	Private         int64                `json:"private_bytes"`
	NewHour         int64                `json:"new_hour"`
	NewDay          int64                `json:"new_day"`
	RecentlyRead    int64                `json:"recently_read,omitempty"`
	HourMix         map[string]int64     `json:"hour_mix,omitempty"`
	DayMix          map[string]int64     `json:"day_mix,omitempty"`
	Week            int64                `json:"week"`
	Month           int64                `json:"month"`
	Quarter         int64                `json:"quarter"`
	OpenImages      int                  `json:"open_images"`
	ChangedLarge    int                  `json:"changed_large"`
	AllocatedGrowth int64                `json:"allocated_growth"`
	QuietDays       int64                `json:"quiet_days"`
	LastWrite       int64                `json:"last_write"`
	Active          bool                 `json:"active"`
	Partial         bool                 `json:"partial"`
	Largest         int64                `json:"largest"`
	Format          string               `json:"format"`
	Overlap         int64                `json:"overlap"`
}

var errVolumeMap = errors.New("本次空间盘点无法核实，请稍后重查。文件未变动。")

func InspectVolume(ctx context.Context, e *Env, budget time.Duration, compare bool) (*VolumeMap, error) {
	if e == nil || ctx == nil || budget <= 0 || budget > 10*time.Minute {
		return nil, errVolumeMap
	}
	return inspectVolume(ctx, e, budget, compare)
}
