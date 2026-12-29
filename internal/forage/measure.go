package forage

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"dustkeeper/internal/assess"
)

// Measure holds the inventory used for both the menu and the space report.
// Tree is a change detector, never evidence that two files have equal bytes.
type Measure struct {
	profile        *cacheComposition
	Bytes          int64
	Length         int64
	Files          int
	Newest         time.Time
	Complete       bool
	Print          Fingerprint
	Repos          []string
	Unsafe         string
	HasUserState   bool
	Links          bool
	UnknownContent bool
	NewestChange   time.Time
	otherOwner     bool
	coldBytes      int64
	coldFiles      int
}

func (m Measure) lastChange() time.Time {
	if m.NewestChange.After(m.Newest) {
		return m.NewestChange
	}
	return m.Newest
}

func diskBytes(info fs.FileInfo) int64 {
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		return int64(st.Blocks) * 512
	}
	if info.Mode().IsRegular() {
		return info.Size()
	}
	return 0
}

func fingerprint(p string) (Fingerprint, error) {
	fi, err := os.Lstat(p)
	if err != nil {
		return Fingerprint{}, err
	}
	return filePrint(p, fi), nil
}

func filePrint(p string, fi fs.FileInfo) Fingerprint {
	st := fi.Sys().(*syscall.Stat_t)
	return Fingerprint{ChangeNS: changeTime(st), Path: p, ModTime: fi.ModTime(), Size: fi.Size(), IsDir: fi.IsDir(), Device: fileDevice(st.Dev), Inode: uint64(st.Ino)}
}

func (fp Fingerprint) sameObject(other Fingerprint) bool {
	return fp.Device == other.Device && fp.Inode == other.Inode && fp.IsDir == other.IsDir
}

func (fp Fingerprint) matches(other Fingerprint) bool {
	return fp.sameObject(other) && fp.ChangeNS == other.ChangeNS && fp.ModTime.Equal(other.ModTime) && fp.Size == other.Size && fp.Tree == other.Tree
}

// Walk once, pruning symlinks, mount points and unreadable directories.
// Missing observations or an exceeded budget prevent every move.
func measure(root string, deadline time.Time, skip func(path string, d fs.DirEntry) bool) Measure {
	return measureTree(root, deadline, skip, "", nil)
}

type fileKey struct{ device, inode uint64 }

func (e *Env) measurePath(p string, deadline time.Time, skip func(string, fs.DirEntry) bool) Measure {
	rel, _ := filepath.Rel(e.Home, p)
	return measureTree(p, deadline, skip, cacheFormatFor(rel), nil)
}

