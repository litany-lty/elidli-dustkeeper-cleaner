package forage

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

// Proof files are local witnesses. They cannot name an arbitrary second
// file: callers select fixed names, inside the inspected product only.
// Neither scripts nor application binaries are executed.
func (w *volumeWalk) witness(p string, limit int64) (*os.File, unix.Stat_t, bool) {
	var st unix.Stat_t
	if w.stop() || !plainPath(p, false) || protectedBy(w.e.userAvoid, p, true) || w.open[pathKey(p)] || w.guard() != nil {
		return nil, st, false
	}
	fd, err := unix.Open(p, goalRead, 0)
	if err != nil {
		return nil, st, false
	}
	if unix.Fstat(fd, &st) != nil || st.Dev != w.dev || st.Nlink != 1 || st.Flags&0x40000000 != 0 || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Uid != uint32(os.Getuid()) && st.Uid != 0 || st.Size <= 0 || st.Size > limit || w.reserved[st.Ino] || len(w.pauses) > 0 && w.pauses[pauseKey(&goalFile{stat: st})] > 0 {
		unix.Close(fd)
		return nil, st, false
	}
	_, _ = unix.FcntlInt(uintptr(fd), unix.F_NOCACHE, 1)
	return os.NewFile(uintptr(fd), p), st, true
}
func (w *volumeWalk) unchanged(f *os.File, st unix.Stat_t) bool {
	var a, b unix.Stat_t
	return !w.stop() && unix.Fstat(int(f.Fd()), &a) == nil && unix.Lstat(f.Name(), &b) == nil && goalSame(a, st) && a.Ctim == st.Ctim && goalSame(b, st) && b.Ctim == st.Ctim && plainPath(f.Name(), false)
}
func (w *volumeWalk) small(p string, limit int64) []byte {
	f, st, ok := w.witness(p, limit)
	if !ok {
		return nil
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, st.Size+1))
	if err != nil || int64(len(data)) != st.Size || !w.unchanged(f, st) {
		return nil
	}
	return data
}

type volumeLock struct {
	Packages map[string]struct {
		Version   string `json:"version"`
		Integrity string `json:"integrity"`
		Link      bool   `json:"link"`
		Resolved  string `json:"resolved"`
	} `json:"packages"`
}

func (w *volumeWalk) lockDetail(a *volumeBucket) string {
	if a.Area != "home" || filepath.Base(a.path) != "node_modules" || strings.Contains(a.path, "/.local/") {
		return ""
	}
	root := filepath.Dir(a.path)
	expected := w.small(filepath.Join(root, "package-lock.json"), 4<<20)
	actual := w.small(filepath.Join(a.path, ".package-lock.json"), 4<<20)
	var given, have volumeLock
	opts := strictjson.Defaults()
	opts.MaxBytes = 4 << 20
	opts.StrictStruct = false
	opts.IntegerOnly = false
	if len(expected) == 0 || len(actual) == 0 || strictjson.Unmarshal(expected, &given, opts) != nil || strictjson.Unmarshal(actual, &have, opts) != nil || len(have.Packages) == 0 || len(given.Packages) == 0 {
		return ""
	}
	count, bad := 0, 0
	for k, m := range have.Packages {
		if k == "" {
			continue
		}
		count++
		wanted, ok := given.Packages[k]
		if !ok || !strings.HasPrefix(k, "node_modules/") || !filepath.IsLocal(k) || m.Link || wanted.Link || strings.HasPrefix(m.Resolved, "file:") || strings.HasPrefix(wanted.Resolved, "file:") || m.Integrity == "" || !strings.HasPrefix(m.Integrity, "sha") || m.Integrity != wanted.Integrity || m.Version == "" || wanted.Version != m.Version || m.Resolved != wanted.Resolved {
			bad++
		}
	}
	if count == 0 {
		return ""
	}
	if bad > 0 {
		a.Evidence = "lockMismatch"
		return fmt.Sprintf("已安装清单中有 %d 项无法与锁文件核实。暂时保留，避免丢失本地依赖。", bad)
	}
	a.Evidence = "lockPresent"
	return fmt.Sprintf("已安装清单中 %d 项与锁文件对应。清单无法证明本地内容未改，先另行验证安装。", count)
}

func (w *volumeWalk) hashReader(src io.Reader, n int64) (string, bool) {
	if n <= 0 || n > 1<<30 || w.read > 64<<30-n {
		return "", false
	}
	h := sha256.New()
	buf := make([]byte, 128<<10)
	var read int64
	for read < n {
		if w.stop() {
			return "", false
		}
		want := min(n-read, int64(len(buf)))
		k, err := io.ReadFull(src, buf[:want])
		if err != nil {
			return "", false
		}
		h.Write(buf[:k])
		read += int64(k)
		w.read += int64(k)
	}
	if k, err := src.Read(buf[:1]); k != 0 || err != io.EOF {
		return "", false
	}
	return string(h.Sum(nil)), true
}
func (w *volumeWalk) fileHash(p string, maxSize int64) (string, bool) {
	f, st, ok := w.witness(p, maxSize)
	if !ok {
		return "", false
	}
	defer f.Close()
	hash, ok := w.hashReader(f, st.Size)
	return hash, ok && w.unchanged(f, st)
}
func (w *volumeWalk) installed(name string) (string, bool) {
	if !plainComponent(name) || !volumeName(name) || !strings.HasSuffix(name, ".app") {
		return "", false
	}
	dirs := []string{w.e.rel("Applications")}
	if w.e.nativeUser() && filepath.Dir(w.e.Home) == "/Users" {
		dirs = append(dirs, "/Applications")
	}
	result := ""
	for _, dir := range dirs {
		app := filepath.Join(dir, name)
		if protectedBy(w.e.userAvoid, app, true) {
			return "", false
		}
		fi, err := os.Lstat(app)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil || !fi.IsDir() || result != "" || !plainPath(app, false) {
			return "", false
		}
		result = app
	}
	return result, result != ""
}

