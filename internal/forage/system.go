package forage

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// System wraps the few outside programs forage asks for facts.
type System interface {
	// GitState reports whether dir is a git work tree with work that only
	// exists here (uncommitted changes, commits not on any remote, or no
	// remote at all). ok=false means it is not a git repo or git failed.
	GitState(dir string) (isRepo bool, onlyHere bool, why string)
	// LastUsed is macOS Spotlight's "last opened" date; ok=false if unknown.
	LastUsed(path string) (t time.Time, ok bool)
}

type realSystem struct{}

func runQuiet(timeout time.Duration, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0", "LC_ALL=C")
	out, err := cmd.Output()
	return strings.TrimSpace(string(out)), err
}

func (realSystem) GitState(dir string) (bool, bool, string) {
	if _, err := os.Lstat(filepath.Join(dir, ".git")); err != nil {
		return false, false, ""
	}
	if _, err := exec.LookPath("git"); err != nil {
		return true, true, "装了 git 才能确认有没有没推送的代码"
	}
	if out, err := runQuiet(10*time.Second, "git", "-C", dir, "status", "--porcelain"); err != nil {
		return true, true, "git 读不了这个仓库"
	} else if out != "" {
		return true, true, "有没提交的改动"
	}
	remotes, err := runQuiet(10*time.Second, "git", "-C", dir, "remote")
	if err != nil || remotes == "" {
		return true, true, "这个 git 仓库没有远程，代码只在本机"
	}
	// Commits reachable from any local branch but from no remote branch.
	out, err := runQuiet(15*time.Second, "git", "-C", dir, "rev-list", "--count", "--branches", "--not", "--remotes")
	if err != nil {
		return true, true, "查不清有没有没推送的提交"
	}
	if n, _ := strconv.Atoi(out); n > 0 {
		return true, true, "有 " + out + " 个没推送的提交"
	}
	if out, _ := runQuiet(10*time.Second, "git", "-C", dir, "stash", "list"); out != "" {
		return true, true, "有 git stash 没处理"
	}
	return true, false, ""
}

func (realSystem) LastUsed(path string) (time.Time, bool) {
	if runtime.GOOS != "darwin" {
		return time.Time{}, false
	}
	out, err := runQuiet(5*time.Second, "mdls", "-raw", "-name", "kMDItemLastUsedDate", path)
	if err != nil || out == "" || out == "(null)" {
		return time.Time{}, false
	}
	t, err := time.Parse("2006-01-02 15:04:05 -0700", out)
	if err != nil {
		return time.Time{}, false
	}
	return t, true
}
