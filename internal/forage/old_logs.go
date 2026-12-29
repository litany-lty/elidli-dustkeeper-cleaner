package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"
)

// Logs can be unique diagnostic records. Never select them automatically,
// stage their parent or trust a folder just because it sits under Logs.
var rotatedLog = regexp.MustCompile("(?i)^[^.[:cntrl:]/][^[:cntrl:]/]{0,170}\\.log([.-]([0-9]{1,8}|[0-9]{4}-[0-9]{2}-[0-9]{2}))?(\\.gz)?$")

func (e *Env) oldLog(path string, m Measure, now time.Time) bool {
	base := e.rel("Library", "Logs")
	name := filepath.Base(path)
	if !contains(base, path) || !rotatedLog.MatchString(name) || !m.Complete || m.Print.IsDir || m.Bytes <= 0 ||
		m.Links || m.Unsafe != "" || m.HasUserState || m.otherOwner || m.Newest.IsZero() || now.Sub(m.Newest) < idleReport*24*time.Hour ||
		now.Sub(m.lastChange()) < 72*time.Hour || e.inCheckout(path) {
		return false
	}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return false
	}
	if strings.HasSuffix(strings.ToLower(name), ".gz") {
		f, fp, ok := localReviewFile(path, 4<<30)
		if !ok {
			return false
		}
		defer f.Close()
		var b [3]byte
		n, err := f.ReadAt(b[:], 0)
		if err != nil || n != 3 || b != [3]byte{0x1f, 0x8b, 0x08} || !unchangedLocal(fp) {
			return false
		}
	}
	return true
}

func (f *finder) ruleOldLogs() {
	root := f.env.rel("Library", "Logs")
	deadline := time.Now().Add(f.budget)
	var files []string
	left := 8192
	var walk func(string, int)
	walk = func(dir string, depth int) {
		if left <= 0 || time.Now().After(deadline) || !f.env.canList(dir) || f.env.inCheckout(filepath.Join(dir, "index")) {
			return
		}
		entries, ok := apkEntries(dir, min(left, 4096))
		if !ok {
			return
		}
		left -= len(entries)
		for _, de := range entries {
			if time.Now().After(deadline) {
				return
			}
			if strings.HasPrefix(de.Name(), ".") || !duplicateNameOK(de.Name(), false) {
				continue
			}
			path := filepath.Join(dir, de.Name())
			if de.IsDir() && depth < 2 {
				walk(path, depth+1)
			} else if de.Type().IsRegular() && rotatedLog.MatchString(de.Name()) {
				m := f.measure(path, nil)
				if !f.env.oldLog(path, m, f.now) {
					continue
				}
				if hide, skip := f.env.choices.decision(m.Print, TierMaybe); !hide && !skip {
					files = append(files, path)
				}
			}
		}
	}
	walk(root, 0)
	sort.SliceStable(files, func(i, j int) bool { return f.measure(files[i], nil).Bytes > f.measure(files[j], nil).Bytes })
	files = files[:min(len(files), 64)]
	var total int64
	for _, path := range files {
		total += f.measure(path, nil).Bytes
	}
	if total < lim.logs {
		return
	}
	busy := f.env.busyPaths(files, false, deadline, 72*time.Hour)
	total = 0
	var paths []string
	var newest time.Time
	for _, path := range files {
		if active, ok := busy[path]; !ok || active {
			continue
		}
		m := f.measure(path, nil)
		paths = append(paths, path)
		total += m.Bytes
		if m.Newest.After(newest) {
			newest = m.Newest
		}
	}
	if total >= lim.logs {
		f.add(TierMaybe, KindLogs, "旧日志", fmt.Sprintf("%d 份日志至少 14 天未更新。排查历史问题时可能用到，仅供手动核对，保留目录和其他文件。", len(paths)), paths, total, true, newest)
	}
}
