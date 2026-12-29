package forage

import (
	"context"

	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Obtaining a space reading may take us past the last permitted instant.
// This probes the interval between isolation and unlink.
func TestCareExpiryDuringFinalRead(t *testing.T) {
	x := makeWebTest(t)
	item := x.choice()
	now := x.env.Now()
	x.env.Now = func() time.Time { return now }
	old, err := os.Lstat(x.old)
	if err != nil {
		t.Fatal(err)
	}
	isolated := false
	r, err := applyCare(x.env, []string{item.ID}, 1, 12*time.Second, func(string) (int64, error) {
		tmp, err := filepath.Glob(filepath.Join(x.dir, ".dustkeeper-*"))
		if err == nil && !isolated && len(tmp) != 0 {
			isolated = true
			now = now.Add(releaseLifetime + time.Second)
		}
		return 0, err
	})
	if err != nil || !isolated || r.Deleted != 0 || r.Files != 0 || r.Reason != errCareTimeout.Error() {
		t.Fatalf("expired while pinned: receipt=%+v err=%v", r, err)
	}
	st, err := os.Lstat(x.old)
	if err != nil || !os.SameFile(old, st) || !exists(x.medium) {
		t.Fatal("did not restore the isolated object", err)
	}
}

func TestCareRejectNonCanonicalMixedSelection(t *testing.T) {
	f, p, ids := careFixture(t)
	for _, invalid := range []string{
		ids[1][:2] + "0" + ids[1][2:],
		ids[1][:len(ids[1])-1] + "z",
		strings.ToUpper(ids[1][2:]),
		"f." + ids[1][2:],
		ids[1] + "~1~" + strings.Repeat("a", 32),
	} {
		r, err := applyCare(f.env, []string{ids[0], invalid}, 0, 5*time.Second, func(string) (int64, error) { return 0, nil })
		if err == nil || r != nil || !exists(p.Choices[0].Path) || !exists(p.Choices[1].Path) {
			t.Fatalf("another selection accepted with %q: %+v %v", invalid, r, err)
		}
	}
}

func TestGuardWindowCanExpireDuringMeasurement(t *testing.T) {
	for _, probe := range []string{"volume", "local"} {
		t.Run(probe, func(t *testing.T) {
			f, q, d := guardFixture(t)
			now := f.env.Now()
			gate := guardFence{request: q, ctx: context.Background(), now: func() time.Time { return now },
				read: func() (guardReading, error) {
					if probe == "volume" {
						now = now.Add(time.Minute)
					}
					return d, nil
				},
				local: func(string) bool {
					if probe == "local" {
						now = now.Add(time.Minute)
					}
					return true
				},
			}
			ok := false
			if probe == "volume" {
				ok = gate.allows(f.env.Config)
			} else {
				ok = gate.fits(f.p(renewalSample), 4096, f.env.Config)
			}
			if ok || gate.receipt.Reason != "revoked" {
				t.Fatal("age gate not refreshed after measurement", ok, gate.receipt)
			}
		})
	}
}
