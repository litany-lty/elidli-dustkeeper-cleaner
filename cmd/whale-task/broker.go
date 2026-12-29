//go:build darwin

package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
)

type owner struct {
	ID     string `json:"id"`
	Alias  string `json:"alias"`
	Source string `json:"source"`
}
type record struct {
	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Kind      string  `json:"kind"`
	Size      int     `json:"size"`
	Port      int     `json:"port"`
	PID       int     `json:"pid"`
	Started   int64   `json:"started"`
	Created   int64   `json:"created"`
	Changed   int64   `json:"changed"`
	State     string  `json:"state"`
	Version   uint64  `json:"version"`
	Auto      bool    `json:"auto"`
	Held      bool    `json:"held"`
	Origin    owner   `json:"origin"`
	Owners    []owner `json:"owners"`
	Last      owner   `json:"last"`
	Transfers int     `json:"transfers"`
	Pending   int     `json:"pending"`
	Active    int     `json:"active"`
	Quiet     int     `json:"quiet"`
	Due       int64   `json:"due"`
	Reason    string  `json:"reason"`
}
type resource struct {
	record
	worker                   *workerProcess
	invitations              map[string]time.Time
	since, proof, lastSample time.Time
	reading                  uint64
	passes                   int
	oneOff                   bool
}
type broker struct {
	sync.Mutex
	root, secret               string
	rows                       map[string]*resource
	sessions                   map[string]owner
	attached, ready, automatic bool
	pulse                      time.Time
	dirty                      bool
}

func randomID() string {
	var v [24]byte
	if _, err := rand.Read(v[:]); err != nil {
		panic("no entropy")
	}
	return hex.EncodeToString(v[:])
}
func label(v string) bool {
	if len(v) == 0 || len(v) > 90 || strings.TrimSpace(v) != v {
		return false
	}
	for _, c := range v {
		if !unicode.IsLetter(c) && !unicode.IsDigit(c) && !strings.ContainsRune(" ._-·（）()", c) {
			return false
		}
	}
	return true
}
func (r *resource) owns(id string) bool {
	for _, o := range r.Owners {
		if o.ID == id {
			return true
		}
	}
	return false
}
func (r *resource) live() bool {
	return r.State == "using" || r.State == "waiting" || r.State == "idle"
}
func (r *resource) change(now time.Time) {
	r.Version++
	r.Changed = now.Unix()
	r.Quiet = 0
	r.since = time.Time{}
	r.passes = 0
}
func (r *resource) refresh(now time.Time) {
	r.change(now)
	r.Pending = len(r.invitations)
	switch {
	case len(r.Owners) > 0 || r.Active > 0:
		r.State = "using"
	case r.Pending > 0:
		r.State = "waiting"
	default:
		r.State = "idle"
	}
}
func (r *resource) leave(id string, now time.Time) {
	for i, o := range r.Owners {
		if o.ID == id {
			r.Owners = append(r.Owners[:i], r.Owners[i+1:]...)
			if r.live() {
				r.refresh(now)
			} else {
				r.change(now)
			}
			return
		}
	}
}
func (b *broker) list() []record {
	out := make([]record, 0, len(b.rows))
	for _, r := range b.rows {
		v := r.record
		v.Owners = append([]owner{}, v.Owners...)
		out = append(out, v)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Created == out[j].Created {
			return out[i].ID < out[j].ID
		}
		return out[i].Created > out[j].Created
	})
	return out
}

// A failed journal, a desktop disconnect and an expired heartbeat all end
// the same grant. Existing borrows and invitations are independent of it.
func (b *broker) revoke(now time.Time) {
	wasActive := b.ready || b.automatic
	b.ready, b.automatic = false, false
	for _, r := range b.rows {
		if (r.live() || r.State == "starting") && (wasActive || r.Auto || r.passes > 0) {
			r.Auto = false
			r.change(now)
			b.dirty = true
		}
	}
}

