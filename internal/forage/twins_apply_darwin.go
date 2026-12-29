package forage

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"time"

	"dustkeeper/internal/fsops"
	"golang.org/x/sys/unix"
)

// The normal application lock serializes writers. Also catch out-of-band
// changes and verify our own durable intent before a single rename. Only
// accounting for an already-committed intent may outlive cancellation.
func (r *twinRun) persist() error {
	if !twinCurrent(r.lock) || !twinCurrent(r.seal) || !goalSameDir(r.home.DirFD(), r.e.Home) || r.seal.Inode == 0 {
		return errTwinLedger
	}
	if saveLedger(r.e, r.ledger) != nil {
		return errTwinLedger
	}
	stamp, ok := twinWitness(r.seal.Path)
	if !ok || stamp.Inode == 0 || stamp.Device != r.volume.Device {
		return errTwinLedger
	}
	got, err := os.ReadFile(stamp.Path)
	want, marshalErr := json.MarshalIndent(r.ledger, "", "  ")
	if err != nil || marshalErr != nil || !bytes.Equal(got, want) || !twinCurrent(stamp) {
		return errTwinLedger
	}
	r.seal = stamp
	return nil
}

// Re-resolve owner exclusions, including aliases whose targets can move
// without changing the configuration file. Do not refresh the grant.
func (r *twinRun) allowed(g *twinGroup) bool {
	e := *r.e
	if e.fromDisk && e.loadConfig() != nil || twinConfig(&e) != r.config || e.loadProtection() != nil ||
		e.Config.held(g.entry.ID) || e.isProtected(g.entry.KeepPath) {
		return false
	}
	for _, b := range g.entry.Bites {
		if e.isProtected(b.Orig) || e.excludedStored(b.Stored) || b.PendingTo != "" && e.excludedStored(b.PendingTo) {
			return false
		}
	}
	return true
}

func (r *twinRun) canCommit(g *twinGroup) error {
	if err := r.ready(); err != nil {
		return err
	}
	if !r.allowed(g) || !g.places(r.e) {
		return errTwinChanged
	}
	for i, p := range g.pins[1:] {
		if p.fd < 0 {
			if _, err := os.Lstat(g.entry.Bites[i].Stored); !os.IsNotExist(err) {
				return errTwinChanged
			}
			continue
		}
		if !p.current(p.path, p.stat.Ctim.Nano()) {
			return errTwinChanged
		}
	}
	k := g.pins[0]
	if !k.current(k.path, k.stat.Ctim.Nano()) || r.ctx.Err() != nil || !time.Now().Before(r.until) {
		return errTwinChanged
	}
	return nil
}

// The random sibling is already named in the journal. A racing substitution
// at the source cannot become a deletion target. On any veto try to put
// only our pinned survivor back, without overwriting a new occupant.
func (r *twinRun) isolate(g *twinGroup, i int) (removed bool, err error) {
	b := &g.entry.Bites[i]
	p, keep := g.pins[i+1], g.pins[0]
	if err = r.canCommit(g); err != nil {
		return false, err
	}
	name, tmp := filepath.Base(b.Stored), filepath.Base(b.PendingTo)
	if !goalAt(g.dir.DirFD(), name, p.stat) || fsops.RenameNoReplace(g.dir, name, g.dir, tmp) != nil {
		return false, errTwinChanged
	}
	var isolated unix.Stat_t
	if unix.Fstat(p.fd, &isolated) != nil || !goalSame(p.stat, isolated) || !goalLive(b.PendingTo, isolated, true) {
		return false, errTwinLedger
	}
	original := p.stat
	p.path = b.PendingTo
	p.stat = isolated
	defer func() {
		if !removed && goalSameDir(g.dir.DirFD(), g.folder) && goalLive(p.path, isolated, true) && goalAt(g.dir.DirFD(), tmp, isolated) {
			_ = fsops.RenameNoReplace(g.dir, tmp, g.dir, name)
			_ = fsops.DurableDir(g.dir)
		}
		p.path = b.Stored
		p.stat = original
	}()
	if !r.equal(keep, p, g.entry.ContentHash) {
		return false, errTwinChanged
	}
	if !r.idle(g.pins) {
		return false, errTwinBusy
	}
	if !twinSameMetadata(keep.fd, p.fd) {
		return false, errTwinChanged
	}
	if err = r.canCommit(g); err != nil {
		return false, err
	}
	if _, _, missing := g.dir.StatEntry(name); !os.IsNotExist(missing) {
		return false, errTwinChanged
	}
	// No callback or slow operation between the final pinned-name checks
	// and the single, non-recursive unlink in the private entry directory.
	if !goalAt(g.dir.DirFD(), tmp, isolated) || !goalLive(p.path, isolated, true) ||
		!goalLive(keep.path, keep.stat, true) || r.ctx.Err() != nil || !time.Now().Before(r.until) ||
		fsops.UnlinkAt(g.dir, tmp) != nil {
		return false, errTwinChanged
	}
	unix.Close(p.fd)
	p.fd = -1
	if fsops.DurableDir(g.dir) != nil {
		return true, errTwinLedger
	}
	if !keep.current(keep.path, keep.stat.Ctim.Nano()) {
		return true, errTwinChanged
	}
	return true, nil
}

