package forage

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"

	"dustkeeper/internal/assess"
)

// Filter while streaming. A timeout, truncation or unavailable lsof never
// establishes idleness. Retain only paths under the requested root.
func visibleHandlesUnder(root string) assess.CommandRunner {
	prefix := []byte("n" + filepath.Clean(root) + "/")
	return func(ctx context.Context, name string, args ...string) ([]byte, error) {
		seen := false
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()
		cmd := exec.CommandContext(ctx, name, append(args, "-u", strconv.Itoa(os.Getuid()))...)
		pipe, err := cmd.StdoutPipe()
		if err != nil {
			return nil, err
		}
		if err = cmd.Start(); err != nil {
			return nil, err
		}
		limited := &io.LimitedReader{R: pipe, N: 64 << 20}
		input := bufio.NewReaderSize(limited, 64<<10)
		var out bytes.Buffer
		for {
			field, err := input.ReadSlice(0)
			if err == io.EOF && len(bytes.TrimSpace(field)) == 0 && limited.N > 0 {
				break
			}
			if err != nil || out.Len() > 2<<20 {
				cancel()
				_ = cmd.Wait()
				return out.Bytes(), errors.New("占用检查未完成")
			}
			field = bytes.TrimLeft(field, "\n")
			if bytes.HasPrefix(field, []byte("n/")) {
				seen = true
			}
			if root == "/private/tmp" && bytes.HasPrefix(field, []byte("n/tmp/")) {
				out.WriteString("n/private")
				out.Write(field[1:])
			} else if bytes.HasPrefix(field, prefix) {
				out.Write(field)
			}
		}
		err = cmd.Wait()
		if !seen {
			return out.Bytes(), errors.New("没有可用的进程占用信息")
		}
		return out.Bytes(), err
	}
}
