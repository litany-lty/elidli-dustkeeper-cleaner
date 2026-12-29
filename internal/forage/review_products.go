package forage

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

var (
	archiveUnit      = regexp.MustCompile("^gpuarchiver-[0-9a-fA-F]{4,32}$")
	gpuFolder        = regexp.MustCompile("^(air[0-9]+_v[0-9]+|applegpu_[a-zA-Z0-9_]+)$")
	gpuPayload       = regexp.MustCompile("^(default-[0-9a-fA-F]+[.]metallib|descriptor-[0-9a-fA-F]+[.]airp|reflection-[0-9a-fA-F]+[.]airr)$")
	installerVersion = regexp.MustCompile("(?i)^([a-z][a-z0-9. _-]*?)[ _-]+v?([0-9]+[.][0-9]+(?:[.][0-9]+){0,2})(?:[ _-]+(?:apple[ _-]silicon|universal|arm64|intel|x86_64))?[.](xip|dmg)$")
)

// A managed path alone is insufficient. Check the contents of the old
// directory, plus independent evidence the compiler has rebuilt its cache.
// The old tree has already passed the stored fingerprint/links checks.
func gpuLayout(root string, deadline time.Time) bool {
	if !plainPath(root, false) {
		return false
	}
	count := 0
	parts := map[string]int{}
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		count++
		if err != nil || time.Now().After(deadline) || count > 500000 || d.Type()&os.ModeSymlink != 0 {
			return os.ErrInvalid
		}
		if p == root {
			if !d.IsDir() {
				return os.ErrInvalid
			}
			return nil
		}
		segments := strings.Split(p[len(root)+1:], "/")
		unit := segments[0]
		if !archiveUnit.MatchString(unit) {
			return os.ErrInvalid
		}
		if d.IsDir() {
			if len(segments) == 1 {
				parts[unit] = 0
				return nil
			}
			if len(segments) == 2 && (d.Name() == "descriptor" || d.Name() == "reflection" || gpuFolder.MatchString(d.Name())) {
				return nil
			}
			return os.ErrInvalid
		}
		if !d.Type().IsRegular() {
			return os.ErrInvalid
		}
		if len(segments) == 2 && (d.Name() == "PersistentState" || d.Name() == "PersistentState-lock") {
			return nil
		}
		if len(segments) != 3 || !gpuPayload.MatchString(d.Name()) {
			return os.ErrInvalid
		}
		switch {
		case segments[1] == "descriptor" && strings.HasSuffix(d.Name(), ".airp"):
			parts[unit] |= 1
		case segments[1] == "reflection" && strings.HasSuffix(d.Name(), ".airr"):
			parts[unit] |= 2
		case gpuFolder.MatchString(segments[1]) && strings.HasSuffix(d.Name(), ".metallib"):
			parts[unit] |= 4
		default:
			return os.ErrInvalid
		}
		return nil
	})
	complete := 0
	for _, bits := range parts {
		if bits == 7 {
			complete++
		} else if bits != 0 {
			return false
		}
	}
	return err == nil && complete > 0
}

func (e *Env) rebuiltGPU(b Bite, deadline time.Time) bool {
	if filepath.Base(b.Orig) != "com.apple.gpuarchiver" || !e.blenderCachePath(b.Orig) || b.Print.Tree == "" || !b.Print.IsDir ||
		e.Now().Sub(b.Print.ModTime) < diskIdle || !plainPath(b.Orig, false) {
		return false
	}
	now, err := os.Lstat(b.Orig)
	if err != nil || !now.IsDir() || now.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) || b.Print.sameObject(filePrint(b.Orig, now)) {
		return false
	}
	return gpuLayout(b.Stored, deadline) && gpuLayout(b.Orig, deadline)
}

// Only inspect package structure, never unpack, mount or run an installer.
// Bound both compressed input and decompressed XML, including malformed XARs.
func packageShape(p, extension string) bool {
	f, fp, ok := localReviewFile(p, 1<<63-1)
	if !ok {
		return false
	}
	defer f.Close()
	if extension == "dmg" {
		var h [4]byte
		_, err := f.ReadAt(h[:], fp.Size-512)
		return fp.Size >= 1024 && err == nil && string(h[:]) == "koly" && unchangedLocal(fp)
	}
	return extension == "xip" && xarInstaller(f, fp.Size, ".xip") && unchangedLocal(fp)
}

// A package name is only a version hint. Never suggest that a matching
// installed bundle makes an offline installer unconditionally disposable.
func (e *Env) installedProduct(b Bite, deadline time.Time) (string, string) {
	m := installerVersion.FindStringSubmatch(filepath.Base(b.Orig))
	if len(m) == 0 || b.Print.IsDir || b.Print.Tree == "" || time.Now().After(deadline) {
		return "", ""
	}
	product, version, ext := m[1], m[2], strings.ToLower(m[3])
	if ext == "xip" && !strings.EqualFold(product, "Xcode") {
		return "", ""
	}
	if !packageShape(b.Stored, ext) {
		return "", ""
	}
	roots := []string{e.rel("Applications")}
	if e.nativeUser() {
		roots = append(roots, "/Applications")
	}
	for _, dir := range roots {
		app := filepath.Join(dir, product+".app")
		plist := filepath.Join(app, "Contents", "Info.plist")
		if protectedBy(e.userAvoid, app, true) || !plainPath(plist, false) || !locallyAvailable(plist) {
			continue
		}
		fi, err := os.Lstat(plist)
		if err != nil || !fi.Mode().IsRegular() || fi.Size() > 4<<20 {
			continue
		}
		get := func(key string) string {
			if time.Now().After(deadline) {
				return ""
			}
			v, err := runQuiet(min(time.Until(deadline), time.Second), "/usr/bin/plutil", "-extract", key, "raw", "-o", "-", plist)
			if err != nil {
				return ""
			}
			return v
		}
		if get("CFBundleShortVersionString") != version || get("CFBundlePackageType") != "APPL" {
			continue
		}
		id := get("CFBundleIdentifier")
		if id == "" || strings.EqualFold(product, "Xcode") && id != "com.apple.dt.Xcode" {
			continue
		}
		exe := get("CFBundleExecutable")
		bin := filepath.Join(app, "Contents", "MacOS", exe)
		if exe == "" || filepath.Base(exe) != exe || !plainPath(bin, false) {
			continue
		}
		info, err := os.Lstat(bin)
		if err != nil || !info.Mode().IsRegular() || info.Mode()&0111 == 0 {
			continue
		}
		return app, fmt.Sprintf("安装包格式匹配，文件名中的版本与已安装的 %s %s 一致。需要离线重装或回退时请保留。", product, version)
	}
	return "", ""
}