func (b *broker) save() (saved bool) {
	if b.root == "" || !b.dirty {
		return true
	}
	defer func() {
		if !saved {
			b.revoke(time.Now())
		}
	}()
	f, e := os.CreateTemp(b.root, ".state-")
	if e != nil {
		return false
	}
	defer os.Remove(f.Name())
	ok := json.NewEncoder(f).Encode(b.list()) == nil && f.Sync() == nil
	if f.Close() != nil || !ok || os.Rename(f.Name(), filepath.Join(b.root, "history.json")) != nil {
		return false
	}
	b.dirty = false
	return true
}
func (b *broker) restore(rows []record, now time.Time) bool {
	if len(rows) > 256 {
		return false
	}
	for _, old := range rows {
		if len(old.ID) != 48 || !label(old.Name) || b.rows[old.ID] != nil {
			return false
		}
		// A historical record can never recreate a worker, a permission, or a target.
		closed := old.State == "closed" && old.PID > 1 && old.Started > 0 && old.Version > 0 &&
			old.Pending == 0 && old.Active == 0 && len(old.Owners) == 0 && !old.Auto && !old.Held && old.Reason == ""
		if !closed && old.State != "conflict" {
			old.State = "unknown"
			old.Reason = "interrupted"
			old.Owners = []owner{}
			old.Pending = 0
			old.Auto = false
			old.Changed = now.Unix()
			old.Due = 0
		}
		b.rows[old.ID] = &resource{record: old}
	}
	b.dirty = true
	return true
}
func (b *broker) permitted(now time.Time) bool {
	return b.attached && b.ready && !b.pulse.IsZero() && elapsed(now, b.pulse, 15*time.Second)
}
func elapsed(now, then time.Time, limit time.Duration) bool {
	diff := now.Sub(then)
	drift := now.Round(0).Sub(then.Round(0)) - diff
	return diff >= 0 && diff <= limit && drift < 2*time.Second && drift > -2*time.Second
}
func (b *broker) open(name, source string) (owner, string) {
	b.Lock()
	defer b.Unlock()
	if !label(name) || len(b.sessions) >= 48 || !b.attached {
		return owner{}, ""
	}
	id, key := randomID(), randomID()
	o := owner{id, name, source}
	b.sessions[key] = o
	return o, key
}
func (b *broker) disconnect(key string) {
	b.Lock()
	defer b.Unlock()
	o, ok := b.sessions[key]
	if !ok {
		return
	}
	delete(b.sessions, key)
	for _, r := range b.rows {
		if r.owns(o.ID) {
			r.leave(o.ID, time.Now())
			b.dirty = true
		}
	}
	b.save()
}
func (b *broker) create(op operation, o owner) result {
	if !label(op.Name) || !validAllocation(op) || len(b.rows) >= 256 || !b.attached {
		return reject("invalid or full")
	}
	count, size := 0, op.Size
	for _, r := range b.rows {
		if r.worker != nil {
			count++
			size += r.Size
		}
		if op.Kind == "slot" && r.Kind == "slot" && r.Name == op.Name && r.State != "closed" {
			return reject("reserved")
		}
	}
	if count >= 24 || size > 96<<20 {
		return reject("capacity")
	}
	id := randomID()
	now := time.Now()
	r := &resource{record: record{ID: id, Name: op.Name, Kind: op.Kind, Size: op.Size, Created: now.Unix(), Changed: now.Unix(), Origin: o, Last: o, Owners: []owner{o}, State: "starting", Version: 1}, invitations: map[string]time.Time{}}
	b.rows[id] = r
	b.dirty = true
	if !b.save() {
		delete(b.rows, id)
		return reject("history unavailable")
	}
	w, response := startWorker(operation{Op: "create", Kind: op.Kind, Size: op.Size, Data: op.Data})
	if w == nil {
		delete(b.rows, id)
		b.dirty = true
		b.save()
		return response
	}
	r.worker = w
	r.PID = w.cmd.Process.Pid
	r.Started = birth(r.PID)
	r.Port = response.Port
	r.reading = response.Version
	r.Auto = b.automatic && b.permitted(time.Now())
	r.refresh(time.Now())
	b.dirty = true
	if !b.save() {
		r.Auto = false
		r.Held = true
		r.Reason = "storage"
	}
	return result{OK: true, ID: id, Port: r.Port}
}

