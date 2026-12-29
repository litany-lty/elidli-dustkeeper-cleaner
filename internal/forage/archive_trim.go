package forage

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"

	"dustkeeper/internal/assess"
	"dustkeeper/internal/fsops"
)

var errArchiveChange = errors.New("旧缓存的身份、占用、保留件或授权有变化，已停止")

// Never use Digest or recursive removal here. A retained index, unrelated
// file and every directory must survive. No path comes from the clock file.
type archiveBatch struct {
	dirs  map[string]compilerEntry
	files []compilerDirectory
}

func prepareArchive(root *fsops.Root, b Bite, p *archiveProof, deadline time.Time) (*archiveBatch, error) {
	if p == nil || p.protected || len(p.names) == 0 || p.bytes <= 0 || p.bytes >= b.Bytes || root.Dev() != p.snapshot.Device {
		return nil, errArchiveChange
	}
	batch := archiveBatch{dirs: map[string]compilerEntry{}}
	prefix := filepath.Join(filepath.Base(filepath.Dir(b.Stored)), filepath.Base(b.Stored))
	var n int64
	var prev string
	var parent *fsops.Dir
	defer func() {
		if parent != nil {
			parent.Close()
		}
	}()
	for _, rel := range p.names {
		if !filepath.IsLocal(rel) || filepath.Clean(rel) != rel || rel == "." || prev >= rel || time.Now().After(deadline) {
			return nil, errArchiveChange
		}
		prev = rel
		target := filepath.Join(prefix, rel)
		dir, name := filepath.Dir(target), filepath.Base(target)
		if parent == nil || batch.files[len(batch.files)-1].name != dir {
			if parent != nil {
				parent.Close()
				parent = nil
			}
			var chain string
			for _, segment := range strings.Split(dir, "/") {
				d, err := root.OpenDir([]byte(chain))
				if err != nil {
					return nil, errArchiveChange
				}
				id, tok, blocked, err := d.StatEntryWithBlocked(segment)
				d.Close()
				if err != nil || blocked || id.Kind != "directory" || id.Device != root.Dev() || tok.UID != uint32(os.Getuid()) {
					return nil, errArchiveChange
				}
				chain = filepath.Join(chain, segment)
				if chain == prefix && (id.Inode != p.snapshot.Inode || tok.CTimeNS != p.snapshot.ChangeNS) {
					return nil, errArchiveChange
				}
				if old, seen := batch.dirs[chain]; seen && !old.matches(id, tok) {
					return nil, errArchiveChange
				}
				batch.dirs[chain] = compilerEntry{name: chain, id: id, token: tok}
			}
			var err error
			parent, err = root.OpenDir([]byte(dir))
			if err != nil {
				return nil, errArchiveChange
			}
			batch.files = append(batch.files, compilerDirectory{compilerEntry: batch.dirs[dir]})
		}
		id, tok, blocked, err := parent.StatEntryWithBlocked(name)
		if err != nil || blocked || id.Device != root.Dev() || id.Kind != "regular" || tok.NLink != 1 || tok.UID != uint32(os.Getuid()) {
			return nil, errArchiveChange
		}
		fi, err := os.Lstat(filepath.Join(b.Stored, rel))
		if err != nil || !fi.Mode().IsRegular() {
			return nil, errArchiveChange
		}
		entry := compilerEntry{name: name, id: id, token: tok, bytes: diskBytes(fi)}
		group := &batch.files[len(batch.files)-1]
		group.files = append(group.files, entry)
		n += entry.bytes
	}
	if n != p.bytes {
		return nil, errArchiveChange
	}
	m := compilerManifest{dirs: batch.files}
	if err := m.preflight(root, deadline); err != nil {
		return nil, err
	}
	return &batch, nil
}

func (a *archiveBatch) clearGroup(root *fsops.Root, dir compilerDirectory, deadline time.Time, guard func() error) (int64, error) {
	if !filepath.IsLocal(dir.name) || filepath.Clean(dir.name) != dir.name || dir.name == "." {
		return 0, errArchiveChange
	}
	var parents []compilerEntry
	for p := filepath.Dir(dir.name); p != "."; p = filepath.Dir(p) {
		parents = append(parents, a.dirs[p])
	}
	return dir.releaseListed(root, parents, deadline, manifestPolicy{errArchiveChange, guard, nil, func(d *fsops.Dir) error { return fsops.DurableDir(d) }})
}

