package forage

import (
	"bytes"
	"crypto/sha512"
	"encoding/base64"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

func updatePair(t *testing.T, root, version string) {
	pkg := appZIP(t, bundleFixture("org.test.editor", version, "404"), "")
	digest := sha512.Sum512(pkg)
	webWrite(t, root+"/pending/payload.zip", pkg)
	webWrite(t, root+"/update.zip", pkg)
	webWrite(t, root+"/pending/update-info.json", []byte(fmt.Sprintf("{\"fileName\":\"payload.zip\",\"sha512\":%q}", base64.StdEncoding.EncodeToString(digest[:]))))
}
func updateFixture(t *testing.T, live string) (*fixture, Entry, string) {
	f := idleFixture(t)
	root := f.p("Library/Caches/editor-updater")
	verdictApp(t, f, "3.9")
	updatePair(t, root, "3.7")
	entry := holdFixture(t, f, root, KindCache)
	if live != "" {
		updatePair(t, root, live)
	}
	return f, entry, root
}
func startUpdate(t *testing.T, e *Env) *UpdateObservation {
	t.Helper()
	r, err := ObserveUpdates(e, 5*time.Second, false)
	if err != nil || r == nil || len(r.Groups) != 1 {
		t.Fatal(err, r)
	}
	return r
}
func afterUpdate(t *testing.T, f *fixture, d time.Duration) UpdateGroup {
	t.Helper()
	archiveAdvance(f, d)
	if err := MaintainUpdateObservation(f.env, 5*time.Second); err != nil {
		t.Fatal(err)
	}
	v, blocked := f.env.UpdateObservationStatus()
	if blocked || v == nil || len(v.Groups) != 1 {
		t.Fatal(v, blocked)
	}
	return v.Groups[0]
}
func TestUpdateOnlyContinuity(t *testing.T) {
	for _, mode := range []string{"3.9", "3.10", ""} {
		t.Run("successor"+mode, func(t *testing.T) {
			f, v, _ := updateFixture(t, mode)
			e := f.env
			before, _ := os.ReadFile(e.ledgerPath())
			if err := MaintainUpdateObservation(e, time.Second); err != nil || exists(e.updateObservationPath()) {
				t.Fatal("implicit start", err)
			}
			if prev, err := PreviewUpdates(e, 5*time.Second); err != nil || len(prev.Groups) != 1 || exists(e.updateObservationPath()) {
				t.Fatal("preview", prev, err)
			}
			r := startUpdate(t, e)
			if r.Groups[0].Bytes != v.Bytes || r.Groups[0].Checks != 1 || r.Until.Sub(r.Started) != 30*archiveDay || r.Finished {
				t.Fatal(r)
			}
			raw, _ := os.ReadFile(e.updateObservationPath())
			if bytes.Contains(raw, []byte(f.home)) || bytes.Contains(raw, []byte(v.ID)) {
				t.Fatal("local path leaked")
			}
			if next := startUpdate(t, e); next.Groups[0].Checks != 1 || !next.Until.Equal(r.Until) {
				t.Fatal("duplicate", next)
			}
			if g := afterUpdate(t, f, 12*time.Hour); g.Checks != 1 {
				t.Fatal(g)
			}
			for i := 0; i < 6; i++ {
				g := afterUpdate(t, f, 2*archiveDay)
				if g.Kind == "lower_need" {
					t.Fatal(g)
				}
			}
			g := afterUpdate(t, f, 2*archiveDay)
			if g.Days != 14 || g.Checks != 8 || g.Kind != map[string]string{"3.9": "lower_need", "3.10": "pending", "": "fallback"}[mode] {
				t.Fatal(g)
			}
			for i := 0; i < 5; i++ {
				afterUpdate(t, f, 3*archiveDay)
			}
			state, _ := os.ReadFile(e.updateObservationPath())
			afterUpdate(t, f, archiveDay)
			if current, _ := e.UpdateObservationStatus(); current == nil || !current.Finished || !current.Until.Equal(r.Until) {
				t.Fatal(current)
			}
			final, _ := os.ReadFile(e.updateObservationPath())
			ledger, _ := os.ReadFile(e.ledgerPath())
			if !bytes.Equal(final, state) || !bytes.Equal(before, ledger) || !exists(v.Bites[0].Stored) || exists(e.webObservationPath()) {
				t.Fatal("unexpected mutation")
			}
			if _, err := ObserveUpdates(e, time.Second, true); err != nil {
				t.Fatal(err)
			}
			if s, b := e.UpdateObservationStatus(); s != nil || b {
				t.Fatal(s, b)
			}
		})
	}
}
func TestUpdateOnlyReset(t *testing.T) {
	for _, mode := range []string{"gap", "oldbytes", "rollback", "replace", "busy", "protected", "badtime", "malformed", "wrongbuild", "brokenpair", "other"} {
		t.Run(mode, func(t *testing.T) {
			f, v, path := updateFixture(t, "3.9")
			e := f.env
			init := startUpdate(t, e)
			afterUpdate(t, f, archiveDay)
			d := archiveDay
			switch mode {
			case "gap":
				d = 5 * archiveDay
			case "oldbytes":
				webWrite(t, v.Bites[0].Stored+"/other", []byte("changed"))
			case "rollback":
				verdictApp(t, f, "3.6")
			case "replace":
				updatePair(t, path, "3.9")
			case "busy":
				e.Sys = &activitySys{busy: true, known: true}
			case "protected":
				e.Config.Protect = []string{v.Bites[0].Stored}
			case "wrongbuild":
				webWrite(t, f.p("Applications/Editor.app/Contents/Info.plist"), bundleFixture("org.test.editor", "3.9", "999"))
			case "brokenpair":
				webWrite(t, path+"/update.zip", []byte("damaged"))
			case "badtime", "malformed":
				if mode == "badtime" {
					archiveAdvance(f, -2*archiveDay)
				} else {
					webWrite(t, e.updateObservationPath(), []byte("{}"))
				}
				if _, bad := e.UpdateObservationStatus(); !bad {
					t.Fatal("unverified status")
				}
				if _, err := ObserveUpdates(e, time.Second, false); err == nil {
					t.Fatal("invalid record reused")
				}
				return
			case "other":
				incoming := f.p("Library/Caches/second-updater")
				updatePair(t, incoming, "3.7")
				stageForReview(t, f, incoming)
			}
			g := afterUpdate(t, f, d)
			if mode == "replace" || mode == "gap" {
				if g.Checks != 1 || g.Days != 0 {
					t.Fatal(g)
				}
			} else if mode != "other" && (g.Kind != "protected" || g.Checks != 0) {
				t.Fatal(g)
			}
			if s, _ := e.UpdateObservationStatus(); s == nil || !s.Until.Equal(init.Until) || !exists(v.Bites[0].Stored) {
				t.Fatal(s)
			}
		})
	}
}
func TestUpdateOnlyNoAutomaticJoin(t *testing.T) {
	for _, ver := range []string{"3.9", "3.10"} {
		f := idleFixture(t)
		verdictApp(t, f, "3.9")
		path := f.p("Library/Caches/editor-updater")
		updatePair(t, path, ver)
		holdFixture(t, f, path, KindCache)
		if _, err := ObserveUpdates(f.env, 3*time.Second, false); err == nil || exists(f.env.updateObservationPath()) {
			t.Fatal("unverified update enrolled")
		}
	}
}
func TestUpdateOnlyMigration(t *testing.T) {
	f := idleFixture(t)
	root := f.p("Library/Caches/org.test.editor.BundleMigration")
	verdictApp(t, f, "3.9")
	verdictMigration(t, root, "3.7")
	holdFixture(t, f, root, KindCache)
	verdictMigration(t, root, "3.10")
	r := startUpdate(t, f.env)
	if r.Groups[0].Kind != "pending" {
		t.Fatal(r)
	}
	if err := os.Rename(root, root+".away"); err != nil {
		t.Fatal(err)
	}
	verdictApp(t, f, "3.10")
	if g := afterUpdate(t, f, archiveDay); g.Checks != 1 || g.Kind != "watch" || !strings.Contains(g.Note, "3.10") {
		t.Fatal(g)
	}
}