// Only the owning session can access contents. An invitation is deliberately
// separate from both the display ID and the session credential.
func (b *broker) submit(key string, op operation) result {
	b.Lock()
	defer b.Unlock()
	o, ok := b.sessions[key]
	if !ok {
		return reject("session ended")
	}
	now := time.Now()
	if op.Op == "create" {
		return b.create(op, o)
	}
	if op.Op == "borrow" {
		for _, r := range b.rows {
			deadline, ok := r.invitations[op.Token]
			if !ok || !r.live() || !now.Before(deadline) || r.owns(o.ID) || len(r.Owners) >= 16 {
				continue
			}
			delete(r.invitations, op.Token)
			r.Owners = append(r.Owners, o)
			r.Transfers++
			// One-off desktop permission does not follow a new borrower.
			r.Auto = r.Auto && !r.oneOff && b.automatic && b.permitted(now)
			r.Last = o
			r.Due = 0
			r.refresh(now)
			b.dirty = true
			if !b.save() {
				r.Auto = false
				r.Held = true
				r.Reason = "storage"
			}
			return result{OK: true, ID: r.ID, Port: r.Port}
		}
		return reject("invalid invitation")
	}
	r := b.rows[op.ID]
	if r == nil || !r.live() || r.worker == nil || !r.owns(o.ID) {
		return reject("no active borrow")
	}
	reply := result{OK: true, ID: r.ID, Port: r.Port}
	switch op.Op {
	case "drop":
		r.leave(o.ID, now)
	case "share":
		if len(r.invitations) >= 8 {
			return reject("too many invitations")
		}
		reply.Token = randomID()
		r.invitations[reply.Token] = now.Add(5 * time.Minute)
		r.refresh(now)
	case "get", "put":
		if r.Kind == "slot" || r.Kind == "tool" {
			return reject("not storage")
		}
		got := r.worker.call(operation{Op: op.Op, Data: op.Data})
		if !got.OK {
			if got.Error != "write failed" {
				r.Auto = false
				r.Held = true
				r.Reason = "unreadable"
				r.change(now)
				b.dirty = true
			}
			return got
		}
		r.reading = got.Version
		reply.Data = got.Data
		return reply
	default:
		return reject("unsupported operation")
	}
	b.dirty = true
	b.save()
	return reply
}
func (b *broker) control(op operation) result {
	b.Lock()
	defer b.Unlock()
	now := time.Now()
	switch op.Op {
	case "pulse":
		if !op.Ready || !op.Auto || !b.automatic || !b.permitted(now) {
			b.revoke(now)
			b.save()
			return reject("approval expired")
		}
		b.pulse = now
	case "policy":
		if !op.Ready || !b.permitted(now) || (b.automatic && !op.Auto) {
			b.revoke(now)
		}
		b.pulse = now
		b.ready = op.Ready
		b.automatic = op.Ready && op.Auto
	case "status":
	case "arm", "keep", "later", "forget":
		r := b.rows[op.ID]
		if r == nil || op.Version != r.Version {
			return reject("stale")
		}
		switch op.Op {
		case "forget":
			if r.worker != nil || (r.State != "closed" && r.State != "unknown" && r.State != "conflict") {
				return reject("still open")
			}
			delete(b.rows, r.ID)
		case "later":
			r.Due = now.Add(30 * time.Minute).Unix()
			if r.live() {
				r.Auto = false
			}
			r.change(now)
		default:
			if !r.live() || (op.Op == "arm" && (r.worker == nil || !b.permitted(now))) {
				return reject("protected")
			}
			r.Auto = op.Op == "arm"
			r.oneOff = r.Auto
			r.Held = op.Op == "keep"
			r.Due = 0
			r.refresh(now)
		}
		b.dirty = true
	default:
		return reject("unsupported control")
	}
	if !b.save() {
		return reject("history unavailable")
	}
	return result{OK: true, Rows: b.list()}
}
func (b *broker) tick(now time.Time) {
	b.Lock()
	defer b.Unlock()
	if now.Before(b.pulse) {
		now = time.Now()
	}
	allow := b.permitted(now)
	for _, r := range b.rows {
		old := r.Version
		b.sample(r, now, allow)
		if r.Version != old {
			b.dirty = true
		}
	}
	b.save()
}
func (b *broker) sample(r *resource, now time.Time, allow bool) {
	if r.worker != nil {
		if exited, clean := r.worker.exit(); exited {
			r.worker.dispose()
			r.worker = nil
			r.Auto = false
			r.change(now)
			if r.State != "draining" || !clean || r.Started == 0 {
				r.State = "unknown"
				r.Reason = "unexpectedExit"
				return
			}
			// Wait is the kernel's receipt for this exact child. The independent bind
			// check rejects a service that has reclaimed the same endpoint.
			if !portFree(r.Port) {
				r.State = "conflict"
				r.Reason = "rebound"
				return
			}
			r.State = "verifying"
			r.proof = now
			return
		}
	}
	switch r.State {
	case "verifying", "closed":
		if r.proof.IsZero() {
			return
		}
		if now.Sub(r.proof) > 5*time.Minute && r.State == "closed" {
			r.proof = time.Time{}
			return
		}
		if r.State == "closed" && now.Sub(r.lastSample) < time.Minute {
			return
		}
		if r.State == "verifying" && now.Sub(r.proof) < proofGap {
			return
		}
		r.lastSample = now
		gone, clear, known := toolStatus(r.PID, r.Started)
		if !known || !gone || !clear {
			r.State = "unknown"
			r.Reason = "recheck"
			r.change(now)
			return
		}
		if !portFree(r.Port) {
			r.State = "conflict"
			r.Reason = "rebound"
			r.change(now)
			return
		}
		if r.State == "verifying" {
			if !elapsed(now, r.proof, 90*time.Second) {
				r.proof = now
				return
			}
			if now.Sub(r.proof) >= proofGap {
				r.State = "closed"
				r.change(now)
			}
		}
		return
	case "draining":
		if now.Unix()-r.Changed >= 30 {
			r.State = "unknown"
			r.Reason = "timeout"
			r.change(now)
		}
		return
	}
	if !r.live() || r.worker == nil {
		return
	}
	for token, expiry := range r.invitations {
		if !now.Before(expiry) {
			delete(r.invitations, token)
			r.refresh(now)
		}
	}
	if !allow || (!r.lastSample.IsZero() && !elapsed(now, r.lastSample, 10*time.Second)) {
		if r.Auto || r.passes > 0 {
			r.Auto = false
			r.refresh(now)
		}
		r.lastSample = now
		if !allow {
			return
		}
	}
	if !r.lastSample.IsZero() && now.Sub(r.lastSample) < time.Second {
		return
	}
	r.lastSample = now
	if len(r.Owners) > 0 || len(r.invitations) > 0 {
		return
	}
	probe := r.worker.call(operation{Op: "probe"})
	if !probe.OK || r.Started == 0 || birth(r.PID) != r.Started {
		if r.Held && r.Reason == "unreadable" && !r.Auto {
			return
		}
		r.Held = true
		r.Auto = false
		r.Reason = "unreadable"
		r.refresh(now)
		return
	}
	if r.reading != probe.Version || r.Active != probe.Active {
		r.reading = probe.Version
		r.Active = probe.Active
		r.refresh(now)
		return
	}
	if r.Active != 0 {
		return
	}
	if r.passes == 0 {
		r.since = now
	}
	r.passes++
	r.Quiet = int(now.Sub(r.since) / time.Second)
	if !r.Auto || r.Held || r.passes < 3 || now.Sub(r.since) < grace || !b.permitted(time.Now()) {
		return
	}
	r.State = "draining"
	r.Reason = ""
	r.Auto = false
	r.change(now)
	b.dirty = true
	if !b.save() {
		r.Held = true
		r.Reason = "storage"
		r.refresh(now)
		return
	}
	if !b.permitted(time.Now()) {
		r.refresh(now)
		return
	}
	reply := r.worker.call(operation{Op: "drain", Version: r.reading})
	if !reply.OK {
		if reply.Error == "active" {
			r.Auto = !r.oneOff && b.automatic && b.permitted(time.Now())
			r.refresh(now)
			return
		}
		r.State = "unknown"
		r.Reason = "timeout"
	}
}
