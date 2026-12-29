package forage

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSuperCheckPartialWeb(t *testing.T) {
	for _, tt := range []struct{ size, goal int }{{129, 0}, {127, 1}, {128, 1}, {129, 1}, {257, 129}, {129, 400}} {
		t.Run(fmt.Sprintf("n%d_GOALafter%d", tt.size, tt.goal), func(t *testing.T) {
			x := makeWebTest(t)
			cnt := tt.size
			idx := indexFixtureIndex(cnt)
			le := binary.LittleEndian
			le.PutUint64(idx[len(idx)-8:], indexFixtureStamp(x.env.Now().Add(-time.Hour)))
			paths := []string{}
			var total uint64
			for i := 0; i < cnt; i++ {
				key := fmt.Sprintf("https://invalid.example/sample/run/%d", i)
				b, k := indexFixturePayload(key)
				split := 24 + len(key)
				b = append(append(bytes.Clone(b[:split]), bytes.Repeat([]byte{0x86}, 16384)...), b[split:]...)
				p := filepath.Join(x.dir, fmt.Sprintf("%016x_0", k))
				paths = append(paths, p)
				webWrite(t, p, b)
				record := idx[40+24*i:]
				le.PutUint64(record, k)
				le.PutUint64(record[8:], indexFixtureStamp(x.env.Now().Add(-40*archiveDay)))
				v := (uint64(len(b)) + 255) &^ 255
				le.PutUint64(record[16:], v)
				total += v
			}
			le.PutUint64(idx[28:], total)
			indexFixtureSeal(idx)
			webWrite(t, x.index, idx)
			plan, err := PlanCare(x.env, 10*time.Second)
			if err != nil || len(plan.Choices) != 1 || plan.Web.Files != cnt {
				t.Fatalf("plan err=%v groups=%v verified=%d", err, len(plan.Choices), plan.Web.Files)
			}
			removed := func() int {
				n := 0
				for _, p := range paths {
					if !exists(p) {
						n++
					}
				}
				return n
			}
			calls := 0
			// An isolated file still occupies space until unlink. Counting
			// missing original names would incorrectly signal the goal
			// during the final capacity probe on the still-pinned file.
			before, err := os.ReadDir(x.dir)
			if err != nil {
				t.Fatal(err)
			}
			meter := func(_ string) (int64, error) {
				items, err := os.ReadDir(x.dir)
				if err != nil {
					return 0, err
				}
				calls++
				return 5_000_000_000 + int64(len(before)-len(items))*20480, nil
			}
			goal := int64(5_000_000_000 + tt.goal*20480)
			r, err := applyCare(x.env, []string{plan.Choices[0].ID}, goal, 12*time.Second, meter)
			if err != nil {
				t.Fatal(err)
			}
			x.checkKept()
			n := min(tt.goal, cnt)
			t.Logf("actual=%d remaining=%d probes=%d", removed(), cnt-removed(), calls)
			entries, readErr := os.ReadDir(x.dir)
			if readErr != nil || len(before)-len(entries) != n {
				t.Fatalf("unexpected entries or stranded isolated files: deleted %d want %d, %v", len(before)-len(entries), n, readErr)
			}
			if removed() != n {
				t.Fatalf("overshoot: processed=%d want=%d", removed(), n)
			}
			if n > 0 && n < cnt && (r.Files != n || len(r.Partial) != 1 || r.Partial[0].Files != n || r.Partial[0].Remaining != cnt-n || r.Partial[0].Bytes != r.Deleted || r.Stopped != 0 || r.Count != 0 || len(r.Skipped) != 0) {
				t.Fatalf("partial counted as a whole group: %+v", r)
			}
		})
	}
}

func TestWebGoalReachedByOutsideWriterWhilePinned(t *testing.T) {
	x := makeWebTest(t)
	item := x.choice()
	before, err := os.ReadFile(x.old)
	if err != nil {
		t.Fatal(err)
	}
	// Another job frees the last bytes between isolation and unlink.
	reached := false
	meter := func(_ string) (int64, error) {
		matches, err := filepath.Glob(filepath.Join(x.dir, ".dustkeeper-*"))
		if err != nil {
			return 0, err
		}
		reached = reached || len(matches) > 0
		if reached {
			return 5_000_000_001, nil
		}
		return 5_000_000_000, nil
	}
	r, err := applyCare(x.env, []string{item.ID}, 5_000_000_001, 12*time.Second, meter)
	if err != nil || !reached || r.Reason != errCareEnough.Error() || r.Stopped != 1 || r.Count != 0 || r.Deleted != 0 || r.Files != 0 || len(r.Partial)+len(r.Skipped) != 0 {
		t.Fatalf("did not stop at the pin: %v %+v", err, r)
	}
	after, err := os.ReadFile(x.old)
	if err != nil || !bytes.Equal(before, after) || !exists(x.medium) {
		t.Fatal("did not restore pinned file", err)
	}
	if tmp, err := filepath.Glob(filepath.Join(x.dir, ".dustkeeper-*")); err != nil || len(tmp) > 0 {
		t.Fatal("stranded pin", err)
	}
	x.checkKept()
}

