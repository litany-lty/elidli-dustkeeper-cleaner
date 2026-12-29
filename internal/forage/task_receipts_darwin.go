package forage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"golang.org/x/sys/unix"
	"golang.org/x/text/unicode/norm"
)

// This one-way handoff has no path, text or command fields. Only match
// observations independently discovered under the normal local roots.
const taskIndexName = "task-links-v1.json"

var errTaskIndex = errors.New("任务索引已变化、格式不完整或权限异常。请让 Codex 重新生成本机索引。")

type taskIndex struct {
	Version int          `json:"version"`
	At      int64        `json:"at"`
	Salt    string       `json:"salt"`
	Partial *bool        `json:"partial"`
	Threads []taskThread `json:"threads"`
}
type taskHistory struct {
	End    int64 `json:"end"`
	Linked *bool `json:"linked"`
	Final  *bool `json:"final"`
}
type taskThread struct {
	Scratch *taskHistory `json:"scratch,omitempty"`
	Key     string       `json:"key"`
	Base    string       `json:"base"`
	Mark    string       `json:"mark"`
	State   string       `json:"state"`
	Partial *bool        `json:"partial"`
	Events  []taskTurn   `json:"events"`
}
type taskTurn struct {
	batch   int      // volatile ordinal, never accepted on the wire
	Start   int64    `json:"start"`
	End     int64    `json:"end"`
	State   string   `json:"state"`
	Partial *bool    `json:"partial"`
	Work    []string `json:"work"`
	Cited   []string `json:"cited"`
	Outputs []string `json:"outputs"`
}

func (i *taskIndex) token(kind, value string) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(i.Salt+"\x00"+kind+"\x00"+norm.NFC.String(value))))
}
func taskStamp(s *unix.Stat_t) string {
	return fmt.Sprintf("%d:%d:%d:%d:%d", s.Dev, s.Ino, s.Size, s.Mtim.Nano(), s.Ctim.Nano())
}
func (i *taskIndex) fileToken(rel string, s *unix.Stat_t) string {
	return i.token("file", rel+"\x00"+taskStamp(s))
}
func taskDatePart(name string, level int) bool {
	n := 2
	if level == 0 {
		n = 4
	}
	return len(name) == n && strings.Trim(name, "0123456789") == ""
}

func validTaskTokens(values []string, limit int) bool {
	if values == nil || len(values) > limit {
		return false
	}
	seen := map[string]bool{}
	for _, s := range values {
		if !taskHash(s) || seen[s] {
			return false
		}
		seen[s] = true
	}
	return true
}
func taskHash(s string) bool { return len(s) == 64 && strings.Trim(s, "0123456789abcdef") == "" }
func (i *taskIndex) valid(now int64) bool {
	if i.Version != 1 || i.At <= 0 || i.At > now || i.Partial == nil || len(i.Salt) != 32 || !taskHash(i.Salt+i.Salt) || len(i.Threads) == 0 || len(i.Threads) > 1024 {
		return false
	}
	n := 0
	seen := map[string]bool{}
	for _, t := range i.Threads {
		if !taskHash(t.Key) || seen[t.Key] || t.Partial == nil || t.Events == nil || t.Base != "" && !taskHash(t.Base) || t.Mark != "" && !taskHash(t.Mark) {
			return false
		}
		seen[t.Key] = true
		if s := t.Scratch; s != nil && (s.Linked == nil || s.Final == nil || s.End < 0 || s.End > i.At) {
			return false
		}
		switch t.State {
		case "busy", "ended", "stopped", "unknown":
		default:
			return false
		}
		for _, e := range t.Events {
			n++
			if n > 12000 || t.Base == "" || e.Start <= 0 || e.End < e.Start || e.End > i.At || e.Partial == nil || !validTaskTokens(e.Work, 512) || !validTaskTokens(e.Cited, 512) || !validTaskTokens(e.Outputs, 128) {
				return false
			}
			switch e.State {
			case "delivery", "answer", "unfinished", "stopped":
			default:
				return false
			}
		}
	}
	return true
}

func readTaskIndex(path string, now int64) (*taskIndex, error) {
	idx, _, err := readObservation(path, 4<<20, 0077, errTaskIndex, func(v taskIndex) bool { return v.valid(now) })
	if err != nil {
		return nil, err
	}
	return &idx, nil
}

// These layouts contain year/month/day components. Listing a session
// directory never authorizes opening its files. A stale parent or incomplete
// enumeration cannot prove that a task is quiet.
func (w *taskWalk) dated(root string, depth int, n *int, limit int, visit func(*localDirectory, string)) bool {
	if w.stop() || *n > limit || !w.folder(root) {
		return false
	}
	dir, err := (directoryScope{dev: w.g.dev, forbidMode: 0022}).read(root, nil, 0)
	if err != nil {
		return false
	}
	defer dir.Close()
	complete := true
	for name := range dir.entries(256, w.stop) {
		*n++
		if *n > limit || w.stop() {
			return false
		}
		if depth == 3 {
			visit(dir, name)
		} else if taskDatePart(name, depth) && !w.dated(filepath.Join(root, name), depth+1, n, limit, visit) {
			complete = false
		}
	}
	return dir.err == nil && complete
}

var taskLogName = regexp.MustCompile(`^rollout-[0-9T:-]+-([0-9a-f-]{36})\.jsonl(?:\.zst)?$`)

// Compare file identities only. Session data, including compressed logs, is
// never opened. Rotation, duplicates, newer writes or missing metadata veto
// the quiet ranking. Nothing here grants the app access to chat transcripts.
func (w *taskWalk) marks() map[string]string {
	found := map[string]string{}
	idx, g := w.idx, &w.g
	if idx.At == 0 {
		return found
	}
	root := g.e.rel(".codex")
	if protectedBy(g.e.userAvoid, root, false) || !plainPath(root, false) || !g.e.eligibleFolder(root, g.dev) {
		return found
	}
	wanted := map[string]bool{}
	for _, t := range idx.Threads {
		wanted[t.Key] = true
	}
	n := 0
	visit := func(d *localDirectory, name string) {
		m := taskLogName.FindStringSubmatch(name)
		if m == nil {
			return
		}
		key := idx.token("thread", m[1])
		if !wanted[key] {
			return
		}
		_, prior := found[key]
		found[key] = ""
		if prior || protectedBy(g.e.userAvoid, filepath.Join(d.path, name), false) {
			return
		}
		st, err := d.member(name)
		if err == nil && st.Mode&unix.S_IFMT == unix.S_IFREG && st.Size > 0 && st.Nlink == 1 && st.Mtim.Sec <= idx.At {
			found[key] = idx.token("mark", taskStamp(&st))
		}
	}
	for _, layout := range []struct {
		dir   string
		depth int
	}{{"sessions", 0}, {"archived_sessions", 3}} {
		path := filepath.Join(root, layout.dir)
		if _, err := os.Lstat(path); os.IsNotExist(err) {
			continue
		}
		if !w.dated(path, layout.depth, &n, 100000, visit) {
			return nil
		}
	}
	return found
}