// A crash during selective removal must never replay any unlink. Recount the
// remaining data and keep restoration available. An unverified replacement
// stays disputed; a partial transaction is never enrolled a second time.
func (v *Entry) finishArchive(e *Env, complete bool) error {
	if v.Pending != "archive" || v.State != StateInStomach || len(v.Bites) != 1 || !e.validBite(v.ID, v.Bites[0]) {
		return errArchiveChange
	}
	b := &v.Bites[0]
	v.DigestPaused = true
	v.Note = "旧缓存处理未完成，剩余文件已保留"
	v.Pending = ""
	if b.Gone || !b.at(b.Stored) || e.excludedStored(b.Stored) {
		return nil
	}
	m := measure(b.Stored, time.Now().Add(10*time.Second), nil)
	if !m.Complete || !m.Print.sameObject(b.Print) || m.Bytes <= 0 || m.Links || m.Unsafe != "" || m.otherOwner {
		return nil
	}
	b.Bytes = m.Bytes
	v.Bytes = m.Bytes
	b.Print = m.Print
	b.Print.Path = b.Orig
	if complete {
		v.Note = "已按授权清理核实过的旧缓存，剩余文件继续保留"
	}
	return nil
}

func (e *Env) archiveBusy(b Bite, deadline time.Time) bool {
	if _, real := e.Sys.(realSystem); real {
		ctx, cancel := context.WithDeadline(context.Background(), deadline)
		defer cancel()
		return e.reviewBusy(b, e.reviewOpen(ctx))
	}
	return e.reviewBusy(b, assess.OpenObservation{})
}

func (p *archiveProof) keeperStable() bool {
	for _, fp := range p.refs {
		if !unchangedLocal(fp) {
			return false
		}
	}
	return true
}

// Called only for an independently matured observation under the mutation
// lock. The second proof is rebuilt after preflight and before journaling.
func (e *Env) trimArchive(l *Ledger, index int, p *archiveProof, grant string, deadline time.Time) (int64, error) {
	if grant == "" || e.Config.archiveConsent() != grant || p == nil || p.protected || !careReady(l) {
		return 0, errArchiveChange
	}
	v := &l.Entries[index]
	if !e.Config.approvedArchive(v.ID) || e.archiveKind(*v) != p.kind {
		return 0, errArchiveChange
	}
	b := v.Bites[0]
	root, err := fsops.OpenRoot(e.stomachDir())
	if err != nil {
		return 0, err
	}
	defer root.Close()
	batch, err := prepareArchive(root, b, p, deadline)
	if err != nil {
		return 0, err
	}
	valid := func() bool {
		return e.Config.archiveConsent() == grant && e.Config.approvedArchive(v.ID) && !e.isProtected(b.Orig) && !e.excludedStored(b.Stored) && p.keeperStable()
	}
	guard := e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.ledgerPath(), e.archivePath()}, deadline, valid)
	// Preflight descriptors must all be closed before re-probing for users.
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	check := e.proveArchive(*v, e.reviewOpen(ctx), deadline)
	if check == nil || check.protected || check.stamp != p.stamp || e.archiveBusy(b, deadline) || !e.archiveCurrent(l, grant) || guard() != nil {
		return 0, errArchiveChange
	}
	v.Pending = "archive"
	if v.Bites[0].Print.Inode == 0 {
		v.Bites[0].Print = p.snapshot
		v.Bites[0].Print.Path = b.Orig
	}
	if err := saveLedger(e, l); err != nil {
		return 0, err
	}
	guard = e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.ledgerPath(), e.archivePath()}, deadline, valid)
	var removed int64
	var issue error
	if !e.archiveCurrent(l, grant) || guard() != nil {
		issue = errArchiveChange
	} else {
		for _, dir := range batch.files {
			n, err := batch.clearGroup(root, dir, deadline, guard)
			removed += n
			if err != nil {
				issue = err
				break
			}
		}
	}
	if err := v.finishArchive(e, issue == nil && removed == p.bytes); err != nil {
		return removed, err
	}
	if err := saveLedger(e, l); err != nil {
		return removed, err
	}
	if removed > 0 {
		appendLog(e, "archive_cache", map[string]any{"kind": p.kind, "bytes": removed, "complete": issue == nil})
	}
	return removed, issue
}