const volumeUpdatePair = "两份更新包内容相同。"
const volumeUpdateInstalled = "版本、资源清单和主程序与已安装应用一致。确认不再需要回退后，从原应用清理。"

func (w *volumeWalk) bundleEvidence(name string, data []byte, read func(string, int64) (string, bool)) string {
	if len(data) == 0 {
		return ""
	}
	pkg, ok := imageReleaseFromPlist(data, name, w.until)
	if !ok || !volumeName(pkg.exe) {
		return ""
	}
	app, ok := w.installed(name)
	if !ok {
		return ""
	}
	real := w.small(filepath.Join(app, "Contents/Info.plist"), 512<<10)
	release, ok := imageReleaseFromPlist(real, name, w.until)
	if !ok || release.id != pkg.id || release.build == "" || pkg.build == "" {
		return ""
	}
	if release != pkg {
		return "版本与当前应用不同，可能是待升级或回退包。保留交给原应用。"
	}
	if !bytes.Equal(real, data) {
		return "版本号相同，但应用信息不同。保留更新文件。"
	}
	for _, file := range []struct {
		name string
		size int64
	}{{"Contents/_CodeSignature/CodeResources", 16 << 20}, {"Contents/MacOS/" + pkg.exe, 256 << 20}} {
		d, ok := read(file.name, file.size)
		if !ok {
			return ""
		}
		actual, ok := w.fileHash(filepath.Join(app, file.name), file.size)
		if !ok {
			return ""
		}
		if actual != d {
			return "版本号相同，但资源清单或主程序不同。保留更新文件。"
		}
	}
	if !bytes.Equal(real, w.small(filepath.Join(app, "Contents/Info.plist"), 512<<10)) {
		return ""
	}
	return volumeUpdateInstalled
}
func (w *volumeWalk) zipEvidence(v volumeFile) string {
	f, st, ok := w.witness(v.path, 1<<30)
	if !ok {
		return ""
	}
	defer f.Close()
	if !v.match(st, w.dev) {
		return ""
	}
	a, ok := applicationZIP(f, st.Size)
	if !ok {
		return ""
	}
	result := w.bundleEvidence(a.name, a.info, func(p string, max int64) (string, bool) {
		m := a.member(p, max)
		if m == nil {
			return "", false
		}
		stream, err := m.Open()
		if err != nil {
			return "", false
		}
		defer stream.Close()
		return w.hashReader(stream, int64(m.UncompressedSize64))
	})
	if !w.unchanged(f, st) {
		return ""
	}
	return result
}
func (w *volumeWalk) updateDetail(a *volumeBucket) string {
	if a.Area != "home" || a.Partial || w.open[pathKey(a.path)] {
		return ""
	}
	if len(a.staged) > 1 {
		return "同时含多套应用，可能有待升级与回退副本，保留至迁移结束。"
	}
	if len(a.staged) == 1 {
		v := a.staged[0]
		if !v.stable(w) {
			return ""
		}
		app := filepath.Dir(filepath.Dir(v.path))
		r := w.bundleEvidence(filepath.Base(app), w.small(v.path, 512<<10), func(p string, n int64) (string, bool) { return w.fileHash(filepath.Join(app, p), n) })
		if v.stable(w) {
			if len(a.packages) > 0 {
				if r == volumeUpdateInstalled {
					return "暂存程序和已装版本吻合，另有下载包尚未核实。等待更新器完成。"
				}
				return "另有下载包待核实，保留更新目录。" + r
			}
			return r
		}
	}
	if len(a.packages) < 1 || len(a.packages) > 2 || !strings.HasSuffix(strings.ToLower(a.Folder), "-updater") {
		return ""
	}
	v := a.packages[0]
	if len(a.packages) == 2 {
		other := a.packages[1]
		if v.e.logical != other.e.logical || v.e.inode == other.e.inode {
			return ""
		}
		if filepath.Base(other.path) == "update.zip" {
			v, other = other, v
		}
		if filepath.Base(v.path) != "update.zip" {
			return ""
		}
		h, ok := w.fileHash(v.path, 1<<30)
		if !ok {
			return ""
		}
		d, ok := w.fileHash(other.path, 1<<30)
		if !ok || h != d || !v.stable(w) || !other.stable(w) {
			return ""
		}
		if result := w.zipEvidence(v); result != "" && v.stable(w) && other.stable(w) {
			return volumeUpdatePair + result
		}
		return "两份包内容相同，尚未核实已安装版本。更新器可能仍需两条路径。"
	}
	return w.zipEvidence(v)
}
