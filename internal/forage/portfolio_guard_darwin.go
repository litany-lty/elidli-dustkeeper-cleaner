package forage

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

func stateObject(b []byte) bool {
	b = bytes.TrimSpace(b)
	return len(b) > 2 && b[0] == '{' && b[len(b)-1] == '}'
}
func directTrial(scope, output string) bool {
	return smallStudy.MatchString(filepath.Base(scope)) &&
		filepath.Dir(output) == filepath.Join(filepath.Dir(filepath.Dir(scope)), "outputs") &&
		trialFile.MatchString(filepath.Base(output)) &&
		!cleanPart.MatchString(filepath.Base(output)) &&
		taskMediaRole(filepath.Base(output)) != "master" && goalComponent(filepath.Base(output))
}

// Fingerprint unselected siblings as well. Ignore the known direct parent
// timestamp changes from our own renames; names, child identities, flags
// and file contents' change timestamps are still bound.
func surroundings(root string, selected []string, until time.Time) (string, bool) {
	exclude := map[string]bool{}
	parents := map[string]bool{}
	for _, p := range selected {
		exclude[p] = true
		parents[filepath.Dir(p)] = true
	}
	if exclude[root] {
		return dossierKey("whole/v1" + root), true
	}
	n := 0
	h := sha256.New()
	err := filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		n++
		if err != nil || n > 20000 || time.Now().After(until) {
			return errDish
		}
		if exclude[path] {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		var s unix.Stat_t
		if unix.Lstat(path, &s) != nil || s.Uid != uint32(os.Getuid()) || s.Flags&0x40000000 != 0 {
			return errDish
		}
		if parents[path] {
			if s.Mode&unix.S_IFMT != unix.S_IFDIR {
				return errDish
			}
			fmt.Fprintf(h, "%s\x00%d:%d:%d:%d:%d\n", path, s.Dev, s.Ino, s.Mode, s.Flags, s.Btim.Nano())
		} else {
			fmt.Fprintf(h, "%s\x00%s\n", path, taskStamp(&s))
		}
		return nil
	})
	return fmt.Sprintf("%x", h.Sum(nil)), err == nil && n > 0
}