func TestCompilerGoalBoundary(t *testing.T) {
	f := idleFixture(t)
	cache := "temp/session/build/swift-cache"
	clangCompilerFixture(f, cache, 32<<20)
	for i := 0; i < 5; i++ {
		compilerFixtureFile(f, fmt.Sprintf("%s/ABCD123456/Other%d-ABCDEF.pcm", cache, i), "CPCH", 1024*1024)
	}
	keep := f.file("temp/session/sources/presentation.swift", 1234)
	p, err := PlanCare(f.env, 8*time.Second)
	if err != nil || len(p.Choices) != 1 || p.Choices[0].Kind != "swift_modules" {
		t.Fatal(err, "fixture count", len(p.Choices))
	}
	count := func() (int, int64) {
		n := 0
		var size int64
		err := filepath.Walk(f.p(cache), func(path string, info os.FileInfo, err error) error {
			if err != nil {
				return err
			}
			if info.Mode().IsRegular() {
				n++
				size += info.Size()
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		return n, size
	}
	before, n := count()
	points := []int{}
	r, err := applyCare(f.env, []string{p.Choices[0].ID}, 5_000_000_001, 18*time.Second, func(_ string) (int64, error) {
		ok, now := count()
		points = append(points, before-ok)
		return 5_000_000_000 + (n - now), nil
	})
	if err != nil || !exists(keep) {
		t.Fatal(err)
	}
	left, _ := count()
	b, _ := json.Marshal(r)
	if left != before-1 || len(r.Partial) != 1 || r.Partial[0].Remaining != left || r.Files != 1 {
		t.Errorf("overshoot, want %d files left", before-1)
	}
	t.Logf("compiler_reads_at=%v files=%d left=%d %s", points, before, left, b)
}

func TestCareHaltAfterMoveDoesNotDelete(t *testing.T) {
	f, p, ids := careFixture(t)
	r, err := applyCare(f.env, ids, 120, 6*time.Second, func(string) (int64, error) {
		if !exists(p.Choices[0].Path) {
			return 120, nil
		}
		return 100, nil
	})
	if err != nil || r.Stopped != 1 || r.Staged != 1 || r.Deleted != 0 || r.Count != 0 || !exists(p.Choices[1].Path) {
		t.Fatal(r, err)
	}
	ledger, err := loadLedger(f.env)
	if err != nil || len(ledger.Entries) != 1 {
		t.Fatal(err)
	}
	entry := ledger.Entries[0]
	if !entry.DigestPaused || entry.State != StateInStomach || !exists(entry.Bites[0].Stored) {
		t.Fatal("expected paused, restorable cache")
	}
}

func TestCompilerStopOrUnreadableAfterFirstFile(t *testing.T) {
	for _, mode := range []string{"stop", "lost reading", "before start"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			cache := "temp/session/build/swift-cache"
			clangCompilerFixture(f, cache, 32<<20)
			plan, err := PlanCare(f.env, 8*time.Second)
			if err != nil || len(plan.Choices) != 1 {
				t.Fatal(err)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if mode == "before start" {
				cancel()
			}
			n := func() int {
				files := 0
				err := filepath.Walk(f.p(cache), func(_ string, info os.FileInfo, err error) error {
					if err == nil && info.Mode().IsRegular() {
						files++
					}
					return err
				})
				if err != nil {
					t.Fatal(err)
				}
				return files
			}
			before := n()
			result, err := applyCareWithContext(ctx, f.env, []string{plan.Choices[0].ID}, 0, 10*time.Second, func(string) (int64, error) {
				if n() < before {
					if mode == "lost reading" {
						return 0, errors.New("unavailable")
					}
					cancel()
				}
				return 100, nil
			})
			if err != nil {
				t.Fatal(err)
			}
			if mode == "before start" {
				if result.Stopped != 1 || n() != before || exists(f.env.DataDir) {
					t.Fatal(result)
				}
				return
			}
			if n() != before-1 || result.Count != 0 || result.Stopped != 0 || len(result.Partial) != 1 || result.Partial[0].Remaining != before-1 || result.Deleted == 0 || result.Operation == "" {
				t.Fatal(result)
			}
			if mode == "lost reading" && (result.After != nil || result.Reason != errCareReading.Error()) {
				t.Fatal(result)
			}
			if mode == "stop" && result.Reason != errCareCancelled.Error() {
				t.Fatal(result)
			}
			data, _ := os.ReadFile(f.env.logPath())
			if bytes.Count(data, []byte(result.Operation)) != 2 || bytes.Contains(data, []byte(f.home)) {
				t.Fatal("batch did not match or leaked a path")
			}
		})
	}
}

func TestManualMatureSubsetDoesNotExpand(t *testing.T) {
	for _, mode := range []string{"exact", "changed", "expired", "duplicate", "observed", "busy"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			full := x.choice()
			sub := full.Mature
			if sub == nil || sub.Idle < 30 || full.IdleDays != 16 || sub.Files != 1 || full.Files != 2 || sub.Revision == full.Revision || sub.Bytes >= full.Bytes {
				t.Fatal(full, sub)
			}
			ids := []string{sub.ID}
			switch mode {
			case "changed":
				webWrite(t, x.old, []byte("some other content"))
			case "expired":
				archiveAdvance(x.fixture, 20*time.Minute)
			case "duplicate":
				ids = append(ids, full.ID)
			case "observed":
				if _, err := ObserveWeb(x.env, time.Second*4, false); err != nil {
					t.Fatal(err)
				}
			case "busy":
				x.env.Sys = &activitySys{busy: true, known: true}
			}
			result, err := ApplyCare(x.env, ids, 0, 10*time.Second)
			if mode == "exact" {
				if err != nil || result.Count != 1 || result.Files != 1 || result.Deleted != sub.Bytes || exists(x.old) {
					t.Fatal(result, err)
				}
			} else if !exists(x.old) || err == nil && (result.Count != 0 || result.Deleted != 0) {
				t.Fatal("stale review", mode, result, err)
			}
			if !exists(x.medium) {
				t.Fatal("included a 16-day entry")
			}
			x.checkKept()
		})
	}
}

