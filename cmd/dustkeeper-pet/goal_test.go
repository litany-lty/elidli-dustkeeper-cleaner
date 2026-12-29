package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"dustkeeper/internal/forage"
)

func TestGoalRejectUnconfirmedOrCrossScope(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, cmd := range []string{
		"goal-project-preview --json --folder /", "goal-project-preview --json --ids 1", "goal-project-preview --json --ref junk --policy purge", "goal-project-preview --json --ref junk --policy edit --policy final",
		"goal-tasks --json --accept pause-trials", "goal-tasks --json --compare-tracks --compare-tracks", "goal-project-store --json --id mock", "goal-project-store --json --ticket fake --accept pause-trials --path /",
		"goal-project-store --json --ticket fake --accept pause-trials --confirm", "assist --json --scope goal-project-store", "assist --json --scope goal-project-preview",
		"goal-restore-track --json --id fake --confirm-restore", "goal-restore-track --json --id ../../demo", "goal-tracks --json --ids W1.0",
		"goal-clear --json --kind stream --accept rebuild-index --ids W1.1 --target-bytes 120",
		"goal-clear --json --kind rustobj --accept rebuild-index --ids W1.1 --target-bytes 120",
		"goal-audit --json --ids discard", "goal-clear --json", "goal-clear --json --kind offline --accept redownload-offline --ids W1.0 --target-bytes 123",
		"goal-clear --json --kind rust --accept lose-portable-rollback --ids W1.1 --target-bytes 100",
		"goal-clear --json --kind rust --kind rust --accept rebuild-index --ids W1.1 --target-bytes 100",
		"goal-clear --json --kind rust --accept rebuild-index --ids /tmp/source --target-bytes 100",
		"goal-clear --json --kind rust --accept rebuild-index --ids G1.xxx --target-bytes 100",
		"assist --json --scope goal-clear", "goal-trim --json --ids W1.0 --confirm-frame-loss --target-bytes 100",
		"goal-workspace --json --ids anything", "goal-workspace --json --confirm-frame-loss",
		"goal-trim --json", "goal-trim --json --ids foo --target-bytes 50", "goal-trim --json --ids foo --confirm-frame-loss",
		"goal-trim --json --ids ../work --target-bytes 9 --confirm-frame-loss", "goal-trim --json --ids R1.zzz --confirm-frame-loss --target-bytes 90 --home /",
		"goal-trim --json --ids R1.zzz --confirm-frame-loss --confirm-frame-loss --target-bytes 99",
		"goal-share --json --ids R1.zzz --confirm-frame-loss --target-bytes 99", "assist --json --scope goal-trim",
		"goal-plan --json --confirm-sharing", "goal-plan --json --ids X", "goal-plan --json --path /tmp",
		"goal-plan --json --data /tmp", "goal-plan --json --home /tmp", "goal-plan --json --budget 3h",
		"goal-plan --json --json", "goal-share --json", "goal-share --json --ids foo --confirm",
		"goal-share --json --ids x --target-bytes 2000", "goal-share --json --ids x --confirm-sharing",
		"goal-share --json --ids x --target-bytes 30 --confirm-sharing --confirm-sharing",
		"goal-share --json --ids x --target-bytes 30 --confirm-sharing --home .",
		"goal-share --json --ids ../work --confirm-sharing --target-bytes 99",
		"goal-share --json --ids h.cache --target-bytes 500 --confirm-sharing",
		"assist --scope savings --json --confirm-sharing", "assist --scope savings --json --query project",
		"goal-volume --json --ids G1.test", "goal-volume --json --folder /", "goal-volume --json --confirm", "goal-volume --json --target-bytes 100", "goal-volume --json --confirm-frame-loss", "goal-volume --json --compare-content --compare-content", "goal-volume --json --budget 15m", "goal-workspace --json --compare-content",
		"goal-usage --json --video-metadata", "goal-tasks --json --video-metadata --video-metadata", "goal-clear --json --video-metadata", "goal-tasks --json --confirm-sharing", "goal-tasks --json --ids x", "goal-tasks --json --folder /", "goal-tasks --json --compare-content", "goal-tasks --json --confirm-frame-loss", "goal-tasks --json --target-bytes 7", "assist --scope goal-tasks --json",
		"goal-usage --json --confirm-sharing", "goal-usage --json --ids G1.test", "goal-usage --json --folder /", "goal-usage --json --target-bytes 1",
		"assist --scope savings --json --target-bytes 100", "assist --scope goal-share --json",
	} {
		var out, log bytes.Buffer
		if run(strings.Fields(cmd), &out, &log) == 0 {
			t.Fatal("unexpectedly accepted", cmd)
		}
	}
}

