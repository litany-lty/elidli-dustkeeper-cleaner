package forage

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const goalProject = "Documents/Codex/2025-08-17-codex/demo/"

func goalSetup(t *testing.T) (*fixture, *goalScan) {
	t.Helper()
	f := newFixture(t)
	now := time.Now().Add(5 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	dev, err := goalVolume(f.env)
	if err != nil {
		t.Skip("APFS only")
	}
	scan := &goalScan{e: f.env, plan: &GoalPlan{}, dev: dev, cutoff: now.Add(-goalMinAge).UnixNano(), deadline: time.Now().Add(time.Minute)}
	return f, scan
}

func goalOptions(t *testing.T, s *goalScan) []ShareChoice {
	t.Helper()
	if err := s.e.goalGuard(); err != nil {
		t.Fatal(err)
	}
	s.files = nil
	s.plan = &GoalPlan{}
	s.gather()
	if !s.handles() {
		t.Fatal("no handle data")
	}
	s.choices(s.match(), s.e.Now())
	return s.plan.Choices
}
func goalStat(t *testing.T, path string) unix.Stat_t {
	t.Helper()
	var s unix.Stat_t
	if err := unix.Lstat(path, &s); err != nil {
		t.Fatal(err)
	}
	return s
}
func goalExpect(t *testing.T, s *goalScan, n int) []ShareChoice {
	t.Helper()
	choices := goalOptions(t, s)
	if len(choices) != n {
		t.Fatalf("expected %d options, got %d (visited %d, eligible %d, compared %d)", n, len(choices), s.plan.Visited, len(s.files), s.plan.Compared)
	}
	return choices
}
func TestGoalShareIndependentPaths(t *testing.T) {
	for _, where := range []string{"outputs", "work"} {
		t.Run(where, func(t *testing.T) {
			f, s := goalSetup(t)
			a := f.file(goalProject+where+"/first.png", goalMinSize+832)
			b := f.file(goalProject+"work/unpacked/second.png", goalMinSize+832)
			c := f.file(goalProject+"work/unpacked/third.png", goalMinSize+832)
			beforeA, beforeB, beforeC := goalStat(t, a), goalStat(t, b), goalStat(t, c)
			choices := goalExpect(t, s, 2)
			if choices[0].Keep != a || choices[1].Keep != a {
				t.Fatal("keeper order changed")
			}
			r, err := ShareGoal(context.Background(), f.env, []string{choices[0].ID, choices[1].ID}, 1<<60, time.Minute)
			if err != nil || len(r.Done) != 2 || r.Pending || r.Stopped != 0 || r.Shared <= 0 || len(r.Skipped) > 0 {
				t.Fatalf("share failed %+v %v", r, err)
			}
			if !goalSame(beforeA, goalStat(t, a)) || goalInterrupted(f.env) {
				t.Fatal("keeper changed or incomplete transaction")
			}
			for path, prior := range map[string]unix.Stat_t{b: beforeB, c: beforeC} {
				now := goalStat(t, path)
				if prior.Ino == now.Ino || beforeA.Ino == now.Ino {
					t.Fatal("no independent inode")
				}
				prior.Ino = now.Ino
				prior.Gen = now.Gen
				if !goalSame(prior, now) {
					t.Fatal("file metadata changed")
				}
			}
			goalExpect(t, s, 0)
			if err := os.WriteFile(b, []byte("independent"), 0644); err != nil {
				t.Fatal(err)
			}
			for _, p := range []string{a, c} {
				data, err := os.ReadFile(p)
				if err != nil || !bytes.Equal(data, bytes.Repeat([]byte{'x'}, goalMinSize+832)) {
					t.Fatal("write propagated")
				}
			}
		})
	}
}
func TestGoalGuards(t *testing.T) {
	f, s := goalSetup(t)
	f.file(goalProject+"outputs/keeper.png", goalMinSize)
	good := f.file(goalProject+"work/check.png", goalMinSize)
	for _, dir := range []string{"assets", "masters", "原画", "母版", "成片", "素材", "outputs", "originals", "input", "src", "node_modules", ".dir", "book.app", "repository", "raw", "backups", "素材.photoslibrary", "models"} {
		f.file(goalProject+"work/"+dir+"/source.png", goalMinSize)
	}
	f.file(goalProject+"work/repository/.git", 14)
	f.file("Documents/ChatGPT/other/work/other.png", goalMinSize)
	f.file("Documents/ChatGPT/other/work/other.psd", goalMinSize)
	f.file(goalProject+"src/elsewhere.png", goalMinSize)
	f.file(goalProject+"work/other.png", goalMinSize, '9')
	for _, ext := range []string{".blend", ".blend1", ".gguf", ".glb", ".safetensors", ".sqlite", ".js", ".zip"} {
		f.file(goalProject+"outputs/original"+ext, goalMinSize)
		f.file(goalProject+"work/possible"+ext, goalMinSize)
	}
	hard := f.file(goalProject+"work/hard.png", goalMinSize)
	if os.Link(hard, hard+"2.png") != nil || os.Symlink(good, good+"link.png") != nil {
		t.Fatal("links")
	}
	if err := os.Symlink(filepath.Dir(good), f.p(goalProject+"work/child")); err != nil {
		t.Fatal(err)
	}
	x := f.file(goalProject+"work/tagged.png", goalMinSize)
	if err := unix.Setxattr(x, "test.whale", []byte("tag"), 0); err != nil {
		t.Fatal(err)
	}
	// Both direct and directory references veto the previously eligible
	// independent work file. Removing only these fixture links must
	// restore precisely that option, not any of the guarded neighbours.
	goalExpect(t, s, 0)
	if err := os.Remove(good + "link.png"); err != nil {
		t.Fatal(err)
	}
	goalExpect(t, s, 0)
	if err := os.Remove(f.p(goalProject + "work/child")); err != nil {
		t.Fatal(err)
	}
	if goalExpect(t, s, 1)[0].Path != good {
		t.Fatal("protected file was selected")
	}
	f.env.Config.Protect = []string{filepath.Dir(good)}
	goalExpect(t, s, 0)
}

func TestGoalStopAndRecheck(t *testing.T) {
	f, g := goalSetup(t)
	keep := f.file(goalProject+"outputs/page.mp4", goalMinSize)
	first := f.file(goalProject+"work/a.mp4", goalMinSize)
	second := f.file(goalProject+"work/b.mp4", goalMinSize)
	originals := map[string]unix.Stat_t{}
	for _, p := range []string{keep, first, second} {
		originals[p] = goalStat(t, p)
	}
	options := goalExpect(t, g, 2)
	ids := []string{options[0].ID, options[1].ID}
	for _, set := range [][]string{{ids[0], ids[0]}, {strings.Replace(ids[0], "G1.", "0.", 1)}, {"review"}, {"/work/path"}, {ids[0], ids[1] + "."}} {
		if _, _, err := parseGoalIDs(set, f.env.Now()); err == nil {
			t.Fatal("invalid selector accepted")
		}
	}
	if _, _, err := parseGoalIDs(ids, f.env.Now().Add(goalLifetime)); err == nil {
		t.Fatal("expired plan")
	}
	if _, _, err := parseGoalIDs(ids, f.env.Now().Add(-time.Minute)); err == nil {
		t.Fatal("future plan")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	r, err := ShareGoal(ctx, f.env, ids, 1<<60, time.Minute)
	if err != nil || len(r.Done) != 0 || r.Stopped != 2 {
		t.Fatal("cancellation ignored", r, err)
	}
	r, err = ShareGoal(context.Background(), f.env, ids, 1, time.Minute)
	if err != nil || r.Stopped != 2 || r.Shared != 0 {
		t.Fatal("target already met", r, err)
	}
	r, err = shareGoal(context.Background(), f.env, ids, 1<<40, time.Minute, func(string) (int64, error) { return 0, errors.New("offline") })
	if err == nil {
		t.Fatal("measurement failure ignored")
	}
	stale := first
	if err := os.WriteFile(stale, bytes.Repeat([]byte{0xff}, goalMinSize), 0644); err != nil {
		t.Fatal(err)
	}
	r, err = ShareGoal(context.Background(), f.env, []string{ids[0]}, 1<<60, time.Minute)
	if err != nil || len(r.Skipped) != 1 || r.Shared != 0 {
		t.Fatal("changed victim accepted", r, err)
	}
	p := second
	parts := strings.Split(ids[1], ".")
	parts[4] = strings.Repeat("A", 43)
	r, err = ShareGoal(context.Background(), f.env, []string{strings.Join(parts, ".")}, 1<<60, time.Minute)
	if err != nil || r.Shared != 0 || len(r.Skipped) != 1 {
		t.Fatal("unmatched proof accepted", r, err)
	}
	if !goalSame(originals[p], goalStat(t, p)) {
		t.Fatal("touched unverified object")
	}
	f.file(goalProject+"work/c.mp4", goalMinSize)
	o := goalExpect(t, g, 2)
	read := func(string) (int64, error) {
		if goalStat(t, second).Ino != originals[p].Ino {
			return 400 << 20, nil
		}
		return 200 << 20, nil
	}
	r, err = shareGoal(context.Background(), f.env, []string{o[0].ID, o[1].ID}, 350<<20, time.Minute, read)
	if err != nil || len(r.Done) != 1 || r.Stopped != 1 || r.After == nil || *r.After != 400<<20 || r.Shared != goalMinSize {
		t.Fatalf("threshold %+v %v", r, err)
	}
	if !goalSame(originals[keep], goalStat(t, keep)) {
		t.Fatal("keeper was replaced")
	}
}

func TestGoalMiddleAndTimeGuard(t *testing.T) {
	f, g := goalSetup(t)
	p := f.file(goalProject+"work/preview/same.html", goalMinSize)
	q := f.file(goalProject+"outputs/same.html", goalMinSize)
	before := goalStat(t, p)
	cut := g.cutoff
	g.cutoff = time.Now().Add(-time.Hour).UnixNano()
	goalExpect(t, g, 0)
	g.cutoff = cut
	c := goalExpect(t, g, 1)
	if !c[0].Delivered || c[0].Keep != q {
		t.Fatal("bad keeper")
	}
	h, err := os.OpenFile(q, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = h.WriteAt([]byte("y"), goalMinSize/2); err != nil {
		t.Fatal(err)
	}
	h.Close()
	goalExpect(t, g, 0)
	if g.plan.Compared != 2 {
		t.Fatal("test pair did not pass sample")
	}
	r, err := ShareGoal(context.Background(), f.env, []string{c[0].ID}, 1<<60, time.Minute)
	if err != nil || len(r.Done) != 0 || !goalSame(before, goalStat(t, p)) {
		t.Fatal("keeper changed but victim replaced", err)
	}
}

func TestGoalExternalOpenAndRecovery(t *testing.T) {
	for _, phase := range []int{0, 1, 2} {
		t.Run(fmt.Sprint(phase), func(t *testing.T) {
			f, g := goalSetup(t)
			f.file(goalProject+"outputs/demo.jpg", goalMinSize)
			path := f.file(goalProject+"work/demo.jpg", goalMinSize)
			goalExpect(t, g, 1)
			matches := g.match()
			if len(matches) != 1 {
				t.Fatal("expected a match")
			}
			refreshGoalSnapshot(t, matches[0])
			g.e.Sys = realSystem{}
			if err := os.MkdirAll(g.e.DataDir, 0700); err != nil {
				t.Fatal(err)
			}
			prior := goalStat(t, path)
			var write func()
			defer func() {
				if write != nil {
					write()
				}
			}()
			// Phase 1 simulates a non-cooperating editor. Phase 2 races the very
			// last check before the swap and saves via the old inode afterwards.
			start := func() {
				h, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
				if err != nil {
					t.Fatal(err)
				}
				cmd := exec.Command("/bin/cat")
				cmd.Stdout = h
				input, err := cmd.StdinPipe()
				if err != nil {
					t.Fatal(err)
				}
				if err = cmd.Start(); err != nil {
					t.Fatal(err)
				}
				h.Close()
				write = func() {
					if _, err := input.Write([]byte("late edit")); err != nil {
						t.Error(err)
					}
					input.Close()
					if err := cmd.Wait(); err != nil {
						t.Error(err)
					}
					write = nil
				}
			}
			if phase == 1 {
				start()
			}
			n := 0
			result := g.commit(matches[0], func() string {
				n++
				if n == 3 && phase == 2 {
					start()
				}
				return ""
			})
			if write != nil {
				write()
			}
			if result.halt == goalBlocked {
				t.Skip("requires working lsof with process visibility")
			}
			if phase == 0 {
				if !result.complete || result.pending {
					t.Fatalf("idle copy: %+v", result)
				}
				return
			}
			if result.complete {
				t.Fatal("open file acted on")
			}
			if phase == 1 && prior.Ino != goalStat(t, path).Ino {
				t.Fatal("open editor was ignored")
			}
			if phase == 2 {
				if !goalInterrupted(f.env) || !result.pending {
					t.Fatalf("no recovery after delayed writer %+v", result)
				}
				path = filepath.Join(f.env.DataDir, "goal-pending", goalBackup)
				if prior.Ino != goalStat(t, path).Ino {
					t.Fatal("wrong recovery file")
				}
			}
			data, err := os.ReadFile(path)
			if err != nil || !bytes.HasSuffix(data, []byte("late edit")) {
				t.Fatal("lost late edit")
			}
		})
	}
}
func TestGoalACLAndRecoveryBlock(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"outputs/keeper.png", goalMinSize)
	path := f.file(goalProject+"work/held.png", goalMinSize)
	o := goalExpect(t, g, 1)
	if err := os.MkdirAll(filepath.Join(f.env.DataDir, "goal-pending"), 0700); err != nil {
		t.Fatal(err)
	}
	note := filepath.Join(f.env.DataDir, "goal-pending", goalNote)
	if err := os.WriteFile(note, []byte("retain"), 0600); err != nil {
		t.Fatal(err)
	}
	r, err := ShareGoal(context.Background(), f.env, []string{o[0].ID}, 1<<60, time.Minute)
	if err != nil || !r.Pending || len(r.Done) > 0 {
		t.Fatal("interrupted transaction ignored")
	}
	if n, err := os.ReadFile(note); err != nil || string(n) != "retain" {
		t.Fatal("recovery overwritten")
	}
	if err := exec.Command("/bin/chmod", "+a", "everyone allow read", path).Run(); err != nil {
		t.Skip("no ACL on test volume")
	}
	goalExpect(t, g, 0)
}

func TestGoalHoldOnlyAndPrivateReport(t *testing.T) {
	f, g := goalSetup(t)
	path := f.file(goalProject+"work/unpacked/retained.blend", 64<<20)
	keep := f.file(goalProject+"outputs/delivery.blend", 64<<20)
	goalExpect(t, g, 0)
	if g.plan.retained[path] != keep {
		t.Fatal("missing retained proof")
	}
	m := g.match()
	if len(m) != 1 || goalCompatible(m[0].f, m[0].keep) {
		t.Fatal("entered mutation domain")
	}
	r, err := ShareGoal(context.Background(), f.env, []string{m[0].ticket(f.env.Now().Unix())}, 1<<60, time.Minute)
	if err != nil || r.Shared != 0 || len(r.Skipped) != 1 {
		t.Fatal("held object changed", r, err)
	}
	p := g.plan
	p.Choices = []ShareChoice{{Path: "/work/private-name", Keep: "/deliver/delivery", ID: "secret-token", Bytes: 123, Kind: "离线预览"}}
	p.explain(&DiskReport{Items: []DiskItem{{Origin: "创作工作区", Exact: true, Path: path, Bytes: 64 << 20}, {Origin: "创作工作区", Exact: true, Path: "/work/private-name", Bytes: 123}, {Origin: "创作工作区", Path: "/share1", Bytes: 50, CloneGroup: "1"}, {Origin: "创作工作区", Path: "/share2", Bytes: 50, CloneGroup: "1"}}}, goalPrivate)
	if p.OverviewSavings != 123 || p.Saving != 123 || p.OverviewBytes != (64<<20)+123+50 || len(p.Overview) != 3 {
		t.Fatal("incorrect totals")
	}
	a := assistSavings(p)
	data, err := json.Marshal(a)
	if err != nil || !a.ReadOnly || a.Bytes != 123 || a.Matched != 1 || strings.Contains(string(data), "private-name") || strings.Contains(string(data), "delivery") || strings.Contains(string(data), "secret-token") || strings.Contains(string(data), "retained") {
		t.Fatal("assist leaked selection")
	}
	p.Blocked = "internal path"
	if a = assistSavings(p); a.Bytes != 0 || !a.Limited || a.Matched != 0 {
		t.Fatal("blocked savings reused")
	}
}

func TestGoalProtectedIdentitySurvivesRename(t *testing.T) {
	f, g := goalSetup(t)
	p := f.file(goalProject+"work/renamed/p.png", goalMinSize)
	for _, path := range []string{p, filepath.Dir(p)} {
		st := goalStat(t, path)
		fp, err := fingerprint(path)
		if err != nil {
			t.Fatal(err)
		}
		fp.Path = "/previous/preferred"
		g.e.choices = preferences{keepers: map[string]Fingerprint{fp.Path: fp}}
		if !g.e.goalReserved(st) {
			t.Fatal("renamed keeper")
		}
		g.e.choices = preferences{restored: map[string]Fingerprint{fp.Path: fp}}
		if !g.e.goalReserved(st) {
			t.Fatal("renamed restore")
		}
	}
}

func TestGoalMidflightChangeAndDiskRead(t *testing.T) {
	f, s := goalSetup(t)
	keep := f.file(goalProject+"outputs/keeper.png", goalMinSize)
	p := f.file(goalProject+"work/target.png", goalMinSize)
	opt := goalExpect(t, s, 1)[0]
	before := goalStat(t, p)
	readCount := 0
	read := func(string) (int64, error) {
		readCount++
		if readCount == 4 {
			if err := os.WriteFile(p, bytes.Repeat([]byte("a"), goalMinSize), 0644); err != nil {
				t.Fatal(err)
			}
		}
		return 155 << 20, nil
	}
	r, err := shareGoal(context.Background(), f.env, []string{opt.ID}, 1<<60, time.Minute, read)
	if err != nil || r.Shared != 0 {
		t.Fatal("modified victim", err, r)
	}
	if goalStat(t, p).Ino != before.Ino && !r.Pending {
		t.Fatal("changed file swapped out of view")
	}
	if r.Pending {
		p = filepath.Join(f.env.DataDir, "goal-pending", goalBackup)
	}
	data, _ := os.ReadFile(p)
	if len(data) != goalMinSize || data[0] != 'a' {
		t.Fatal("modified bytes lost")
	}
	if s := goalStat(t, keep); s.Size != goalMinSize {
		t.Fatal("keeper changed")
	}
}

func TestCloneProtectionReportsExactReason(t *testing.T) {
	f := idleFixture(t)
	p := f.file("tmp/a.png", 32000)
	a := goalStat(t, p)
	if goalCloneStatIssue(a, a) != "" {
		t.Fatal("unchanged")
	}
	z := a
	z.Btim.Nsec++
	if goalCloneStatIssue(z, a) != goalTimesMismatch {
		t.Fatal("creation time")
	}
	z = a
	z.Mtim.Nsec++
	if goalCloneStatIssue(z, a) != goalTimesMismatch {
		t.Fatal("modification time")
	}
	z = a
	z.Mode ^= 0004
	if goalCloneStatIssue(z, a) != goalStatMismatch {
		t.Fatal("permissions")
	}
	if goalPairIssue(-1, -1, a, a, "") != goalAttributesUnknown {
		t.Fatal("unreadable metadata")
	}
	fd, err := unix.Open(p, goalRead, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	if goalPairIssue(fd, fd, a, a, "different") != goalOriginMismatch || goalSharedPair(fd, fd, a, a, "different") {
		t.Fatal("provenance is mandatory")
	}
}
