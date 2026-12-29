package forage

import (
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Regressions from build 34. No automatic job may move these originals.
func auditBuild34(t *testing.T) {
	prev := lim
	t.Cleanup(func() { lim = prev })
	lim.idleSort = 128 * mb
	lim.snack = 50 * mb
	lim.appCache = 200 * mb
	lim.logs = 20 * mb
	lim.tool = 300 * mb
	lim.media = 300 * mb
	lim.mediaChild = 100 * mb
	lim.deps = 20 * mb
	lim.dir = mb
	lim.installer = mb
}

func TestRisk34Proof(t *testing.T) {
	auditBuild34(t)
	for _, mode := range []string{"disabled", "protected", "enabled", "missing-master-after-stage", "revoked"} {
		t.Run(mode, func(t *testing.T) {
			f := sortFixture(t)
			if mode == "disabled" {
				f.env.Config = defaultConfig()
			}
			const dir = "Movies/demo/"
			const rel = dir + "work/proof.rgba"
			if mode == "protected" {
				f.env.Config.Protect = []string{rel}
			}
			p := f.file(rel, 1280*720*4*38)
			script := "from pathlib import Path\nsource = Path('materials/master.rgba')\nframes = source.read_bytes()\nPath('work/proof.rgba').write_bytes(frames)\nout='delivery.mp4'\n"
			if mode == "missing-master-after-stage" {
				f.file(dir+"materials/master.rgba", 1280*720*4*38)
			}
			if err := os.WriteFile(f.p(dir+"render.py"), []byte(script), 0600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(f.p(dir+"delivery.mp4"), exampleMovie("vide"), 0600); err != nil {
				t.Fatal(err)
			}
			pre := sortPass(t, f, 0)
			stage := sortPass(t, f, 25)
			if mode == "disabled" {
				if pre != nil || stage != nil || !exists(p) {
					t.Fatal("disabled path moved")
				}
				t.Log("default permissions: original retained")
				return
			}
			if mode == "protected" {
				if stage.Staged > 0 || !exists(p) {
					t.Fatal("protected path moved")
				}
				t.Log("protected: original retained")
				return
			}
			if pre.Watching != 0 || stage.Staged != 0 || !exists(p) {
				t.Fatal("source moved", pre, stage)
			}
			if mode == "revoked" {
				f.env.Config.AutoSort = false
				f.env.Config.AutoSortConsent = ""
			}
			if mode == "missing-master-after-stage" {
				if err := os.Rename(f.p(dir+"materials/master.rgba"), f.p("master-elsewhere.rgba")); err != nil {
					t.Fatal(err)
				}
			}
			after := sortPass(t, f, 31*24)
			if after != nil && (after.Cleared > 0 || after.Staged > 0) || !exists(p) {
				t.Fatal("source changed")
			}
		})
	}
}
func TestRisk34PausedArchive(t *testing.T) {
	auditBuild34(t)
	for _, mode := range []string{"disabled", "authorized", "revoke"} {
		t.Run(mode, func(t *testing.T) {
			f, v := archiveGradle(t)
			if mode != "disabled" {
				grantArchives(f.env)
			}
			p := filepath.Join(v.Bites[0].Stored, archiveJar)
			archiveAfter(f, 0)
			archiveAfter(f, 3)
			initial := GetStatus(f.env)
			if mode == "revoke" {
				f.env.Config.AutoArchives = false
				f.env.Config.AutoArchivesConsent = ""
			}
			r := archiveAfter(f, 4)
			count := 0
			if r != nil {
				count = r.Count
			}
			final := GetStatus(f.env)
			if count != 0 || !exists(p) || final.Stomach.Paused != 1 {
				t.Fatal("blanket opt-in touched paused group")
			}
			t.Logf("paused_before=%d paused_after=%d parts_removed=%d stored_jar_present=%t sibling_present=%t live_copy_present=%t", initial.Stomach.Paused, final.Stomach.Paused, count, exists(p), exists(filepath.Join(v.Bites[0].Stored, "retained.bin")), exists(f.p(gradleHome+"/"+archiveJar)))
			if mode != "authorized" && !exists(p) {
				t.Fatal("deleted without grant")
			}
		})
	}
}
func TestRisk34Chrome(t *testing.T) {
	auditBuild34(t)
	f := idleFixture(t)
	grantRenewable(f.env)
	const prefix = chromeDir + "/Cache_Data/"
	for _, name := range []string{"index", "0123456789abcdef_0", "abcdef0123456789_1"} {
		b := make([]byte, 64)
		binary.LittleEndian.PutUint64(b, 0xfcfb6d1ba7725c30)
		binary.LittleEndian.PutUint32(b[8:], 5)
		binary.LittleEndian.PutUint32(b[12:], 8)
		copy(b[24:], "abcdefgh")
		size := 27 << 20
		if name == "index" {
			size = 8192
		}
		compilerFixtureFile(f, prefix+name, string(b), size)
	}
	f.file(prefix+"index-dir/the-real-index", 4096)
	first := renewAfter(t, f, 72)
	last := renewAfter(t, f, 25)
	if last.Count != 0 || !exists(f.p(chromeFile)) {
		t.Fatal("cross policy deletion")
	}
	t.Logf("auto_web=%t auto_renewable=%t watching=%d later_cleared=%d cache_present=%t", f.env.Config.AutoWeb, f.env.Config.AutoRenewable, first.Watching, last.Count, exists(f.p(chromeFile)))
}

func TestRisk34Pressure(t *testing.T) {
	auditBuild34(t)
	for _, mode := range []string{"off", "on", "mixed", "protected"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			if mode != "off" {
				grantRelief(f.env)
			}
			const kernel = ".cache/cycles/kernels/Apple_Test/only.metallib"
			p := f.file(kernel, 51<<20)
			personal := f.file("Desktop/important.rgba", 42<<10)
			if mode == "mixed" {
				f.file(".cache/cycles/kernels/Apple_Test/production.txt", 2048)
			}
			if mode == "protected" {
				f.env.Config.Protect = []string{kernel}
			}
			r, err := relieve(f.env, 6*time.Second, func() bool { return true })
			if err != nil {
				t.Fatal(err)
			}
			t.Logf("text_only_metallib_exists=%t cleared=%d normal_desktop_file=%t", exists(p), r.DeletedCount, exists(personal))
			if !exists(personal) || !exists(p) {
				t.Fatal("lost guard")
			}
		})
	}
}

