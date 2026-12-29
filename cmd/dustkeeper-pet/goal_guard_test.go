package main

import (
	"bytes"
	"testing"
)

func TestGoalGuardIsNotAPlanOrShellAction(t *testing.T) {
	t.Setenv("DUSTKEEPER_INTERFACE", "")
	for _, args := range [][]string{{"goal-guard"}, {"goal-guard", "--json"}, {"goal-guard", "--json", "--confirm"}, {"goal-guard", "--json", "--folder", "tmp"}, {"goal-guard", "--json", "--target-bytes", "55"}} {
		var out, err bytes.Buffer
		if run(args, &out, &err) == 0 {
			t.Fatal("terminal accepted guard request", args)
		}
	}
}
