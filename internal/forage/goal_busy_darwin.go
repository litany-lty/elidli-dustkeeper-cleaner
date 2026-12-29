package forage

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"strconv"
	"time"
)

// Unlike a path-only snapshot, these checks can find a writer still
// pointing at the old inode after a rename. Every expected device/inode
// must be visible in this process, with no other visible holder. Do not
// retain process names, arguments or the list of unrelated open files.
func goalOccupant(data []byte, dev int32, want []uint64) (busy, known bool) {
	if len(data) == 0 || len(data) > 1<<20 || len(want) == 0 {
		return
	}
	expected := map[uint64]bool{}
	for _, ino := range want {
		expected[ino] = false
	}
	var pid int
	var device uint64
	for _, field := range bytes.Split(data, []byte{0}) {
		field = bytes.TrimLeft(field, "\n")
		if len(field) == 0 {
			continue
		}
		var err error
		value := string(field[1:])
		switch field[0] {
		case 'p':
			pid, err = strconv.Atoi(value)
			if err != nil || pid <= 0 {
				return false, false
			}
			device = 0
			if pid != os.Getpid() {
				return true, true
			}
		case 'f':
			device = 0
		case 'D':
			device, err = strconv.ParseUint(value, 0, 64)
			if err != nil {
				return false, false
			}
		case 'i':
			ino, err := strconv.ParseUint(value, 10, 64)
			if err != nil || device != uint64(uint32(dev)) || pid != os.Getpid() {
				return false, false
			}
			if _, ok := expected[ino]; !ok {
				return false, false
			}
			expected[ino] = true
		default:
			return false, false
		}
	}
	for _, seen := range expected {
		if !seen {
			return busy, false
		}
	}
	return busy, true
}

func (g *goalScan) onlyUs(paths []string, want []uint64) (bool, bool) {
	if g.photo != nil {
		return g.photo.probe(paths, want)
	}
	if _, real := g.e.Sys.(realSystem); !real {
		for _, p := range paths {
			busy, known := g.e.Sys.Open(p, false)
			if busy || !known {
				return false, known
			}
		}
		return true, true
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	args := append([]string{"-nP", "-w", "-F0pDi", "--"}, paths...)
	cmd := exec.CommandContext(ctx, "/usr/sbin/lsof", args...)
	cmd.WaitDelay = 100 * time.Millisecond
	data, err := cmd.Output()
	if err != nil || ctx.Err() != nil {
		return false, false
	}
	busy, known := goalOccupant(data, g.dev, want)
	if busy {
		return false, true
	}
	return !busy && known, known
}
