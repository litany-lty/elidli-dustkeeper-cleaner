package forage

import (
	"encoding/binary"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
)

// Names are checked relative to an exact cache root. A familiar location
// alone is not enough to authorise deleting an unknown payload.
type cacheFormat string

const (
	goBuild           cacheFormat = "Go 编译缓存"
	pipDownloads      cacheFormat = "pip 下载缓存"
	npmDownloads      cacheFormat = "npm 下载缓存"
	cargoDownloads    cacheFormat = "Cargo 下载缓存"
	homebrewDownloads cacheFormat = "Homebrew 下载缓存"
	pythonBytecode    cacheFormat = "Python 编译缓存"
	chromeHTTP        cacheFormat = "网页缓存"
	chromeCode        cacheFormat = "代码缓存"
	chromeGPU         cacheFormat = "图形缓存"
	cyclesKernels     cacheFormat = "Cycles 渲染内核缓存"
)

var fixedCaches = map[string]cacheFormat{
	"Library/Caches/go-build":           goBuild,
	".cache/go-build":                   goBuild,
	"Library/Caches/pip":                pipDownloads,
	".cache/pip":                        pipDownloads,
	".npm/_cacache":                     npmDownloads,
	".cargo/registry/cache":             cargoDownloads,
	"Library/Caches/Homebrew/downloads": homebrewDownloads,
	"Library/Caches/com.apple.python":   pythonBytecode,
	".cache/cycles/kernels":             cyclesKernels,
}

var chromeProfile = regexp.MustCompile("^(Default|Profile [0-9]+|Guest Profile)$")

// Do not infer a browser or a cache from an arbitrary "Code Cache"
// directory. Only these profile roots qualify for manual review.
var codeBrowserRoots = [...]struct{ path, name string }{
	{"Library/Caches/Chromium", "Chromium"},
	{"Library/Caches/Microsoft Edge", "Edge"},
	{"Library/Caches/BraveSoftware/Brave-Browser", "Brave"},
	{"Library/Caches/Vivaldi", "Vivaldi"},
}

func codeBrowser(rel string) string {
	for _, browser := range codeBrowserRoots {
		if rest, ok := strings.CutPrefix(rel, browser.path+"/"); ok {
			profile, child, _ := strings.Cut(rest, "/")
			if chromeProfile.MatchString(profile) && child == "Code Cache" {
				return browser.name
			}
		}
	}
	return ""
}

func cacheFormatFor(rel string) cacheFormat {
	if codeBrowser(rel) != "" {
		return chromeCode
	}
	if format := fixedCaches[rel]; format != "" {
		return format
	}
	if rest, ok := strings.CutPrefix(rel, "Library/Caches/Google/Chrome/"); ok {
		profile, child, _ := strings.Cut(rest, "/")
		if chromeProfile.MatchString(profile) {
			switch child {
			case "Cache":
				return chromeHTTP
			case "Code Cache":
				return chromeCode
			case "GPUCache":
				return chromeGPU
			}
		}
	}
	return ""
}

// Restrict automatic staging to a subset of the existing snack list.
// Pressure relief checks additional formats with the stricter disk inspector.
func (e *Env) autoCache(p string) bool {
	rel, err := filepath.Rel(e.Home, p)
	if err != nil || !e.knownCache(p) {
		return false
	}
	switch cacheFormatFor(rel) {
	case goBuild:
		return true
	}
	return false
}

