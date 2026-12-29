package forage

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

type twinFixtureSys struct {
	fakeSys
	boot time.Time
	open func(string) (bool, bool)
	last func(string) (time.Time, bool)
}

func (s *twinFixtureSys) twinBoot() time.Time { return s.boot }
func (s *twinFixtureSys) Open(p string, dir bool) (bool, bool) {
	if s.open != nil {
		return s.open(p)
	}
	return false, true
}
func (s *twinFixtureSys) LastUsed(p string) (time.Time, bool) {
	if s.last != nil {
		return s.last(p)
	}
	return time.Time{}, false
}

// All files, locks, journals and observations live in t.TempDir. Arrange
// them through the same no-replace staging operation as real duplicates.
func twinFixture(t *testing.T, groups ...int) (*fixture, *Ledger, *twinFixtureSys) {
	t.Helper()
	f := newFixture(t)
	sys := &twinFixtureSys{fakeSys: f.sys}
	f.env.Sys = sys
	unlock, err := f.env.lock()
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	l := &Ledger{}
	for i, n := range groups {
		dir := "Downloads"
		if i%2 == 1 {
			dir = "Desktop"
		}
		base := fmt.Sprintf("%s/样稿-%d", dir, i)
		keep := f.file(base+".pdf", 32957+i, 'a'+byte(i%20))
		k := measure(keep, time.Time{}, nil)
		hash, ok := contentHash(keep, time.Now().Add(time.Second))
		if !ok {
			t.Fatal("fixture hash")
		}
		c := Candidate{Kind: KindDuplicate, ID: fmt.Sprint(i), Tier: TierMeal, Exact: true, ContentHash: hash, KeepPath: keep, KeepPrint: &k.Print}
		for j := 1; j <= n; j++ {
			path := f.file(fmt.Sprintf("%s (%d).pdf", base, j), 32957+i, 'a'+byte(i%20))
			m := measure(path, time.Time{}, nil)
			c.Paths = append(c.Paths, path)
			c.Prints = append(c.Prints, m.Print)
			c.Bytes += m.Bytes
		}
		entry, skips, err := eatOne(f.env, l, c, time.Now(), "fixture", nil)
		if err != nil || len(skips) != 0 || entry == nil {
			t.Fatal(skips, err)
		}
	}
	now := time.Now().Add(12 * 24 * time.Hour)
	sys.boot = now.Add(-2 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	return f, l, sys
}

func twinPlan(t *testing.T, f *fixture, n int) *TwinPlan {
	t.Helper()
	p, err := PlanTwins(context.Background(), f.env, 5*time.Second)
	if err != nil || p == nil || !p.ReadOnly || p.Limited || p.Expires-p.Started != 900 || len(p.Choices) != n {
		t.Fatalf("plan %+v %v", p, err)
	}
	return p
}

func twinIDs(p *TwinPlan) []string {
	var ids []string
	for _, c := range p.Choices {
		ids = append(ids, c.ID)
	}
	return ids
}

func TestTwinsReadOnly(t *testing.T) {
	f, l, _ := twinFixture(t, 2, 1)
	before, err := os.ReadFile(f.env.ledgerPath())
	if err != nil {
		t.Fatal(err)
	}
	p := twinPlan(t, f, 2)
	q := twinPlan(t, f, 2)
	if p.Started != q.Started || p.Choices[0].ID == q.Choices[0].ID || len(p.Choices[0].Originals) != 2 {
		t.Fatal("round was reused", p, q)
	}
	for _, c := range p.Choices {
		if !twinID.MatchString(c.ID) || !filepath.IsLocal(c.Keep) || c.Days < 7 || c.Bytes <= 0 || c.Reverified {
			t.Fatal(c)
		}
		for _, path := range c.Originals {
			if !filepath.IsLocal(path) {
				t.Fatal(path)
			}
		}
	}
	after, err := os.ReadFile(f.env.ledgerPath())
	if err != nil || !bytes.Equal(before, after) || exists(f.env.logPath()) || exists(f.env.preferencesPath()) || exists(f.env.configPath()) {
		t.Fatal("preview wrote state", err)
	}
	for _, v := range l.Entries {
		if !exists(v.KeepPath) {
			t.Fatal("keeper missing")
		}
		for _, b := range v.Bites {
			if !exists(b.Stored) || exists(b.Orig) {
				t.Fatal("move in preview")
			}
		}
	}
	empty := newFixture(t)
	twinPlan(t, empty, 0)
	if exists(empty.env.DataDir) {
		t.Fatal("preview created a data directory")
	}
}

func TestTwinsBatch(t *testing.T) {
	f, l, _ := twinFixture(t, 2, 1, 1)
	p := twinPlan(t, f, 3)
	out, err := ApplyTwins(context.Background(), f.env, twinIDs(p)[:2], TwinConsent, 5*time.Second)
	if err != nil || out.Groups != 2 || out.Files != 3 || out.Skipped != 0 || out.Bytes != p.Choices[0].Bytes+p.Choices[1].Bytes || out.FreeChange == nil || out.Reason != "" {
		t.Fatal(out, err)
	}
	saved, err := loadLedger(f.env)
	if err != nil || !careReady(saved) {
		t.Fatal(saved, err)
	}
	for i, v := range l.Entries {
		if !exists(v.KeepPath) {
			t.Fatal("keeper removed")
		}
		done := saved.Entries[i].State == StateDigested
		for _, b := range v.Bites {
			if exists(b.Orig) || exists(b.Stored) == done {
				t.Fatal("wrong data moved")
			}
		}
	}
	if replay, err := ApplyTwins(context.Background(), f.env, twinIDs(p)[2:], TwinConsent, time.Second); err == nil && replay.Files != 0 {
		t.Fatal("stale round accepted", replay)
	}
	twinPlan(t, f, 1)
}

func twinSave(t *testing.T, f *fixture, l *Ledger) {
	t.Helper()
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
}
func twinOld(l *Ledger) {
	for i := range l.Entries {
		v := &l.Entries[i]
		v.KeepPrint = nil
		for j := range v.Bites {
			v.Bites[j].Print.Device++
		}
	}
}
func twinApply(t *testing.T, f *fixture, p *TwinPlan) *TwinReceipt {
	t.Helper()
	r, err := ApplyTwins(context.Background(), f.env, twinIDs(p), TwinConsent, 5*time.Second)
	if err != nil || r == nil {
		t.Fatal(r, err)
	}
	return r
}
func twinPreserved(t *testing.T, l *Ledger) {
	t.Helper()
	for _, v := range l.Entries {
		for _, b := range v.Bites {
			if !exists(b.Stored) {
				t.Fatal("unexpected change to staged file")
			}
		}
	}
}
func TestTwinsPriorMountManualOnly(t *testing.T) {
	f, l, _ := twinFixture(t, 2, 1)
	twinOld(l)
	twinSave(t, f, l)
	p := twinPlan(t, f, 2)
	if !p.Choices[0].Reverified || !p.Choices[1].Reverified {
		t.Fatal("missing fresh-check evidence")
	}
	if out, err := Digest(f.env, nil); err != nil || out.Bytes != 0 {
		t.Fatal("automatic digest", out, err)
	}
	if out, err := Digest(f.env, twinIDs(p)); err != nil || out.Bytes != 0 {
		t.Fatal("ordinary digest accepted plan IDs", out, err)
	}
	twinPreserved(t, l)
	out := twinApply(t, f, p)
	if out.Groups != 2 || out.Files != 3 || out.Reason != "" {
		t.Fatal(out)
	}
	saved, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	for i, v := range saved.Entries {
		if v.KeepPrint != nil || !exists(v.KeepPath) || v.State != StateDigested {
			t.Fatal(v)
		}
		for j, b := range v.Bites {
			if !b.Print.matches(l.Entries[i].Bites[j].Print) || !b.Gone || exists(b.Stored) {
				t.Fatal("history was rebound", b)
			}
		}
	}
}

func TestTwinsPriorMountNeedsEvidence(t *testing.T) {
	for _, mode := range []string{"noBoot", "before", "future", "directory", "inode", "ctime", "mtime", "tree", "size", "mode", "hash", "device", "device-mixed"} {
		t.Run(mode, func(t *testing.T) {
			f, l, sys := twinFixture(t, 2)
			twinOld(l)
			v := &l.Entries[0]
			b := &v.Bites[0]
			switch mode {
			case "noBoot":
				sys.boot = time.Time{}
			case "before":
				sys.boot = v.EatenAt.Add(-time.Hour)
			case "future":
				sys.boot = f.env.Now().Add(time.Hour)
			case "directory":
				v.EatenAt = v.EatenAt.Add(-2 * time.Hour)
			case "inode":
				b.Print.Inode++
			case "ctime":
				b.Print.ChangeNS++
			case "mtime":
				b.Print.ModTime = b.Print.ModTime.Add(time.Nanosecond)
			case "tree":
				b.Print.Tree = strings.Repeat("0", 64)
			case "size":
				b.Print.Size++
			case "mode":
				if err := os.Chmod(b.Stored, 0600); err != nil {
					t.Fatal(err)
				}
			case "hash":
				v.ContentHash = strings.Repeat("0", 64)
			case "device":
				b.Print.Device = 0
			case "device-mixed":
				b.Print.Device++
			}
			twinSave(t, f, l)
			p := twinPlan(t, f, 0)
			if len(p.Held) != 1 {
				t.Fatal("missing veto", p)
			}
			twinPreserved(t, l)
		})
	}
}

func TestTwinsVeto(t *testing.T) {
	for _, mode := range []string{"other", "notPaused", "label", "hold", "legacyBite", "legacyKeep", "manual", "partial", "restored", "protectedKeep", "protectedOrig", "protectedStored", "reject", "keeperMissing", "keeperReplacement", "keeperSymlink", "hardlink", "clone", "metadata", "occupied", "outside", "differentName", "otherFolder", "folder", "zero", "wrongBytes", "pendingBite", "nohash", "age", "recent", "busy", "unknown", "partialTransfer", "project", "changedContent"} {
		t.Run(mode, func(t *testing.T) {
			f, l, sys := twinFixture(t, 2)
			v := &l.Entries[0]
			b := &v.Bites[1]
			must := func(err error) {
				if err != nil {
					t.Fatal(err)
				}
			}
			switch mode {
			case "other":
				v.Kind = "fed"
			case "notPaused":
				v.DigestPaused = false
			case "label":
				v.Tier = TierSnack
			case "hold":
				f.env.Config.KeepEntries = []string{v.ID}
			case "legacyBite":
				b.Print.Tree = ""
			case "legacyKeep":
				v.KeepPrint.Tree = ""
			case "manual":
				v.ManualBlocked = true
			case "partial":
				v.Note = "paused"
			case "restored":
				b.RestoredTo = b.Orig
			case "protectedKeep":
				f.env.Config.Protect = []string{v.KeepPath}
			case "protectedOrig":
				f.env.Config.Protect = []string{b.Orig}
			case "protectedStored":
				f.env.Config.Protect = []string{b.Stored}
			case "reject":
				must(writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{b.Orig: {Count: 1}}}))
			case "keeperMissing":
				must(os.Remove(v.KeepPath))
			case "keeperReplacement":
				must(os.Rename(v.KeepPath, v.KeepPath+".saved"))
				must(os.WriteFile(v.KeepPath, bytes.Repeat([]byte{'a'}, int(b.Print.Size)), 0644))
			case "keeperSymlink":
				must(os.Rename(v.KeepPath, v.KeepPath+".saved"))
				must(os.Symlink(v.KeepPath+".saved", v.KeepPath))
			case "hardlink":
				must(os.Link(b.Stored, f.p("another-file")))
			case "clone":
				must(unix.Clonefile(b.Stored, f.p("extra-clone"), 0))
			case "metadata":
				must(unix.Setxattr(b.Stored, "com.example.fixture", []byte("named data"), 0))
			case "occupied":
				must(os.WriteFile(b.Orig, []byte("replacement"), 0644))
			case "outside":
				b.Orig = f.p("Documents/example.pdf")
				b.Print.Path = b.Orig
			case "differentName":
				b.Orig = f.p("Downloads/other.pdf")
				b.Print.Path = b.Orig
			case "otherFolder":
				b.Orig = f.p("Desktop/" + filepath.Base(b.Orig))
				b.Print.Path = b.Orig
			case "folder":
				b.Print.IsDir = true
			case "zero":
				b.Bytes = 0
			case "wrongBytes":
				v.Bytes += 4096
				b.Bytes += 4096
			case "pendingBite":
				b.PendingTo = f.p("other")
			case "nohash":
				v.ContentHash = ""
			case "age":
				v.EatenAt = f.env.Now().Add(-7*24*time.Hour + time.Second)
			case "recent":
				sys.last = func(path string) (time.Time, bool) { return f.env.Now().Add(-time.Minute), path == b.Stored }
			case "busy":
				sys.open = func(path string) (bool, bool) { return path == v.KeepPath, true }
			case "unknown":
				sys.open = func(path string) (bool, bool) { return false, false }
			case "partialTransfer":
				must(os.WriteFile(b.Orig+".aria2", nil, 0600))
			case "project":
				must(os.Mkdir(f.p("Downloads/.git"), 0700))
			case "changedContent":
				// Give the staged file a matching fresh metadata record so
				// only the byte/recorded-hash check can catch the mismatch.
				stamp := b.Print.ModTime
				must(os.WriteFile(b.Stored, bytes.Repeat([]byte{'b'}, int(b.Print.Size)), 0644))
				must(os.Chtimes(b.Stored, stamp, stamp))
				b.Print = measure(b.Stored, time.Time{}, nil).Print
				b.Print.Path = b.Orig
			}
			twinSave(t, f, l)
			if mode == "pendingBite" {
				if _, err := PlanTwins(context.Background(), f.env, time.Second); err == nil {
					t.Fatal("dangling intent")
				}
				twinPreserved(t, l)
				return
			}
			g := twinPlan(t, f, 0)
			if mode != "other" && len(g.Held) != 1 {
				t.Fatal(g)
			}
			twinPreserved(t, l)
		})
	}
}

