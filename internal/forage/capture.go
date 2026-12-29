package forage

const maxCaptureGroups = 512

// CaptureReview is a local explanation of occupied space. It intentionally
// has no action identifiers, estimates, source paths or executable choices.
type CaptureReview struct {
	Groups  []CaptureGroup `json:"groups"`
	Limited bool           `json:"limited"`
}

type CaptureGroup struct {
	Folder     string `json:"folder"` // relative to Documents
	Format     string `json:"format"` // take, record, preview
	Kind       string `json:"kind"`   // trial, edit, unknown, preview
	Source     string `json:"source"` // same, changed, missing, unknown
	Status     string `json:"status"` // complete, missing, incomplete, unknown
	Count      int    `json:"count"`
	Total      int    `json:"total"` // inferred from the state count and stride, zero if unknown
	Step       int    `json:"step"`
	Referenced int    `json:"referenced"`    // distinct present frames in literal edit ranges
	Linked     int    `json:"linked"`        // direct or ancestor symlinks observed in scope
	Private    int64  `json:"private_bytes"` // subset of occupied bytes, never savings
	VideoHint  bool   `json:"video_hint"`
	Days       int    `json:"days"`
	ReadOnly   bool   `json:"read_only"`
	Reason     string `json:"reason"`
	Newer      string `json:"newer,omitempty"`
	layout     [32]byte
	written    int64
}
