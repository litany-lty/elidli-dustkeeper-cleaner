package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"dustkeeper/internal/forage"
	"golang.org/x/sys/unix"
)

func droppedFile(t *testing.T, path string) map[string]any {
	t.Helper()
	var st, parent unix.Stat_t
	if unix.Lstat(path, &st) != nil || unix.Lstat(filepath.Dir(path), &parent) != nil {
		t.Fatal("missing synthetic source")
	}
	return map[string]any{
		"path": path, "device": uint64(uint32(st.Dev)), "inode": st.Ino,
		"changed_ns": st.Ctim.Nano(), "modified_ns": st.Mtim.Nano(),
		"parent_device": uint64(uint32(parent.Dev)), "parent_inode": parent.Ino,
	}
}

func droppedPayload(t *testing.T, files ...map[string]any) []byte {
	t.Helper()
	data, err := json.Marshal(files)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func runDesktopFeed(t *testing.T, body []byte, flags ...string) (int, []byte) {
	t.Helper()
	if len(flags) == 0 {
		flags = []string{"--json", "--snapshot", "--confirm"}
	}
	return pipeFeed(t, body, append([]string{"feed"}, flags...)...)
}

func pipeFeed(t *testing.T, body []byte, args ...string) (int, []byte) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	if _, err := w.Write(body); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	stdin := os.Stdin
	os.Stdin = r
	defer func() { os.Stdin = stdin }()
	var out, stderr bytes.Buffer
	code := run(args, &out, &stderr)
	return code, out.Bytes()
}

func TestDesktopFeedSnapshotRoundTrip(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("DUSTKEEPER_INTERFACE", "desktop")
	var files []map[string]any
	for i, rel := range []string{"Downloads/first/name", "Downloads/first/other", "Downloads/second/name"} {
		path := syntheticFile(t, home, rel, i+32)
		files = append(files, droppedFile(t, path))
	}
	code, body := runDesktopFeed(t, droppedPayload(t, files...))
	var result forage.EatResult
	if code != 0 || json.Unmarshal(body, &result) != nil || result.BatchID == "" || len(result.Eaten) != len(files) || len(result.Skipped) != 0 || bytes.Contains(body, []byte("parent_inode")) {
		t.Fatalf("bad staging receipt %d %s", code, body)
	}
	for i, file := range files {
		if _, err := os.Lstat(file["path"].(string)); !os.IsNotExist(err) || !result.Eaten[i].DigestPaused {
			t.Fatal("desktop item must be staged with permanent deletion paused")
		}
	}
	var restored struct{ Entries []forage.Entry }
	invoke(t, home, &restored, "spit", "--batch", result.BatchID)
	if len(restored.Entries) != len(files) {
		t.Fatal("incomplete restore")
	}
	for i, file := range files {
		data, err := os.ReadFile(file["path"].(string))
		if err != nil || !bytes.Equal(data, bytes.Repeat([]byte{'a'}, i+32)) {
			t.Fatal("wrong file after restore", err)
		}
	}
}

func TestDesktopFeedRejectsStaleBatch(t *testing.T) {
	for _, change := range []string{"replaced", "rewritten", "parent", "symlink", "missing"} {
		t.Run(change, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("HOME", home)
			t.Setenv("DUSTKEEPER_INTERFACE", "desktop")
			first := syntheticFile(t, home, "Downloads/first", 17)
			last := syntheticFile(t, home, "Downloads/folder/last", 19)
			dir := filepath.Dir(last)
			a, b := droppedFile(t, first), droppedFile(t, last)
			must := func(err error) {
				t.Helper()
				if err != nil {
					t.Fatal(err)
				}
			}
			switch change {
			case "replaced":
				must(os.Rename(last, last+".old"))
				must(os.WriteFile(last, bytes.Repeat([]byte{'a'}, 19), 0600))
			case "rewritten":
				time.Sleep(2 * time.Millisecond)
				must(os.WriteFile(last, bytes.Repeat([]byte{'b'}, 19), 0600))
				old := time.Unix(0, b["modified_ns"].(int64))
				must(os.Chtimes(last, old, old))
				if b["changed_ns"] == droppedFile(t, last)["changed_ns"] {
					t.Fatal("fixture needs a new ctime")
				}
			case "parent":
				must(os.Rename(dir, dir+".old"))
				must(os.Mkdir(dir, 0700))
				must(os.Rename(filepath.Join(dir+".old", "last"), last))
				// Even with every leaf field current, the old parent cannot authorize a move.
				b["changed_ns"] = droppedFile(t, last)["changed_ns"]
			case "symlink":
				must(os.Rename(last, last+".old"))
				must(os.Symlink(last+".old", last))
				b = droppedFile(t, last)
			case "missing":
				must(os.Rename(last, last+".old"))
			}
			code, body := runDesktopFeed(t, droppedPayload(t, a, b))
			if code == 0 || bytes.Contains(body, []byte(home)) {
				t.Fatal("accepted or disclosed stale batch", string(body))
			}
			if _, err := os.Lstat(first); err != nil {
				t.Fatal("partial staging", err)
			}
			if change != "missing" {
				if _, err := os.Lstat(last); err != nil {
					t.Fatal("moved unauthorized replacement", err)
				}
			}
		})
	}
}

