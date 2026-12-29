package forage

import (
	"context"
	"fmt"
	"golang.org/x/sys/unix"
	"testing"
)

// The data is entirely synthetic. Only the mount counters come from the host.
func TestGoalGuardUsesRealVolumeOnPrivateFixture(t *testing.T) {
	f, q, _ := guardFixture(t)
	if _, err := goalVolume(f.env); err != nil {
		t.Skip("requires private APFS fixture")
	}
	var fs unix.Statfs_t
	if err := unix.Statfs(f.env.Home, &fs); err != nil {
		t.Fatal(err)
	}
	q.Volume = fmt.Sprintf("%d.%d", fs.Fsid.Val[0], fs.Fsid.Val[1])
	q.Capacity = int64(fs.Blocks) * int64(fs.Bsize)
	q.Floor = int64(fs.Bavail)*int64(fs.Bsize) + (2 << 30)
	q.Trigger = q.Floor
	q.Stop = q.Floor + (256 << 20)
	if q.Stop > q.Capacity {
		t.Skip("test requires more than 2.25 GiB in use")
	}
	for _, linked := range []func() bool{nil, func() bool { return false }} {
		if _, err := GuardRenewable(context.Background(), f.env, q, linked); err == nil || !exists(f.p(renewalSample)) {
			t.Fatal("detached request")
		}
	}
	r, err := GuardRenewable(context.Background(), f.env, q, func() bool { return true })
	if err != nil || r == nil || r.Count != 1 || r.Bytes <= 0 || r.After == nil || exists(f.p(renewalSample)) {
		t.Fatalf("APFS receipt %+v %v", r, err)
	}
	t.Logf("APFS fixture only: %d verified bytes, contemporaneous net %+d bytes", r.Bytes, *r.After-r.Before)
}
