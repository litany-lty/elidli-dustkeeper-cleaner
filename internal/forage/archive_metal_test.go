package forage

import (
	"bytes"
	"context"
	"encoding/binary"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

// The old and regenerated lists share exactly one keyed extent per family.
// Slot names, offsets, unrelated records and bytes outside that extent differ.
func archiveMetalFixture(t *testing.T) (*fixture, Entry) {
	t.Helper()
	f := newFixture(t)
	const stored = ".dustkeeper-pet/stomach/unit/000-com.apple.metal"
	const live = "C/org.blenderfoundation.blender/com.apple.metal"
	f.env.blenderCacheOverride = filepath.Dir(f.p(live))
	le := binary.LittleEndian
	for i, root := range []string{stored, live} {
		slot := []string{"77_8", "99"}[i]
		for j, kind := range []string{"functions", "libraries"} {
			base := root + "/" + slot + "/" + kind
			index := make([]byte, 44+3*56)
			le.PutUint32(index, 0x18273645)
			index[4] = byte(10 + j)
			le.PutUint64(index[36:], 2)
			off := 256 + i*256
			le.PutUint64(index[44:], 128)
			le.PutUint64(index[52:], uint64(off))
			index[60] = byte(30 + j)
			le.PutUint64(index[100:], 128)
			le.PutUint64(index[108:], 0)
			index[116] = byte(40 + i)
			// Inactive trailing slot is deliberately invalid.
			le.PutUint64(index[156:], ^uint64(0))
			data := bytes.Repeat([]byte{byte(1 + i)}, 4096)
			copy(data[off:], bytes.Repeat([]byte{byte(70 + j)}, 128))
			f.file(base+".data", len(data))
			archiveMetalWrite(t, f.p(base+".data"), data)
			archiveMetalWrite(t, f.p(base+".list"), index)
		}
		f.file(root+"/archiveUsage.db/data.mdb", 4096)
		f.file(root+"/archiveUsage.db/lock.mdb", 4096)
	}
	f.age(stored, 2)
	m := measure(f.p(stored), time.Now().Add(2*time.Second), nil)
	if !archiveSafe(m) {
		t.Fatal(m)
	}
	m.Print.Path = f.p(live)
	b := Bite{Orig: f.p(live), Stored: f.p(stored), Bytes: m.Bytes, Print: m.Print}
	return f, Entry{ID: "unit", Tier: TierMeal, Kind: "fed", State: StateInStomach, DigestPaused: true, EatenAt: time.Now().Add(-time.Hour), Bytes: b.Bytes, Bites: []Bite{b}}
}

func archiveMetalWrite(t *testing.T, path string, b []byte) {
	t.Helper()
	if err := os.WriteFile(path, b, 0600); err != nil {
		t.Fatal(err)
	}
}

func archiveMetalRead(t *testing.T, path string) []byte {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func archiveMetalProof(f *fixture, v Entry) *archiveProof {
	return f.env.proveArchive(v, f.env.reviewOpen(context.Background()), time.Now().Add(3*time.Second))
}

func TestArchiveMetalStagedEntry(t *testing.T) {
	f, v := archiveMetalFixture(t)
	b := v.Bites[0]
	v.DigestPaused = false // Legacy manual staging predates the pause flag.
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{v}}); err != nil {
		t.Fatal(err)
	}
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	v = l.Entries[0]
	if !v.DigestPaused || f.env.archiveKind(v) != "metal" {
		t.Fatal("manual staging was not recognized")
	}
	deadline := time.Now().Add(3 * time.Second)
	old, live := measure(b.Stored, deadline, nil), measure(b.Orig, deadline, nil)
	p := archiveMetalProof(f, v)
	want := []string{"77_8/functions.data", "77_8/functions.list", "77_8/libraries.data", "77_8/libraries.list"}
	if p == nil || p.kind != "metal" || p.records != 4 || !slices.Equal(p.names, want) || p.advice().Days != 14 {
		t.Fatalf("unexpected proof: %+v", p)
	}
	var retained int64
	for _, name := range []string{"data.mdb", "lock.mdb"} {
		fi, err := os.Stat(filepath.Join(b.Stored, metalIndex, name))
		if err != nil {
			t.Fatal(err)
		}
		retained += diskBytes(fi)
	}
	if retained == 0 || p.bytes+retained != v.Bytes || !old.Print.matches(measure(b.Stored, deadline, nil).Print) || !live.Print.matches(measure(b.Orig, deadline, nil).Print) {
		t.Fatal("wrong subset size or read-only proof changed files")
	}
	for _, mode := range []string{"no-fingerprint", "different-root", "no-tree", "pending", "unpaused", "other-tier", "wrong-size", "other-note", "protected"} {
		t.Run(mode, func(t *testing.T) {
			x := v
			x.Bites = []Bite{b}
			e := *f.env
			switch mode {
			case "no-fingerprint":
				x.Bites[0].Print = Fingerprint{}
				x.Note = legacyCacheNote
			case "different-root":
				x.Bites[0].Print.Inode++
			case "no-tree":
				x.Bites[0].Print.Tree = ""
			case "pending":
				x.Pending = "archive"
			case "unpaused":
				x.DigestPaused = false
			case "other-tier":
				x.Tier = TierSnack
			case "wrong-size":
				x.Bytes++
				x.Bites[0].Bytes++
			case "other-note":
				x.Note = "keep"
			case "protected":
				e.userAvoid = []string{pathKey(filepath.Join(b.Stored, "77_8/functions.data"))}
			}
			if e.proveArchive(x, e.reviewOpen(context.Background()), time.Now().Add(time.Second)) != nil {
				t.Fatal("unsafe entry accepted")
			}
		})
	}
}