func TestTwinsRejectBeforeAnyWrite(t *testing.T) {
	f, l, _ := twinFixture(t, 1, 1)
	a, b := twinPlan(t, f, 2), twinPlan(t, f, 2)
	valid := twinIDs(a)
	altered := valid[1][:111] + "0"
	if altered == valid[1] {
		altered = valid[1][:111] + "f"
	}
	before, err := os.ReadFile(f.env.ledgerPath())
	if err != nil {
		t.Fatal(err)
	}
	now := f.env.Now()
	for _, mode := range []string{"ordinary", "missing", "duplicate", "mixed", "oversize", "forged", "forgedNonce", "expired", "future", "consent", "crossConsent", "cancelled", "timeout", "staleLock"} {
		t.Run(mode, func(t *testing.T) {
			ids := append([]string{}, valid...)
			consent := TwinConsent
			when := now
			budget := 5 * time.Second
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			switch mode {
			case "ordinary":
				ids = []string{l.Entries[0].ID}
			case "missing":
				ids = nil
			case "duplicate":
				ids[1] = ids[0]
			case "mixed":
				ids[1] = b.Choices[1].ID
			case "oversize":
				ids = make([]string, 129)
			case "forged":
				ids[1] = altered
			case "forgedNonce":
				ids[1] = ids[1][:48] + b.Choices[1].ID[48:]
			case "expired":
				when = now.Add(twinLifetime)
			case "future":
				when = now.Add(-time.Second)
			case "consent":
				consent = "yes"
			case "crossConsent":
				consent = "remove-redundant-copy"
			case "cancelled":
				cancel()
			case "timeout":
				budget = time.Nanosecond
			case "staleLock":
				unlock, err := f.env.lock()
				if err != nil {
					t.Fatal(err)
				}
				defer unlock()
			}
			f.env.Now = func() time.Time { return when }
			out, err := ApplyTwins(ctx, f.env, ids, consent, budget)
			if err == nil && (out == nil || out.Files != 0 || out.Reason == "") {
				t.Fatal(out, err)
			}
			after, err := os.ReadFile(f.env.ledgerPath())
			if err != nil || !bytes.Equal(before, after) || exists(f.env.logPath()) {
				t.Fatal("unexpected write", out, err)
			}
			twinPreserved(t, l)
		})
	}
}

