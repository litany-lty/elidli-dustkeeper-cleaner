package forage

import (
	"context"
	"errors"
	"time"
)

// WorkStudy is descriptive. All buckets are disjoint APFS private allocations.
// Ref lets a foreground *preview* locate an unchanged observation. It is not
// an execution token and is never accepted by a stage, care or digest command.
type MediaCoverage struct {
	Total         int   `json:"total"`
	Full          int   `json:"full"`
	Fragments     int   `json:"fragments"`
	FullBytes     int64 `json:"full_bytes"`
	FragmentBytes int64 `json:"fragment_bytes"`
	Limited       bool  `json:"limited"`
}
type WorkStudy struct {
	// MP4 elementary video only, never an equivalence or recovery claim.
	SamePicture   [][]string     `json:"same_picture,omitempty"`
	Stills        int64          `json:"stills,omitempty"`
	Footage       int64          `json:"footage,omitempty"`
	Anchors       int64          `json:"anchors,omitempty"`
	Finished      int            `json:"finished,omitempty"`
	HandledBytes  int64          `json:"handled_bytes,omitempty"`
	MediaProof    *MediaCoverage `json:"media_proof,omitempty"`
	RelatedMovies int            `json:"related_movies,omitempty"`
	MovieBytes    int64          `json:"movie_bytes,omitempty"`
	Modes         []string       `json:"modes,omitempty"`
	Package       *WorkCoverage  `json:"package,omitempty"`
	CaptureReview bool           `json:"capture_review,omitempty"`

	ProjectOutput bool     `json:"project_output,omitempty"`
	AllExamples   []string `json:"all_examples,omitempty"`

	Policy         string `json:"policy"`
	Reason         string `json:"reason"`
	Guard          string `json:"guard,omitempty"`
	Ref            string `json:"ref,omitempty"`
	Checks         int64  `json:"checks"`
	Trials         int64  `json:"trials"`
	Sequences      int64  `json:"sequences"`
	Tracks         int64  `json:"tracks"`
	Masters        int64  `json:"masters"`
	Editable       int64  `json:"editable"`
	Builds         int64  `json:"builds"`
	Other          int64  `json:"other"`
	Groups         int    `json:"groups"`
	OutputEvidence string `json:"output_evidence,omitempty"`
	LinkedOutput   bool   `json:"linked_output,omitempty"`
}
type WorkCoverage struct {
	Compared int   `json:"compared"`
	Matched  int   `json:"matched"`
	Bytes    int64 `json:"bytes"`
	Complete bool  `json:"complete"`
	Skipped  bool  `json:"skipped"`
}
type DishProof struct {
	VerifiedCopy bool          `json:"verified_copy,omitempty"`
	Scope        string        `json:"scope"`
	Count        int           `json:"count"`
	Keep         []Fingerprint `json:"keep"`
	History      string        `json:"history"`
	Surroundings string        `json:"surroundings"`
}
type WorkPortion struct {
	Path  string `json:"path"` // relative to Documents
	Files int    `json:"files"`
	Bytes int64  `json:"bytes"`
}
type WorkDish struct {
	Policy   string        `json:"policy"`
	Ref      string        `json:"ref"`
	Folder   string        `json:"folder"`
	Keep     string        `json:"keep"`
	Ticket   string        `json:"ticket"`
	Issued   int64         `json:"issued"`
	Portions []WorkPortion `json:"portions"`
	Files    int           `json:"files"`
	Bytes    int64         `json:"bytes"`
	Private  int64         `json:"private"`
	Effect   string        `json:"effect"`
}
type WorkStored struct {
	Stored int    `json:"stored"`
	Bytes  int64  `json:"bytes"`
	Paused bool   `json:"paused"`
	Note   string `json:"note"`
}

const kindWorkDish = "work_dish"
const dishLife = 10 * time.Minute

var errDish = errors.New("作品、活动或保留依据已变化。请重新核对作品。")
var errHeldDish = errors.New("未找到能单独暂存的内容，已保留原位。")

func DishConsent(policy string) string {
	switch policy {
	case "edit":
		return "pause-trials"
	case "final":
		return "pause-working-files"
	case "retire":
		return "pause-entire-work"
	}
	return ""
}
func PreviewWorkDish(ctx context.Context, e *Env, ref, policy string, budget time.Duration) (*WorkDish, error) {
	if ctx == nil || e == nil || budget <= 0 || budget > 10*time.Minute || DishConsent(policy) == "" || ref == "" {
		return nil, errDish
	}
	return previewWorkDish(ctx, e, ref, policy, budget)
}
func StoreWorkDish(ctx context.Context, e *Env, ticket, consent string, budget time.Duration) (*WorkStored, error) {
	if ctx == nil || e == nil || budget <= 0 || budget > 10*time.Minute || ticket == "" || consent == "" || e.compilerBase() == "" {
		return nil, errDish
	}
	return storeWorkDish(ctx, e, ticket, consent, budget)
}
func soundDish(m Measure) bool {
	return m.Complete && m.Files > 0 && m.Print.Tree != "" && m.Bytes > 0 && m.Unsafe == "" && !m.Links && !m.otherOwner && !m.HasUserState && len(m.Repos) == 0
}
