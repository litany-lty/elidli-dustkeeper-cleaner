package main

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// Mutations are never eligible for the asynchronous read-only watchdog,
// even when cancellation or a blocked directory would make it convenient.
func TestGoalCapabilitiesRequireSeparateLocalAuthority(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	writes := map[string]string{
		"goal-restore-track": "confirm-restore", "goal-restore-object": "confirm-restore",
		"goal-share": "confirm-sharing", "goal-trim": "confirm-frame-loss",
		"goal-picture-share": "confirm-file-id-change", "coach-clear-twins": "accept",
		"goal-clear": "accept", "goal-project-store": "accept",
	}
	for name, confirmation := range writes {
		spec, ok := goalTools[name]
		if !ok || spec.run == nil || spec.silence != 0 || !slices.Contains(spec.options, confirmation) {
			t.Fatal("missing synchronous authority", name, confirmation)
		}
		var out, diag bytes.Buffer
		if run([]string{name, "--json"}, &out, &diag) == 0 {
			t.Fatal("accepted absent confirmation", name)
		}
	}
	for name, spec := range goalTools {
		if name == "goal-guard" || name == "assist" || name == "assist-mcp" {
			t.Fatal("cross-transport route", name)
		}
		for _, field := range spec.options {
			if field == "accept" || field == "confirm-restore" || field == "confirm-sharing" || field == "confirm-frame-loss" || field == "confirm-file-id-change" {
				if writes[name] != field {
					t.Fatal("authority present on wrong route", name, field)
				}
			}
		}
	}
	if _, err := os.Stat(filepath.Join(home, ".dustkeeper-pet")); !os.IsNotExist(err) {
		t.Fatal("unconfirmed action touched local storage")
	}
}
