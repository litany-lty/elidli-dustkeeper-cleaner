package main

import (
	"errors"
	"io"
)

func desktopGuard(_ []string, out, errw io.Writer) int {
	return fail(out, errw, true, errors.New("仅限本机 macOS 桌面端"))
}
