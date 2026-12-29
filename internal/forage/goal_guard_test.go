package forage

import (
	"bytes"
	"context"
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

func guardFixture(t *testing.T) (*fixture, GuardRequest, guardReading) {
	t.Helper()
	f := idleFixture(t)
	grantRenewable(f.env)
	f.python39(renewalSample)
	first := renewAfter(t, f, 0)
	if first == nil || first.Watching != 1 || first.Deleted != 0 {
		t.Fatal(first)
	}
	now := f.env.Now().Add(72 * time.Hour)
	f.env.Now = func() time.Time { return now }
	q := GuardRequest{Volume: "1.2", Capacity: 100 << 30, Floor: 30 << 30, Trigger: 31 << 30, Stop: 32 << 30, Limit: 2 << 30, Began: now.Add(-time.Hour).UnixMilli(), Issued: now.UnixMilli(), Epoch: renewalScope(f.env.Config.renewableConsent())}
	return f, q, guardReading{q.Volume, q.Capacity, q.Floor - 1}
}

func TestGoalGuardRefusesInvalidAuthority(t *testing.T) {
	f, q, d := guardFixture(t)
	for _, edit := range []func(*GuardRequest){
		func(x *GuardRequest) { x.Volume = "" }, func(x *GuardRequest) { x.Epoch = "" }, func(x *GuardRequest) { x.Trigger++ },
		func(x *GuardRequest) { x.Stop++ }, func(x *GuardRequest) { x.Limit++ }, func(x *GuardRequest) { x.Limit = 0 },
		func(x *GuardRequest) { x.Capacity = x.Stop - 1 }, func(x *GuardRequest) { x.Trigger = x.Floor - 1 },
		func(x *GuardRequest) { x.Floor = 0 }, func(x *GuardRequest) { x.Issued -= 46000 }, func(x *GuardRequest) { x.Issued++ },
		func(x *GuardRequest) { x.Began -= 7 * 86400_000 }, func(x *GuardRequest) { x.Began = x.Issued + 1 },
	} {
		p := q
		edit(&p)
		if p.valid(f.env.Now(), f.env.Config) {
			t.Fatal("invalid goal accepted")
		}
	}
	local := func(string) bool { return true }
	bad := d
	bad.volume = "1.3"
	for _, x := range []guardReading{bad, {d.volume, d.capacity + 1, d.free}, {d.volume, d.capacity, -1}, {d.volume, d.capacity, d.capacity + 1}} {
		if _, err := runGuard(context.Background(), f.env, q, func() (guardReading, error) { return x, nil }, local); err == nil {
			t.Fatal(x)
		}
	}
	f.env.Config.AutoRenewableConsent = "C01198D2-A891-4665-ABBA-CA1C7B181656"
	if _, err := runGuard(context.Background(), f.env, q, func() (guardReading, error) { return d, nil }, local); err == nil {
		t.Fatal("new opt-in inherited an old request")
	}
	if !exists(f.p(renewalSample)) {
		t.Fatal("cache missing")
	}
}

func TestGoalGuardConcurrentWriter(t *testing.T) {
	f, q, d := guardFixture(t)
	before, _ := os.ReadFile(f.env.renewalPath())
	stream := f.file("Documents/ChatGPT/art/work/frames/active.exr", 128)
	writer, err := os.OpenFile(stream, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	pattern := bytes.Repeat([]byte("new-frame"), 16384)
	step := make(chan struct{})
	ack := make(chan error)
	go func() {
		for range step {
			_, err := writer.Write(pattern)
			if err == nil {
				err = writer.Sync()
			}
			ack <- err
		}
	}()
	defer close(step)
	writes := 0
	read := func() (guardReading, error) {
		if writes < 6 {
			step <- struct{}{}
			if err := <-ack; err != nil {
				return guardReading{}, err
			}
			writes++
			d.free -= int64(len(pattern))
		}
		return d, nil
	}
	r, err := runGuard(context.Background(), f.env, q, read, func(string) bool { return true })
	if err != nil || r.Count != 1 || r.Bytes <= 0 || r.Bytes > q.Limit || r.After == nil || *r.After >= r.Before || exists(f.p(renewalSample)) {
		t.Fatal(r, err)
	}
	data, err := os.ReadFile(stream)
	if err != nil || writes != 6 || len(data) != 128+len(pattern)*writes || !bytes.Equal(data[128:], bytes.Repeat(pattern, writes)) {
		t.Fatal("active output affected", err)
	}
	after, _ := os.ReadFile(f.env.renewalPath())
	if !bytes.Equal(before, after) {
		t.Fatal("goal altered normal policy observation")
	}
	t.Logf("verified removal %d bytes; writer added %d bytes; simulated free delta %+d bytes", r.Bytes, writes*len(pattern), *r.After-r.Before)
	again, err := runGuard(context.Background(), f.env, q, read, func(string) bool { return true })
	if err != nil || again.Bytes != 0 {
		t.Fatal("duplicate pass", again, err)
	}
}

func TestGoalGuardRevokesBeforeStaging(t *testing.T) {
	for _, kind := range []string{"threshold", "rebound", "midway", "remount", "denied", "cancel", "stale", "stopped", "budget", "detached", "unknown", "new", "in-use", "capacity", "changed", "history", "future"} {
		t.Run(kind, func(t *testing.T) {
			f, q, d := guardFixture(t)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			n := 0
			clock := f.env.Now()
			f.env.Now = func() time.Time { return clock }
			if kind == "denied" {
				if err := writeJSON(f.env.configPath(), f.env.Config); err != nil {
					t.Fatal(err)
				}
				f.env.fromDisk = true
			}
			if kind == "threshold" {
				d.free = q.Trigger
			}
			if kind == "capacity" {
				d.free = q.Trigger - 1
				q.Stop = q.Trigger
			}
			if kind == "budget" {
				q.Limit = 1
			}
			if kind == "new" {
				f.python39(strings.Replace(renewalSample, "runner", "active", 1))
			}
			if kind == "in-use" {
				f.env.Sys = renewProbe{fakeSys: f.sys, busy: true, known: true}
			}
			if kind == "history" {
				if err := os.Remove(f.env.renewalPath()); err != nil {
					t.Fatal(err)
				}
			}
			if kind == "future" {
				now := f.env.Now().Add(-70 * time.Hour)
				f.env.Now = func() time.Time { return now }
				q.Began = now.Add(-time.Hour).UnixMilli()
				q.Issued = now.UnixMilli()
			}
			read := func() (guardReading, error) {
				n++
				if n >= 3 {
					switch kind {
					case "cancel":
						cancel()
					case "rebound":
						if n == 3 {
							d.free = q.Stop
						} else {
							d.free = q.Floor - 1
						}
					case "midway":
						d.free = q.Trigger
					case "remount":
						d.volume = "2.3"
					case "stopped":
						d.free = q.Stop
					case "denied":
						if n == 3 {
							revoked := f.env.Config
							revoked.AutoRenewable = false
							if err := writeJSON(f.env.configPath(), revoked); err != nil {
								t.Fatal(err)
							}
						}
					case "unknown":
						return guardReading{}, errors.New("volume unavailable")
					case "stale":
						clock = clock.Add(time.Minute)
					}
				}
				return d, nil
			}
			r, _ := runGuard(ctx, f.env, q, read, func(path string) bool {
				if kind == "changed" {
					f.python39(strings.Replace(renewalSample, "runner", "new", 1))
				}
				return kind != "detached"
			})
			if kind == "midway" && (n < 3 || r == nil || r.Reason != "recovered") {
				t.Fatal("recovery while probing ignored", n, r)
			}
			if (kind == "denied" || kind == "stale") && (n < 3 || r == nil || r.Reason != "revoked") {
				t.Fatal("revocation not observed", n, r)
			}
			if r != nil && r.Bytes != 0 || !exists(f.p(renewalSample)) {
				t.Fatal(r, n)
			}
		})
	}
}