// This veto is independent of the index timestamp or salt, so refreshing
// unrelated conversations does not re-authorise a resumed task.
func (w *taskWalk) historyMark(scope string) string {
	key := w.idx.token("area", strings.TrimPrefix(scope, w.g.e.Home+"/"))
	marks := w.marks()
	var current []string
	for _, t := range w.idx.Threads {
		for _, r := range t.Events {
			if !slices.Contains(r.Work, key) && !slices.Contains(r.Cited, key) {
				continue
			}
			if t.State != "ended" || t.Mark == "" || marks[t.Key] != t.Mark || *t.Partial {
				return ""
			}
			current = append(current, fmt.Sprintf("%s/%s/%d/%s", t.Key, t.Mark, r.End, r.State))
		}
	}
	if len(current) == 0 {
		return ""
	}
	slices.Sort(current)
	return dossierKey(strings.Join(current, ";"))
}
func (p *dishPlan) makeProof() (*DishProof, bool) {
	snapshot, ok := surroundings(p.scope, p.item.Paths, p.w.g.deadline)
	if !ok {
		return nil, false
	}
	history := p.w.historyMark(p.scope)
	if history == "" {
		return nil, false
	}
	proof := &DishProof{VerifiedCopy: p.a.study.verifiedCopy, Scope: p.scope, Count: len(p.item.Paths), History: history, Surroundings: snapshot}
	if p.Policy != "retire" {
		proof.Keep = append([]Fingerprint(nil), p.outputs...)
	}
	return proof, true
}
func (p *dishPlan) upToDate(i int) bool {
	if p.item.dish == nil || i >= p.item.dish.Count {
		return false
	}
	if i == 0 || i%20 == 0 || p.Policy == "retire" || i == p.item.dish.Count-1 {
		// If an original reappears (including between the two retire moves),
		// do not remove the corresponding delivery.
		for _, path := range p.item.Paths[:i] {
			if _, err := os.Lstat(path); !os.IsNotExist(err) {
				return false
			}
		}
		for _, f := range p.outputs {
			st, err := fingerprint(f.Path)
			if err != nil || !f.matches(st) {
				return false
			}
		}
		stamp, ok := surroundings(p.scope, p.item.Paths, p.w.g.deadline)
		if !ok || stamp != p.item.dish.Surroundings {
			return false
		}
	}
	path := p.item.Paths[i]
	if p.a.study.CaptureReview {
		meta := strings.TrimSuffix(path, ".png") + ".json"
		for _, n := range []string{meta, filepath.Join(filepath.Dir(path), "errors.json")} {
			var s unix.Stat_t
			if unix.Lstat(n, &s) != nil || taskStamp(&s) != p.trail[n] {
				return false
			}
		}
	}
	return true
}
func (e *Env) reviewDishRelease(x *Entry) func(int) bool {
	proof := x.Dish
	token := strings.Split(x.CandidateID, ".")
	if proof == nil || x.Pending != "" || x.Kind != kindWorkDish || len(token) != 6 || token[0] != "P1" || token[2] != x.ContentHash || !taskHash(token[5]) || !taskHash(token[4]) || token[3] != regionKey(strings.TrimPrefix(proof.Scope, e.rel("Documents")+"/")) ||
		!ordinaryWorkshop(e, proof.Scope) || x.Tier != TierMeal || x.SortMarker != "" || x.SnackMarker != "" || x.State != StateInStomach || !x.DigestPaused || x.Held ||
		x.EatenAt.After(e.Now()) || len(x.Bites) == 0 || len(x.Bites) > 768 || proof.Count != len(x.Bites) || !taskHash(proof.History) || !taskHash(proof.Surroundings) ||
		(x.ContentHash == "retire") != (len(proof.Keep) == 0) || len(proof.Keep) > 128 {
		return nil
	}
	local := *e
	deadline := time.Now().Add(150 * time.Second)
	index := filepath.Join(e.DataDir, taskIndexName)
	guard := local.changeGuard([]string{e.configPath(), e.preferencesPath(), index, e.pausePath()}, deadline, func() bool { return true })
	if local.fromDisk && local.loadConfig() != nil || local.goalGuard() != nil || local.Config.held(x.ID) || protectedBy(local.userAvoid, proof.Scope, true) || local.inCheckout(proof.Scope) || goalInterrupted(&local) {
		return nil
	}
	idx, err := readTaskIndex(index, e.Now().Unix())
	dev, er := goalVolume(e)
	if err != nil || er != nil || idx.Partial == nil || *idx.Partial {
		return nil
	}
	w := &taskWalk{idx: idx, out: &TaskReview{}, g: goalScan{e: &local, dev: dev, deadline: deadline, plan: &GoalPlan{}}, ctx: context.Background(), guard: guard}
	if w.g.readPauses() != nil {
		return nil
	}
	selected := make([]string, 0, len(x.Bites))
	seen := map[string]bool{}
	total := int64(0)
	for i := range x.Bites {
		b := &x.Bites[i]
		if b.Gone || b.PendingTo != "" || b.RestoredTo != "" || b.Bytes <= 0 || !local.heldWorkDish(x, b) || local.checkStored(x.ID, b) != nil || local.excludedStored(b.Stored) || local.inCheckout(b.Orig) ||
			!contains(proof.Scope, b.Orig) && !(x.ContentHash == "retire" && i == 1) || seen[pathKey(b.Orig)] || seen[pathKey(b.Stored)] {
			return nil
		}
		if x.ContentHash != "edit" && !proof.VerifiedCopy && i == 0 && proof.Scope != b.Orig {
			return nil
		}
		seen[pathKey(b.Orig)] = true
		seen[pathKey(b.Stored)] = true
		m := measure(b.Stored, deadline, nil)
		if !soundDish(m) || !b.Print.matches(m.Print) || m.Bytes != b.Bytes || m.Newest.After(x.EatenAt) {
			return nil
		}
		selected = append(selected, b.Orig)
		total += m.Bytes
	}
	if total != x.Bytes {
		return nil
	}
	valid := func(i int) bool {
		if guard() != nil || i < 0 || i >= len(selected) || goalInterrupted(&local) || local.Config.held(x.ID) {
			return false
		}
		for _, f := range proof.Keep {
			if !strings.HasPrefix(f.Path, filepath.Dir(filepath.Dir(proof.Scope))+"/outputs/") || !plainPath(f.Path, false) || protectedBy(local.userAvoid, f.Path, false) {
				return false
			}
			fresh, err := fingerprint(f.Path)
			if err != nil || !f.matches(fresh) || fresh.IsDir {
				return false
			}
		}
		if i%20 == 0 || i == len(selected)-1 || x.ContentHash == "retire" {
			if protectedBy(local.trackProtections(), proof.Scope, true) || w.historyMark(proof.Scope) != proof.History || !w.g.trackOpened(e.Home) {
				return false
			}
			for _, path := range selected {
				if _, err := os.Lstat(path); !os.IsNotExist(err) {
					return false
				}
			}
			check := []string{proof.Scope, filepath.Join(e.stomachDir(), x.ID)}
			for _, f := range proof.Keep {
				check = append(check, f.Path)
			}
			for _, path := range check {
				if w.g.workBusy[pathKey(path)] {
					return false
				}
				if _, real := e.Sys.(realSystem); !real {
					busy, known := e.Sys.Open(path, true)
					if busy || !known {
						return false
					}
				}
			}
			before, ok := surroundings(proof.Scope, selected, deadline)
			if !ok || before != proof.Surroundings {
				return false
			}
			for j := i; j < len(x.Bites); j++ {
				b := x.Bites[j]
				f, err := fingerprint(b.Stored)
				f.Tree = b.Print.Tree
				if err != nil || !f.matches(b.Print) {
					return false
				}
			}
		}
		return guard() == nil
	}
	if !valid(0) {
		return nil
	}
	return valid
}

