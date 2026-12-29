package forage

import (
	"fmt"
	"os"
	"testing"
	"time"
)

// Change one endpoint after the content comparison. Replacing file bytes
// inside a directory need not change that directory's modification time.
func TestReviewCopyRejectsLateChanges(t *testing.T) {
	for _, mode := range []string{"stored", "keeper", "legacy", "stored-child", "keeper-child", "transfer", "original"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			name, child := "clip.mp4", ""
			if mode == "stored-child" || mode == "keeper-child" {
				name, child = "bundle", "/assets/video.mp4"
			}
			stored, orig, keep := ".dustkeeper-pet/stomach/test/000-"+name, "Desktop/"+name, "Downloads/"+name
			f.file(stored+child, 32768)
			f.file(keep+child, 32768)
			b := materialBite(t, f, stored, orig)
			if mode == "legacy" {
				b.Print = Fingerprint{}
			}
			v := Entry{ID: "test", Kind: KindDuplicate, DigestPaused: true, State: StateInStomach,
				Bytes: b.Bytes, Bites: []Bite{b}, KeepPath: f.p(keep)}
			if err := saveLedger(f.env, &Ledger{Entries: []Entry{v}}); err != nil {
				t.Fatal(err)
			}
			if r := manualReview(t, f); r.PriorityBytes != b.Bytes || r.Stored[0].Kind != "verified_copy" {
				t.Fatal("expected a valid match before the change", r.Stored[0].Reason)
			}
			mutated := false
			f.env.InspectionProgress = func(stage string, _, _ int) {
				if stage != "depth" || mutated {
					return
				}
				mutated = true
				switch mode {
				case "keeper", "keeper-child":
					f.file(keep+child, 32768, 'y')
				case "transfer":
					f.file(keep+".aria2", 48)
				case "original":
					f.file(orig, 1024, 'z')
				default:
					f.file(stored+child, 32768, 'z')
				}
			}
			r := manualReview(t, f)
			row := r.Stored[0]
			if !mutated || r.PriorityBytes != 0 || row.Kind != "keep" || row.Reference != "" || !row.Changed ||
				row.Judgment != nil && row.Judgment.Kind != "changed" || row.Verdict == nil || row.Verdict.Kind != "check" ||
				row.Verdict.EvidenceBytes != 0 || row.Depth != nil && (row.Depth.Kind != "hold" || row.Depth.Bytes != 0) {
				t.Fatalf("retained stale match: priority=%d kind=%q verdict=%+v depth=%+v", r.PriorityBytes, row.Kind, row.Verdict, row.Depth)
			}
		})
	}
}

func TestWebPlanEligibleExcludesObserved(t *testing.T) {
	x := makeWebTest(t)
	plan := func() *CarePlan {
		t.Helper()
		p, err := PlanCare(x.env, 5*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	before := plan()
	w := startWebObservation(t, x)
	if w.ObservedBytes <= 0 || before.Web.EligibleAuto != w.ObservedBytes {
		t.Fatal("inconsistent initial age threshold")
	}
	held := plan()
	if len(held.Choices) != 0 || len(held.Web.Observed) != 1 || held.Web.EligibleAuto != 0 || held.Web.Bytes != before.Web.Bytes {
		t.Fatalf("held bytes counted as eligible: held=%d eligible=%d", w.ObservedBytes, held.Web.EligibleAuto)
	}
	donor := makeWebTest(t)
	if err := os.Rename(donor.app, x.app+" 2"); err != nil {
		t.Fatal(err)
	}
	mixed := plan()
	if len(mixed.Choices) != 1 || len(mixed.Web.Observed) != 1 || mixed.Web.EligibleAuto != w.ObservedBytes ||
		mixed.Web.Observed[0].Bytes != w.ObservedBytes || mixed.Web.Bytes != 2*before.Web.Bytes {
		t.Fatal("new files should not inherit the observation", mixed.Web)
	}
	if _, err := ObserveWeb(x.env, time.Second, true); err != nil {
		t.Fatal(err)
	}
	after := plan()
	if len(after.Web.Observed) != 0 || len(after.Choices) != 2 || after.Web.EligibleAuto != 2*before.Web.EligibleAuto {
		t.Fatal("observation did not end", after.Web)
	}
	if r := startWebObservation(t, x); r.Watching != 2 || r.Stable != 0 {
		t.Fatal("observation did not restart", r)
	}
	x.checkKept()
}

func TestWebObservationFullCohort(t *testing.T) {
	x := makeWebTest(t)
	first := startWebObservation(t, x)
	h, err := x.env.readWebObservation()
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; len(h.Files) < webGlobalLimit; i++ {
		h.Files[fmt.Sprintf("%064x", i)] = webObservedFile{Bytes: 4096}
	}
	*h.Last = h.summary()
	if err := writeJSON(x.env.webObservationPath(), h); err != nil {
		t.Fatal(err)
	}
	status := x.env.WebObservationStatus()
	if status == nil || status.Watching != 1 || status.ObservedBytes != first.ObservedBytes || status.Missing != webGlobalLimit-1 {
		t.Fatal("full observation unreadable", status)
	}
	if _, err := ObserveWeb(x.env, 5*time.Second, true); err != nil {
		t.Fatal(err)
	}
	if r := startWebObservation(t, x); r.Watching != 1 || r.Missing != 0 {
		t.Fatal("observation did not restart after a full cohort", r)
	}
}
