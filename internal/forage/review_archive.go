package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/xml"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type appRelease struct{ name, id, version, build, exe string }

var versionDigits = regexp.MustCompile("^[0-9]{1,9}([.][0-9]{1,9}){1,3}$")
var bundleID = regexp.MustCompile("^[A-Za-z0-9-]+([.][A-Za-z0-9-]+)+$")

func compareRelease(a, b string) int {
	if !versionDigits.MatchString(a) || !versionDigits.MatchString(b) {
		return 0
	}
	x, y := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < max(len(x), len(y)); i++ {
		m, n := 0, 0
		if i < len(x) {
			m, _ = strconv.Atoi(x[i])
		}
		if i < len(y) {
			n, _ = strconv.Atoi(y[i])
		}
		if m != n {
			return m - n
		}
	}
	return 0
}

// Plists are data, never launch the app, mount a disk image or extract
// package members onto disk. Only accept one top-level app with its binary.
func releaseFromPlist(data []byte, name string, deadline time.Time) (appRelease, bool) {
	return boundedRelease(data, name, deadline, false)
}

// Numeric prereleases are recognized only to describe an offline image.
// They must never enter compareRelease or the old-update observer.
var imagePrerelease = regexp.MustCompile("^[0-9]{1,9}([.][0-9]{1,9}){1,3}-(rc|alpha|beta)[.][0-9]{1,6}$")

func imageReleaseFromPlist(data []byte, name string, deadline time.Time) (appRelease, bool) {
	return boundedRelease(data, name, deadline, true)
}
func boundedRelease(data []byte, name string, deadline time.Time, image bool) (appRelease, bool) {
	var none appRelease
	if len(data) > 512<<10 || time.Now().After(deadline) {
		return none, false
	}
	if bytes.HasPrefix(data, []byte("bplist00")) {
		ctx, cancel := context.WithDeadline(context.Background(), minDeadline(deadline, time.Second))
		defer cancel()
		cmd := exec.CommandContext(ctx, "/usr/bin/plutil", "-convert", "xml1", "-o", "-", "--", "-")
		cmd.Stdin = bytes.NewReader(data)
		pipe, err := cmd.StdoutPipe()
		if err != nil || cmd.Start() != nil {
			return none, false
		}
		data, err = io.ReadAll(io.LimitReader(pipe, 1<<20))
		pipe.Close()
		if cmd.Wait() != nil || err != nil || len(data) >= 1<<20 {
			return none, false
		}
	}
	var obj struct {
		XMLName xml.Name `xml:"plist"`
		Dicts   []struct {
			Items []struct {
				XMLName xml.Name
				Text    string `xml:",chardata"`
			} `xml:",any"`
		} `xml:"dict"`
	}
	if xml.Unmarshal(data, &obj) != nil || len(obj.Dicts) != 1 {
		return none, false
	}
	items := obj.Dicts[0].Items
	fields := map[string]string{}
	for i := 0; i < len(items); i += 2 {
		if i+1 >= len(items) || items[i].XMLName.Local != "key" {
			return none, false
		}
		key := items[i].Text
		if _, exists := fields[key]; exists {
			return none, false
		}
		fields[key] = ""
		if items[i+1].XMLName.Local == "string" {
			fields[key] = items[i+1].Text
		}
	}
	r := appRelease{name, fields["CFBundleIdentifier"], fields["CFBundleShortVersionString"], fields["CFBundleVersion"], fields["CFBundleExecutable"]}
	if fields["CFBundlePackageType"] != "APPL" || len(r.id) > 255 || !bundleID.MatchString(r.id) || (!versionDigits.MatchString(r.version) && !(image && imagePrerelease.MatchString(r.version))) || !plainComponent(r.exe) {
		return none, false
	}
	return r, true
}

func plainComponent(name string) bool {
	return name != "" && len(name) < 256 && !strings.HasPrefix(name, ".") && filepath.Base(name) == name && !strings.ContainsAny(name, "\\\x00\r\n\t") && name != "/"
}

func localReviewFile(path string, maxBytes int64) (*os.File, Fingerprint, bool) {
	var none Fingerprint
	if !plainPath(path, false) {
		return nil, none, false
	}
	parent, err := localParent(path)
	if err != nil {
		return nil, none, false
	}
	defer parent.Close()
	fd, err := unix.Openat(parent.DirFD(), filepath.Base(path), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, none, false
	}
	f := os.NewFile(uintptr(fd), path)
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() || st.Size() <= 0 || st.Size() > maxBytes || st.Sys().(*syscall.Stat_t).Nlink != 1 {
		f.Close()
		return nil, none, false
	}
	return f, filePrint(path, st), true
}

func unchangedLocal(fp Fingerprint) bool {
	after, err := fingerprint(fp.Path)
	return err == nil && fp.matches(after) && plainPath(fp.Path, false)
}

