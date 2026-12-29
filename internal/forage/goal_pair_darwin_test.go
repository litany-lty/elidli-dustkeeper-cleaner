package forage

import (
	"context"
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Load evidence as it would exist on a different launch. No fresh selector,
// file name or previous permission is part of a stored rejection.
func TestPairVetoOldScanAndChangedEvidence(t *testing.T) {
	f, g := goalSetup(t)
	a := f.file(goalProject+"work/one/review-private.png", goalMinSize)
	b := f.file(goalProject+"outputs/keep.png", goalMinSize)
	old := goalExpect(t, g, 1)[0]
	key := fmt.Sprintf("%x", sha256.Sum256([]byte("goal-pair-v1\x00"+old.Revision)))
	path := filepath.Join(f.env.DataDir, "goal-pairs.json")
	if err := writeJSON(path, map[string]string{key: "origin"}); err != nil {
		t.Fatal(err)
	}
	check := func(n int) *GoalPlan {
		t.Helper()
		fresh := *f.env
		p, err := PlanGoal(&fresh, time.Minute)
		if err != nil || p.Blocked != "" || len(p.Choices) != n || p.Saving != int64(n)*old.Bytes || p.OverviewSavings > p.Saving {
			t.Fatalf("expected %d, err=%v, blocked=%q, options=%d saving=%d", n, err, p.Blocked, len(p.Choices), p.Saving)
		}
		return p
	}
	p := check(0)
	if len(p.Observations) != 1 || p.Observations[0].Code != "origin" || p.Observations[0].Bytes != old.Bytes {
		t.Fatal(p.Observations)
	}
	before, keep := goalStat(t, a), goalStat(t, b)
	r, err := ShareGoal(context.Background(), f.env, []string{old.ID}, 1<<60, time.Minute)
	if err != nil || r.Shared != 0 || len(r.Skipped) != 1 || !strings.Contains(r.Skipped[0].Why, "来源") || !goalSame(before, goalStat(t, a)) || !goalSame(keep, goalStat(t, b)) {
		t.Fatal("stale selection", err, r)
	}
	if _, err := os.Stat(f.env.pausePath()); !os.IsNotExist(err) {
		t.Fatal("must not set activity hold")
	}
	now := f.env.Now().Add(48 * time.Hour)
	f.env.Now = func() time.Time { return now }
	check(0)
	other := f.file(goalProject+"work/two/good.png", goalMinSize)
	if p = check(1); p.Choices[0].Path != other || p.Choices[0].Keep != b {
		t.Fatal("unrelated pair affected")
	}
	// A new revision, even at the old path with identical content, deserves review.
	if err := os.Chtimes(a, now.Add(-10*24*time.Hour), now.Add(-10*24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if p = check(2); len(p.Observations) != 0 {
		t.Fatal("stale veto", p.Observations)
	}
}

// Keep a second valid candidate that has the very same keeper. Its sharing
// must succeed without erasing the failure or invalidating an unrelated veto.
func TestPairVetoMixedAndPrivate(t *testing.T) {
	f, g := goalSetup(t)
	a := f.file(goalProject+"work/one/bad.png", goalMinSize)
	b := f.file(goalProject+"outputs/keep.png", goalMinSize)
	items := goalExpect(t, g, 1)
	var source, keeper *goalFile
	for _, v := range g.files {
		if v.path == a {
			source = v
		}
		if v.path == b {
			keeper = v
		}
	}
	if source == nil || keeper == nil {
		t.Fatal("expected both files")
	}
	for _, out := range []goalOutcome{
		{skip: goalTimesMismatch}, {skip: goalSyncIssue}, {skip: goalAttributesUnknown}, {skip: goalPairMismatch},
		{mismatch: true, skip: goalOriginMismatch, busy: true}, {mismatch: true, skip: goalOriginMismatch, pending: true},
	} {
		g.notePair(source, keeper, out)
	}
	if g.savePairs() != nil || len(g.pairChanges) != 0 {
		t.Fatal("transient failure became permanent")
	}
	g.notePair(source, keeper, goalOutcome{mismatch: true, skip: goalOriginMismatch})
	if err := g.savePairs(); err != nil {
		t.Fatal(err)
	}
	file := f.env.pairPath()
	raw, err := os.ReadFile(file)
	if err != nil || len(raw) > 100 || strings.ContainsAny(string(raw), "/.-") || goalStat(t, file).Mode&0777 != 0600 {
		t.Fatal("expected one private hashed pair")
	}
	key := pairVetoKey(source, keeper)
	if key == pairVetoKey(keeper, source) {
		t.Fatal("wrong direction")
	}
	clone := *keeper
	clone.provenance += "changed"
	if key == pairVetoKey(source, &clone) {
		t.Fatal("changed provenance on keeper")
	}
	clone = *keeper
	clone.stat.Atim.Sec++
	if key != pairVetoKey(source, &clone) {
		t.Fatal("our own scan changed the key")
	}
	clone.stat.Ino++
	if key == pairVetoKey(source, &clone) {
		t.Fatal("new keeper inode")
	}
	c := f.file(goalProject+"work/two/new.png", goalMinSize)
	item := goalExpect(t, g, 1)[0]
	if item.Path != c || item.Keep != b {
		t.Fatal("valid sibling missing")
	}
	before, other := goalStat(t, a), goalStat(t, c)
	r, err := ShareGoal(context.Background(), f.env, []string{items[0].ID, item.ID}, 1<<60, time.Minute)
	if err != nil || r.Pending || len(r.Done) != 1 || r.Done[0] != item.ID || len(r.Skipped) != 1 || r.Skipped[0].ID != items[0].ID || r.Shared != item.Bytes || !goalSame(before, goalStat(t, a)) || other.Ino == goalStat(t, c).Ino {
		t.Fatal("unexpected mixed result", r, err)
	}
	plan, err := PlanGoal(f.env, time.Minute)
	if err != nil || len(plan.Choices) != 0 || plan.Saving != 0 || len(plan.Observations) != 1 || plan.Observations[0].Code != "origin" {
		t.Fatal("reappeared after mixed batch", err, plan)
	}
	if after, err := os.ReadFile(file); err != nil || string(raw) != string(after) {
		t.Fatal("unrelated share updated persistent hold")
	}
}

func TestPairVetoGuard(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"work/one/bad.png", goalMinSize)
	f.file(goalProject+"outputs/keep.png", goalMinSize)
	item := goalExpect(t, g, 1)[0]
	file := f.env.pairPath()
	if err := os.MkdirAll(f.env.DataDir, 0700); err != nil {
		t.Fatal(err)
	}
	k := strings.Repeat("e", 64)
	for _, s := range []string{"null", "{}", `{"unknown":"dates"}`, `{"` + k + `":"busy"}`, `{"` + k + `":"origin","` + k + `":"dates"}`} {
		if err := os.WriteFile(file, []byte(s), 0600); err != nil {
			t.Fatal(err)
		}
		p, err := PlanGoal(f.env, time.Minute)
		if err != nil || p.Blocked == "" || len(p.Choices) != 0 || p.Saving != 0 {
			t.Fatal("bad record exposed choice")
		}
		r, err := ShareGoal(context.Background(), f.env, []string{item.ID}, 1<<60, time.Minute)
		if err != nil || r.Reason == "" || r.Shared != 0 {
			t.Fatal("bad record admitted share")
		}
		if got, err := os.ReadFile(file); err != nil || string(got) != s {
			t.Fatal("malformed file overwritten")
		}
	}
}
