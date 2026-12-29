//go:build darwin

package main

import (
	"path/filepath"
	"testing"
	"time"
)

func TestBorrowCannotInheritManualApproval(t *testing.T) {
	for _, enableFirst := range []bool{false, true} {
		b, _, a, r := freshBroker()
		r.Auto = false
		b.automatic = enableFirst
		if !b.control(operation{Op: "arm", ID: r.ID, Version: r.Version}).OK || !r.Auto {
			t.Fatal("individual approval refused")
		}
		if !b.control(operation{Op: "policy", Ready: true, Auto: true}).OK {
			t.Fatal("explicit approval for future allocations refused")
		}
		invite := b.submit(a, operation{Op: "share", ID: r.ID}).Token
		b.disconnect(a)
		other, key := b.open("Beta", "")
		if !b.submit(key, operation{Op: "borrow", Token: invite}).OK || !r.owns(other.ID) {
			t.Fatal("handoff failed")
		}
		if r.Auto || !b.automatic {
			t.Error("manual permission transferred to a different borrower")
		}
	}
}

func TestRejectedApprovalCannotReviveAfterWriteFailure(t *testing.T) {
	b, _, _, r := freshBroker()
	b.root = filepath.Join(t.TempDir(), "missing")
	r.Auto = false
	if b.control(operation{Op: "arm", ID: r.ID, Version: r.Version}).OK {
		t.Fatal("unexpected write")
	}
	b.root = t.TempDir()
	if !b.control(operation{Op: "policy", Ready: true}).OK {
		t.Fatal("reconnect")
	}
	if r.Auto || r.passes != 0 {
		t.Fatal("failed approval was silently re-enabled")
	}
}

func TestPulseOnlyRenewsExistingConsent(t *testing.T) {
	b, _, _, r := freshBroker()
	pulse := operation{Op: "pulse", Ready: true, Auto: true}
	r.Auto = false
	if b.control(pulse).OK || b.automatic {
		t.Fatal("heartbeat granted access")
	}
	if !b.control(operation{Op: "policy", Ready: true, Auto: true}).OK || !b.control(pulse).OK {
		t.Fatal("timely renewal did not work")
	}
	r.Auto = true
	r.passes = 3
	b.pulse = time.Now().Add(-20 * time.Second)
	if b.control(pulse).OK || b.automatic || r.Auto || r.passes != 0 {
		t.Fatal("sleep or connection gap restored automatic permission")
	}
	if b.control(pulse).OK || b.automatic {
		t.Fatal("queued pulse renewed after loss")
	}
	if !b.control(operation{Op: "policy", Ready: true, Auto: true}).OK || !b.automatic || r.Auto {
		t.Fatal("fresh opt-in applied retroactively")
	}
}

func TestStoreErrorWithdrawsBeforeNextSample(t *testing.T) {
	b, _, key, r := freshBroker()
	b.automatic = true
	b.root = filepath.Join(t.TempDir(), "missing")
	b.disconnect(key)
	if b.permitted(time.Now()) || r.Auto || b.automatic || !b.dirty {
		t.Fatal("state loss left a previously authorised operation armed")
	}
}

func TestClosedHistoryWithBorrowerIsUnverified(t *testing.T) {
	b, _, _, r := freshBroker()
	r.State = "closed"
	r.PID = 13
	r.Started = 321
	r.Auto = false
	fresh := &broker{rows: map[string]*resource{}}
	if !fresh.restore(b.list(), time.Now()) || fresh.rows[r.ID].State != "unknown" {
		t.Fatal("malformed closed history appeared verified")
	}
}

func TestPauseRetiresUnsentVersion(t *testing.T) {
	b, _, _, r := freshBroker()
	r.Auto = false
	old := operation{Op: "arm", ID: r.ID, Version: r.Version}
	b.control(operation{Op: "policy"})
	b.control(operation{Op: "policy", Ready: true})
	if b.control(old).OK || r.Auto {
		t.Fatal("pre-pause approval accepted after recovery")
	}
}
