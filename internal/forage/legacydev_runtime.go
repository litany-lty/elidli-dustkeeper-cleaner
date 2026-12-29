package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

const (
	legacyBuild    = "未找到唯一可核验的本地 Maven 构建或启动入口"
	legacyMismatch = "文件名摘要、应用入口或运行包结构与本地构建不符"
	legacyKeep     = "保留当前构建、最近三版及并列版本"
	legacyTracked  = "版本库已跟踪或无法排除版本库引用"
)

var (
	legacyArtifact = regexp.MustCompile("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
	legacyDigest   = regexp.MustCompile("^([A-Za-z0-9][A-Za-z0-9._-]{0,127})-([a-f0-9]{16}|[a-f0-9]{64})[.]jar$")
	legacyClass    = regexp.MustCompile("^[A-Za-z_$][A-Za-z0-9_$]*([.][A-Za-z_$][A-Za-z0-9_$]*)*$")
)

// One level below development roots. Only look at Maven markers, local
// runtime folders and target. Never read launch scripts or private settings.
func (r *legacyReview) runtimes() {
	roots := append(r.e.projectRoots(), r.e.rel("Documents"), r.e.rel("Developer"), r.e.rel("Development"))
	seen, projects := map[string]bool{}, map[string]bool{}
	for _, root := range roots {
		if r.stopped() {
			return
		}
		if !r.e.insideHome(root) || seen[pathKey(root)] ||
			(r.e.protected(root, false) && !contains(r.e.rel("Documents"), root)) {
			continue
		}
		allowed := true
		for _, n := range strings.Split(root[len(r.e.Home)+1:], "/") {
			if !legacyProjectName(n) {
				allowed = false
				break
			}
		}
		if !allowed {
			continue
		}
		list, ok := r.listing(root, 2048)
		if !ok {
			continue
		}
		seen[pathKey(root)] = true
		try := func(project string) {
			if projects[pathKey(project)] || r.stopped() {
				return
			}
			projects[pathKey(project)] = true
			if _, ok := r.stat(filepath.Join(project, "pom.xml"), true); !ok {
				return
			}
			for _, sub := range []string{".run-runtime", ".local/runtime/local/releases"} {
				dir := filepath.Join(project, sub)
				if info, ok := r.stat(dir, false); ok && info.IsDir() {
					r.runtimeSet(project, dir)
				}
			}
		}
		try(root)
		for _, d := range list {
			if r.stopped() {
				return
			}
			if d.IsDir() && legacyProjectName(d.Name()) {
				try(filepath.Join(root, d.Name()))
			}
		}
	}
}

func legacyProjectName(name string) bool {
	if !legacyName(name) {
		return false
	}
	name = strings.ToLower(name)
	if hasAnyPrefix(name, "dropbox", "onedrive", "google drive", "icloud", "cloudstorage", "mobile documents") {
		return false
	}
	switch name {
	case "production", "prod", "deploy", "backups", "backup", "node_modules", "vendor", "trash", "备份", "归档":
		return false
	}
	return !strings.HasSuffix(name, ".app") && !strings.HasSuffix(name, ".icloud")
}

// This probe is restricted to the named release directory. A repository
// marker that is unreadable, indirect or ambiguous is always a veto. Check
// both the index and HEAD, including staged deletions. No status, filters,
// credential prompts, optional locks, hooks or lazy object fetches.
func (r *legacyReview) untracked(dir string) bool {
	for root := dir; root == r.e.Home || r.e.insideHome(root); root = filepath.Dir(root) {
		if r.stopped() {
			return false
		}
		for _, name := range []string{".hg", ".svn", ".jj", ".bzr"} {
			if _, err := os.Lstat(filepath.Join(root, name)); !os.IsNotExist(err) {
				return false
			}
		}
		git := filepath.Join(root, ".git")
		if _, err := os.Lstat(git); os.IsNotExist(err) {
			continue
		}
		if root == dir || root == r.e.Home {
			return false
		}
		for _, sub := range []string{"", "objects", "refs", "index", "HEAD", "config"} {
			fi, ok := r.stat(filepath.Join(git, sub), true)
			if !ok || fi.IsDir() != (sub == "" || sub == "objects" || sub == "refs") {
				return false
			}
		}
		for _, sub := range []string{"index.lock", "commondir", "objects/info/alternates", "objects/info/http-alternates"} {
			if _, err := os.Lstat(filepath.Join(git, sub)); !os.IsNotExist(err) {
				return false
			}
		}
		rel, err := filepath.Rel(root, dir)
		if err != nil || !filepath.IsLocal(rel) {
			return false
		}
		ctx, cancel := context.WithDeadline(context.Background(), minDeadline(r.deadline, 2*time.Second))
		cmd := exec.CommandContext(ctx, "/usr/bin/git", "--no-pager", "--literal-pathspecs", "--git-dir="+git, "--work-tree="+root,
			"-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.untrackedCache=false",
			"ls-files", "-z", "--cached", "--with-tree=HEAD", "--", rel)
		cmd.Dir = root
		cmd.Env = []string{"HOME=/dev/null", "PATH=/usr/bin:/bin", "LC_ALL=C", "GIT_OPTIONAL_LOCKS=0", "GIT_TERMINAL_PROMPT=0", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL="}
		cmd.WaitDelay = 100 * time.Millisecond
		var found legacyTracking
		cmd.Stdout = &found
		err = cmd.Run()
		cancel()
		if err != nil || found {
			return false
		}
	}
	return true
}

type legacyTracking bool

func (w *legacyTracking) Write(b []byte) (int, error) {
	if len(b) > 0 {
		*w = true
		return 0, io.ErrShortWrite
	}
	return 0, nil
}

type legacyRuntime struct {
	info   os.FileInfo
	fp     Fingerprint
	digest string
}

type legacyMain struct {
	main, start, classPath, bootClasses, bootLib, agent string
}

// Only compare the executable entry point. A matching digest or filename
// does not establish that an arbitrary ZIP is a local application build.
func legacyLaunch(z *zip.Reader) (legacyMain, bool) {
	var zero legacyMain
	var manifest *zip.File
	classes := map[string]*zip.File{}
	for _, f := range z.File {
		if !legacyZipMember(f) {
			return zero, false
		}
		if strings.EqualFold(f.Name, "META-INF/MANIFEST.MF") {
			if manifest != nil || f.Name != "META-INF/MANIFEST.MF" {
				return zero, false
			}
			manifest = f
		}
		if strings.HasSuffix(f.Name, ".class") && f.UncompressedSize64 > 0 {
			if classes[f.Name] != nil {
				return zero, false
			}
			classes[f.Name] = f
		}
	}
	raw, ok := zipPayload(manifest, 128<<10)
	if !ok {
		return zero, false
	}
	raw = bytes.ReplaceAll(raw, []byte("\r\n"), []byte("\n"))
	raw = bytes.ReplaceAll(raw, []byte("\n "), nil)
	fields := map[string]string{}
	for _, line := range strings.Split(string(raw), "\n") {
		if line == "" {
			break
		}
		name, val, ok := strings.Cut(line, ": ")
		key := strings.ToLower(name)
		if _, exists := fields[key]; !ok || exists {
			return zero, false
		}
		fields[key] = val
	}
	id := legacyMain{fields["main-class"], fields["start-class"], fields["class-path"], fields["spring-boot-classes"], fields["spring-boot-lib"], fields["launcher-agent-class"]}
	class := func(name, base string) bool {
		if !legacyClass.MatchString(name) {
			return false
		}
		data, ok := zipPayload(classes[base+strings.ReplaceAll(name, ".", "/")+".class"], 4<<20)
		return ok && len(data) >= 10 && binary.BigEndian.Uint32(data[:4]) == 0xcafebabe && binary.BigEndian.Uint16(data[6:8]) >= 45
	}
	if !class(id.main, "") {
		return zero, false
	}
	if id.start != "" && !class(id.start, "BOOT-INF/classes/") {
		return zero, false
	}
	if strings.HasPrefix(id.main, "org.springframework.boot.loader.") && id.start == "" {
		return zero, false
	}
	return id, true
}

func legacyZipMember(f *zip.File) bool {
	n := strings.TrimSuffix(f.Name, "/")
	return n != "" && path.Clean(n) == n && filepath.IsLocal(n) && !strings.ContainsAny(n, "\\\x00\r\n") &&
		(f.Mode().IsRegular() || f.Mode().IsDir()) && f.Flags&1 == 0
}

func (r *legacyReview) hashJar(fp Fingerprint, buf []byte) (string, legacyMain, bool) {
	var zero legacyMain
	if r.stopped() {
		return "", zero, false
	}
	if fp.Size > r.readLeft {
		r.readLeft = 0
		r.stopped()
		return "", zero, false
	}
	f, now, ok := localReviewFile(fp.Path, 512<<20)
	if !ok {
		return "", zero, false
	}
	defer f.Close()
	if !fp.matches(now) {
		return "", zero, false
	}
	z, ok := indexedZip(f, fp.Size, 32000)
	if !ok {
		return "", zero, false
	}
	id, ok := legacyLaunch(z)
	if !ok {
		return "", zero, false
	}
	h := sha256.New()
	for left := fp.Size; left > 0; {
		if r.stopped() {
			return "", zero, false
		}
		n, err := io.ReadFull(f, buf[:min(int64(len(buf)), left)])
		if err != nil {
			return "", zero, false
		}
		h.Write(buf[:n])
		left -= int64(n)
		r.readLeft -= int64(n)
	}
	end, err := f.Stat()
	return hex.EncodeToString(h.Sum(nil)), id, err == nil && fp.matches(filePrint(fp.Path, end)) && unchangedLocal(fp) && !r.stopped()
}

func (r *legacyReview) runtimeSet(project, dir string) {
	r.e.inspectionProgress("legacyRuntime", len(r.out.Items), 0)
	rootInfo, ok := r.stat(dir, false)
	if !ok {
		r.skip(legacyUnsafe)
		return
	}
	rootFP := filePrint(dir, rootInfo)
	list, ok := r.listing(dir, 768)
	if !ok {
		r.skip(legacyUnsafe)
		return
	}
	raw, pom, ok := r.smallFile(filepath.Join(project, "pom.xml"), 2<<20)
	var model struct {
		XMLName  xml.Name `xml:"project"`
		Artifact []string `xml:"artifactId"`
		Final    []string `xml:"build>finalName"`
	}
	if !ok || xml.Unmarshal(raw, &model) != nil || len(model.Artifact) != 1 || len(model.Final) > 1 ||
		!legacyArtifact.MatchString(model.Artifact[0]) {
		r.skip(legacyBuild)
		return
	}
	stem := model.Artifact[0]
	var jars []legacyRuntime
	for _, d := range list {
		if r.stopped() {
			return
		}
		name := d.Name()
		tag := strings.ToLower(strings.SplitN(strings.TrimPrefix(name, "."), ".", 2)[0])
		if d.Type()&os.ModeSymlink != 0 || tag == "current" || tag == "latest" || tag == "active" || tag == "running" {
			r.skip("本地运行目录存在链接或额外的当前版本指针")
			return
		}
		if !strings.HasSuffix(strings.ToLower(name), ".jar") {
			continue
		}
		m := legacyDigest.FindStringSubmatch(name)
		if m == nil || m[1] != stem {
			r.skip(legacyMismatch)
			return
		}
		p := filepath.Join(dir, name)
		info, ok := r.stat(p, true)
		if !ok || info.IsDir() || info.Size() <= 0 || diskBytes(info) <= 0 {
			r.skip(legacyUnsafe)
			return
		}
		jars = append(jars, legacyRuntime{info, filePrint(p, info), m[2]})
	}
	if len(jars) <= 3 {
		for range jars {
			r.skip(legacyKeep)
		}
		return
	}
	targetDir := filepath.Join(project, "target")
	targetInfo, ok := r.stat(targetDir, false)
	if !ok {
		r.skip(legacyBuild)
		return
	}
	targetRoot := filePrint(targetDir, targetInfo)
	entries, ok := r.listing(targetDir, 1024)
	if !ok {
		r.skip(legacyBuild)
		return
	}
	var target Fingerprint
	for _, d := range entries {
		name := d.Name()
		if !strings.HasSuffix(strings.ToLower(name), ".jar") {
			continue
		}
		base := strings.TrimSuffix(name, ".jar")
		if target.Path != "" || !legacyName(name) || (base != stem && !strings.HasPrefix(base, stem+"-") &&
			!(len(model.Final) == 1 && legacyArtifact.MatchString(model.Final[0]) && base == model.Final[0])) {
			r.skip(legacyBuild)
			return
		}
		p := filepath.Join(targetDir, name)
		info, ok := r.stat(p, true)
		if !ok || info.IsDir() {
			r.skip(legacyBuild)
			return
		}
		target = filePrint(p, info)
	}
	if target.Path == "" || !unchangedLocal(rootFP) {
		r.skip(legacyBuild)
		return
	}
	if !r.untracked(dir) {
		r.skip(legacyTracked)
		return
	}
	buf := make([]byte, 256<<10)
	current, main, ok := r.hashJar(target, buf)
	if !ok {
		r.skip(legacyBuild)
		return
	}
	sort.Slice(jars, func(i, j int) bool {
		if jars[i].fp.ModTime.Equal(jars[j].fp.ModTime) {
			return jars[i].fp.Path < jars[j].fp.Path
		}
		return jars[i].fp.ModTime.After(jars[j].fp.ModTime)
	})
	// Keep ties. Verify three *different* rollback packages, not merely
	// three names which could all point to the same bytes.
	latest := map[string]bool{}
	var retained []Fingerprint
	var threshold time.Time
	for _, jar := range jars {
		if r.stopped() {
			return
		}
		if len(latest) >= 3 && jar.fp.ModTime.Before(threshold) && !strings.HasPrefix(current, jar.digest) {
			continue
		}
		sum, entry, ok := r.hashJar(jar.fp, buf)
		if !ok || main != entry || !strings.HasPrefix(sum, jar.digest) {
			r.skip(legacyMismatch)
			return
		}
		if len(latest) < 3 {
			latest[sum] = true
			threshold = jar.fp.ModTime
		}
		retained = append(retained, jar.fp)
		r.skip(legacyKeep)
	}
	if len(latest) < 3 {
		return
	}
	first := len(r.out.Items)
	for _, jar := range jars {
		if r.stopped() {
			break
		}
		if !jar.fp.ModTime.Before(threshold) || strings.HasPrefix(current, jar.digest) {
			continue
		}
		var a legacyActivity
		if why := r.observe(jar.fp.Path, jar.info, &a); why != "" {
			r.skip(why)
			continue
		}
		sum, entry, ok := r.hashJar(jar.fp, buf)
		if !ok || entry != main || !strings.HasPrefix(sum, jar.digest) {
			r.skip(legacyMismatch)
			continue
		}
		if latest[sum] || sum == current {
			r.skip(legacyKeep)
			continue
		}
		if !unchangedLocal(jar.fp) || r.busy(jar.fp.Path, false) {
			r.skip(legacyChanged)
			continue
		}
		r.add(LegacyDevItem{
			Kind: "runtime_jar", Project: filepath.Base(project), Group: filepath.Base(jar.fp.Path), Path: jar.fp.Path,
			Files: 1, Bytes: diskBytes(jar.info), Fingerprint: sum,
			Reason: "本地旧运行包。移走会失去这一版的直接回滚副本，源码无法保证复现原构建。",
			Evidence: []string{
				fmt.Sprintf("全文 SHA-256 与文件名的 %d 位摘要一致。", len(jar.digest)),
				"当前构建与启动类已核对，保留当前构建和最近三个不同版本，未见版本库跟踪。",
			},
		}, a, []Fingerprint{jar.fp})
	}
	r.bind(first, append(retained, rootFP, pom, targetRoot, target), dir)
}