// Local readers all bind the bytes to a single observed identity. Optional
// witnesses must match before the first byte is read, not only afterwards.
func reviewBytes(path string, limit int64, expected *Fingerprint) ([]byte, Fingerprint, bool) {
	f, fp, ok := localReviewFile(path, limit)
	if !ok {
		return nil, fp, false
	}
	defer f.Close()
	if expected != nil && !expected.matches(fp) {
		return nil, fp, false
	}
	b, err := io.ReadAll(io.LimitReader(f, fp.Size+1))
	return b, fp, err == nil && int64(len(b)) == fp.Size && unchangedLocal(fp)
}

func zipPayload(member *zip.File, maxBytes int64) ([]byte, bool) {
	if member == nil || !member.Mode().IsRegular() || member.Flags&1 != 0 || member.UncompressedSize64 == 0 || member.UncompressedSize64 > uint64(maxBytes) || member.CompressedSize64 > uint64(maxBytes) {
		return nil, false
	}
	in, err := member.Open()
	if err != nil {
		return nil, false
	}
	defer in.Close()
	data, err := io.ReadAll(io.LimitReader(in, int64(member.UncompressedSize64)+1))
	return data, err == nil && uint64(len(data)) == member.UncompressedSize64
}

type applicationArchive struct {
	name  string
	info  []byte
	files map[string]*zip.File
}

func (a applicationArchive) member(p string, maxBytes int64) *zip.File {
	m := a.files[a.name+"/"+p]
	if m == nil || !m.Mode().IsRegular() || m.UncompressedSize64 > uint64(maxBytes) || m.CompressedSize64 > uint64(maxBytes) || m.Flags&1 != 0 {
		return nil
	}
	return m
}

// Read one top-level application only. The map comes from the same bounded
// index as the Info.plist, so another entry cannot supply the executable.
func applicationZIP(f *os.File, size int64) (applicationArchive, bool) {
	var a applicationArchive
	z, _, ok := boundedZIP(f, size, 30000, 8<<20)
	if !ok {
		return a, false
	}
	a.files = map[string]*zip.File{}
	for _, m := range z.File {
		if !filepath.IsLocal(m.Name) || strings.ContainsAny(m.Name, "\\\x00") || len(m.Name) > 4096 || a.files[m.Name] != nil {
			return a, false
		}
		a.files[m.Name] = m
		if strings.HasSuffix(m.Name, ".app/Contents/Info.plist") && strings.Count(m.Name, "/") == 2 {
			if a.name != "" {
				return a, false
			}
			a.name, _, _ = strings.Cut(m.Name, "/")
		}
	}
	if !plainComponent(a.name) {
		return a, false
	}
	a.info, ok = zipPayload(a.member("Contents/Info.plist", 512<<10), 512<<10)
	return a, ok
}

func readAppArchive(path string, deadline time.Time) (appRelease, bool) {
	if time.Now().After(deadline) {
		return appRelease{}, false
	}
	f, fp, ok := localReviewFile(path, 1<<30)
	if !ok {
		return appRelease{}, false
	}
	defer f.Close()
	a, ok := applicationZIP(f, fp.Size)
	if !ok {
		return appRelease{}, false
	}
	r, ok := releaseFromPlist(a.info, a.name, deadline)
	m := a.member("Contents/MacOS/"+r.exe, 1<<63-1)
	return r, ok && m != nil && m.UncompressedSize64 > 0 && unchangedLocal(fp) && time.Now().Before(deadline)
}

func applicationAt(dir, name string, deadline time.Time, image bool) (appRelease, bool) {
	p := filepath.Join(dir, "Contents/Info.plist")
	if !locallyAvailable(p) {
		return appRelease{}, false
	}
	data, fp, ok := reviewBytes(p, 512<<10, nil)
	if !ok {
		return appRelease{}, false
	}
	r, ok := boundedRelease(data, name, deadline, image)
	if !ok || !unchangedLocal(fp) {
		return appRelease{}, false
	}
	bin := filepath.Join(dir, "Contents/MacOS", r.exe)
	st, err := os.Lstat(bin)
	return r, err == nil && st.Mode().IsRegular() && st.Mode().Perm()&0111 != 0 && plainPath(bin, false) && locallyAvailable(bin)
}

func (e *Env) findInstalledVersion(pkg appRelease, deadline time.Time) (appRelease, bool) {
	return e.installedBundle(pkg, deadline, false)
}
func (e *Env) installedBundle(pkg appRelease, deadline time.Time, image bool) (appRelease, bool) {
	dirs := []string{e.rel("Applications")}
	if e.nativeUser() {
		dirs = append(dirs, "/Applications")
	}
	var found appRelease
	for _, root := range dirs {
		app := filepath.Join(root, pkg.name)
		if _, err := os.Lstat(app); os.IsNotExist(err) {
			continue
		}
		if time.Now().After(deadline) || protectedBy(e.userAvoid, app, true) {
			return appRelease{}, false
		}
		r, ok := applicationAt(app, pkg.name, deadline, image)
		if !ok || r.id != pkg.id || found.id != "" && found != r {
			return appRelease{}, false
		}
		found = r
	}
	return found, found.id != ""
}