func TestTwinsCompareMetadataPrivately(t *testing.T) {
	for _, mode := range []string{"same", "different", "missing", "unknown"} {
		t.Run(mode, func(t *testing.T) {
			f, l, _ := twinFixture(t, 1)
			v := &l.Entries[0]
			b := &v.Bites[0]
			key := "com.apple.metadata:kMDItemWhereFroms"
			if mode == "unknown" {
				key = "com.example.private"
			}
			a := []byte("synthetic-origin-sentinel")
			d := a
			if mode == "different" {
				d = []byte("synthetic-origin-different")
			}
			if err := unix.Setxattr(v.KeepPath, key, a, 0); err != nil {
				t.Fatal(err)
			}
			if mode != "missing" {
				if err := unix.Setxattr(b.Stored, key, d, 0); err != nil {
					t.Fatal(err)
				}
			}
			v.KeepPrint = nil
			b.Print = measure(b.Stored, time.Time{}, nil).Print
			b.Print.Path = b.Orig
			v.EatenAt = time.Now()
			twinSave(t, f, l)
			want := 0
			if mode == "same" {
				want = 1
			}
			p := twinPlan(t, f, want)
			encoded, err := json.Marshal(p)
			if err != nil || bytes.Contains(encoded, a) || bytes.Contains(encoded, d) || bytes.Contains(encoded, []byte(key)) || bytes.Contains(encoded, []byte(f.home)) {
				t.Fatal("private data in preview")
			}
			if mode == "same" {
				out := twinApply(t, f, p)
				encoded, err = json.Marshal(out)
				if err != nil || out.Groups != 1 || out.Files != 1 || bytes.Contains(encoded, a) || bytes.Contains(encoded, []byte(f.home)) || bytes.Contains(encoded, []byte(p.Choices[0].ID)) {
					t.Fatal(out, err)
				}
				for _, path := range []string{f.env.ledgerPath(), f.env.logPath()} {
					raw, err := os.ReadFile(path)
					if err != nil || bytes.Contains(raw, a) || bytes.Contains(raw, []byte(p.Choices[0].ID)) {
						t.Fatal("private material persisted", err)
					}
				}
			} else if len(p.Held) != 1 || p.Held[0].Reason != "metadata" {
				t.Fatal(p)
			}
		})
	}
}

