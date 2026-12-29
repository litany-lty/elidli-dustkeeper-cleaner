package forage

import (
	"os"
	"strings"
	"testing"
	"time"
)

func TestWebRecheckPinsAgeAndRequiresFreshApproval(t *testing.T) {
	for _, tt := range []string{"full", "mature", "relisted", "edited", "held", "busy", "unknown", "tampered", "older", "expired", "mixed", "stop", "never-reuse"} {
		t.Run(tt, func(t *testing.T) {
			x := makeWebTest(t)
			const budget = 8 * time.Second
			original := x.choice()
			id := original.ID
			expected := original.Bytes
			count := 2
			if tt == "mature" {
				id = original.Mature.ID
				count = 1
				expected = original.Mature.Bytes
			}
			// A previously recent web response now passes the age test. Never
			// incorporate it into an existing user selection.
			archiveAdvance(x.fixture, 16*archiveDay)
			plain, err := PlanCare(x.env, budget)
			if err != nil || len(plain.Choices) != 1 || plain.Choices[0].Files != 3 {
				t.Fatalf("new listing: %v %v", err, plain.Choices)
			}
			if _, err := ApplyCare(x.env, []string{id}, 0, budget); err == nil {
				t.Fatal("expiry was ignored")
			}
			if tt == "edited" {
				d, err := os.ReadFile(x.old)
				if err != nil {
					t.Fatal(err)
				}
				d[len(d)/2] ^= 1
				webWrite(t, x.old, d)
			}
			if tt == "held" {
				x.env.Config.Protect = append(x.env.Config.Protect, x.app)
			}
			fresh, err := PlanCareRecheck(x.env, budget, []string{id})
			if err != nil {
				t.Fatal(err)
			}
			x.checkKept()
			if tt == "edited" || tt == "held" {
				if len(fresh.Choices) != 0 {
					t.Fatal("changed batch silently replaced")
				}
				return
			}
			if len(fresh.Choices) != 1 {
				t.Fatal("missing matched listing")
			}
			entry := fresh.Choices[0]
			if entry.Files != count || entry.Bytes != expected || !strings.Contains(entry.ID, "~") || entry.ID == id {
				t.Fatal("wrong narrowed scope", entry.Files, entry.Bytes)
			}
			sel := []string{entry.ID}
			target := int64(0)
			switch tt {
			case "busy":
				x.env.Sys = renewProbe{fakeSys: x.sys, busy: true, known: true}
			case "unknown":
				x.env.Sys = renewProbe{fakeSys: x.sys}
			case "relisted":
				archiveAdvance(x.fixture, time.Hour)
				r, err := PlanCareRecheck(x.env, budget, sel)
				if err != nil || len(r.Choices) != 1 || r.Choices[0].Revision != entry.Revision {
					t.Fatal("relist failed", err)
				}
				sel = []string{r.Choices[0].ID}
			case "tampered":
				last := "0"
				if strings.HasSuffix(sel[0], "0") {
					last = "1"
				}
				sel[0] = sel[0][:len(sel[0])-1] + last
			case "older":
				sel[0] = strings.Split(sel[0], "~")[0]
			case "expired":
				archiveAdvance(x.fixture, 16*time.Minute)
			case "mixed":
				sel = append(sel, plain.Choices[0].ID)
			case "never-reuse":
				sel = []string{id}
			case "stop":
				target = 1
			}
			res, err := ApplyCare(x.env, sel, target, budget)
			x.checkKept()
			if tt == "full" || tt == "mature" || tt == "relisted" {
				if err != nil || res.Deleted != expected || res.Files != count || exists(x.old) || exists(x.medium) != (count == 1) {
					t.Fatalf("did not honor intended scope %v %+v", err, res)
				}
			} else if !exists(x.old) || !exists(x.medium) || err == nil && res.Deleted != 0 {
				t.Fatalf("changed on failed check %v %+v", err, res)
			}
		})
	}
}
func TestWebRecheckRejectsNonWebInput(t *testing.T) {
	x := makeWebTest(t)
	original := x.choice()
	for _, sel := range [][]string{{""}, {"o." + original.ID[2:]}, {original.ID, original.ID}, {original.ID + "~"}, {"c." + original.ID[2:]}, {"/tmp"}} {
		if _, err := PlanCareRecheck(x.env, time.Second, sel); err == nil {
			t.Fatal("invalid historical selection")
		}
	}
	x.checkKept()
}

func TestWebRecheckProtectionAndOuterBinding(t *testing.T) {
	x := makeWebTest(t)
	original := x.choice()
	archiveAdvance(x.fixture, 16*archiveDay)
	plan, err := PlanCareRecheck(x.env, 8*time.Second, []string{original.ID})
	if err != nil || len(plan.Choices) != 1 {
		t.Fatal("no original scope", err)
	}
	id := plan.Choices[0].ID
	outer, _, _ := strings.Cut(id, "~")
	offset := len(outer) - 1
	last := "a"
	if id[offset] == 'a' {
		last = "f"
	}
	wrong := id[:offset] + last + id[offset+1:]
	if app, err := ProtectWebApp(x.env, wrong); err == nil || app != "" {
		t.Fatal("edited protection")
	}
	if app, err := ProtectWebApp(x.env, "o."+id[2:]); err == nil || app != "" {
		t.Fatal("wrong list")
	}
	if p, err := PlanCareRecheck(x.env, 8*time.Second, []string{wrong}); err == nil && len(p.Choices) != 0 {
		t.Fatal("edited scope restored")
	}
	if app, err := ProtectWebApp(x.env, id); err != nil || app != x.app {
		t.Fatal("could not protect", app, err)
	}
	if out, err := ApplyCare(x.env, []string{id}, 0, 8*time.Second); err == nil && out.Deleted > 0 {
		t.Fatal("protected scope was executed")
	}
	if !exists(x.old) || !exists(x.medium) {
		t.Fatal("did not preserve")
	}
	x.checkKept()
}
