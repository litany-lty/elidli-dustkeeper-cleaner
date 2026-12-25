package forage

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"dustkeeper/internal/assess"
)

// System wraps the few outside programs forage asks for facts.
type System interface {
	// GitState reports whether dir is a git work tree with work that only
	// exists here (uncommitted changes, commits not on any remote, or no
	// remote at all). ok=false means it is not a git repo or git failed.
	GitState(dir string) (isRepo bool, onlyHere bool, why string)
	// LastUsed is macOS Spotlight's "last opened" date; ok=false if unknown.
	LastUsed(path string) (t time.Time, ok bool)
	Open(path string, dir bool) (busy bool, known bool)
}

type realSystem struct{}

func runQuiet(timeout time.Duration, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.WaitDelay = 100 * time.Millisecond
	for _, item := range os.Environ() {
		if !strings.HasPrefix(item, "GIT_") {
			cmd.Env = append(cmd.Env, item)
		}
	}
	cmd.Env = append(cmd.Env, "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0", "GIT_NO_LAZY_FETCH=1", "LC_ALL=C")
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
	if out, err := runQuiet(10*time.Second, "git", "-C", dir, "-c", "core.fsmonitor=false", "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none"); err != nil {
		return true, true, "git 读不了这个仓库"
	} else if out != "" {
		return true, true, "有没提交的改动"
	}
	remotes, err := runQuiet(10*time.Second, "git", "-C", dir, "remote")
	if err != nil || remotes == "" {
		return true, true, "这个 git 仓库没有远程，代码只在本机"
	}
	// Commits reachable from any local branch but from no remote branch.
	out, err := runQuiet(15*time.Second, "git", "-C", dir, "rev-list", "--count", "HEAD", "--branches", "--tags", "--not", "--remotes")
	if err != nil {
		return true, true, "查不清有没有没推送的提交"
	}
	if n, err := strconv.Atoi(out); err != nil || n < 0 {
		return true, true, "读不清提交状态"
	} else if n > 0 {
		return true, true, "有 " + out + " 个没推送的提交"
	}
	if out, err := runQuiet(10*time.Second, "git", "-C", dir, "stash", "list"); err != nil {
		return true, true, "无法确认 git stash 状态"
	} else if out != "" {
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

func (realSystem) Open(path string, dir bool) (bool, bool) {
	probe := assess.ProbeOpenPath
	if dir {
		probe = assess.ProbeOpenUnder
	}
	obs := probe(context.Background(), path, nil)
	return obs.VisibleMatches > 0, obs.Coverage == "visible_processes_only"
}

// Check every repository in the tree and its ancestors. A failing probe
// for a known .git marker must not turn a repository into an ordinary folder.
func (e *Env) repoRisk(m Measure) string {
	roots := append([]string{}, m.Repos...)
	for p := filepath.Dir(m.Print.Path); e.insideHome(p) || p == e.Home; p = filepath.Dir(p) {
		if strings.EqualFold(filepath.Base(p), ".git") {
			return "仓库内部文件"
		}
		fi, err := os.Lstat(filepath.Join(p, ".git"))
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil || fi.Mode()&os.ModeSymlink != 0 {
			return "无法确认仓库的状态"
		}
		roots = append(roots, p)
	}
	for _, p := range roots {
		isRepo, local, why := e.Sys.GitState(p)
		if !isRepo {
			return "无法确认仓库的状态"
		}
		if local {
			if why == "" {
				why = "可能有仅存于本机的代码"
			}
			return why
		}
	}
	return ""
}

func (e *Env) activityRisk(p string, dir bool, window time.Duration) string {
	if last, known := e.Sys.LastUsed(p); known && e.Now().Sub(last) < window {
		return "最近打开过"
	}
	busy, known := e.Sys.Open(p, dir)
	if busy {
		return "有程序正在使用"
	}
	if !known {
		return "无法确认是否正在使用"
	}
	return ""
}
