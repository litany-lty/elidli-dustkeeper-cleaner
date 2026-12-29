package forage

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func twinIsolated(p string) bool {
	prefix, _, _ := strings.Cut(filepath.Base(p), "-")
	return len(prefix) == twinDigits && strings.Trim(prefix, "0123456789") == ""
}

func TestTwinsWholeBatchPreflight(t *testing.T) {
	for _, mode := range []string{"keeper", "stored", "protected", "rejected", "busy", "recreated", "pending", "now", "denied", "cancel", "ledger", "unrelatedPreference", "missing-lock"} {
		t.Run(mode, func(t *testing.T) {
			f, l, sys := twinFixture(t, 2, 1)
			twinOld(l)
			twinSave(t, f, l)
			p := twinPlan(t, f, 2)
			v := &l.Entries[1]
			b := &v.Bites[0]
			must := func(err error) {
				if err != nil {
					t.Fatal(err)
				}
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			switch mode {
			case "keeper":
				// Same data and mode still cannot inherit an old approval.
				must(os.Rename(v.KeepPath, v.KeepPath+".saved"))
				must(os.WriteFile(v.KeepPath, bytes.Repeat([]byte{'b'}, int(b.Print.Size)), 0644))
			case "stored":
				must(os.WriteFile(b.Stored, []byte("replaced"), 0644))
			case "protected":
				f.env.Config.KeepEntries = []string{v.ID}
			case "rejected":
				must(writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{b.Orig: {Count: 1}}}))
			case "busy":
				sys.open = func(path string) (bool, bool) { return path == b.Stored, true }
			case "recreated":
				must(os.WriteFile(b.Orig, []byte("other"), 0644))
			case "pending":
				v.Pending = "digest"
				twinSave(t, f, l)
			case "now":
				sys.open = func(path string) (bool, bool) {
					if path == b.Stored {
						f.env.Now = func() time.Time { return time.Unix(p.Expires, 0) }
					}
					return false, true
				}
			case "denied":
				sys.open = func(path string) (bool, bool) { return false, path != b.Stored }
			case "cancel":
				sys.open = func(path string) (bool, bool) {
					if path == b.Stored {
						cancel()
					}
					return false, true
				}
			case "ledger":
				v.CandidateID = "another"
				twinSave(t, f, l)
			case "unrelatedPreference":
				must(writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{f.p("Desktop/else"): {Count: 1}}}))
			case "missing-lock":
				must(os.Remove(f.env.lockPath()))
			}
			before, err := os.ReadFile(f.env.ledgerPath())
			must(err)
			out, err := ApplyTwins(ctx, f.env, twinIDs(p), TwinConsent, 5*time.Second)
			if err != nil || out == nil || out.Groups != 0 || out.Files != 0 || out.Bytes != 0 || out.Skipped != 2 || out.Reason == "" {
				t.Fatal(out, err)
			}
			twinPreserved(t, l)
			after, err := os.ReadFile(f.env.ledgerPath())
			if err != nil || !bytes.Equal(before, after) || exists(f.env.logPath()) || mode == "missing-lock" && exists(f.env.lockPath()) {
				t.Fatal("unexpected write", out, err)
			}
		})
	}
}

