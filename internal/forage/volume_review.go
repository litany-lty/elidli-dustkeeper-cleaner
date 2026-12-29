package forage

import (
	"path/filepath"
	"time"
)

// A remount can change st_dev. The tree signature omits device numbers,
// but records every child's name, inode, type, size, link count and times.
// Only audit and an explicit restore may use this ephemeral fingerprint.
// Never rebind the ledger: digest must still fail the original device check.
func (env *Env) verifiedDeviceChange(id string, b Bite) (Fingerprint, bool) {
	want := b.Print
	if b.Gone || b.RestoredTo != "" || want.Path != b.Orig || want.Inode == 0 ||
		want.Device == 0 || want.ChangeNS == 0 || want.ModTime.IsZero() || want.Tree == "" ||
		!env.validBite(id, b) || !plainPath(b.Orig, true) {
		return Fingerprint{}, false
	}
	// parentDir pins the entry directory without following links or crossing
	// mount points below the stomach. The item must be on that same device.
	from, err := parentDir(env.stomachDir(), b.Stored)
	if err != nil {
		return Fingerprint{}, false
	}
	defer from.Close()
	device, err := from.Dev()
	if err != nil || device == 0 || device == want.Device {
		return Fingerprint{}, false
	}
	want.Device = device
	if checkMoveSource(from, b.Stored, want) != nil {
		return Fingerprint{}, false
	}
	rel, err := filepath.Rel(env.Home, b.Orig)
	if err != nil {
		return Fingerprint{}, false
	}
	m := measureTree(b.Stored, time.Now().Add(15*time.Second), nil, cacheFormatFor(rel), nil)
	if !m.Complete || m.Unsafe != "" || m.Links || m.HasUserState || m.UnknownContent ||
		len(m.Repos) != 0 || m.Bytes != b.Bytes || !want.matches(m.Print) ||
		checkMoveSource(from, b.Stored, want) != nil {
		return Fingerprint{}, false
	}
	return m.Print, true
}
