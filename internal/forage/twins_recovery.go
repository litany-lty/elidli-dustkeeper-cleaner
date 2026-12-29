package forage

import (
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// A one-file intent records both names before isolation. Both names obey
// validBite, so a surviving isolated file remains restorable by the normal
// Restore command. Never teach a deletion check a new fingerprint.
const twinPending = "twins"
const twinDigits = 40

func twinIsolationName(b Bite) string {
	var nonce [16]byte
	rand.Read(nonce[:])
	name := fmt.Sprintf("%020d%020d-%s", binary.BigEndian.Uint64(nonce[:8]), binary.BigEndian.Uint64(nonce[8:]), filepath.Base(b.Orig))
	return filepath.Join(filepath.Dir(b.Stored), name)
}

func (env *Env) twinRecoveryScope(v *Entry, b *Bite) bool {
	dir := filepath.Dir(v.KeepPath)
	if !env.insideHome(v.KeepPath) || !env.insideHome(b.Orig) || dir != filepath.Dir(b.Orig) ||
		dir != env.rel("Downloads") && dir != env.rel("Desktop") || overlaps(v.KeepPath, b.Orig) || b.Bytes <= 0 ||
		b.Print.Device == 0 || b.Print.ChangeNS <= 0 || b.Print.Size <= 0 || len(b.Print.Tree) != 64 || len(v.ContentHash) != 64 {
		return false
	}
	a, _ := dupKey(filepath.Base(v.KeepPath), false)
	c, _ := dupKey(filepath.Base(b.Orig), false)
	return a == c
}

// Reconciliation is accounting only. No unlink, rename, or resumption, even
// if the interrupted selection is still fresh and the keeper still exists.
func (e *Entry) recoverTwin(env *Env) error {
	if e.Pending != twinPending || e.Kind != KindDuplicate || e.State != StateInStomach || !e.DigestPaused {
		return errTwinLedger
	}
	var active *Bite
	for i := range e.Bites {
		b := &e.Bites[i]
		if b.PendingTo == "" {
			continue
		}
		if active != nil || b.TwinRestoreNS != 0 || b.Gone || b.RestoredTo != "" || b.Print.IsDir || b.Print.Inode == 0 || b.Print.Tree == "" ||
			b.Print.Path != b.Orig || !env.twinRecoveryScope(e, b) || !env.validBite(e.ID, *b) {
			return errTwinLedger
		}
		other := *b
		other.Stored = b.PendingTo
		prefix, _, _ := strings.Cut(filepath.Base(other.Stored), "-")
		if len(prefix) != twinDigits || pathKey(b.Stored) == pathKey(other.Stored) || !env.validBite(e.ID, other) {
			return errTwinLedger
		}
		active = b
	}
	if active == nil || !plainPath(filepath.Dir(active.Stored), false) {
		return errTwinLedger
	}
	a, ea := fingerprint(active.Stored)
	b, eb := fingerprint(active.PendingTo)
	if ea != nil && !os.IsNotExist(ea) || eb != nil && !os.IsNotExist(eb) {
		return errTwinLedger
	}
	parent, err := fingerprint(filepath.Dir(active.Stored))
	if err != nil || !parent.IsDir {
		return errTwinLedger
	}
	match := func(fp Fingerprint) bool {
		return fp.Device == parent.Device && !fp.IsDir && fp.Inode == active.Print.Inode && fp.Size == active.Print.Size &&
			fp.ModTime.Equal(active.Print.ModTime) && fp.ChangeNS > 0
	}
	switch {
	case eb == nil && match(b) && (ea != nil || !match(a)):
		// The original name might already be occupied by someone else's file.
		active.Stored = active.PendingTo
		active.TwinRestoreNS = b.ChangeNS
	case ea == nil && match(a) && os.IsNotExist(eb):
		if active.Print.ChangeNS != a.ChangeNS {
			active.TwinRestoreNS = a.ChangeNS
		}
		// The process stopped before the rename or rolled it back.
	case os.IsNotExist(ea) && os.IsNotExist(eb):
		// The isolated file left the directory before the final ledger save.
		// Recovery never credits bytes or repeats the requested operation.
		active.Gone = true
	default:
		return errTwinLedger
	}
	active.PendingTo = ""
	e.SortMarker = ""
	e.Note = "上次清理重复下载时中断，已保留余项，未继续删除。"
	e.finish(StateDigested)
	return nil
}

// A controlled rename can advance ctime even on a rollback. An explicit
// restore needs fresh evidence before the move. Keep the historical print
// intact and do not make this exception available to any removal path.
func (env *Env) verifiedTwinRestore(id string, b Bite) (Fingerprint, bool) {
	none := Fingerprint{}
	if b.TwinRestoreNS <= 0 || b.Gone || b.Print.IsDir || b.Print.Path != b.Orig || b.Print.Inode == 0 ||
		b.Print.Device == 0 || b.Print.Tree == "" || !env.insideHome(b.Orig) || !env.validBite(id, b) ||
		env.excludedStored(b.Stored) || !plainPath(b.Stored, false) || !locallyAvailable(b.Stored) {
		return none, false
	}
	ledger, err := loadLedger(env)
	if err != nil {
		return none, false
	}
	var hash string
	for _, v := range ledger.Entries {
		if v.ID != id || v.Kind != KindDuplicate || v.State != StateInStomach || !v.DigestPaused ||
			v.Pending != "" && v.Pending != "spit" || !env.twinRecoveryScope(&v, &b) {
			continue
		}
		for _, record := range v.Bites {
			if !record.Gone && record.Orig == b.Orig && record.Stored == b.Stored && record.TwinRestoreNS == b.TwinRestoreNS &&
				record.Print.Path == b.Orig && record.Print.matches(b.Print) && record.Bytes == b.Bytes {
				if hash != "" {
					return none, false
				}
				hash = v.ContentHash
			}
		}
	}
	if hash == "" {
		return none, false
	}
	home, err := fingerprint(env.Home)
	if err != nil || !home.IsDir {
		return none, false
	}
	want := b.Print
	want.Device = home.Device
	want.ChangeNS = b.TwinRestoreNS
	until := time.Now().Add(20 * time.Second)
	m := measure(b.Stored, until, nil)
	if !m.Complete || m.Links || m.HasUserState || m.Unsafe != "" || m.otherOwner || m.Bytes != b.Bytes ||
		!want.matches(m.Print) {
		return none, false
	}
	if got, ok := contentHash(b.Stored, until); !ok || got != hash {
		return none, false
	}
	d, err := parentDir(env.stomachDir(), b.Stored)
	if err != nil {
		return none, false
	}
	defer d.Close()
	if checkMoveSource(d, b.Stored, want) != nil {
		return none, false
	}
	return m.Print, true
}

// A crash can occur after a verified old-volume restore has succeeded
// but before the spit receipt is saved. Credit only this exact endpoint,
// never a same-named replacement. No data is moved by reconciliation.
func (env *Env) restoredTwinAfterRemount(v *Entry, b Bite) bool {
	if v.Kind != KindDuplicate || v.Pending != "spit" || !v.DigestPaused || b.Gone || b.Print.IsDir ||
		b.Print.Path != b.Orig || b.Print.Inode == 0 || !env.twinRecoveryScope(v, &b) ||
		filepath.Dir(b.PendingTo) != filepath.Dir(b.Orig) || overlaps(v.KeepPath, b.PendingTo) ||
		!plainPath(b.PendingTo, false) || !locallyAvailable(b.PendingTo) || !env.validBite(v.ID, b) {
		return false
	}
	home, err := fingerprint(env.Home)
	if err != nil || !home.IsDir || home.Device == b.Print.Device {
		return false
	}
	until := time.Now().Add(15 * time.Second)
	m := measure(b.PendingTo, until, nil)
	want := b.Print
	want.Device = home.Device
	want.ChangeNS = m.Print.ChangeNS
	if !m.Complete || m.otherOwner || m.Links || m.HasUserState || m.Unsafe != "" || m.Bytes != b.Bytes ||
		m.Print.ChangeNS <= 0 || !want.matches(m.Print) {
		return false
	}
	hash, ok := contentHash(b.PendingTo, until)
	if !ok || hash != v.ContentHash {
		return false
	}
	after, err := fingerprint(b.PendingTo)
	return err == nil && m.Print.sameObject(after) && after.ChangeNS == m.Print.ChangeNS &&
		after.ModTime.Equal(m.Print.ModTime) && after.Size == m.Print.Size
}