var (
	goCacheFile     = regexp.MustCompile("^(?:[a-f0-9]{2}/[a-f0-9]{64}-[ad]|README|trim[.]txt|testexpire[.]txt)$")
	pipCacheFile    = regexp.MustCompile("^(?:http(?:-v2)?/(?:[0-9a-f]/){5}[0-9a-f]{56}(?:[.]body)?|selfcheck/[0-9a-f]{56}|wheels/(?:[a-f0-9]{2}/){3}[a-f0-9]+/(?:[^/]+[.]whl|origin[.]json))$")
	npmCacheFile    = regexp.MustCompile("^(?:content-v2/sha512/[0-9a-f]{2}/[0-9a-f]{2}/[0-9a-f]{124}|index-v5/[0-9a-f]{2}/[0-9a-f]{2}/[0-9a-f]{60})$")
	cargoCacheFile  = regexp.MustCompile("^index[.]crates[.]io-[a-f0-9]{16}/[a-zA-Z0-9_-]+-[0-9][a-zA-Z0-9.+_-]*[.]crate$")
	brewCacheFile   = regexp.MustCompile("^[0-9a-f]{64}--[a-zA-Z0-9@_+.-]+[.](?:bottle[.]tar[.]gz|bottle_manifest[.]json)$")
	chromeCacheFile = regexp.MustCompile("^(?:index|index-dir/the-real-index|[0-9a-f]{16}_(?:0|1|s)|data_[0-3]|f_[0-9a-f]{6})$")
	pythonCacheFile = regexp.MustCompile("^[\\p{L}0-9_][\\p{L}\\p{M}0-9_.-]*[.]cpython-39[.]pyc$")
	cyclesCacheFile = regexp.MustCompile("^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+[.](?:metallib|cubin|optixir)$")
	cyclesMetalPSO  = regexp.MustCompile("^Apple_[A-Za-z0-9_-]+/[A-Za-z0-9_]+/PSO_(?:GENERIC|SPECIALIZED_SHADE)/[A-F0-9]{32}[.]bin$")
)

// requests_toolbelt has a Python module literally named "cookies". Only
// the two known compiled modules are cache data, never browser cookies.
func pythonCookieModule(rel string) bool {
	return strings.HasSuffix("/"+rel, "/requests_toolbelt/cookies")
}

// CPython 3.9 uses magic 3425, the 16-byte PEP 552 header and a
// marshalled code object. Never import or unmarshal the payload. Bind each
// read to the regular, unshared file observed during this tree walk.
func compiledPython39(root *os.Root, rel string, info os.FileInfo) bool {
	if !info.Mode().IsRegular() || info.Size() < 41 || info.Sys().(*syscall.Stat_t).Nlink != 1 {
		return false
	}
	file, err := root.OpenFile(rel, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	defer file.Close()
	before, err := file.Stat()
	if err != nil || !os.SameFile(info, before) {
		return false
	}
	var header [17]byte
	if _, err := io.ReadFull(file, header[:]); err != nil || string(header[:4]) != "\x61\r\r\n" {
		return false
	}
	flags := binary.LittleEndian.Uint32(header[4:8])
	if flags != 0 && flags != 1 && flags != 3 || header[16]&0x7f != 'c' {
		return false
	}
	after, err := file.Stat()
	return err == nil && filePrint(rel, info).matches(filePrint(rel, after))
}

func (format cacheFormat) accepts(rel string) bool {
	switch format {
	case goBuild:
		return goCacheFile.MatchString(rel)
	case pipDownloads:
		return pipCacheFile.MatchString(rel)
	case npmDownloads:
		return npmCacheFile.MatchString(rel)
	case cargoDownloads:
		return cargoCacheFile.MatchString(rel)
	case homebrewDownloads:
		return brewCacheFile.MatchString(rel)
	case pythonBytecode:
		if _, file, ok := strings.Cut("/"+rel, "/requests_toolbelt/cookies/"); ok {
			return file == "forgetful.cpython-39.pyc" || file == "__init__.cpython-39.pyc"
		}
		return pythonCacheFile.MatchString(filepath.Base(rel))
	case chromeHTTP:
		if rel == "No_Vary_Search/journal.baj" || rel == "No_Vary_Search/snapshot.baf" {
			return true
		}
		return chromeCacheFile.MatchString(strings.TrimPrefix(rel, "Cache_Data/"))
	case chromeCode:
		sub, name, _ := strings.Cut(rel, "/")
		return (sub == "js" || sub == "wasm") && chromeCacheFile.MatchString(name)
	case chromeGPU:
		return chromeCacheFile.MatchString(rel)
	case cyclesKernels:
		return cyclesCacheFile.MatchString(rel) || cyclesMetalPSO.MatchString(rel)
	}
	return false
}

// Even a clean checkout is a project. Do not invoke Git (or its helpers)
// for the read-only inventory, and fail closed on an unreadable marker.
func (e *Env) inCheckout(p string) bool {
	for dir := filepath.Dir(p); e.insideHome(dir) || dir == e.Home; dir = filepath.Dir(dir) {
		for _, marker := range []string{".git", ".hg", ".svn"} {
			if _, err := os.Lstat(filepath.Join(dir, marker)); !os.IsNotExist(err) {
				return true
			}
		}
	}
	return false
}
