package forage

import (
	"os"
	"testing"
	"time"
)

func TestWebHoldSeparatesProtectionAndRelease(t *testing.T) {
	x := makeWebTest(t)
	original := x.choice()
	obs, err := ObserveWeb(x.env, 5*time.Second, false)
	if err != nil {
		t.Fatal(err)
	}
	path := x.env.webObservationPath()
	fp, _ := fingerprint(path)
	plan, err := PlanCare(x.env, 5*time.Second)
	if err != nil || len(plan.Web.Observed) != 1 || len(plan.Choices) != 0 || plan.Web.Observed[0].Bytes != obs.ObservedBytes || !unchangedLocal(fp) {
		t.Fatal(err, plan)
	}
	held := plan.Web.Observed[0]
	if _, err := ApplyCare(x.env, []string{held.ID}, 0, 5*time.Second); err == nil {
		t.Fatal("watch id used as release id")
	}
	r, err := ApplyCare(x.env, []string{original.ID}, 0, 5*time.Second)
	if err != nil || r.Deleted != 0 || len(r.Skipped) != 1 {
		t.Fatal("old choice replay", r, err)
	}
	x.grant()
	if w, err := MaintainWeb(x.env, 5*time.Second); w != nil || err != nil || exists(x.env.webHistoryPath()) {
		t.Fatal("overlapping auto", err, w)
	}
	x.env.Config = defaultConfig()
	if name, err := ProtectWebApp(x.env, held.ID); err != nil || name != x.app {
		t.Fatal(err, name)
	}
	if !exists(x.old) || !exists(x.medium) || !unchangedLocal(fp) {
		t.Fatal("touched membership")
	}
	x.checkKept()
}

func TestWebHoldCorruptionBlocksProposalAndGrant(t *testing.T) {
	x := makeWebTest(t)
	c := x.choice()
	webWrite(t, x.env.webObservationPath(), []byte("invalid"))
	plan, err := PlanCare(x.env, 5*time.Second)
	if err != nil || len(plan.Choices) != 0 || !plan.Web.Limited {
		t.Fatal(err, plan)
	}
	r, err := ApplyCare(x.env, []string{c.ID}, 0, 5*time.Second)
	if err != nil || r.Deleted != 0 || len(r.Skipped) != 1 {
		t.Fatal(r, err)
	}
	x.grant()
	if w, err := MaintainWeb(x.env, 5*time.Second); w != nil || err != nil {
		t.Fatal(w, err)
	}
	if _, err := os.Lstat(x.env.webHistoryPath()); !os.IsNotExist(err) {
		t.Fatal("unrequested clock")
	}
	x.checkKept()
}

func TestWebHoldUnobservedRemainder(t *testing.T) {
	x := makeWebTest(t)
	// Start with just the original old entry. New files become eligible
	// after start without inheriting the first file's watch.
	startWebObservation(t, x)
	donor := makeWebTest(t)
	if err := os.Rename(donor.app, x.app+" 2"); err != nil {
		t.Fatal(err)
	}
	plan, err := PlanCare(x.env, 5*time.Second)
	if err != nil || len(plan.Choices) != 1 || len(plan.Web.Observed) != 1 || plan.Choices[0].Path == x.dir {
		t.Fatal(plan, err)
	}
	if _, err := ProtectWebApp(x.env, plan.Choices[0].ID); err != nil {
		t.Fatal(err)
	}
	if !exists(x.old) || !exists(x.medium) {
		t.Fatal("unrelated action touched watched set")
	}
}
