// Package forage is the part of Dustkeeper that looks for junk on its own
// ("找食物"), keeps what it eats in a stomach for a while ("吃"), and only
// deletes for real once that has passed ("消化"). Anything in the stomach can
// be put back ("吐出来").
//
// It uses no cgo or database, so it builds for
// darwin/arm64 from any machine.
package forage

import "time"

// Tier says how sure forage is that something is junk.
type Tier string

const (
	// TierSnack is a cache that the tool that made it recreates by itself.
	// Snacks may be eaten without asking.
	TierSnack Tier = "snack"
	// TierMeal is very likely junk; shown pre-ticked, eaten only after the
	// user confirms.
	TierMeal Tier = "meal"
	// TierMaybe has a signal but not a strong one; shown un-ticked.
	TierMaybe Tier = "maybe"
)

func (t Tier) rank() int {
	switch t {
	case TierSnack:
		return 0
	case TierMeal:
		return 1
	default:
		return 2
	}
}

// Kind is the rule that found a candidate.
const (
	KindCache      = "cache"
	KindLogs       = "logs"
	KindInstaller  = "installer"
	KindCrashDump  = "crash_dump"
	KindDuplicate  = "duplicate"
	KindAIReport   = "ai_report"
	KindOldVersion = "old_version"
	KindDatedDir   = "dated_dir"
	KindTempDir    = "temp_dir"
	KindCheckout   = "stale_checkout"
	KindDeps       = "deps"
	KindIdleTool   = "idle_tool"
	KindOldMedia   = "old_download"
)

// Fingerprint is what a path looked like when it was found. Eating refuses a
// path whose fingerprint changed since the scan.
type Fingerprint struct {
	ChangeNS int64     `json:"change_ns"`
	Path     string    `json:"path"`
	ModTime  time.Time `json:"mtime"`
	Size     int64     `json:"size"`
	IsDir    bool      `json:"is_dir"`
	Device   uint64    `json:"device"`
	Inode    uint64    `json:"inode"`
	Tree     string    `json:"tree"`
}

// DuplicateFile is a member of a verified group, including its default keeper.
type DuplicateFile struct {
	Path       string `json:"path"`
	Bytes      int64  `json:"bytes"`
	CloneGroup string `json:"clone_group,omitempty"`
}

// DuplicateChoice is an explicit subset of an existing menu candidate.
type DuplicateChoice struct {
	KeepPath string   `json:"keep_path"`
	Paths    []string `json:"paths"`
}

// Candidate is one piece of food: one or more paths found by one rule.
type Candidate struct {
	dish           *DishProof
	feed           *feedSelection
	ID             string          `json:"id"`
	Tier           Tier            `json:"tier"`
	Kind           string          `json:"kind"`
	Title          string          `json:"title"`
	Reason         string          `json:"reason"`
	Paths          []string        `json:"paths"`
	Bytes          int64           `json:"bytes"`
	Exact          bool            `json:"size_exact"`
	Newest         time.Time       `json:"newest_mtime"`
	Prints         []Fingerprint   `json:"fingerprints"`
	KeepPath       string          `json:"keep_path,omitempty"`
	KeepPrint      *Fingerprint    `json:"keep_fingerprint,omitempty"`
	KeepLocked     bool            `json:"keep_locked,omitempty"`
	DuplicateFiles []DuplicateFile `json:"duplicate_files,omitempty"`
	ContentHash    string          `json:"content_hash,omitempty"`
	Selected       bool            `json:"selected"` // default tick state in the menu
}

// Menu is the result of one scan.
type Menu struct {
	PolicyVersion    int         `json:"policy_version"`
	SnapshotID       string      `json:"snapshot_id"`
	SnackDigestHours int         `json:"snack_digest_hours"`
	MealDigestDays   int         `json:"meal_digest_days"`
	Space            *Space      `json:"space,omitempty"`
	ScannedAt        time.Time   `json:"scanned_at"`
	Home             string      `json:"home"`
	DurationMs       int64       `json:"duration_ms"`
	Candidates       []Candidate `json:"candidates"`
	Notes            []string    `json:"notes,omitempty"`
}

// Totals sums a menu by tier.
type Totals struct {
	Count int   `json:"count"`
	Bytes int64 `json:"bytes"`
}

func (m *Menu) Totals() map[Tier]Totals {
	out := map[Tier]Totals{TierSnack: {}, TierMeal: {}, TierMaybe: {}}
	for _, c := range m.Candidates {
		t := out[c.Tier]
		t.Count++
		t.Bytes += c.Bytes
		out[c.Tier] = t
	}
	return out
}