func TestTwinsStopDuringIsolation(t *testing.T) {
	for _, mode := range []string{"busy", "cancel", "policy", "keeper", "orig", "stored", "externalLedger", "isolation", "expired"} {
		t.Run(mode, func(t *testing.T) {
			f, l, sys := twinFixture(t, 1)
			twinOld(l)
			twinSave(t, f, l)
			v := l.Entries[0]
			b := v.Bites[0]
			p := twinPlan(t, f, 1)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			var isolated string
			must := func(err error) {
				if err != nil {
					t.Fatal(err)
				}
			}
			sys.open = func(path string) (bool, bool) {
				if !twinIsolated(path) || isolated != "" {
					return false, true
				}
				isolated = path
				switch mode {
				case "busy":
					return true, true
				case "cancel":
					cancel()
				case "policy":
					f.env.Config.Protect = []string{b.Orig}
				case "keeper":
					must(os.Rename(v.KeepPath, v.KeepPath+".saved"))
					must(os.WriteFile(v.KeepPath, bytes.Repeat([]byte{'a'}, int(b.Print.Size)), 0644))
				case "orig":
					must(os.WriteFile(b.Orig, []byte("new"), 0644))
				case "stored":
					must(os.WriteFile(b.Stored, []byte("new"), 0644))
				case "externalLedger":
					current, err := loadLedger(f.env)
					must(err)
					current.Entries[0].Title = "owner edit"
					twinSave(t, f, current)
				case "isolation":
					must(os.Rename(isolated, isolated+".survivor"))
					must(os.WriteFile(isolated, []byte("new"), 0644))
				case "expired":
					f.env.Now = func() time.Time { return time.Unix(p.Expires, 0) }
				}
				return false, true
			}
			out, err := ApplyTwins(ctx, f.env, twinIDs(p), TwinConsent, 5*time.Second)
			if err != nil || out.Groups != 0 || out.Files != 0 || out.Bytes != 0 || out.Skipped != 1 || out.Reason == "" || isolated == "" {
				t.Fatal(out, err, isolated)
			}
			if !exists(v.KeepPath) {
				t.Fatal("keeper removed")
			}
			sys.open = nil
			f.env.Config.Protect = nil
			if mode == "isolation" {
				data, err := os.ReadFile(isolated)
				if err != nil || string(data) != "new" || !exists(isolated+".survivor") {
					t.Fatal("touched substituted name", err)
				}
				if _, err := reconcile(f.env); err == nil {
					t.Fatal("reconciled an unverified occupant")
				}
				return
			}
			saved, err := reconcile(f.env)
			must(err)
			entry := saved.Entries[0]
			if entry.Pending != "" || entry.State != StateInStomach || !entry.DigestPaused || entry.Bites[0].TwinRestoreNS == 0 ||
				!entry.Bites[0].Print.matches(b.Print) || !exists(entry.Bites[0].Stored) {
				t.Fatal(entry)
			}
			if mode == "externalLedger" && entry.Title != "owner edit" {
				t.Fatal("overwrote external edit")
			}
			if mode == "stored" || mode == "orig" {
				path := b.Stored
				if mode == "orig" {
					path = b.Orig
				}
				data, err := os.ReadFile(path)
				if err != nil || string(data) != "new" {
					t.Fatal("overwrote occupant", err)
				}
			}
			r, err := Digest(f.env, []string{v.ID})
			if err != nil || r.Bytes != 0 || len(r.Digested) != 0 || len(r.Errors) != 1 {
				t.Fatal("recovery was a deletion grant", r, err)
			}
			restored, err := Restore(f.env, v.ID, "", true)
			if err != nil || len(restored.RestoredPaths) != 1 {
				t.Fatal(restored, err)
			}
			data, err := os.ReadFile(restored.RestoredPaths[0])
			if err != nil || !bytes.Equal(data, bytes.Repeat([]byte{'a'}, int(b.Print.Size))) {
				t.Fatal("restore lost data", err)
			}
		})
	}
}

func TestTwinsPartialReceipt(t *testing.T) {
	f, l, sys := twinFixture(t, 2, 1)
	p := twinPlan(t, f, 2)
	steps := 0
	sys.open = func(path string) (bool, bool) {
		if twinIsolated(path) {
			steps++
		}
		return steps == 2, true
	}
	out := twinApply(t, f, p)
	first := l.Entries[0].Bites[0]
	if out.Files != 1 || out.Bytes != first.Bytes || out.Groups != 0 || out.FreeChange == nil || out.Skipped != 2 || out.Reason == "" || exists(first.Stored) {
		t.Fatal(out)
	}
	saved, err := loadLedger(f.env)
	if err != nil || !careReady(saved) || !saved.Entries[0].Bites[0].Gone || !exists(saved.Entries[0].Bites[1].Stored) ||
		saved.Entries[0].Bytes != saved.Entries[0].Bites[1].Bytes || !exists(l.Entries[1].Bites[0].Stored) {
		t.Fatal(saved, err)
	}
}

