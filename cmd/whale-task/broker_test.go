//go:build darwin

package main

import (
	"bytes"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func freshBroker() (*broker, owner, string, *resource) {
	b := &broker{sessions: map[string]owner{}, rows: map[string]*resource{}, attached: true, ready: true, pulse: time.Now()}
	a, key := b.open("Alpha", "")
	r := &resource{record: record{ID: randomID(), Name: "item", Kind: "slot", Origin: a, Last: a, Owners: []owner{a}, State: "using", Auto: true, Version: 1}, worker: &workerProcess{}, invitations: map[string]time.Time{}}
	b.rows[r.ID] = r
	return b, a, key, r
}
func TestHandoff(t *testing.T) {
	b, _, key, r := freshBroker()
	o, second := b.open("Beta", "")
	if b.submit(second, operation{Op: "get", ID: r.ID}).OK || b.submit(second, operation{Op: "arm", ID: r.ID}).OK {
		t.Fatal("foreign action")
	}
	token := b.submit(key, operation{Op: "share", ID: r.ID}).Token
	if token == "" {
		t.Fatal("missing token")
	}
	b.disconnect(key)
	if r.State != "waiting" || r.Pending != 1 || len(r.Owners) != 0 {
		t.Fatal("lost invitation")
	}
	if !b.submit(second, operation{Op: "borrow", Token: token}).OK || !r.owns(o.ID) || r.Auto || r.Transfers != 1 || r.Pending != 0 {
		t.Fatal("transfer of consent or mismatched user")
	}
	if b.submit(second, operation{Op: "borrow", Token: token}).OK || b.submit(key, operation{Op: "drop", ID: r.ID}).OK {
		t.Fatal("replayed grant")
	}
	if b.control(operation{Op: "arm", ID: r.ID, Version: 1}).OK {
		t.Fatal("stale approval")
	}
	b.disconnect(second)
	if r.State != "idle" || len(r.Owners) != 0 || r.Auto {
		t.Fatal("lost borrower")
	}
}
func TestConcurrentUses(t *testing.T) {
	b, _, key, r := freshBroker()
	b.automatic = true
	token := b.submit(key, operation{Op: "share", ID: r.ID}).Token
	var g sync.WaitGroup
	keys := make(chan string, 8)
	for i := 0; i < 8; i++ {
		g.Add(1)
		go func() {
			defer g.Done()
			_, k := b.open("same label", "")
			if b.submit(k, operation{Op: "borrow", Token: token}).OK {
				keys <- k
			}
		}()
	}
	g.Wait()
	if len(keys) != 1 || len(r.Owners) != 2 {
		t.Fatal("more than one holder")
	}
	b.disconnect(key)
	if len(r.Owners) != 1 || r.State != "using" || !r.Auto {
		t.Fatal("original borrowed share ended another")
	}
	if !b.control(operation{Op: "policy", Ready: false}).OK || r.Auto {
		t.Fatal("pause failed")
	}
	b.disconnect(<-keys)
	if r.Auto {
		t.Fatal("reactivated after pause")
	}
}
func TestJournalIsNotAnAction(t *testing.T) {
	b, _, key, r := freshBroker()
	b.root = t.TempDir()
	invite := b.submit(key, operation{Op: "share", ID: r.ID}).Token
	data, e := os.ReadFile(filepath.Join(b.root, "history.json"))
	if e != nil || len(data) == 0 || bytes.Contains(data, []byte(key)) || bytes.Contains(data, []byte(invite)) {
		t.Fatal("history secret")
	}
	var journal []record
	if json.Unmarshal(data, &journal) != nil {
		t.Fatal("journal")
	}
	restored := &broker{rows: map[string]*resource{}}
	if !restored.restore(journal, time.Now()) {
		t.Fatal("reopen")
	}
	x := restored.rows[r.ID]
	if x.State != "unknown" || x.Auto || x.worker != nil || len(x.Owners) != 0 || x.Pending > 0 {
		t.Fatal("recreated stale authority")
	}
}
func TestRebound(t *testing.T) {
	l, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	now := time.Now()
	r := &resource{record: record{Kind: "preview", Port: l.Addr().(*net.TCPAddr).Port, State: "verifying", PID: 2000000000, Started: 1}, proof: now.Add(-31 * time.Second)}
	b := &broker{}
	b.sample(r, now, true)
	if r.State != "conflict" || r.Reason != "rebound" {
		t.Fatalf("false success: %v", r.State)
	}
	c, e := net.DialTimeout("tcp4", l.Addr().String(), time.Second)
	if e != nil {
		t.Fatal("other listener affected")
	}
	c.Close()
}
func TestNoFalseReceipt(t *testing.T) {
	r := &resource{record: record{Kind: "tool", PID: os.Getpid(), Started: birth(os.Getpid()), State: "verifying"}, proof: time.Now().Add(-60 * time.Second)}
	b := &broker{}
	b.sample(r, time.Now(), true)
	if r.State != "unknown" {
		t.Fatal("live PID counted as returned")
	}
}
func TestConstraints(t *testing.T) {
	for _, op := range []operation{{Kind: "memory", Size: 1 << 29}, {Kind: "preview", Size: 1, Data: []byte("XX")}, {Kind: "process"}, {Kind: "tool"}, {Kind: "slot", Size: 4}} {
		if validAllocation(op) {
			t.Fatal("arbitrary allocation")
		}
	}
	if _, ok := parse([]byte(`{"op":"drop","command":"not allowed"}`)); ok {
		t.Fatal("external instruction")
	}
	if _, ok := parse([]byte(`{"op":"drop"}{}`)); ok {
		t.Fatal("trailing data")
	}
	a := &allocation{version: 4, last: time.Now().Add(-time.Minute)}
	if a.step(operation{Op: "drain", Version: 3}, 0).OK || a.draining {
		t.Fatal("old activity version")
	}
	a.activity()
	if a.step(operation{Op: "drain", Version: a.version}, 0).OK {
		t.Fatal("recent activity")
	}
	a.last = time.Now().Add(-time.Minute)
	a.connections = map[net.Conn]bool{nil: true}
	if a.step(operation{Op: "drain", Version: a.version}, 0).OK {
		t.Fatal("open connection")
	}
}