func TestArchiveMetalNoCommonRecord(t *testing.T) {
	for _, mode := range []string{"libraries-only", "functions-only", "neither", "other-key", "other-marker", "shorter", "zeroes", "inactive-only"} {
		t.Run(mode, func(t *testing.T) {
			f, v := archiveMetalFixture(t)
			b := v.Bites[0]
			le := binary.LittleEndian
			for _, kind := range []string{"functions", "libraries"} {
				if mode == kind+"-only" {
					continue
				}
				base := filepath.Join(b.Orig, "99", kind)
				data, index := archiveMetalRead(t, base+".data"), archiveMetalRead(t, base+".list")
				switch mode {
				case "other-key":
					index[60]++
				case "other-marker":
					index[4] += 10
				case "shorter":
					le.PutUint64(index[44:], 127)
				case "inactive-only":
					copy(index[156:], index[44:100])
					index[60]++
				case "zeroes":
					clear(data[512:640])
					old := filepath.Join(b.Stored, "77_8", kind+".data")
					saved := archiveMetalRead(t, old)
					clear(saved[256:384])
					archiveMetalWrite(t, old, saved)
					before := v.EatenAt.Add(-time.Hour)
					if err := os.Chtimes(old, before, before); err != nil {
						t.Fatal(err)
					}
				default:
					data[639] ^= 1
				}
				archiveMetalWrite(t, base+".data", data)
				archiveMetalWrite(t, base+".list", index)
			}
			deadline := time.Now().Add(3 * time.Second)
			for _, root := range []string{b.Stored, b.Orig} {
				if _, ok := metalRecords(root, metalInventory(root, b.Print.Device, deadline), deadline); !ok {
					t.Fatal("negative fixture should have a valid index")
				}
			}
			if _, _, ok := f.env.archiveMetal(b, v.EatenAt, deadline); ok || archiveMetalProof(f, v) != nil {
				t.Fatal("missing independent byte proof for both families")
			}
		})
	}
}

func TestArchiveMetalInvalidLayout(t *testing.T) {
	for _, mode := range []string{"magic", "short-index", "short-data", "count", "zero-header", "zero-key", "empty-range", "past-end", "overflow", "overlap", "reserved", "shared-marker", "missing-list", "lookalike", "hardlink", "symlink", "fake-list"} {
		t.Run(mode, func(t *testing.T) {
			f, v := archiveMetalFixture(t)
			b := v.Bites[0]
			base := filepath.Join(b.Orig, "99/functions")
			path := base + ".list"
			index := archiveMetalRead(t, path)
			le := binary.LittleEndian
			var err error
			switch mode {
			case "magic":
				index[0]++
			case "short-index":
				index = index[:len(index)-1]
			case "short-data":
				err = os.Truncate(base+".data", 4095)
			case "count":
				le.PutUint64(index[36:], 4)
			case "zero-header":
				index[4] = 0
			case "zero-key":
				index[116] = 0
			case "empty-range":
				le.PutUint64(index[100:], 0)
			case "past-end":
				le.PutUint64(index[108:], 4096-127)
			case "overflow":
				le.PutUint64(index[108:], ^uint64(0))
			case "overlap":
				le.PutUint64(index[108:], 639)
			case "reserved":
				index[148] = 1
			case "shared-marker":
				index[4] = 11
			case "missing-list":
				err = os.Rename(path, f.p("omitted"))
				index = nil
			case "lookalike":
				archiveMetalWrite(t, base+".data.blend", []byte("scene"))
			case "hardlink":
				err = os.Link(base+".data", f.p("alias"))
			case "symlink":
				if err = os.Rename(base+".data", f.p("alias")); err == nil {
					err = os.Symlink(f.p("alias"), base+".data")
				}
			case "fake-list":
				index = bytes.Repeat([]byte("x"), len(index))
			}
			if err != nil {
				t.Fatal(err)
			}
			if index != nil {
				archiveMetalWrite(t, path, index)
			}
			deadline := time.Now().Add(3 * time.Second)
			if _, _, ok := f.env.archiveMetal(b, v.EatenAt, deadline); ok || archiveMetalProof(f, v) != nil {
				t.Fatal("malformed or unsafe archive accepted")
			}
		})
	}
}