func TestTwinsCrashAccountingNeverResumes(t *testing.T) {
	for _, mode := range []string{"before", "after", "unlinked", "conflict", "replace", "foreignTarget", "tamper", "restoreChanged"} {
		t.Run(mode, func(t *testing.T) {
			f, l, _ := twinFixture(t, 2)
			twinOld(l)
			twinSave(t, f, l)
			p := twinPlan(t, f, 1)
			v := &l.Entries[0]
			b := &v.Bites[0]
			v.Pending = twinPending
			tmp := twinIsolationName(*b)
			b.PendingTo = tmp
			must := func(err error) {
				if err != nil {
					t.Fatal(err)
				}
			}
			if mode == "foreignTarget" {
				b.PendingTo = v.KeepPath
			}
			twinSave(t, f, l)
			if mode != "before" && mode != "foreignTarget" {
				must(os.Rename(b.Stored, tmp))
				switch mode {
				case "unlinked":
					must(os.Remove(tmp))
				case "conflict":
					must(os.WriteFile(b.Stored, []byte("new"), 0600))
				case "replace":
					must(os.Rename(tmp, tmp+".saved"))
					must(os.WriteFile(tmp, []byte("new"), 0600))
				case "tamper":
					must(os.WriteFile(tmp, []byte("different size"), 0600))
				}
			}
			before, err := os.ReadFile(f.env.ledgerPath())
			must(err)
			if _, err := PlanTwins(context.Background(), f.env, time.Second); err == nil {
				t.Fatal("planned during an interrupted operation")
			}
			out := twinApply(t, f, p)
			after, err := os.ReadFile(f.env.ledgerPath())
			if err != nil || out.Files != 0 || !bytes.Equal(before, after) {
				t.Fatal(out, err)
			}
			saved, err := reconcile(f.env)
			if !exists(v.KeepPath) || !exists(v.Bites[1].Stored) {
				t.Fatal("recovery resumed deletion")
			}
			switch mode {
			case "replace", "foreignTarget", "tamper":
				if err == nil {
					t.Fatal("accepted uncertain recovery", mode)
				}
				return
			}
			must(err)
			got := saved.Entries[0]
			if got.State != StateInStomach || got.Pending != "" || !got.DigestPaused || got.Bites[0].Gone != (mode == "unlinked") ||
				got.Bites[1].Gone || got.Bites[0].PendingTo != "" || !got.Bites[0].Print.matches(b.Print) {
				t.Fatal(got)
			}
			if mode == "conflict" {
				data, err := os.ReadFile(b.Stored)
				if err != nil || string(data) != "new" {
					t.Fatal("overwrote current name")
				}
			}
			if mode == "restoreChanged" {
				must(os.WriteFile(tmp, []byte("edited after recovery"), 0644))
			}
			result, err := Restore(f.env, v.ID, "", true)
			if err != nil {
				t.Fatal(err)
			}
			want := 2
			if mode == "unlinked" || mode == "restoreChanged" {
				want = 1
			}
			if len(result.RestoredPaths) != want || mode == "restoreChanged" && !exists(tmp) {
				t.Fatal(result)
			}
		})
	}
}

func TestTwinsJournalWriteFailure(t *testing.T) {
	for _, afterIntent := range []bool{false, true} {
		t.Run(fmt.Sprint(afterIntent), func(t *testing.T) {
			f, l, sys := twinFixture(t, 2, 1)
			p := twinPlan(t, f, 2)
			block := fmt.Sprintf("%s.tmp%d", f.env.ledgerPath(), os.Getpid())
			before, err := os.ReadFile(f.env.ledgerPath())
			if err != nil {
				t.Fatal(err)
			}
			blockWrite := func() {
				if err := os.Mkdir(block, 0700); err != nil {
					t.Fatal(err)
				}
			}
			if afterIntent {
				sys.open = func(path string) (bool, bool) {
					if twinIsolated(path) {
						blockWrite()
					}
					return false, true
				}
			} else {
				blockWrite()
			}
			out := twinApply(t, f, p)
			if err := os.Remove(block); err != nil {
				t.Fatal(err)
			}
			if out.Reason == "" || out.Groups != 0 || out.Skipped != 2 {
				t.Fatal(out)
			}
			if !afterIntent {
				after, err := os.ReadFile(f.env.ledgerPath())
				if err != nil || out.Files != 0 || !bytes.Equal(before, after) {
					t.Fatal(out, err)
				}
				twinPreserved(t, l)
				return
			}
			if out.Files != 1 || out.Bytes != l.Entries[0].Bites[0].Bytes || exists(l.Entries[0].Bites[0].Stored) {
				t.Fatal(out)
			}
			if _, err := PlanTwins(context.Background(), f.env, time.Second); err == nil {
				t.Fatal("uncommitted intent must block new plans")
			}
			saved, err := reconcile(f.env)
			if err != nil || !saved.Entries[0].Bites[0].Gone || !exists(l.Entries[0].Bites[1].Stored) || !exists(l.Entries[1].Bites[0].Stored) {
				t.Fatal(saved, err)
			}
		})
	}
}