func TestLegacyAgentOnlyAnonymousTotals(t *testing.T) {
	p := &LegacyDevReport{ReadOnly: true, Items: []LegacyDevItem{
		{Kind: "runtime_jar", Path: "secret-project", Fingerprint: "secret-content", Bytes: 240},
		{Kind: "ide_plugin", Project: "secret-plugin", Evidence: []string{"secret-tip"}, Bytes: 99},
	}}
	result := assistLegacy(p)
	b, _ := json.Marshal(result)
	if bytes.Contains(b, []byte("secret")) || len(result.Groups) != 2 || result.Matched != 2 || result.Bytes != 339 || !result.ReadOnly {
		t.Fatal("unsafe report")
	}
}

func TestCareGoStopBetweenDependentUnits(t *testing.T) {
	f := idleFixture(t)
	const root = "temp/session/build/go-cache"
	action, output := goCompilerFixture(f, root, 32<<20)
	p, err := PlanCare(f.env, 10*time.Second)
	if err != nil || len(p.Choices) != 1 {
		t.Fatal(p, err)
	}
	first := f.p(root + "/00/" + strings.Repeat("00", 32) + "-a")
	other := f.p(root + "/02/" + strings.Repeat("02", 32) + "-d")
	result, err := applyCare(f.env, []string{p.Choices[0].ID}, 100, 10*time.Second, func(string) (int64, error) {
		if !exists(first) {
			return 102, nil
		}
		return 1, nil
	})
	if err != nil || result.Files != 2 || len(result.Partial) != 1 || result.Partial[0].Remaining != 4 ||
		exists(first) || exists(other) || !exists(f.p(action)) || !exists(f.p(output)) || !exists(f.p(root+"/README")) {
		t.Fatal(result, err)
	}
}

func TestCareRenamedDuringCapacityProbe(t *testing.T) {
	for _, mode := range []string{"web", "compiler"} {
		t.Run(mode, func(t *testing.T) {
			var env *Env
			var path, file, id string
			if mode == "web" {
				w := makeWebTest(t)
				path, file, id, env = w.dir, w.old, w.choice().ID, w.env
			} else {
				f := idleFixture(t)
				root := "temp/session/build/swift-cache"
				clangCompilerFixture(f, root, 32<<20)
				path = f.p(root)
				file = filepath.Join(path, "ABCD123456/modules.idx")
				p, err := PlanCare(f.env, 6*time.Second)
				if err != nil || len(p.Choices) != 1 {
					t.Fatal(err)
				}
				id, env = p.Choices[0].ID, f.env
			}
			n := 0
			r, err := applyCare(env, []string{id}, 1, 8*time.Second, func(string) (int64, error) {
				n++
				if n == 4 {
					if err := os.Rename(path, path+".kept"); err != nil {
						t.Fatal(err)
					}
				}
				return 0, nil
			})
			if err != nil || r.Deleted != 0 || !exists(path+".kept"+strings.TrimPrefix(file, path)) {
				t.Fatal(r, err)
			}
		})
	}
}
