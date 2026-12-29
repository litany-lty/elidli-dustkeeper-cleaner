package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
)

// A veto can remove an offer, never authorize anything. Unlike the activity
// pause it is directional, specific to BOTH revisions, and does not expire
// on the clock. key(0) includes identities, creation/change/modification
// times, ownership, mode and provenance, but neither scan time nor atime.
type goalPairVeto map[string]string

const maxPairVeto = 8192

func pairVetoKey(a, b *goalFile) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte("goal-pair-v1\x00"+a.key(0)+"-"+b.key(0))))
}

func (e *Env) pairPath() string { return filepath.Join(e.DataDir, "goal-pairs.json") }

var errPairVeto = errors.New("无法核实副本兼容记录，已暂停共享。原文件都保留。")

func (e *Env) readPairs() (goalPairVeto, error) {
	path := e.pairPath()
	if !plainPath(e.DataDir, true) {
		return nil, errPairVeto
	}
	records, found, err := readObservation(path, 1<<20, 0077, errPairVeto, func(v goalPairVeto) bool {
		return len(v) > 0 && len(v) <= maxPairVeto
	})
	if err != nil {
		return nil, err
	}
	if !found {
		return make(goalPairVeto), nil
	}
	for k, v := range records {
		if len(k) != 64 || strings.Trim(k, "0123456789abcdef") != "" || (v != "origin" && v != "dates") {
			return nil, errPairVeto
		}
	}
	return records, nil
}

// Only a successfully inspected, unswapped clone of unchanged originals
// can supply permanent evidence. An unavailable attribute, failed syscall,
// failed sync, uncertain allocation, or busy file is never such evidence.
func (g *goalScan) notePair(a, b *goalFile, out goalOutcome) {
	if !out.mismatch || out.pending || out.complete || out.busy || out.halt != "" {
		return
	}
	var code string
	switch out.skip {
	case goalOriginMismatch:
		code = "origin"
	case goalTimesMismatch:
		code = "dates"
	default:
		return
	}
	if g.pairChanges == nil {
		g.pairChanges = make(goalPairVeto)
	}
	g.pairChanges[pairVetoKey(a, b)] = code
}

// Called once under the existing foreground mutation lock. A scan never
// writes, refreshes or prunes the record. Do not evict other pairs at capacity.
func (g *goalScan) savePairs() error {
	if len(g.pairChanges) == 0 {
		return nil
	}
	current, err := g.e.readPairs()
	if err != nil {
		return err
	}
	for key, code := range g.pairChanges {
		current[key] = code
	}
	if len(current) > maxPairVeto {
		return errPairVeto
	}
	return writeJSON(g.e.pairPath(), current)
}
