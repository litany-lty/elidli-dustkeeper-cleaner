package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"dustkeeper/internal/forage"
	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

// Private companion IPC. No general-purpose flag accepts paths, selectors,
// permission tokens or goals. An independent renewable opt-in is mandatory.
// A closed pipe (including application exit) is a stop, not a confirmation.
func desktopGuard(args []string, out, errw io.Writer) int {
	reject := func() int {
		return fail(out, errw, true, errors.New("仅接受鲸鱼娘本轮确认的目标守护请求"))
	}
	if len(args) != 1 || args[0] != "--json" || os.Getenv("DUSTKEEPER_INTERFACE") != "desktop" {
		return reject()
	}
	pipe, err := os.Stdin.Stat()
	if err != nil || pipe.Mode()&os.ModeNamedPipe == 0 {
		return reject()
	}
	parent := os.Getppid()
	image, err := os.Executable()
	if parent <= 1 || err != nil || filepath.Base(image) != "dustkeeper-pet" || filepath.Base(filepath.Dir(image)) != "Resources" {
		return reject()
	}
	info, err := unix.SysctlKinfoProc("kern.proc.pid", parent)
	if err != nil || info == nil || unix.ByteSliceToString(info.Proc.P_comm[:]) != "DustkeeperPet" {
		return reject()
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, 35*time.Second)
	defer cancel()
	// The parent writes one small line before launch and retains the write
	// end. Reject trailing input, an inherited terminal or an ended session.
	fd := int(os.Stdin.Fd())
	if unix.SetNonblock(fd, true) != nil {
		return reject()
	}
	// One atomic write (< PIPE_BUF) precedes exec. Never wait for a missing
	// delimiter or try to assemble a message from several writers.
	var data [512]byte
	n, err := unix.Read(fd, data[:])
	var request forage.GuardRequest
	if err != nil || n < 2 || n >= len(data) || bytes.IndexByte(data[:n], '\n') != n-1 ||
		strictjson.Unmarshal(data[:n], &request, strictjson.Defaults()) != nil {
		return reject()
	}
	active := func() bool {
		if ctx.Err() != nil || os.Getppid() != parent {
			return false
		}
		fds := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
		n, e := unix.Poll(fds, 0)
		return e == nil && n == 0 && fds[0].Revents == 0
	}
	if !active() {
		return reject()
	}
	e, err := forage.NewEnv("")
	if err != nil {
		return reject()
	}
	result, err := forage.GuardRenewable(ctx, e, request, active)
	if err != nil {
		return fail(out, errw, true, errors.New("守护已停，请复核余量、授权和暂存记录"))
	}
	if json.NewEncoder(out).Encode(result) != nil {
		return 1
	}
	return 0
}
