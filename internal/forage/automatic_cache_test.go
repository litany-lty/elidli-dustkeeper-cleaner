package forage

import (
	"testing"
	"time"
)

// No callback or mismatched channel may silently turn the observation
// window into a fresh pressure grant, or the other way round.
func TestAutomaticCacheRequiresIndependentGrant(t *testing.T) {
	f := idleFixture(t)
	grantRenewable(f.env)
	grantRelief(f.env)
	f.python39(renewalSample)
	root := f.p(renewalSample)
	unlock, err := f.env.lock()
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	ledger, err := loadLedger(f.env)
	if err != nil {
		t.Fatal(err)
	}
	always := func() bool { return true }
	eligible := func(renewableProof, int64) bool { return true }
	for _, test := range []struct {
		grant  *autoGrant
		mature func(renewableProof, int64) bool
	}{
		{nil, nil},
		{&autoGrant{id: f.env.Config.renewableConsent(), renew: true}, nil},
		{&autoGrant{id: f.env.Config.reliefConsent(), low: always}, eligible},
		{&autoGrant{id: f.env.Config.renewableConsent(), renew: true, low: always}, eligible},
		{&autoGrant{id: f.env.Config.reliefConsent(), low: always, sorting: &sortPermit{}}, nil},
	} {
		_, r, err := test.grant.releaseCaches(f.env, ledger, f.env.Now(), time.Now().Add(time.Second), test.mature)
		if err == nil || r.DeletedCount != 0 || !exists(root) {
			t.Fatal("mixed grant accepted", r, err)
		}
	}
}
