package forage

import (
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// WorkActivity is a separate view of files seen by manual inventory. It
// overlaps large files and frame sets and must never count toward a release.
type WorkActivity struct {
	Path         string    `json:"path"`
	Bytes        int64     `json:"bytes"`
	Files        int       `json:"files"`
	Latest       time.Time `json:"latest"`
	LargestPath  string    `json:"largest_path"`
	LargestBytes int64     `json:"largest_bytes"`
}

const chatWork = "Documents/ChatGPT"

func visibleChatWork(rel string, dir bool) bool {
	if !visibleForReview(filepath.Base(rel), false, dir) || strings.Count(rel, "/") > 9 {
		return false
	}
	switch strings.Count(rel, "/") {
	case 0:
		return dir
	case 1:
		return dir && filepath.Base(rel) == "work"
	}
	return !dir || projectDirectory(filepath.Base(rel))
}

type workInventory map[string]*WorkActivity

func (w workInventory) record(root, path string, info os.FileInfo, codex bool, now time.Time) {
	modified := info.ModTime()
	if created := birthTime(info); created.After(modified) {
		modified = created
	}
	size := diskBytes(info)
	if size <= 0 || modified.After(now) || now.Sub(modified) > 24*time.Hour {
		return
	}
	// Group by the first directory under work/. Files directly inside work/
	// belong to the workspace itself.
	parts := strings.Split(path[len(root)+1:], "/")
	depth := 2
	if codex {
		depth = 3
	}
	if len(parts) <= depth {
		return
	}
	if len(parts) > depth+1 {
		depth++
	}
	folder := filepath.Join(root, filepath.Join(parts[:depth]...))
	a := w[folder]
	if a == nil {
		a = &WorkActivity{Path: folder}
		w[folder] = a
	}
	a.Files++
	a.Bytes += size
	if modified.After(a.Latest) {
		a.Latest = modified
	}
	if size > a.LargestBytes {
		a.LargestBytes = size
		a.LargestPath = path
	}
}

func (w workInventory) ranked() []WorkActivity {
	var rows []WorkActivity
	for _, a := range w {
		if a.Bytes >= 16*mb {
			rows = append(rows, *a)
		}
	}
	sort.Slice(rows, func(i, j int) bool {
		if rows[i].Bytes == rows[j].Bytes {
			return rows[i].Path < rows[j].Path
		}
		return rows[i].Bytes > rows[j].Bytes
	})
	return rows
}