func TestArchiveMetalObservation(t *testing.T) {
	f, v := archiveMetalFixture(t)
	b := v.Bites[0]
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{v}}); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	now := start
	f.env.Now = func() time.Time { return now }
	p := archiveMetalProof(f, v)
	if p == nil {
		t.Fatal("missing initial proof")
	}
	live := measure(b.Orig, time.Now().Add(time.Second), nil)
	for day := 0; day <= 14; day++ {
		now = start.Add(time.Duration(day) * 24 * time.Hour)
		// Observation has no grant. Never invoke the automatic cleanup path.
		r, err := ObserveArchives(f.env, 3*time.Second, false)
		if err != nil || r == nil || r.Watching != 1 || r.ObservedBytes != p.bytes || r.Deleted != 0 || r.Count != 0 {
			t.Fatalf("day %d: %+v, %v", day, r, err)
		}
		h, err := f.env.readArchives()
		if err != nil {
			t.Fatal(err)
		}
		a := h.describe(p, now)
		if a.Mode != "observe" || a.Checks != day+1 || a.Earliest == nil || !a.Earliest.Equal(start.Add(14*24*time.Hour)) {
			t.Fatalf("day %d: %+v", day, a)
		}
		if _, ready := h.visit(p, now); ready {
			t.Fatal("read-only observations became permission")
		}
	}
	if !live.Print.matches(measure(b.Orig, time.Now().Add(time.Second), nil).Print) || !p.snapshot.matches(measure(b.Stored, time.Now().Add(time.Second), nil).Print) {
		t.Fatal("observation changed the caches")
	}
	// Simulate eligibility in memory only. Observation days must not carry over.
	separate := freshArchives("isolated-test")
	for day := 0; day <= 14; day++ {
		c, ready := separate.visit(p, now.Add(time.Duration(day)*24*time.Hour))
		if ready != (day == 14) || c.Checks != day+1 {
			t.Fatalf("day %d: %+v, ready=%v", day, c, ready)
		}
		separate.Seen[p.stamp] = c
	}
}

func TestArchiveMetalTimes(t *testing.T) {
	f, v := archiveMetalFixture(t)
	b := v.Bites[0]
	path := filepath.Join(b.Stored, "77_8/functions.data")
	before := archiveMetalProof(f, v)
	if before == nil {
		t.Fatal("no initial proof")
	}
	old, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(5 * time.Millisecond)
	if err := os.Chtimes(path, old.ModTime(), old.ModTime()); err != nil {
		t.Fatal(err)
	}
	after := archiveMetalProof(f, v)
	if after == nil || before.stamp == after.stamp || !after.latest.After(before.latest) {
		t.Fatal("ctime alone must restart observation")
	}
	h := freshArchives("")
	h.Seen[before.stamp] = archiveClock{Checks: 4, Counted: before.latest, First: before.latest.Add(-72 * time.Hour)}
	if c, ok := h.visit(after, f.env.Now()); ok || c.Checks != 1 {
		t.Fatal("old evidence was reused")
	}
	late := v.EatenAt.Add(time.Minute)
	if err := os.Chtimes(path, late, late); err != nil {
		t.Fatal(err)
	}
	if _, _, ok := f.env.archiveMetal(b, v.EatenAt, time.Now().Add(time.Second)); ok || archiveMetalProof(f, v) != nil {
		t.Fatal("post-staging mtime accepted")
	}
}

