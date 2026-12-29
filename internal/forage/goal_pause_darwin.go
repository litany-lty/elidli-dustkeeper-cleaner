package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
)

// A short veto following a BUSY skip during a confirmed share. The only
// persisted fields are one-way file identities and times. No names, content,
// process details, approvals or paths. A veto can only remove a suggestion.
// Read-only inspection never creates, updates, ages or clears this record.
const goalQuietSeconds int64 = 24 * 60 * 60
const maxGoalPauses = 8192

var errGoalPause = errors.New("近期活动记录无法核实，请检查本机时间和工作副本保护记录。暂不共享。")

type goalPauses map[string]int64

func (e *Env) pausePath() string { return filepath.Join(e.DataDir, "goal-pauses.json") }
func pauseKey(f *goalFile) string {
	s := f.stat
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("goal-pause-v1:%d:%d:%d", s.Dev, s.Ino, s.Btim.Nano()))))
}
func (g *goalScan) readPauses() error {
	g.pauses = make(goalPauses)
	g.pausesChanged = false
	path := g.e.pausePath()
	if !plainPath(g.e.DataDir, true) {
		return errGoalPause
	}
	values, found, err := readObservation(path, 1<<20, 0077, errGoalPause, func(v goalPauses) bool {
		return len(v) > 0 && len(v) <= maxGoalPauses
	})
	if !found {
		return err
	}
	now := g.e.Now().Unix()
	for key, seen := range values {
		if len(key) != 64 || strings.Trim(key, "0123456789abcdef") != "" || seen <= 0 || seen > now {
			return errGoalPause
		}
		if now-seen < goalQuietSeconds {
			g.pauses[key] = seen
		}
	}
	return nil
}
func (g *goalScan) pauseCopy(f *goalFile) {
	g.pauses[pauseKey(f)] = g.e.Now().Unix()
	g.pausesChanged = true
}

// Called only under the same operation lock as the manual confirmation.
// Never evict a live entry just to make room for another one.
func (g *goalScan) savePauses() error {
	if !g.pausesChanged {
		return nil
	}
	current := goalScan{e: g.e}
	if err := current.readPauses(); err != nil {
		return err
	}
	now := g.e.Now().Unix()
	for key, seen := range g.pauses {
		if seen > now || seen <= 0 {
			return errGoalPause
		}
		if now-seen < goalQuietSeconds {
			current.pauses[key] = max(seen, current.pauses[key])
		}
	}
	if len(current.pauses) > maxGoalPauses {
		return errGoalPause
	}
	if len(current.pauses) == 0 {
		return nil
	}
	return writeJSON(g.e.pausePath(), current.pauses)
}
