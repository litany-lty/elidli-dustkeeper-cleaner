package forage

import (
	"archive/zip"
	"crypto/sha256"
	"fmt"
	"io"
	"path/filepath"
	"strings"
	"time"
)

type buildLibrary struct {
	Size uint64
	Sum  [32]byte
}
type buildSummary struct {
	fp      Fingerprint
	libs    map[string]buildLibrary
	classes int
	name    string
}

// Only compare packaged dependencies. No source, resource, report, archive
// manifest or personal configuration is opened as part of this comparison.
func bootLibraries(path string, deadline time.Time) *buildSummary {
	if time.Now().After(deadline) || !locallyAvailable(path) {
		return nil
	}
	f, fp, ok := localReviewFile(path, 256<<20)
	if !ok {
		return nil
	}
	defer f.Close()
	z, ok := indexedZip(f, fp.Size, 16000)
	if !ok {
		return nil
	}
	a := &buildSummary{fp: fp, libs: map[string]buildLibrary{}, name: filepath.Base(path)}
	var total uint64
	buf := make([]byte, 128<<10)
	for _, part := range z.File {
		if time.Now().After(deadline) {
			return nil
		}
		if strings.HasPrefix(part.Name, "BOOT-INF/classes/") && strings.HasSuffix(part.Name, ".class") {
			a.classes++
		}
		name, lib := strings.CutPrefix(part.Name, "BOOT-INF/lib/")
		if !lib || name == "" || !strings.HasSuffix(name, ".jar") {
			continue
		}
		size := part.UncompressedSize64
		if _, seen := a.libs[name]; seen || !plainComponent(name) || !part.Mode().IsRegular() || part.Method != zip.Store || size == 0 || size > 64<<20 || size != part.CompressedSize64 || total+size > 192<<20 || len(a.libs) >= 512 {
			return nil
		}
		reader, err := part.Open()
		if err != nil {
			return nil
		}
		hash := sha256.New()
		n, err := io.CopyBuffer(hash, io.LimitReader(reader, int64(size+1)), buf)
		reader.Close()
		if err != nil || uint64(n) != size {
			return nil
		}
		total += size
		a.libs[name] = buildLibrary{size, [32]byte(hash.Sum(nil))}
	}
	if a.classes == 0 || len(a.libs) == 0 || !unchangedLocal(fp) || time.Now().After(deadline) {
		return nil
	}
	return a
}
func (e *Env) buildArtifact(b Bite, deadline time.Time) *buildSummary {
	remaining := 1024
	var result *buildSummary
	var walk func(string, int)
	walk = func(dir string, level int) {
		if level > 3 || remaining < 1 || result != nil || time.Now().After(deadline) || e.excludedStored(dir) || !locallyAvailable(dir) {
			return
		}
		list, ok := apkEntries(dir, min(remaining, 256))
		if !ok {
			return
		}
		remaining -= len(list)
		var jar string
		var status, classes bool
		for _, f := range list {
			if f.IsDir() && f.Name() == "maven-status" {
				status = true
			}
			if f.IsDir() && f.Name() == "classes" {
				classes = true
			}
			if f.Name() == ".git" || f.Name() == ".hg" || f.Name() == ".svn" {
				return
			}
			if f.Type().IsRegular() && strings.HasSuffix(f.Name(), ".jar") && plainComponent(f.Name()) {
				if jar != "" {
					return
				}
				jar = filepath.Join(dir, f.Name())
			}
		}
		if status && classes && jar != "" {
			result = bootLibraries(jar, deadline)
			return
		}
		for _, f := range list {
			n := f.Name()
			if !f.IsDir() || !plainComponent(n) || unsafeLibName.MatchString(n) {
				continue
			}
			if n == "target" || n == "backend" || n == "server" || n == "build" || strings.HasPrefix(n, "deployment-") || strings.HasSuffix(n, "-build") {
				walk(filepath.Join(dir, n), level+1)
			}
		}
	}
	walk(b.Stored, 0)
	return result
}
func (e *Env) reviewBuildPairs(out *SpaceReview, entries []Entry, deadline time.Time) {
	groups := map[string][]int{}
	found := map[int]*buildSummary{}
	for i, v := range entries {
		r := &out.Stored[i]
		if r.Depth == nil || r.Depth.Kind != "project" || v.Kind == KindDeps && filepath.Base(v.Bites[0].Orig) != "target" || !r.inspected || r.Changed || len(v.Bites) != 1 || len(found) >= 6 || time.Now().After(deadline) {
			continue
		}
		if a := e.buildArtifact(v.Bites[0], deadline); a != nil {
			found[i] = a
			groups[a.name] = append(groups[a.name], i)
		}
	}
	for _, list := range groups {
		if len(list) != 2 {
			continue
		}
		x, y := list[0], list[1]
		a, b := found[x], found[y]
		if a.fp.sameObject(b.fp) || !unchangedLocal(a.fp) || !unchangedLocal(b.fp) {
			continue
		}
		var n, count int64
		for key, data := range a.libs {
			if b.libs[key] == data {
				n += int64(data.Size)
				count++
			}
		}
		if count == 0 {
			continue
		}
		reason := fmt.Sprintf("两组同名构建包中有 %d 个内嵌依赖逐一校验相同，单份内容 %s。", count, displaySize(n))
		if a.classes != b.classes {
			reason += fmt.Sprintf("应用类文件数量不同（%d 与 %d），两个版本无法互相替代。", a.classes, b.classes)
		} else {
			reason += "尚未确认应用类和资源也相同。"
		}
		for _, i := range list {
			extra := "保留打包结果、测试记录及其他文件。"
			if entries[i].Kind == "dated_dir" {
				extra = "暂存中还可能含独立源码和报告，保留。"
			}
			// The bytes inside a ZIP are logical lengths. They are not disk savings.
			out.Stored[i].Depth = depth("project", reason+extra, 0)
		}
	}
}
