package forage

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"time"
)

// Re-check *after* isolation: a reader can keep an open inode even if the
// name changes and it never takes a flock. Require a positive witness for
// our own descriptor and veto any other visible user process in the app.
// Only match the current file and profile. Never store process or file lists.
func (e *Env) webPinIdle(loc webLocation, name string, f compilerEntry, deadline time.Time) bool {
	if time.Now().After(deadline) {
		return false
	}
	path := filepath.Join(loc.path, name)
	if _, real := e.Sys.(realSystem); !real {
		busy, known := e.Sys.Open(path, false)
		return known && !busy && !e.webBusy(loc, e.webOpen(deadline))
	}
	roots := []string{loc.app}
	if e.profileScripts {
		roots = append(roots, e.splitSupport(loc.app))
	}
	ctx, cancel := context.WithDeadline(context.Background(), minDeadline(deadline, 4*time.Second))
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/sbin/lsof", "-nP", "-w", "-F0pDin", "-u", strconv.Itoa(os.Getuid()))
	cmd.WaitDelay = 100 * time.Millisecond
	out, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return false
	}
	ok := webPinReport(out, roots, path, f.id.Device, f.id.Inode)
	if !ok {
		cancel()
	}
	err = cmd.Wait()
	return err == nil && ctx.Err() == nil && ok
}
func webPinReport(in io.Reader, roots []string, path string, device, inode uint64) bool {
	limited := &io.LimitedReader{R: in, N: 64 << 20}
	input := bufio.NewReaderSize(limited, 64<<10)
	var seen, sameDevice, sameInode bool
	var pid int
	mine := os.Getpid()
	for {
		field, err := input.ReadSlice(0)
		if err == io.EOF {
			return seen && len(bytes.TrimSpace(field)) == 0 && limited.N > 0
		}
		if err != nil || len(field) < 2 {
			return false
		}
		field = bytes.TrimLeft(field[:len(field)-1], "\n")
		if len(field) == 0 {
			return false
		}
		val := field[1:]
		switch field[0] {
		case 'p':
			pid, err = strconv.Atoi(string(val))
			if err != nil || pid <= 0 {
				return false
			}
			sameDevice, sameInode = false, false
		case 'f':
			sameDevice, sameInode = false, false
		case 'D':
			n, err := strconv.ParseUint(string(val), 0, 64)
			sameDevice = err == nil && n == device
		case 'i':
			n, err := strconv.ParseUint(string(val), 10, 64)
			sameInode = err == nil && n == inode
			if sameInode && sameDevice && pid != mine {
				return false
			}
		case 'n':
			if pid <= 0 {
				return false
			}
			if pid == mine {
				if sameDevice && sameInode && bytes.Equal(val, []byte(path)) {
					seen = true
				}
				continue
			}
			if !bytes.HasPrefix(val, []byte("/")) {
				continue
			}
			// Resolve normalisation and case differences only for relevant paths.
			for _, root := range roots {
				if contains(root, string(val)) {
					return false
				}
			}
		default:
			return false
		}
	}
}