func TestRisk34Feed(t *testing.T) {
	f := idleFixture(t)
	p := f.file("Desktop/notes.txt", 2222)
	old, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	a, err := Feed(f.env, []string{p})
	if err != nil || len(a.Eaten) != 1 {
		t.Fatal("feed")
	}
	moved := !exists(p) && exists(a.Eaten[0].Bites[0].Stored)
	archiveAdvance(f, 120*24*time.Hour)
	r, err := Digest(f.env, nil)
	if err != nil || len(r.Digested) != 0 {
		t.Fatal("digest")
	}
	_, _, err = Spit(f.env, a.Eaten[0].ID)
	b, readErr := os.ReadFile(p)
	if err != nil || readErr != nil || !strings.EqualFold(string(old), string(b)) || string(old) != string(b) {
		t.Fatal("restore")
	}
	t.Logf("moved=%t expired_120d=%d restored_byte_identical=true", moved, len(r.Digested))
}

// Same non-standard note in an otherwise compiler-shaped tree, different policies.
func TestRisk34DifferentRules(t *testing.T) {
	auditBuild34(t)
	for _, mode := range []string{"renewable", "daily", "pressure", "daily-protected", "daily-revoke"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			dir := "Library/Caches/go-build"
			goCompilerFixture(f, dir, 51<<20)
			path := f.p(dir + "/README")
			note := []byte("Notes for the next release, edited by hand. Only copy.\n")
			if err := os.WriteFile(path, note, 0600); err != nil {
				t.Fatal(err)
			}
			if mode == "daily-protected" {
				f.env.Config.Protect = []string{path}
			}
			defer func() {
				if !exists(path) {
					t.Error("handwritten README moved")
				}
			}()
			switch mode {
			case "renewable":
				grantRenewable(f.env)
				a, b := renewAfter(t, f, 72), renewAfter(t, f, 25)
				t.Logf("watch=%d count=%d original=%t", a.Watching, b.Count, exists(path))
			case "pressure":
				grantRelief(f.env)
				r, err := relieve(f.env, 7*time.Second, func() bool { return true })
				if err != nil {
					t.Fatal(err)
				}
				t.Logf("cleared=%d original=%t", r.DeletedCount, exists(path))
			default:
				grantSnacks(f.env)
				f.scan()
				r, err := Eat(f.env, nil, true)
				if err != nil {
					t.Fatal(err)
				}
				if mode == "daily-revoke" {
					f.env.Config.AutoSnacks = false
				}
				archiveAdvance(f, 25*time.Hour)
				d, err := Digest(f.env, nil)
				if err != nil {
					t.Fatal(err)
				}
				held := false
				if len(r.Eaten) > 0 {
					held = exists(filepath.Join(r.Eaten[0].Bites[0].Stored, "README"))
				}
				t.Logf("staged=%d cleared=%d original=%t stored=%t", len(r.Eaten), len(d.Digested), exists(path), held)
				if mode == "daily-protected" && !exists(path) || mode == "daily-revoke" && len(d.Digested) > 0 {
					t.Fatal("lost guard")
				}
			}
		})
	}
}

