//go:build darwin

package main

import (
	"encoding/json"
	"golang.org/x/sys/unix"
	"net"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

// The launcher owns the command. Only a *new* child may receive the read
// end on fd 3. EOF requests a cooperative return. The child can defer it
// until its own jobs, writes and user connections finish.
func runTool(args []string) int {
	if len(args) < 5 || args[3] != "--" || !label(args[2]) {
		return 2
	}
	key := os.Getenv("WHALE_TASK_TOKEN")
	if len(key) != 48 {
		return 2
	}
	c := dial(folder(false))
	if c == nil {
		return 2
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(12 * time.Second))
	enc := json.NewEncoder(c)
	if enc.Encode(operation{Op: "tool", Token: key, Name: args[2]}) != nil {
		return 2
	}
	data := make([]byte, 1)
	oob := make([]byte, unix.CmsgSpace(4))
	n, m, _, _, err := c.ReadMsgUnix(data, oob)
	if err != nil || n != 1 || data[0] != 1 {
		return 2
	}
	msgs, e := unix.ParseSocketControlMessage(oob[:m])
	if e != nil || len(msgs) != 1 {
		return 2
	}
	fds, e := unix.ParseUnixRights(&msgs[0])
	if e != nil || len(fds) != 1 {
		return 2
	}
	unix.CloseOnExec(fds[0])
	input := os.NewFile(uintptr(fds[0]), "lifetime")
	defer input.Close()
	cmd := exec.Command(args[4], args[5:]...)
	cmd.ExtraFiles = []*os.File{input}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	for _, v := range os.Environ() {
		if !strings.HasPrefix(v, "WHALE_TASK_TOKEN=") {
			cmd.Env = append(cmd.Env, v)
		}
	}
	cmd.Env = append(cmd.Env, "WHALE_LIFETIME_FD=3")
	if cmd.Start() != nil {
		return 2
	}
	defer cmd.Process.Release()
	if enc.Encode(cmd.Process.Pid) != nil {
		return 2
	}
	var answer result
	if json.NewDecoder(c).Decode(&answer) != nil || !answer.OK {
		return 2
	}
	if json.NewEncoder(os.Stdout).Encode(answer) != nil {
		return 2
	}
	return 0
}

func (b *broker) connectTool(c *net.UnixConn, peerPID int, op operation) {
	if !label(op.Name) {
		return
	}
	b.Lock()
	o, ok := b.sessions[op.Token]
	count := 0
	for _, r := range b.rows {
		if r.worker != nil {
			count++
		}
	}
	if !ok || !b.attached || count >= 24 || len(b.rows) >= 256 {
		b.Unlock()
		return
	}
	in, out, e := os.Pipe()
	if e != nil {
		b.Unlock()
		return
	}
	defer in.Close()
	now := time.Now()
	r := &resource{record: record{ID: randomID(), Kind: "tool", Name: op.Name, Created: now.Unix(), Changed: now.Unix(), State: "starting", Version: 1, Origin: o, Owners: []owner{o}, Last: o}, invitations: map[string]time.Time{}}
	r.Auto = b.automatic && b.permitted(now)
	b.rows[r.ID] = r
	b.dirty = true
	saved := b.save()
	b.Unlock()
	valid := false
	defer func() {
		if !valid {
			out.Close()
			b.Lock()
			r.State = "unknown"
			r.Reason = "interrupted"
			r.change(time.Now())
			b.dirty = true
			b.save()
			b.Unlock()
		}
	}()
	if !saved {
		return
	}
	c.SetDeadline(time.Now().Add(10 * time.Second))
	if _, _, e = c.WriteMsgUnix([]byte{1}, unix.UnixRights(int(in.Fd())), nil); e != nil {
		return
	}
	var pid int
	if json.NewDecoder(c).Decode(&pid) != nil || pid <= 1 {
		return
	}
	p, e := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if e != nil || int(p.Eproc.Ppid) != peerPID || p.Proc.P_pid != int32(pid) || p.Eproc.Pgid != int32(pid) {
		return
	}
	start := birth(pid)
	if start == 0 || start != p.Proc.P_starttime.Sec*1000000+int64(p.Proc.P_starttime.Usec) {
		return
	}
	b.Lock()
	valid = true
	r.worker = &workerProcess{toolPID: pid, toolStart: start, input: out}
	r.PID = pid
	r.Started = start
	r.Auto = r.Auto && b.automatic && b.permitted(time.Now())
	r.refresh(time.Now())
	b.dirty = true
	if !b.save() {
		r.Held = true
		r.Auto = false
		r.Reason = "storage"
	}
	b.Unlock()
	_ = json.NewEncoder(c).Encode(result{OK: true, ID: r.ID})
}

// A missing individual PID probe could mean a permissions failure. Require
// an entire same-user process census and no live foreground-group members.
func toolStatus(pid int, start int64) (gone, clear, known bool) {
	all, err := unix.SysctlKinfoProcSlice("kern.proc.uid", os.Getuid())
	if err != nil || len(all) == 0 {
		return
	}
	hasSelf, alive, peer := false, false, false
	for _, p := range all {
		if int(p.Proc.P_pid) == os.Getpid() {
			hasSelf = true
		}
		if int(p.Proc.P_pid) == pid {
			if p.Proc.P_starttime.Sec*1000000+int64(p.Proc.P_starttime.Usec) != start {
				return false, false, false
			}
			alive = true
		} else if int(p.Eproc.Pgid) == pid || int(p.Eproc.Ppid) == pid {
			peer = true
		}
	}
	if !hasSelf {
		return false, false, false
	}
	return !alive, !peer, true
}
func (w *workerProcess) toolStep(op operation) result {
	gone, clear, known := toolStatus(w.toolPID, w.toolStart)
	if !known || gone {
		return reject("unreadable")
	}
	if !clear {
		if op.Op == "probe" {
			return result{OK: true, Active: 1}
		}
		return reject("active")
	}
	if op.Op == "drain" {
		if w.notified || w.input.Close() != nil {
			return reject("unreadable")
		}
		w.notified = true
	}
	return result{OK: true}
}