func TestGoalAssistHelpMatchesSchema(t *testing.T) {
	var out, log bytes.Buffer
	if run([]string{"--help"}, &out, &log) != 0 || !strings.Contains(out.String(), "--scope "+strings.Join(forage.AssistScopes(), "|")+"]") ||
		!strings.Contains(out.String(), "assist --json --scope savings") {
		t.Fatal("read-only command and MCP scopes must agree with help")
	}
}

func TestVolumeCancellationDoesNotWaitForBlockedOpen(t *testing.T) {
	for _, cancelJob := range []bool{false, true} {
		ctx, cancel := context.WithCancel(context.Background())
		blocked := make(chan struct{})
		ended := make(chan struct{})
		env := &forage.Env{}
		got := false
		env.InspectionProgress = func(name string, done, total int) {
			got = name == "volumeWalk" && done == 10 && total == 0
			if cancelJob {
				cancel()
			}
		}
		start := time.Now()
		r, err := runReadOnlyVolume(ctx, env, 2*time.Second, true, func(ctx context.Context, e *forage.Env, d time.Duration, b bool) (*forage.VolumeMap, error) {
			defer close(ended)
			e.InspectionProgress("volumeWalk", 10, 0)
			select {
			case <-blocked:
			case <-time.After(3 * time.Second):
			}
			return &forage.VolumeMap{ReadOnly: true}, nil
		}, 150*time.Millisecond)
		close(blocked)
		<-ended
		cancel()
		if !got || r != nil || err == nil || time.Since(start) > 2*time.Second || cancelJob != errors.Is(err, context.Canceled) {
			t.Fatal("canceled scan waited, leaked or reported success", err, r)
		}
	}
}
func TestVolumeCancelBeforeWork(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if v, err := runReadOnlyVolume(ctx, &forage.Env{}, time.Minute, false, nil, time.Second); v != nil || !errors.Is(err, context.Canceled) {
		t.Fatal("job started despite cancellation")
	}
}

func TestGoalUnknownNeverRoutesToSharing(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	var out, diagnostic bytes.Buffer
	code := runGoal("goal-not-a-tool", []string{"--json"}, &out, &diagnostic)
	if code == 0 || !strings.Contains(out.String(), "未知目标操作") {
		t.Fatalf("expected closed dispatch before any action, got %d %s", code, out.String())
	}
}
func TestRepeatedConfirmationBlockedBeforeStaging(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, cmd := range []string{"stage-disk", "stage-frames", "release", "digest", "care-apply"} {
		var out, diagnostic bytes.Buffer
		code := run([]string{cmd, "--json", "--confirm=false", "--confirm"}, &out, &diagnostic)
		if code == 0 || !strings.Contains(out.String(), "重复") {
			t.Errorf("%s did not reject ambiguous confirmation at dispatch: %s", cmd, out.String())
		}
	}
}

func TestPickerHandoffRequiresCompleteBoundedPipe(t *testing.T) {
	original := os.Stdin
	defer func() { os.Stdin = original }()
	for _, fixture := range []struct {
		line            string
		complete, valid bool
	}{{"abcd", true, true}, {"abcde", true, false}, {"", true, false}, {"abc", false, false}} {
		input, write, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		os.Stdin = input
		if _, err := write.WriteString(fixture.line); err != nil {
			t.Fatal(err)
		}
		if fixture.complete {
			write.Close()
		}
		duration := time.Second
		if !fixture.complete {
			duration = 30 * time.Millisecond
		}
		body, err := pickerInput(t.Context(), 4, duration)
		write.Close()
		input.Close()
		if (err == nil) != fixture.valid || fixture.valid && string(body) != fixture.line || !fixture.valid && len(body) > 0 {
			t.Fatalf("picker received partial or invalid input: %+v %q %v", fixture, body, err)
		}
	}
}