func TestArchiveApprovalOptOut(t *testing.T) {
	f, v := archiveGradle(t)
	approveFixtureArchives(f.env)
	if s := GetStatus(f.env).Stomach; s.Paused != 0 || s.ArchiveApproved != 1 {
		t.Fatal(s)
	}
	archiveAfter(f, 0)
	archiveAfter(f, 3)
	archiveAfter(f, 3)
	rows, err := InStomach(f.env)
	if err != nil || len(rows) != 1 || rows[0].ArchiveEarliest == nil || !rows[0].ArchiveActive {
		t.Fatal(rows, err)
	}
	f.env.Config.KeepEntries = []string{v.ID}
	if s := GetStatus(f.env).Stomach; s.Paused != 1 || s.ArchiveApproved != 0 {
		t.Fatal(s)
	}
	if r := archiveAfter(f, 2); r == nil || r.Count != 0 || !exists(filepath.Join(v.Bites[0].Stored, archiveJar)) {
		t.Fatal("kept archive touched", r)
	}
	if r, err := Digest(f.env, []string{v.ID}); err != nil || len(r.Digested) != 0 {
		t.Fatal(r, err)
	}
}
func TestSnackKeepAndLateArrival(t *testing.T) {
	for _, test := range []string{"keep", "late"} {
		t.Run(test, func(t *testing.T) {
			f := idleFixture(t)
			grantSnacks(f.env)
			v := stageTestSnack(t, f)
			root := v.Bites[0].Stored
			f.env.Now = func() time.Time { return v.DigestAt.Add(time.Minute) }
			if test == "keep" {
				f.env.Config.KeepEntries = []string{v.ID}
			} else {
				count := 0
				f.env.Sys = consentProbe{f.sys, func(path string) {
					if path == root {
						count++
						if count == 2 {
							if err := os.WriteFile(filepath.Join(root, "new.txt"), []byte("late"), 0600); err != nil {
								t.Fatal(err)
							}
						}
					}
				}}
			}
			r, err := Digest(f.env, nil)
			if err != nil || len(r.Digested) != 0 || !exists(root) {
				t.Fatal(r, err)
			}
			if test == "late" && (!exists(filepath.Join(root, "new.txt")) || !exists(filepath.Join(root, "README"))) {
				t.Fatal("new file lost")
			}
			if test == "keep" {
				if _, skips, err := Spit(f.env, v.ID); err != nil || len(skips) != 0 || !exists(f.p(consentCache+"/README")) {
					t.Fatal(skips, err)
				}
			}
		})
	}
}
func TestMissingLedgerCannotLookEmpty(t *testing.T) {
	f := idleFixture(t)
	f.file(".dustkeeper-pet/stomach/ab/000-only.txt", 1200)
	if _, err := InStomach(f.env); err == nil || !GetStatus(f.env).Stomach.Unavailable {
		t.Fatal("missing ledger")
	}
	for _, raw := range []string{"null", "{}", "{", "{\"entries\":null}"} {
		if err := os.WriteFile(f.env.ledgerPath(), []byte(raw), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := InStomach(f.env); err == nil {
			t.Fatal(raw)
		}
	}
}

func TestProtectBeforeFirstInspection(t *testing.T) {
	f := idleFixture(t)
	f.python39(renewalSample)
	path := f.p(renewalSample)
	parent := filepath.Dir(path)
	alias := f.p("alias")
	if err := os.Symlink(parent, alias); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{alias, f.env.Home, f.env.DataDir, "/tmp", parent + "/../test", ""} {
		if ProtectPath(f.env, p) == nil {
			t.Fatal("unexpected protection", p)
		}
	}
	if err := ProtectPath(f.env, parent); err != nil {
		t.Fatal(err)
	}
	grantRelief(f.env)
	if r, err := relieve(f.env, 5*time.Second, func() bool { return true }); err != nil || r.DeletedCount != 0 || !exists(path) {
		t.Fatal(err, r)
	}
	if err := Unprotect(f.env, parent); err != nil {
		t.Fatal(err)
	}
	if !exists(path) {
		t.Fatal("unprotect touched file")
	}
}

func TestRecoveryPolicyWinsOverPressure(t *testing.T) {
	f := idleFixture(t)
	grantRelief(f.env)
	grantRenewable(f.env)
	grantSnacks(f.env)
	validGoFixture(t, f, consentCache, false)
	if r, err := relieve(f.env, 6*time.Second, func() bool { return true }); err != nil || r.DeletedCount != 0 || !exists(f.p(consentCache)) {
		t.Fatal(err, r)
	}
	if r := renewAfter(t, f, 96); r == nil || r.Watching != 0 || !exists(f.p(consentCache)) {
		t.Fatal(r)
	}
	f.scan()
	r, err := Eat(f.env, nil, true)
	if err != nil || len(r.Eaten) != 1 || r.Eaten[0].DigestPaused || r.Eaten[0].DigestAt.Sub(r.Eaten[0].EatenAt) < 24*time.Hour {
		t.Fatal(err, r)
	}
}
