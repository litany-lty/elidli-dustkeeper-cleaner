package forage

import (
	"context"
	"errors"
	"time"
)

// One short-lived request from the open desktop session, never an action
// ticket for a file. The existing renewable consent and its history are
// required independently of these narrower limits.
type GuardRequest struct {
	Volume   string `json:"volume"`
	Capacity int64  `json:"capacity"`
	Floor    int64  `json:"floor"`
	Trigger  int64  `json:"trigger"`
	Stop     int64  `json:"stop"`
	Limit    int64  `json:"limit"`
	Began    int64  `json:"began_ms"`
	Issued   int64  `json:"issued_ms"`
	Epoch    string `json:"epoch"`
}

type GuardReceipt struct {
	Before   int64  `json:"before"`
	After    *int64 `json:"after,omitempty"`
	Bytes    int64  `json:"bytes"`
	Count    int    `json:"count"`
	Skipped  int    `json:"skipped"`
	Watching int    `json:"watching"`
	Larger   int    `json:"larger"`
	Reason   string `json:"reason"`
}

type guardReading struct {
	volume         string
	capacity, free int64
}
type guardFence struct {
	request GuardRequest
	ctx     context.Context
	read    func() (guardReading, error)
	now     func() time.Time
	local   func(string) bool
	receipt GuardReceipt
	used    int64
	partial int64
}

func (q GuardRequest) valid(now time.Time, c Config) bool {
	token := c.renewableConsent()
	return q.Volume != "" && len(q.Volume) <= 64 && token != "" && q.Epoch == renewalScope(token) &&
		q.Began > 0 && q.Began <= q.Issued && q.Issued <= now.UnixMilli() &&
		now.UnixMilli()-q.Issued <= 45_000 && now.UnixMilli()-q.Began < 7*86400_000 &&
		q.Floor > 0 && q.Floor <= q.Trigger && q.Trigger <= q.Stop && q.Stop <= q.Capacity &&
		q.Trigger-q.Floor <= 1<<30 && q.Stop-q.Floor <= 2<<30 && q.Limit > 0 && q.Limit <= 2<<30
}

func (f *guardFence) reading() (int64, bool) {
	d, err := f.read()
	return d.free, err == nil && d.volume == f.request.Volume && d.capacity == f.request.Capacity &&
		d.free >= 0 && d.free <= d.capacity
}

// A hit is sticky, even if a new writer immediately consumes the released
// space. The UI must take another sample before scheduling a different pass.
func (f *guardFence) current(c Config) bool {
	if f.receipt.Reason == "" {
		if f.ctx.Err() != nil {
			f.receipt.Reason = "stopped"
		} else if !f.request.valid(f.now(), c) {
			f.receipt.Reason = "revoked"
		}
	}
	return f.receipt.Reason == ""
}

func (f *guardFence) sample(c Config) (int64, bool) {
	if !f.current(c) {
		return 0, false
	}
	free, ok := f.reading()
	if !f.current(c) {
		return 0, false
	}
	switch {
	case !ok:
		f.receipt.Reason = "volume"
	case free >= f.request.Stop:
		f.receipt.Reason = "enough"
	case f.used == 0 && f.partial == 0 && free >= f.request.Trigger:
		f.receipt.Reason = "recovered"
	case f.used >= f.request.Limit:
		f.receipt.Reason = "limit"
	default:
		return free, true
	}
	return 0, false
}

func (f *guardFence) allows(c Config) bool {
	if f == nil {
		return true
	}
	_, ok := f.sample(c)
	return ok
}

// Do not split a large directory to force it into a small allowance.
func (f *guardFence) fits(path string, n int64, c Config) bool {
	if f == nil {
		return true
	}
	free, ok := f.sample(c)
	if !ok {
		return false
	}
	if n <= 0 || n > f.request.Limit-f.used || n > f.request.Stop-free {
		f.receipt.Larger++
		return false
	}
	if !f.local(path) {
		f.receipt.Skipped++
		return false
	}
	// Locality can also block. Re-read both the authorization and
	// volume, then apply the smaller remaining allowance.
	free, ok = f.sample(c)
	if !ok {
		return false
	}
	if n > f.request.Stop-free {
		f.receipt.Larger++
		return false
	}
	f.partial = 0
	return true
}

func (f *guardFence) account(n int64) {
	if f != nil {
		f.used += n
		if n < 0 || f.used > f.request.Limit {
			f.receipt.Reason = "changed"
		}
	}
}

func runGuard(ctx context.Context, e *Env, q GuardRequest, read func() (guardReading, error), local func(string) bool) (*GuardReceipt, error) {
	if !q.valid(e.Now(), e.Config) || ctx.Err() != nil {
		return nil, errors.New("守护授权已变化，请重新核对")
	}
	f := &guardFence{ctx: ctx, request: q, read: read, local: local, now: e.Now}
	before, ok := f.reading()
	if !ok {
		return nil, errors.New("本机数据卷已变化，守护已停止")
	}
	f.receipt.Before = before
	if before >= q.Trigger {
		f.receipt.Reason = "recovered"
		f.receipt.After = &before
		return &f.receipt, nil
	}
	report, err := maintainRenewable(e, 25*time.Second, f)
	if err != nil {
		return nil, err
	}
	if report != nil {
		f.receipt.Count = report.Count
		f.receipt.Bytes = report.Deleted
		f.receipt.Skipped += report.Skipped
		f.receipt.Watching = report.Watching
	}
	if after, ok := f.reading(); ok {
		f.receipt.After = &after
		if f.receipt.Reason == "" && after >= q.Stop {
			f.receipt.Reason = "enough"
		}
	} else {
		f.receipt.Reason = "volume"
	}
	if ctx.Err() != nil {
		f.receipt.Reason = "stopped"
	} else if f.receipt.Skipped > 0 && f.receipt.Reason != "volume" && f.receipt.Reason != "revoked" {
		f.receipt.Reason = "changed"
	}
	if f.receipt.Reason == "" {
		switch {
		case report == nil:
			f.receipt.Reason = "revoked"
		case report.Limited:
			f.receipt.Reason = "limited"
		case report.Deleted == 0:
			f.receipt.Reason = "empty"
		default:
			f.receipt.Reason = "checked"
		}
	}
	return &f.receipt, nil
}