func TestTwinsLimitedAndProgress(t *testing.T) {
	f, l, _ := twinFixture(t, 2, 1)
	v := l.Entries[0]
	for len(v.Bites) <= twinMaxFiles {
		b := v.Bites[0]
		b.Stored += fmt.Sprint(len(v.Bites))
		v.Bites = append(v.Bites, b)
	}
	l.Entries[0] = v
	twinSave(t, f, l)
	type event struct{ done, total int }
	seen := map[string]event{}
	f.env.InspectionProgress = func(stage string, done, total int) {
		if done < 0 || done > total || stage != "twinsProof" && stage != "twinsClear" {
			t.Fatalf("progress %s %d/%d", stage, done, total)
		}
		seen[stage] = event{done, total}
	}
	p, err := PlanTwins(context.Background(), f.env, 5*time.Second)
	if err != nil || !p.Limited || len(p.Choices) != 1 || seen["twinsProof"] != (event{2, 2}) {
		t.Fatal(p, err, seen)
	}
	out := twinApply(t, f, p)
	if out.Groups != 1 || seen["twinsProof"] != (event{1, 1}) || seen["twinsClear"] != (event{1, 1}) {
		t.Fatal(out, seen)
	}
}

// Repeated downloads can re-use the exact same original filename over
// several days. Keep those ambiguous groups and preserve unrelated choices.
func TestTwinsReusedOriginal(t *testing.T) {
	f, l, _ := twinFixture(t, 1, 1)
	v := l.Entries[0]
	first := v.Bites[0]
	contents, err := os.ReadFile(first.Stored)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(first.Orig, contents, 0644); err != nil {
		t.Fatal(err)
	}
	m := measure(first.Orig, time.Time{}, nil)
	c := Candidate{Kind: KindDuplicate, ID: "again", Tier: TierMeal, Exact: true, ContentHash: v.ContentHash, KeepPath: v.KeepPath, KeepPrint: v.KeepPrint, Paths: []string{first.Orig}, Prints: []Fingerprint{m.Print}, Bytes: m.Bytes}
	unlock, err := f.env.lock()
	if err != nil {
		t.Fatal(err)
	}
	saved, skips, err := eatOne(f.env, l, c, time.Now(), "second", nil)
	unlock()
	if err != nil || len(skips) != 0 || saved == nil {
		t.Fatal(err, skips)
	}
	p, err := PlanTwins(context.Background(), f.env, 6*time.Second)
	if err != nil || len(p.Choices) != 1 || len(p.Held) != 1 || p.Held[0].Reason != "reused" || p.Held[0].Count != 2 {
		t.Fatalf("ambiguous duplicate path: %v %#v", err, p)
	}
	if !exists(first.Stored) || !exists(saved.Bites[0].Stored) || !exists(v.KeepPath) {
		t.Fatal("changed files during review")
	}
}
