package forage

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// Stage through the regular move code. Simulate a remount by changing only
// the device in the disposable ledger, leaving the real file metadata intact.
func volumeFixture(t *testing.T) (*fixture, *Ledger) {
	t.Helper()
	f := idleFixture(t)
	grantSnacks(f.env)
	const cache = consentCache
	validGoFixture(t, f, cache, false)
	f.age(cache, 3)
	f.scan()
	result, err := Eat(f.env, nil, true)
	if err != nil || len(result.Eaten) != 1 {
		t.Fatal(err, result)
	}
	l, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	e := &l.Entries[0]
	f.env.Now = func() time.Time { return e.DigestAt.Add(time.Minute) }
	e.Bites[0].Print.Device++
	if !f.env.stagedCache(e) {
		t.Fatal("fixture must be eligible for automatic digest")
	}
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	return f, l
}

func TestVolumeReviewOnlyRestoresOnRequest(t *testing.T) {
	f, l := volumeFixture(t)
	e := l.Entries[0]
	b := e.Bites[0]
	before, err := os.ReadFile(f.env.ledgerPath())
	if err != nil {
		t.Fatal(err)
	}
	issues, changed, err := reviewInventory(f.env, l)
	if err != nil || len(issues) != 0 || changed != 1 || l.Entries[0].Bites[0].Print != b.Print {
		t.Fatal(issues, changed, err)
	}
	if issues, err := Audit(f.env); err != nil || len(issues) != 0 {
		t.Fatal(issues, err)
	}
	after, err := os.ReadFile(f.env.ledgerPath())
	if err != nil || !bytes.Equal(before, after) || !exists(b.Stored) || exists(b.Orig) {
		t.Fatal("review changed the ledger or a path", err)
	}
	if err := f.env.checkStored(e.ID, &b); !errors.Is(err, errStoredReplaced) {
		t.Fatal("strict check accepted a different device", err)
	}
	for _, ids := range [][]string{nil, {e.ID}} {
		d, err := Digest(f.env, ids)
		if err != nil || len(d.Digested) != 0 || d.Bytes != 0 || len(d.Errors) != 1 || !exists(b.Stored) {
			t.Fatal("digest accepted a different device", ids, err, d)
		}
	}
	r, err := Restore(f.env, e.ID, "", false)
	if err != nil || len(r.Skipped) != 0 || len(r.RestoredPaths) != 1 ||
		r.RestoredPaths[0] != b.Orig || !exists(b.Orig+"/README") || exists(b.Stored) {
		t.Fatal(r, err)
	}
	saved, err := loadLedger(f.env)
	if err != nil || saved.Entries[0].Bites[0].Print != b.Print || saved.Entries[0].State != StateSpat {
		t.Fatal("restore rewrote the original fingerprint", err, saved)
	}
}

func TestVolumeReviewRefusesChangedChild(t *testing.T) {
	f, l := volumeFixture(t)
	e := l.Entries[0]
	b := e.Bites[0]
	target, err := f.env.restoreTarget(e.ID, &b, false, map[string]bool{})
	if err != nil {
		t.Fatal(err)
	}
	b.PendingTo = target
	child := b.Stored + "/README"
	info, err := os.Stat(child)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(child, bytes.Repeat([]byte{'z'}, int(info.Size())), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(child, info.ModTime(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
	if err := f.env.restoreBite(e.ID, b); err == nil {
		t.Fatal("changed after restore preflight")
	}
	issues, changed, err := reviewInventory(f.env, l)
	if err != nil || len(issues) != 1 || changed != 0 {
		t.Fatal(issues, changed, err)
	}
	r, err := Restore(f.env, e.ID, "", false)
	if err != nil || len(r.Skipped) != 1 || len(r.RestoredPaths) != 0 || !exists(child) || exists(b.Orig) {
		t.Fatal(r, err)
	}
}

func TestVolumeReviewRefusesIncompleteEvidence(t *testing.T) {
	f, l := volumeFixture(t)
	e := l.Entries[0]
	for name, mutate := range map[string]func(*Bite){
		"device": func(b *Bite) { b.Print.Device = 0 },
		"inode":  func(b *Bite) { b.Print.Inode++ },
		"size":   func(b *Bite) { b.Print.Size++ },
		"bytes":  func(b *Bite) { b.Bytes++ },
		"ctime":  func(b *Bite) { b.Print.ChangeNS++ },
		"mtime":  func(b *Bite) { b.Print.ModTime = b.Print.ModTime.Add(time.Nanosecond) },
		"origin": func(b *Bite) { b.Orig = f.p("Desktop/pip") },
		"path":   func(b *Bite) { b.Stored = b.Orig },
		"tree":   func(b *Bite) { b.Print.Tree = "" },
	} {
		t.Run(name, func(t *testing.T) {
			b := e.Bites[0]
			mutate(&b)
			if _, ok := f.env.verifiedDeviceChange(e.ID, b); ok {
				t.Fatal("accepted incomplete or conflicting evidence")
			}
		})
	}
}

func TestVolumeReviewRejectsUnsafeTreesEvenWithMatchingPrint(t *testing.T) {
	for _, name := range []string{"symlink", "hardlink", "settings.json", ".git", ".ssh"} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			const root = ".dustkeeper-pet/stomach/example/000-sample"
			source := f.file(root+"/source", 256)
			switch name {
			case "symlink":
				if err := os.Symlink(source, f.p(root+"/link")); err != nil {
					t.Fatal(err)
				}
			case "hardlink":
				if err := os.Link(source, f.p(root+"/link")); err != nil {
					t.Fatal(err)
				}
			default:
				f.file(filepath.Join(root, name), 256)
			}
			m := measure(f.p(root), time.Time{}, nil)
			b := Bite{Orig: f.p("Desktop/sample"), Stored: f.p(root), Bytes: m.Bytes, Print: m.Print}
			b.Print.Path = b.Orig
			b.Print.Device++
			if _, ok := f.env.verifiedDeviceChange("example", b); ok {
				t.Fatal("accepted unsafe contents")
			}
		})
	}
}

func TestVolumeReviewDoesNotReplayPendingMoves(t *testing.T) {
	f, l := volumeFixture(t)
	l.Entries[0].Pending = "digest"
	if err := saveLedger(f.env, l); err != nil {
		t.Fatal(err)
	}
	issues, err := Audit(f.env)
	if err != nil || len(issues) != 1 {
		t.Fatal(issues, err)
	}
	saved, err := loadLedger(f.env)
	if err != nil || saved.Entries[0].Pending != "digest" || !exists(l.Entries[0].Bites[0].Stored) {
		t.Fatal("review replayed a pending transaction", saved, err)
	}
}