// Only suppress a repeated suggestion when all original paths are still
// absent and the retained project and its evidence have the same identities.
// No previous receipt grants a future move.
func (w *taskWalk) completedScope(a *taskDir) bool {
	x := w.past[a.bucket.path]
	if x == nil || x.Dish == nil || x.State != StateDigested || x.Pending != "" || x.Bytes <= 0 || x.Dish.Count != len(x.Bites) || len(x.Bites) < 1 || len(x.Bites) > 768 || len(x.Dish.Keep) == 0 || a.Open || a.Paused || a.Updated || w.stop() {
		return false
	}
	var gone []string
	for _, b := range x.Bites {
		if !b.Gone || b.RestoredTo != "" || !strings.HasPrefix(b.Orig, a.bucket.path+"/") {
			return false
		}
		if _, err := os.Lstat(b.Orig); !os.IsNotExist(err) {
			return false
		}
		gone = append(gone, b.Orig)
	}
	for _, f := range x.Dish.Keep {
		if !strings.HasPrefix(f.Path, filepath.Dir(filepath.Dir(a.bucket.path))+"/outputs/") || !plainPath(f.Path, false) || protectedBy(w.g.e.userAvoid, f.Path, false) {
			return false
		}
		before, err := fingerprint(f.Path)
		if err != nil || !f.matches(before) {
			return false
		}
	}
	if w.historyMark(a.bucket.path) != x.Dish.History {
		return false
	}
	stamp, ok := surroundings(a.bucket.path, gone, w.g.deadline)
	return ok && stamp == x.Dish.Surroundings
}