func measureTree(root string, deadline time.Time, skip func(string, fs.DirEntry) bool, format cacheFormat, links map[fileKey]bool, inventoryAt ...time.Time) Measure {
	var pyCache, pyParent *os.Root
	var parentDir string
	if format == pythonBytecode {
		var err error
		pyCache, err = os.OpenRoot(root)
		if err != nil {
			return Measure{}
		}
		defer pyCache.Close()
		defer func() {
			if pyParent != nil {
				pyParent.Close()
			}
		}()
	}
	m := Measure{Complete: true}
	if len(inventoryAt) == 1 && format == "" && links != nil {
		m.profile = &cacheComposition{bins: map[string]int64{}}
	}
	h := sha256.New()
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || !utf8.ValidString(p) || (!deadline.IsZero() && time.Now().After(deadline)) {
			m.Complete = false
			return fs.SkipAll
		}
		if d.IsDir() && p != root && skip != nil && skip(p, d) {
			return fs.SkipDir
		}
		fi, err := d.Info()
		if err != nil {
			m.Complete = false
			return fs.SkipAll
		}
		st := fi.Sys().(*syscall.Stat_t)
		if st.Uid != uint32(os.Getuid()) {
			m.otherOwner = true
		}
		if p == root {
			m.Print = filePrint(p, fi)
		}
		if fileDevice(st.Dev) != m.Print.Device || fi.IsDir() && (fi.Mode().Perm()&0444 == 0 || fi.Mode().Perm()&0111 == 0) {
			m.Complete = false
			return fs.SkipAll
		}
		name := strings.ToLower(d.Name())
		rel := strings.TrimPrefix(p[len(root):], "/")
		switch name {
		case "cookies":
			if format != pythonBytecode || !fi.IsDir() || !pythonCookieModule(rel) {
				m.HasUserState = true
			}
		case "session", "sessions.json", "settings", "backups", "backup", "pending", "update.zip":
			m.HasUserState = true
		case "localhistory", "local history", "sessions", "session storage", "local storage", "indexeddb",
			"login data", "bookmarks", "keychain", "preferences", "history", "settings.json", ".hg", ".svn":
			m.HasUserState = true
		}
		switch filepath.Ext(name) {
		case ".gguf", ".safetensors", ".mlpackage", ".mlmodel", ".app", ".sqlite", ".sqlite3":
			m.HasUserState = true
		}
		if name == ".git" {
			m.Repos = append(m.Repos, filepath.Dir(p))
			if fi.Mode()&os.ModeSymlink != 0 {
				m.Unsafe = "仓库信息经过链接"
			}
		}
		validBytecode := false
		if pyCache != nil && fi.Mode().IsRegular() && format.accepts(rel) {
			// Reuse the confined parent descriptor across sibling modules.
			// Opening every deep path from the cache root can time out on
			// installations with tens of thousands of small bytecode files.
			dir := filepath.Dir(rel)
			if dir != parentDir {
				if pyParent != nil {
					pyParent.Close()
				}
				pyParent, err = pyCache.OpenRoot(dir)
				if err != nil {
					m.Complete = false
					return fs.SkipAll
				}
				parentDir = dir
			}
			validBytecode = compiledPython39(pyParent, fi.Name(), fi)
		}
		if name == ".ssh" || name == ".gnupg" || name == ".aws" || name == ".kube" ||
			name == ".config" || name == ".gitconfig" || name == ".zshrc" ||
			!validBytecode && assess.ClassifyName(name).Category == assess.CatCredential {
			m.Unsafe = "里面含有受保护的配置或凭据"
			if fi.IsDir() {
				m.Complete = false
				return fs.SkipDir
			}
		}
		if fi.ModTime().After(m.Newest) {
			m.Newest = fi.ModTime()
		}
		// Include every child's identity, name, ctime and size. A rewrite
		// with a backdated mtime must still invalidate the selection.
		ctime := changeTime(st)
		if changed := time.Unix(0, ctime); changed.After(m.NewestChange) {
			m.NewestChange = changed
		}
		if p == root {
			ctime = 0
		}
		fmt.Fprintf(h, "%s\x00%d:%d:%d:%d:%d:%d\n", p[len(root):], fi.Mode(), fi.Size(), st.Ino, st.Nlink, fi.ModTime().UnixNano(), ctime)
		if fi.IsDir() {
			if format == pythonBytecode && strings.Contains("/"+rel, "/requests_toolbelt/cookies/") {
				m.UnknownContent = true
			}
			return nil
		}
		if format != "" && (!format.accepts(rel) || pyCache != nil && !validBytecode) {
			m.UnknownContent = true
		}
		if fi.Mode()&os.ModeSymlink != 0 || st.Nlink > 1 {
			m.Links = true
		}
		if !fi.Mode().IsRegular() && fi.Mode()&os.ModeSymlink == 0 {
			m.Unsafe = "包含特殊文件，无法安全移动"
		}
		if links != nil && st.Nlink > 1 {
			key := fileKey{fileDevice(st.Dev), uint64(st.Ino)}
			if links[key] {
				return nil
			}
			links[key] = true
		}
		// Reuse the directory walk. Recent metadata is a veto; an old
		// timestamp is only a clue and must never mint a release selector.
		if len(inventoryAt) == 1 && fi.Mode().IsRegular() && format != "" && !m.UnknownContent &&
			inventoryAt[0].Sub(fi.ModTime()) >= 30*24*time.Hour && inventoryAt[0].Sub(time.Unix(0, ctime)) >= 30*24*time.Hour {
			m.coldBytes += diskBytes(fi)
			m.coldFiles++
		}
		if m.profile != nil && fi.Mode().IsRegular() {
			m.profile.sample(rel, fi, inventoryAt[0])
		}
		m.Files++
		m.Bytes += diskBytes(fi)
		m.Length += fi.Size()
		return nil
	})
	if err != nil || m.Newest.IsZero() {
		m.Complete = false
	}
	m.Print.Tree = hex.EncodeToString(h.Sum(nil))
	return m
}
