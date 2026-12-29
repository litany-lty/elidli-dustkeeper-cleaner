package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestReviewHasNoMutatingFlags(t *testing.T) {
	for _, args := range [][]string{
		{"goal-folder", "--json", "--folder", "/tmp", "--confirm-sharing"},
		{"goal-folder", "--json", "--folder", "relative"},
		{"goal-folder", "--json", "--folder", "/tmp", "--folder", "/Users"},
		{"goal-folder", "--json", "--ids", "untrusted"},
		{"legacy-review", "--json", "--confirm"},
		{"legacy-review", "--json", "--folder", "/Users"},
		{"legacy-review", "--json", "--home", "/tmp"},
		{"assist", "--json", "--scope", "legacy", "--query", "hello"},
		{"goal-share", "--json", "--folder", "/Users", "--confirm-sharing"},
	} {
		var out, log bytes.Buffer
		if run(args, &out, &log) == 0 || strings.Contains(out.String(), "choices") {
			t.Errorf("unexpected authorization: %v", args)
		}
	}
}
