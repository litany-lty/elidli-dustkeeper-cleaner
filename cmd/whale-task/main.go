//go:build darwin

// whale-task provides a local, capability-scoped borrowing API. It never
// accepts a command over IPC and never signals a process.
package main

import (
	"encoding/json"
	"fmt"
	"golang.org/x/sys/unix"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func birth(pid int) int64 {
	p, e := unix.SysctlKinfoProc("kern.proc.pid", pid)
	if e != nil || p.Proc.P_pid != int32(pid) || p.Proc.P_stat == 5 || p.Eproc.Ucred.Uid != uint32(os.Getuid()) {
		return 0
	}
	v := p.Proc.P_starttime
	return v.Sec*1000000 + int64(v.Usec)
}
func ancestor(pid int) string {
	var later int64
	for i := 0; i < 24 && pid > 1; i++ {
		p, e := unix.SysctlKinfoProc("kern.proc.pid", pid)
		if e != nil || p.Eproc.Ucred.Uid != uint32(os.Getuid()) || p.Proc.P_pid != int32(pid) {
			break
		}
		t := p.Proc.P_starttime.Sec*1000000 + int64(p.Proc.P_starttime.Usec)
		if t == 0 || (later != 0 && t > later) {
			break
		}
		later = t
		switch strings.ToLower(unix.ByteSliceToString(p.Proc.P_comm[:])) {
		case "codex", "codex app":
			return "Codex"
		case "claude", "claude code":
			return "Claude"
		case "gemini":
			return "Gemini"
		case "cursor":
			return "Cursor"
		}
		pid = int(p.Eproc.Ppid)
	}
	return ""
}
func peer(c *net.UnixConn) int {
	raw, e := c.SyscallConn()
	if e != nil {
		return 0
	}
	pid := 0
	if raw.Control(func(fd uintptr) {
		u, e := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
		if e == nil && u.Uid == uint32(os.Getuid()) {
			pid, _ = unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID)
		}
	}) != nil {
		return 0
	}
	return pid
}
func owned(p string, kind os.FileMode) bool {
	v, e := os.Lstat(p)
	if e != nil || v.Mode().Type() != kind || v.Mode().Perm()&0077 != 0 {
		return false
	}
	s, ok := v.Sys().(*syscall.Stat_t)
	return ok && int(s.Uid) == os.Getuid() && (kind == os.ModeDir || s.Nlink == 1)
}
func folder(create bool) string {
	home, e := os.UserHomeDir()
	if e != nil || !filepath.IsAbs(home) || filepath.Clean(home) != home || os.Getuid() == 0 || os.Getuid() != os.Geteuid() {
		return ""
	}
	root := home
	for _, leaf := range []string{".dustkeeper-pet", "task-host"} {
		root = filepath.Join(root, leaf)
		if create {
			if e := os.Mkdir(root, 0700); e != nil && !os.IsExist(e) {
				return ""
			}
		}
		if !owned(root, os.ModeDir) {
			return ""
		}
	}
	if len(root)+10 > 103 {
		return ""
	}
	return root
}
func privateRead(path string, limit int64) ([]byte, error) {
	if !owned(path, 0) {
		return nil, os.ErrPermission
	}
	f, e := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	v, e := io.ReadAll(io.LimitReader(f, limit+1))
	if int64(len(v)) > limit {
		return nil, os.ErrInvalid
	}
	return v, e
}
func (b *broker) desktop(input io.Reader, output io.Writer) {
	s := lines(input)
	enc := json.NewEncoder(output)
	for s.Scan() {
		op, ok := parse(s.Bytes())
		if !ok || enc.Encode(b.control(op)) != nil {
			break
		}
	}
	b.Lock()
	b.attached = false
	b.revoke(time.Now())
	b.save()
	b.Unlock()
}
func (b *broker) client(c *net.UnixConn) {
	defer c.Close()
	pid := peer(c)
	if pid <= 1 {
		return
	}
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	s := lines(c)
	enc := json.NewEncoder(c)
	if !s.Scan() {
		return
	}
	hello, ok := parse(s.Bytes())
	if !ok {
		return
	}
	_ = c.SetReadDeadline(time.Time{})
	switch hello.Op {
	case "tool":
		b.connectTool(c, pid, hello)
	case "open", "run":
		started := birth(pid)
		if started == 0 {
			return
		}
		o, key := b.open(hello.Name, ancestor(pid))
		if key == "" {
			_ = enc.Encode(reject("not available"))
			return
		}
		defer b.disconnect(key)
		if hello.Op == "run" {
			defer func() {
				for birth(pid) == started {
					time.Sleep(2 * time.Second)
				}
			}()
		}
		if enc.Encode(result{OK: true, ID: o.ID, Token: key}) != nil {
			return
		}
		for s.Scan() {
			op, ok := parse(s.Bytes())
			if !ok {
				_ = enc.Encode(reject("invalid request"))
				return
			}
			if enc.Encode(b.submit(key, op)) != nil {
				return
			}
		}
	case "attach":
		_ = c.SetDeadline(time.Now().Add(10 * time.Second))
		if !s.Scan() {
			return
		}
		op, ok := parse(s.Bytes())
		if ok {
			_ = enc.Encode(b.submit(hello.Token, op))
		}
	case "desktop":
		b.Lock()
		ok := !b.attached && len(b.secret) == 48 && hello.Token == b.secret
		if ok {
			b.attached = true
		}
		b.Unlock()
		if !ok {
			_ = enc.Encode(reject("another controller is active"))
			return
		}
		_ = enc.Encode(result{OK: true})
		// The reconnecting desktop waits for the handshake before writing.
		b.desktop(c, c)
	}
}
func dial(root string) *net.UnixConn {
	if root == "" || !owned(root+"/bus", os.ModeSocket) {
		return nil
	}
	c, e := net.DialUnix("unix", nil, &net.UnixAddr{Name: root + "/bus", Net: "unix"})
	if e != nil {
		return nil
	}
	if peer(c) <= 1 {
		c.Close()
		return nil
	}
	return c
}
func resume(root string) int {
	token, e := privateRead(root+"/controller", 48)
	if e != nil || len(token) != 48 {
		return 2
	}
	c := dial(root)
	if c == nil {
		return 2
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(4 * time.Second))
	if json.NewEncoder(c).Encode(operation{Op: "desktop", Token: string(token)}) != nil {
		return 2
	}
	var a result
	if json.NewDecoder(c).Decode(&a) != nil || !a.OK {
		return 2
	}
	_ = c.SetDeadline(time.Time{})
	go func() { io.Copy(c, os.Stdin); c.CloseWrite() }()
	_, _ = io.Copy(os.Stdout, c)
	return 0
}
func host() int {
	root := folder(true)
	if root == "" {
		return 2
	}
	lock, e := os.OpenFile(root+"/lock", os.O_RDWR|os.O_CREATE|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0600)
	if e != nil {
		return 2
	}
	defer lock.Close()
	if !owned(lock.Name(), 0) {
		return 2
	}
	if unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB) != nil {
		return resume(root)
	}
	b := &broker{root: root, secret: randomID(), rows: map[string]*resource{}, sessions: map[string]owner{}, attached: true}
	if _, e = os.Lstat(root + "/history.json"); !os.IsNotExist(e) {
		data, e := privateRead(root+"/history.json", 2<<20)
		var rows []record
		if e != nil || json.Unmarshal(data, &rows) != nil || !b.restore(rows, time.Now()) || !b.save() {
			return 2
		}
	}
	for _, name := range []string{"controller", "bus"} {
		path := root + "/" + name
		kind := os.FileMode(0)
		if name == "bus" {
			kind = os.ModeSocket
		}
		if _, e := os.Lstat(path); os.IsNotExist(e) {
			continue
		}
		if !owned(path, kind) || os.Remove(path) != nil {
			return 2
		}
	}
	f, e := os.OpenFile(root+"/controller", os.O_WRONLY|os.O_CREATE|os.O_EXCL|unix.O_NOFOLLOW, 0600)
	if e != nil {
		return 2
	}
	defer os.Remove(root + "/controller")
	_, e = f.WriteString(b.secret)
	if f.Close() != nil || e != nil {
		return 2
	}
	l, e := net.ListenUnix("unix", &net.UnixAddr{Name: root + "/bus", Net: "unix"})
	if e != nil {
		return 2
	}
	defer l.Close()
	if os.Chmod(root+"/bus", 0600) != nil {
		return 2
	}
	go b.desktop(os.Stdin, os.Stdout)
	slots := make(chan struct{}, 64)
	go func() {
		for {
			c, e := l.AcceptUnix()
			if e != nil {
				return
			}
			select {
			case slots <- struct{}{}:
				go func() { defer func() { <-slots }(); b.client(c) }()
			default:
				c.Close()
			}
		}
	}()
	for {
		time.Sleep(2 * time.Second)
		b.tick(time.Now())
		b.Lock()
		done := !b.attached && len(b.sessions) == 0
		for _, r := range b.rows {
			if r.worker != nil || r.State == "verifying" {
				done = false
			}
		}
		if done {
			return 0
		}
		b.Unlock()
	}
}
func main() {
	code := 2
	if len(os.Args) >= 2 {
		switch os.Args[1] {
		case "host":
			code = host()
		case "tool":
			code = runTool(os.Args)
		case "worker":
			code = worker()
		case "session", "run", "request":
			code = connect(os.Args[1:])
		default:
			fmt.Fprintln(os.Stderr, "whale-task session NAME | run NAME -- PROGRAM [ARG...] | request")
		}
	}
	if code != 0 {
		fmt.Fprintln(os.Stderr, "任务托管未确认，请在鲸鱼娘中检查。")
	}
	os.Exit(code)
}
func connect(args []string) int {
	c := dial(folder(false))
	if c == nil {
		return 2
	}
	defer c.Close()
	enc := json.NewEncoder(c)
	dec := json.NewDecoder(c)
	request := args[0] == "request"
	if request {
		key := os.Getenv("WHALE_TASK_TOKEN")
		if len(key) != 48 || enc.Encode(operation{Op: "attach", Token: key}) != nil {
			return 2
		}
	} else {
		method := "open"
		if args[0] == "run" {
			method = "run"
		}
		if len(args) < 2 || !label(args[1]) || enc.Encode(operation{Op: method, Name: args[1]}) != nil {
			return 2
		}
		var answer result
		if dec.Decode(&answer) != nil || !answer.OK {
			return 2
		}
		if args[0] == "run" {
			if len(args) < 4 || args[2] != "--" {
				return 2
			}
			// Only the launching client executes the user's foreground command.
			// The broker never sees arguments, environment, output or working files.
			exe, e := exec.LookPath(args[3])
			if e != nil {
				return 2
			}
			fd, e := c.File()
			if e != nil {
				return 2
			}
			defer fd.Close()
			if _, e = unix.FcntlInt(fd.Fd(), unix.F_SETFD, 0); e != nil {
				return 2
			}
			if os.Setenv("WHALE_TASK_TOKEN", answer.Token) != nil {
				return 2
			}
			_ = syscall.Exec(exe, args[3:], os.Environ())
			return 2
		}
		answer.Token = ""
		if json.NewEncoder(os.Stdout).Encode(answer) != nil {
			return 2
		}
	}
	s := lines(os.Stdin)
	for s.Scan() {
		op, ok := parse(s.Bytes())
		if !ok || enc.Encode(op) != nil {
			return 2
		}
		var r result
		if dec.Decode(&r) != nil || json.NewEncoder(os.Stdout).Encode(r) != nil {
			return 2
		}
		if request {
			if r.OK {
				return 0
			}
			return 2
		}
	}
	if s.Err() != nil || request {
		return 2
	}
	return 0
}
