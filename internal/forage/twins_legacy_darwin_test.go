package forage

import (
	"context"
	"os"
	"testing"
	"time"
)

// A keeper promised by a previous operation remains a veto after a new scan.
func TestTwinsKeepAcrossScans(t *testing.T) {
	for _, mode := range []string{"legacy", "remount", "normal"} {
		t.Run(mode, func(t *testing.T) {
			f, l, _ := twinFixture(t, 1)
			original := l.Entries[0].KeepPrint
			if mode != "normal" {
				twinOld(l)
			}
			twinSave(t, f, l)
			plan := twinPlan(t, f, 1)
			receipt, err := ApplyTwins(context.Background(), f.env, twinIDs(plan), TwinConsent, 5*time.Second)
			if err != nil || receipt.Groups != 1 {
				t.Fatal(err, receipt)
			}
			check, err := loadLedger(f.env)
			if err != nil {
				t.Fatal(err)
			}
			if mode == "remount" {
				fp := *original
				fp.Device++
				check.Entries[0].KeepPrint = &fp
			}
			var p preferences
			p.rememberRestores(check)
			if !reservedMember(p.keepers, *original) {
				t.Fatal("retained original lost its keeper protection")
			}
		})
	}
}

func TestTwinsOrdinaryDigestRechecksReference(t *testing.T) {
	for _, mode := range []string{"missing", "changed", "protected", "legacy", "valid"} {
		t.Run(mode, func(t *testing.T) {
			f, l, sys := twinFixture(t, 2)
			v := l.Entries[0]
			if mode == "legacy" {
				l.Entries[0].KeepPrint = nil
				twinSave(t, f, l)
			}
			once := false
			sys.open = func(p string) (bool, bool) {
				if p == v.Bites[0].Stored && !once {
					once = true
					switch mode {
					case "missing":
						if err := os.Rename(v.KeepPath, v.KeepPath+".saved"); err != nil {
							t.Fatal(err)
						}
					case "changed":
						if err := os.WriteFile(v.KeepPath, []byte("different"), 0644); err != nil {
							t.Fatal(err)
						}
					case "protected":
						f.env.userAvoid = append(f.env.userAvoid, pathKey(p))
					}
				}
				return false, true
			}
			r, err := Digest(f.env, []string{v.ID})
			if err != nil {
				t.Fatal(err)
			}
			if mode == "valid" {
				if r.Bytes == 0 || len(r.Digested) != 1 || !exists(v.KeepPath) {
					t.Fatal(r)
				}
				return
			}
			if mode != "legacy" && !once {
				t.Fatal("probe missed")
			}
			if r.Bytes != 0 || len(r.Errors) == 0 {
				t.Fatalf("unsafe removal: %d bytes", r.Bytes)
			}
			twinPreserved(t, l)
		})
	}
}

func TestTwinsRecoverAfterLegacyRestore(t *testing.T) {
	for _, mode := range []string{"restored", "replaced"} {
		t.Run(mode, func(t *testing.T) {
			f, l, _ := twinFixture(t, 1)
			twinOld(l)
			v := &l.Entries[0]
			b := &v.Bites[0]
			prior := b.Print
			b.TwinRestoreNS = b.Print.ChangeNS
			v.Pending = "spit"
			v.DigestPaused = true
			b.PendingTo = b.Orig
			twinSave(t, f, l)
			if err := f.env.restoreBite(v.ID, *b); err != nil {
				t.Fatal(err)
			}
			if mode == "replaced" {
				if err := os.Rename(b.Orig, b.Orig+".old"); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(b.Orig, []byte("new"), 0644); err != nil {
					t.Fatal(err)
				}
			}
			check, err := reconcile(f.env)
			if mode == "replaced" {
				if err == nil && check.Entries[0].Bites[0].RestoredTo != "" {
					t.Fatal("credited a replacement")
				}
				if !exists(b.Orig) || !exists(b.Orig+".old") {
					t.Fatal("changed a restored path")
				}
				return
			}
			if err != nil || len(check.Entries) != 1 {
				t.Fatal(err)
			}
			row := check.Entries[0]
			item := row.Bites[0]
			if !prior.matches(item.Print) || row.State != StateSpat || !item.Gone || item.RestoredTo != b.Orig || !exists(b.Orig) {
				t.Fatal("lost a successful restore after interruption")
			}
			p := preferences{}
			p.rememberRestores(check)
			fp, err := fingerprint(b.Orig)
			if err != nil || !reservedMember(p.restored, fp) {
				t.Fatal("restored copy can be offered again")
			}
		})
	}
}