func TestDesktopFeedRejectsAmbiguousInput(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("DUSTKEEPER_INTERFACE", "desktop")
	path := syntheticFile(t, home, "Downloads/sub/file", 18)
	if err := os.Link(path, path+".second"); err != nil {
		t.Fatal(err)
	}
	a := droppedFile(t, path)
	one := droppedPayload(t, a)
	reject := func(body []byte, flags ...string) {
		t.Helper()
		if code, output := runDesktopFeed(t, body, flags...); code == 0 {
			t.Fatalf("accepted %v %s", flags, output)
		}
		if _, err := os.Lstat(path); err != nil {
			t.Fatal(err)
		}
	}
	reject([]byte("null"))
	reject([]byte("[]"))
	reject(one[:len(one)-1])
	reject(droppedPayload(t, a, a))
	reject(droppedPayload(t, a, droppedFile(t, path+".second")))
	reject(droppedPayload(t, droppedFile(t, filepath.Dir(path)), a))
	reject(bytes.Replace(one, []byte("[{"), []byte("[{\"inode\":0,"), 1))
	for key := range a {
		v := maps.Clone(a)
		delete(v, key)
		reject(droppedPayload(t, v))
		v[key] = nil
		reject(droppedPayload(t, v))
	}
	for key, value := range map[string]any{"action": "delete", "Path": path, "path": filepath.Dir(path) + "/./file", "device": 0, "parent_device": 0, "modified_ns": 0} {
		v := maps.Clone(a)
		v[key] = value
		reject(droppedPayload(t, v))
	}
	for _, flags := range [][]string{
		{"--json", "--snapshot"}, {"--snapshot", "--confirm"}, {"--json", path},
		{"--json", "--snapshot=false", "--confirm", path}, {"--json", path, "--snapshot", "--confirm"},
		{"--json", "--snapshot", "--confirm", "--confirm"}, {"--json", "--snapshot", "--confirm", "--id", "x"},
	} {
		reject(one, flags...)
	}
	t.Setenv("DUSTKEEPER_INTERFACE", "")
	reject(one)
	other := syntheticFile(t, home, "Downloads/legacy", 32)
	var result forage.EatResult
	invoke(t, home, &result, "feed", other)
	if len(result.Eaten) != 1 {
		t.Fatal("legacy CLI feed unavailable")
	}
}

func TestDesktopFeedPreviewBindsDescendants(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("DUSTKEEPER_INTERFACE", "desktop")
	first := syntheticFile(t, home, "Downloads/other", 17)
	child := syntheticFile(t, home, "Downloads/selected/nested/file", 32)
	dir := filepath.Dir(filepath.Dir(child))
	fields := droppedPayload(t, droppedFile(t, first), droppedFile(t, dir))
	preview := func() []byte {
		t.Helper()
		code, body := pipeFeed(t, fields, "feed-preview", "--json")
		var rows []struct {
			Path string `json:"path"`
			Tree string `json:"tree"`
		}
		if code != 0 || json.Unmarshal(body, &rows) != nil || len(rows) != 2 || rows[0].Path != first || rows[1].Path != dir || rows[0].Tree != "" {
			t.Fatalf("invalid preview: %d %s", code, body)
		}
		tree, err := hex.DecodeString(rows[1].Tree)
		if err != nil || len(tree) != 32 || strings.ToLower(rows[1].Tree) != rows[1].Tree {
			t.Fatal("bad tree witness")
		}
		return body
	}
	receipt := preview()
	if code, _ := pipeFeed(t, receipt, "feed-preview", "--json"); code == 0 {
		t.Fatal("refreshed an earlier confirmation")
	}
	if code, _ := pipeFeed(t, fields, "feed-preview", "--json", "--confirm"); code == 0 {
		t.Fatal("preview accepted a mutation flag")
	}
	if _, err := os.Lstat(filepath.Join(home, ".dustkeeper-pet")); !os.IsNotExist(err) {
		t.Fatal("read-only preview wrote state")
	}
	if code, _ := runDesktopFeed(t, fields); code == 0 {
		t.Fatal("directory staged without preview")
	}
	childBefore := droppedFile(t, child)
	time.Sleep(2 * time.Millisecond)
	if err := os.WriteFile(child, bytes.Repeat([]byte{'b'}, 32), 0600); err != nil {
		t.Fatal(err)
	}
	old := time.Unix(0, childBefore["modified_ns"].(int64))
	if err := os.Chtimes(child, old, old); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(fields, droppedPayload(t, droppedFile(t, first), droppedFile(t, dir))) {
		t.Fatal("fixture changed top-level metadata")
	}
	if code, _ := runDesktopFeed(t, receipt); code == 0 {
		t.Fatal("reused an obsolete subtree")
	}
	if _, err := os.Lstat(first); err != nil {
		t.Fatal("partially staged stale batch")
	}
	code, body := runDesktopFeed(t, preview())
	var result forage.EatResult
	if code != 0 || json.Unmarshal(body, &result) != nil || len(result.Eaten) != 2 {
		t.Fatalf("fresh batch not accepted: %d %s", code, body)
	}
	var restored struct{ Entries []forage.Entry }
	invoke(t, home, &restored, "spit", "--batch", result.BatchID)
	data, err := os.ReadFile(child)
	if err != nil || !bytes.Equal(data, bytes.Repeat([]byte{'b'}, 32)) {
		t.Fatal("wrong nested content after restore", err)
	}
}