// A new, unrelated data file cannot vouch for matching bytes in a different
// file. Each family needs its own freshly regenerated matching record.
func TestArchiveMetalFreshMatch(t *testing.T) {
	for _, mode := range []string{"both-stale", "libraries-stale", "functions-future", "unrelated-fresh-pair"} {
		t.Run(mode, func(t *testing.T) {
			f, v := archiveMetalFixture(t)
			b := v.Bites[0]
			for _, kind := range []string{"functions", "libraries"} {
				if mode == "libraries-stale" && kind == "functions" || (mode == "functions-future" || mode == "unrelated-fresh-pair") && kind == "libraries" {
					continue
				}
				base := filepath.Join(b.Orig, "99", kind)
				at := v.EatenAt.Add(-time.Hour)
				if mode == "functions-future" {
					at = time.Now().Add(time.Hour)
				}
				if err := os.Chtimes(base+".data", at, at); err != nil {
					t.Fatal(err)
				}
				if mode == "unrelated-fresh-pair" {
					index := archiveMetalRead(t, base+".list")
					index[60] += 20
					index[116] += 20
					archiveMetalWrite(t, base+"1.list", index)
					archiveMetalWrite(t, base+"1.data", bytes.Repeat([]byte("u"), 4096))
				}
			}
			if p := archiveMetalProof(f, v); p != nil {
				t.Fatalf("a stale or future match authorized %v", p.names)
			}
		})
	}
}

func TestArchiveMetalNoActivePair(t *testing.T) {
	f, v := archiveMetalFixture(t)
	b := &v.Bites[0]
	base := filepath.Join(b.Stored, "77_8/functions")
	index := archiveMetalRead(t, base+".list")
	binary.LittleEndian.PutUint64(index[36:], 0)
	archiveMetalWrite(t, base+"1.list", index)
	archiveMetalWrite(t, base+"1.data", bytes.Repeat([]byte("personal"), 512))
	// Recreate the original staging snapshot with this extra pair already
	// present so it cannot be rejected just for a size or mtime mismatch.
	f.age(".dustkeeper-pet/stomach/unit/000-com.apple.metal", 2)
	m := measure(b.Stored, time.Now().Add(time.Second), nil)
	if !archiveSafe(m) {
		t.Fatal(m)
	}
	b.Print = m.Print
	b.Print.Path = b.Orig
	v.Bytes = m.Bytes
	b.Bytes = m.Bytes
	if p := archiveMetalProof(f, v); p != nil {
		t.Fatalf("pair with no active records accepted: %v", p.names)
	}
}

func TestArchiveMetalScopedExpiry(t *testing.T) {
	f, v := archiveMetalFixture(t)
	b := v.Bites[0]
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{v}}); err != nil {
		t.Fatal(err)
	}
	approveFixtureArchives(f.env)
	p := archiveAfter(f, 0)
	if p == nil || p.Watching != 1 || p.Deleted != 0 || p.ProtectedBytes != 0 {
		t.Fatal(p)
	}
	live := measure(b.Orig, time.Now().Add(time.Second), nil)
	for _, days := range []int{4, 4, 4, 1} {
		if r := archiveAfter(f, days); r.Count != 0 || r.Watching != 1 {
			t.Fatal(r)
		}
	}
	r := archiveAfter(f, 1)
	if r.Count != 1 || r.Deleted != p.ObservedBytes || r.Watching != 0 {
		t.Fatal("expiry", r)
	}
	if !live.Print.matches(measure(b.Orig, time.Now().Add(time.Second), nil).Print) {
		t.Fatal("modified active cache")
	}
	for _, name := range []string{"lock.mdb", "data.mdb"} {
		if !exists(filepath.Join(b.Stored, metalIndex, name)) {
			t.Fatal(name)
		}
	}
	for _, kind := range []string{"functions", "libraries"} {
		for _, ext := range []string{".data", ".list"} {
			if exists(filepath.Join(b.Stored, "77_8", kind+ext)) {
				t.Fatal(kind + ext)
			}
		}
	}
}

func TestArchiveMetalSeparateUnprovenPair(t *testing.T) {
	// A legitimate regenerated pair in a family does not prove that
	// unrelated contents in an adjacent pair can be reproduced.
	f, v := archiveMetalFixture(t)
	b := &v.Bites[0]
	base := filepath.Join(b.Stored, "77_8/functions")
	idx := archiveMetalRead(t, base+".list")
	idx[60], idx[116] = 92, 93
	archiveMetalWrite(t, base+"1.list", idx)
	archiveMetalWrite(t, base+"1.data", bytes.Repeat([]byte("personal"), 512))
	f.age(".dustkeeper-pet/stomach/unit/000-com.apple.metal", 2)
	m := measure(b.Stored, time.Now().Add(time.Second), nil)
	b.Print = m.Print
	b.Print.Path = b.Orig
	v.Bytes = m.Bytes
	b.Bytes = m.Bytes
	p := archiveMetalProof(f, v)
	if p == nil || len(p.names) != 4 || slices.Contains(p.names, "77_8/functions1.data") || slices.Contains(p.names, "77_8/functions1.list") {
		t.Fatalf("unexpected scope %+v", p)
	}
}