func (r *twinRun) removeGroup(g *twinGroup, out *TwinReceipt) error {
	v := g.entry
	for i := range v.Bites {
		// Hashing a large group can take long enough for a reader to
		// return. Refuse even the isolation rename if activity resumed.
		if !r.idle(g.pins) {
			return errTwinBusy
		}
		if err := r.canCommit(g); err != nil {
			return err
		}
		if n, err := freeSpace(r.e.Home); err != nil || n < 64<<20 {
			return errTwinSpace
		}
		b := &v.Bites[i]
		b.PendingTo = twinIsolationName(*b)
		v.Pending = twinPending
		if err := r.persist(); err != nil {
			return err
		}
		removed, err := r.isolate(g, i)
		if removed {
			out.Files++
			out.Bytes += b.Bytes
			b.Gone = true
			b.PendingTo = ""
			v.Note = "所选重复下载仅处理了部分副本，余项继续保留。"
			v.finish(StateDigested)
			if v.State == StateDigested {
				v.Bytes = g.choice.Bytes
				out.Groups++
			}
		} else if v.recoverTwin(r.e) != nil {
			// Leave the durable intent in place for investigation. Never
			// guess that an occupied or unreadable pathname means success.
			return errTwinLedger
		}
		if r.persist() != nil {
			return errTwinLedger
		}
		if err != nil {
			return err
		}
		r.done = out.Files
		r.progress(r.done == r.total)
		if err = r.ready(); err != nil {
			return err
		}
	}
	return nil
}

func applyTwins(ctx context.Context, env *Env, ids []string, at int64, prefix string, budget time.Duration) (*TwinReceipt, error) {
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	out := &TwinReceipt{Skipped: len(ids)}
	var before int64
	e := *env
	finish := func(err error) (*TwinReceipt, error) {
		out.Skipped = len(ids) - out.Groups
		if ctx.Err() != nil && out.Skipped > 0 && err != errTwinLedger {
			err = errTwinStop
		}
		if err != nil {
			out.Reason = err.Error()
		}
		if out.Files > 0 {
			appendLog(&e, "digest", map[string]any{"category": "staged_duplicates", "files": out.Files, "groups": out.Groups, "bytes": out.Bytes, "automatic": false, "complete": out.Skipped == 0})
			if n, err := freeSpace(e.Home); err == nil {
				delta := n - before
				out.FreeChange = &delta
			}
		}
		return out, nil
	}
	if ctx.Err() != nil {
		return finish(errTwinStop)
	}
	r, err := newTwinRun(ctx, env, &e, at, prefix)
	if err != nil {
		return finish(err)
	}
	defer r.home.Close()
	byKey := map[string]*Entry{}
	for i := range r.ledger.Entries {
		v := &r.ledger.Entries[i]
		if v.Kind != KindDuplicate || v.State != StateInStomach {
			continue
		}
		key := r.key(v)
		if byKey[key] != nil {
			return finish(errTwinLedger)
		}
		byKey[key] = v
	}
	var entries []*Entry
	for _, id := range ids {
		key := id[:len(id)-48]
		v := byKey[key]
		if v == nil {
			return finish(errTwinChanged)
		}
		delete(byKey, key)
		entries = append(entries, v)
	}
	// Staging already created the lock. Refuse a missing or unsafe one
	// rather than creating files in response to an unverified request.
	lock, ok := twinWitness(e.lockPath())
	if !ok || lock.Inode == 0 || lock.Device != r.volume.Device || r.ready() != nil {
		return finish(errTwinChanged)
	}
	unlock, err := e.lock()
	if err != nil {
		return finish(errTwinBusy)
	}
	defer unlock()
	r.lock = lock
	e.choices.rememberRestores(r.ledger)
	if !twinCurrent(lock) || twinConfig(&e) != r.config {
		return finish(errTwinChanged)
	}
	// Pass one verifies the entire selection before the first journal write.
	// Pass two holds all members of each group through the actual operation.
	total := 0
	for _, v := range entries {
		total += len(v.Bites)
	}
	r.start("twinsProof", len(entries))
	for _, commit := range []bool{false, true} {
		if commit {
			r.start("twinsClear", total)
			before, err = freeSpace(e.Home)
			if err != nil || before < 64<<20 {
				return finish(errTwinSpace)
			}
		}
		for i, v := range entries {
			if err = r.ready(); err != nil {
				return finish(err)
			}
			if !twinCurrent(lock) {
				return finish(errTwinChanged)
			}
			g, why := r.inspect(v, true)
			if why != "" {
				if !r.timeOK() {
					return finish(errTwinStop)
				}
				if why == "busy" {
					return finish(errTwinBusy)
				}
				return finish(errTwinChanged)
			}
			if g.choice.ID != ids[i] {
				g.close()
				return finish(errTwinChanged)
			}
			if commit {
				err = r.removeGroup(g, out)
			} else {
				r.done++
				r.progress(r.done == r.total)
			}
			g.close()
			if err != nil {
				return finish(err)
			}
		}
	}
	return finish(nil)
}
