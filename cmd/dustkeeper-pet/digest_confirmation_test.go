package main

import (
	"bytes"
	"dustkeeper/internal/forage"
	"os"
	"path/filepath"
	"testing"
)

func TestDigestManualConfirmation(t *testing.T) {
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, flags := range [][]string{
		{"--ids", "item", "--confirm=false", "--confirm"}, {"--ids", "item"}, {"--ids", "item", "--confirm=false"}, {"--confirm"}, {"--confirm=false"},
		{"--ids", ",item", "--confirm"}, {"--ids", "item,item", "--confirm"}, {"--ids", " a,b", "--confirm"},
		{"--ids", "a", "--ids", "b", "--confirm"}, {"--ids", "a", "--confirm", "--path", "elsewhere"},
		{"--ids", "a", "--confirm", "anything"}, {"--ids", "a", "--confirm", "--snacks=false"},
	} {
		var out, errs bytes.Buffer
		if run(append([]string{"digest", "--home", home, "--json"}, flags...), &out, &errs) == 0 {
			t.Errorf("accepted %v", flags)
		}
	}
	var d forage.DigestResult
	invoke(t, home, &d, "digest", "--ids", "a,b", "--confirm")
	invoke(t, home, &d, "digest")
}

func TestTickRejectsAmbiguousRequestBeforeObservation(t *testing.T) {
	for _, args := range [][]string{{"--confirm=false", "--ids", "a"}, {"--ids", ""}, {"--path", "home"}, {"--snacks=false"}, {"--budget=0s"}, {"--budget", "-1s"}, {"--budget=121s"}, {"--budget=1s", "--budget", "3s"}, {"--json=false"}, {"one"}, {"--"}, {"--data="}} {
		home, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		var out bytes.Buffer
		if run(append([]string{"tick", "--home", home, "--json"}, args...), &out, &out) == 0 {
			t.Errorf("accepted: %v", args)
		}
		if files, err := os.ReadDir(home); err != nil || len(files) > 0 {
			t.Errorf("entered heartbeat for %v", args)
		}
	}
}

func TestCoachNoMutatingArguments(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, cmd := range []string{"coach-plan", "coach-sources", "coach-review", "coach-twins"} {
		for _, args := range [][]string{{"--confirm"}, {"--ids", "all"}, {"--path", "Documents"}, {"--home", "/tmp"}, {"--data", "other"}, {"--budget=0s"}, {"--budget=1s", "--budget=2s"}, {"--json=false"}, {"--target-bytes=1"}, {"--folder", "/"}, {"--accept", "everything"}, {"--compare-content"}, {"--", "abc"}} {
			var out bytes.Buffer
			if run(append([]string{cmd, "--json"}, args...), &out, &out) == 0 {
				t.Errorf("unexpected %s %v", cmd, args)
			}
		}
	}
}

func TestCoachSeparateConsent(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, args := range [][]string{{}, {"--accept=everything", "--ids=all"}, {"--accept=permanently-delete-staged-duplicates-keep-original"}, {"--confirm", "--ids=123"}, {"--accept=permanently-delete-staged-duplicates-keep-original", "--ids=one,,two"}, {"--accept=permanently-delete-staged-duplicates-keep-original", "--ids=one", "--ids=two"}, {"--selected"}, {"--folder", "Downloads"}} {
		var out bytes.Buffer
		if run(append([]string{"coach-clear-twins", "--json"}, args...), &out, &out) == 0 {
			t.Errorf("unsafe confirmation %v", args)
		}
	}
}
