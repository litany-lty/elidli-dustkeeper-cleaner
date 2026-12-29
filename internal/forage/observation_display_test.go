package forage

import (
	"bytes"
	"os"
	"testing"
	"time"
)

func TestObserveChangesAreScoped(t *testing.T) {
	x := makeWebTest(t)
	e := x.env
	e.fromDisk = true
	startWebObservation(t, x)
	before, err := os.ReadFile(e.webObservationPath())
	if err != nil {
		t.Fatal(err)
	}
	// A different policy may create the config file for the first time.
	if err := writeJSON(e.configPath(), map[string]any{"auto_archives": true}); err != nil {
		t.Fatal(err)
	}
	if r := e.WebObservationStatus(); r == nil || r.Watching != 1 || r.PauseReason != "" {
		t.Fatal("unrelated", r)
	}
	if err := writeJSON(e.configPath(), map[string]any{"auto_archives": false, "web_observation_epoch": "new"}); err != nil {
		t.Fatal(err)
	}
	if r := e.WebObservationStatus(); r == nil || r.Watching != 0 || r.Missing != 1 || r.MissingBytes <= 0 || r.PauseReason != "settings" || !e.webObservationHolds() {
		t.Fatal("stale", r)
	}
	after, _ := os.ReadFile(e.webObservationPath())
	if !bytes.Equal(before, after) {
		t.Fatal("status changed history")
	}
	archiveAdvance(x.fixture, 5*archiveDay)
	if r := e.WebObservationStatus(); r == nil || r.PauseReason != "gap" {
		t.Fatal("gap", r)
	}
}
func TestObserveOldClockCanMigrate(t *testing.T) {
	f, _, _ := updateFixture(t, "3.10")
	e := f.env
	first := startUpdate(t, e)
	h, err := e.readUpdates()
	if err != nil {
		t.Fatal(err)
	}
	h.Scope = e.webObservationScope()
	if err = writeJSON(e.updateObservationPath(), h); err != nil {
		t.Fatal(err)
	}
	if r, b := e.UpdateObservationStatus(); b || r.Groups[0].Kind != "pending" || r.Groups[0].Checks != 1 {
		t.Fatal("lost legacy streak", r)
	}
	archiveAdvance(f, archiveDay)
	if err := MaintainUpdateObservation(e, 5*time.Second); err != nil {
		t.Fatal(err)
	}
	if err := writeJSON(e.configPath(), map[string]any{"auto_renewable": true}); err != nil {
		t.Fatal(err)
	}
	r, b := e.UpdateObservationStatus()
	if b || r.Groups[0].Checks != 2 || !r.Until.Equal(first.Until) {
		t.Fatal("restarted on an unrelated change", r)
	}
	e.Config.Protect = []string{f.p("saved")}
	r, b = e.UpdateObservationStatus()
	if b || r.Groups[0].Kind != "protected" || r.Groups[0].PreviousChecks != 2 || r.Groups[0].Checks != 0 || r.Groups[0].PauseReason != "settings" || !r.Until.Equal(first.Until) {
		t.Fatal("invalid progress", r)
	}
}
