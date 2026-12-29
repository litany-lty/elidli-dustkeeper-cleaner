package main

import (
	"bytes"
	"dustkeeper/internal/forage"
	"os"
	"path/filepath"
	"testing"
)

func TestCareCLIRequiresSinglePlanAndExplicitConfirmation(t *testing.T) {
	home := t.TempDir()
	var p forage.CarePlan
	invoke(t, home, &p, "care-plan")
	if p.Report == nil || p.Choices == nil || len(p.Choices) != 0 || p.Expires.IsZero() || p.Deferred == nil {
		t.Fatal(p)
	}
	for _, args := range [][]string{
		{"care-plan", "--recheck-web", home}, {"care-plan", "--recheck-web", "o.bad"}, {"care-plan", "--recheck-web", "x,y,"},
		{"care-plan", "--recheck-web", "x", "--recheck-web", "y"}, {"care-apply", "--recheck-web", "x", "--ids", "x", "--confirm"},
		{"care-plan", "--confirm"}, {"care-plan", "--ids", "x"}, {"care-plan", "--path", home}, {"care-plan", "--target-bytes", "42"},
		{"care-apply", "--ids", "x"}, {"care-apply", "--confirm"}, {"care-apply", "--ids", "x", "--confirm", "--path", home}, {"care-apply", "--confirm", home},
		{"care-apply", "--ids", "x", "--confirm", "--target-bytes", "-1"}, {"care-apply", "--ids", "x,", "--confirm"}, {"care-apply", "--ids", home, "--confirm"},
	} {
		var stdout, stderr bytes.Buffer
		if run(append(args, "--home", home, "--json"), &stdout, &stderr) == 0 {
			t.Fatal(args, stdout.String())
		}
	}
	if _, err := os.Stat(filepath.Join(home, ".dustkeeper-pet")); !os.IsNotExist(err) {
		t.Fatal("changed user state")
	}
}