func TestTwinsPolicyAliasDuringIsolation(t *testing.T) {
	f, l, sys := twinFixture(t, 1)
	alias := f.p("alias")
	if err := os.Symlink(f.file("elsewhere", 1024), alias); err != nil {
		t.Fatal(err)
	}
	f.env.Config.Protect = []string{alias}
	p := twinPlan(t, f, 1)
	sys.open = func(path string) (bool, bool) {
		if twinIsolated(path) {
			if err := os.Remove(alias); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(l.Entries[0].KeepPath, alias); err != nil {
				t.Fatal(err)
			}
		}
		return false, true
	}
	if out := twinApply(t, f, p); out.Files != 0 || out.Reason == "" {
		t.Fatal(out)
	}
	twinPreserved(t, l)
}

func TestTwinsConcurrentConfirmation(t *testing.T) {
	f, l, _ := twinFixture(t, 1)
	p := twinPlan(t, f, 1)
	ids := twinIDs(p)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	active, resume := make(chan struct{}), make(chan struct{})
	first := *f.env
	blocked := false
	first.InspectionProgress = func(stage string, n, total int) {
		if !blocked && stage == "twinsProof" && n == 0 {
			blocked = true
			close(active)
			select {
			case <-ctx.Done():
			case <-resume:
			}
		}
	}
	completed := make(chan *TwinReceipt, 1)
	go func() { out, _ := ApplyTwins(ctx, &first, ids, TwinConsent, 5*time.Second); completed <- out }()
	select {
	case <-ctx.Done():
		t.Fatal("no mutation lock")
	case <-active:
	}
	if out := twinApply(t, f, p); out.Files != 0 || out.Reason == "" {
		t.Fatal("second grant succeeded", out)
	}
	twinPreserved(t, l)
	close(resume)
	out := <-completed
	if out == nil || out.Groups != 1 || out.Files != 1 {
		t.Fatal(out)
	}
}

func TestTwinsTwentyThreeGroups(t *testing.T) {
	var sizes []int
	for i := range 23 {
		n := 1
		if i < 14 {
			n++
		}
		sizes = append(sizes, n)
	}
	f, l, _ := twinFixture(t, sizes...)
	twinOld(l)
	twinSave(t, f, l)
	p := twinPlan(t, f, len(sizes))
	var total int64
	for _, v := range l.Entries {
		total += v.Bytes
	}
	out, err := ApplyTwins(context.Background(), f.env, twinIDs(p), TwinConsent, 30*time.Second)
	if err != nil || out.Files != 37 || out.Groups != 23 || out.Skipped != 0 || out.Bytes != total || out.FreeChange == nil || out.Reason != "" {
		t.Fatal(out, err)
	}
	saved, err := loadLedger(f.env)
	if err != nil || !careReady(saved) {
		t.Fatal(err)
	}
	for i, v := range saved.Entries {
		if v.State != StateDigested || v.Bytes != l.Entries[i].Bytes || !exists(v.KeepPath) || v.KeepPrint != nil {
			t.Fatal("incorrect ledger result")
		}
		for j, b := range v.Bites {
			if !b.Gone || b.TwinRestoreNS != 0 || exists(b.Stored) || !b.Print.matches(l.Entries[i].Bites[j].Print) {
				t.Fatal("incorrect member result")
			}
		}
	}
	twinPlan(t, f, 0)
}

func TestTwinsReopenedBeforeIsolation(t *testing.T) {
	f, l, sys := twinFixture(t, 1)
	p := twinPlan(t, f, 1)
	seen := 0
	before, err := os.ReadFile(f.env.ledgerPath())
	if err != nil {
		t.Fatal(err)
	}
	sys.open = func(path string) (bool, bool) {
		if path == l.Entries[0].KeepPath {
			seen++
		}
		return seen >= 3, true
	}
	out := twinApply(t, f, p)
	after, err := os.ReadFile(f.env.ledgerPath())
	if err != nil || out.Files != 0 || seen != 3 || !bytes.Equal(before, after) {
		t.Fatal(out, err)
	}
	twinPreserved(t, l)
}
