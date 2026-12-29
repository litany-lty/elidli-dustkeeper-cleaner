package forage

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// The desktop's authority is deliberately narrower here than a file picker.
// In particular there is no support for a caller-provided executable or command.
var deepWorkspaces = []string{".codex/visualizations", ".minimax/bunny/spaces", ".workbuddy/workspace/sessions"}
var deepBlur = regexp.MustCompile(`(?i)(?:^|[/_. -])(?:checks?|proofs?|drafts?|preview[s]?|compare|comparison|renders?|turntable|validation|rehearsal|trial|experiments?|tests?|qa|wide[a-z]|previewclean|prior|before|old|stages?)(?:[0-9_-]*[./ -]|$)|测试|预演|预览|对照|旧版`)
var deepMaster = regexp.MustCompile(`(?i)(?:master|uncaptioned|original|production|final|[/-]uhd|4k|成片|母版|原片|交付|无水印|定稿|终剪)`)
var deepSensitive = regexp.MustCompile(`(?i)(application-local|\.env($|\.)|secrets?|token[s]?($|[_.-])|credentials?|private[_-]?key|password|passwd|keychain|密钥|密码|证件|收据|钱包|助记词|\.kdbx$|\.p12$|\.pem$|\.key$|\.jks$|\.mobileprovision$|\.sqlite|\.db$|\.plist$)`)

func deepMount(p string) string {
	for _, root := range deepWorkspaces {
		if p == root || strings.HasPrefix(p, root+"/") {
			return root
		}
	}
	for _, root := range personalRoots {
		if p == root || strings.HasPrefix(p, root+"/") {
			return root
		}
	}
	return ""
}
func deepPath(path string, isDir bool) bool {
	if len(path) > 1100 || !filepath.IsLocal(path) || filepath.Clean(path) != path || strings.Contains(path, "\\") {
		return false
	}
	root := deepMount(path)
	if root == "" || !isDir && path == root {
		return false
	}
	if path == root {
		return isDir
	}
	parts := strings.Split(path[len(root)+1:], "/")
	if len(parts) > 22 {
		return false
	}
	for i, name := range parts {
		x := strings.ToLower(name)
		if !volumeName(name) || strings.HasPrefix(name, ".") || personalSecret.MatchString(name) || deepSensitive.MatchString(name) {
			return false
		}
		if !isDir && i == len(parts)-1 {
			continue
		}
		switch x {
		case "auth", "users", "profiles", "protected", "secrets", "mobile-updates", "ota-server", "object-recovery", "stomach", "public", "photos", "icloud", "passwords", "snapshots", "modify_backup_v2", "caches", "keyrings", "chatlogs", "sessions", "history", "bin-cache", "backup", "cloudstorage", "keyfiles", "simulators", "deriveddata", "node_modules", "third_party", "vendor", "generated-sources", "android-sdk", "sdk", "go-cache", "swift-cache", "credentials", "logs", "private", "site-packages", "toolchains":
			return false
		}
		if !personalDir(name, i) && x != "incremental" {
			return false
		}
		if hasAnySuffix(x, ".app.bak", ".app.previous", ".app.backup") {
			return false
		}
	}
	return true
}

func deepRust(path string) string {
	p := strings.Split(path, "/")
	for i := 1; i+3 < len(p); i++ {
		if p[i] == "target" && (p[i+1] == "debug" || p[i+1] == "release") &&
			(p[i+2] == "build" || p[i+2] == "deps" || p[i+2] == "incremental") {
			return strings.Join(p[:i], "/")
		}
	}

	return ""
}

// Cargo packages may place executables, source files, fonts or distribution
// archives inside target. Preserve all but known compiler intermediates.
func deepCargoProof(path string) string {
	switch filepath.Ext(path) {
	case ".rlib", ".rmeta", ".o", ".d", ".pcm", ".swiftmodule":
		return "rust"
	default:
		return "buildExtra"
	}
}

func deepProject(path string) string {
	if k := deepRust(path); k != "" {
		return k
	}
	root := deepMount(path)
	p := strings.Split(strings.TrimPrefix(path, root+"/"), "/")
	if root == ".codex/visualizations" && len(p) >= 6 {
		return root + "/" + strings.Join(p[:5], "/")
	}
	if len(p) <= 1 {
		return root
	}
	for i, x := range p[:len(p)-1] {
		switch strings.ToLower(x) {
		case "work", "projects", "workspace", "workspaces":
			if i+1 < len(p)-1 {
				return root + "/" + strings.Join(p[:i+2], "/")
			}
		case "target", "build", "dist", "renders":
			if i > 0 {
				return root + "/" + strings.Join(p[:i], "/")
			}
		}
	}
	if root == "Documents" && len(p) >= 3 && strings.EqualFold(p[0], "codex") {
		return root + "/" + strings.Join(p[:min(3, len(p)-1)], "/")
	}
	return root + "/" + p[0]
}

func deepKind(rel string, size int64) string {
	if size <= 0 || size >= 1<<47 {
		return ""
	}
	if deepRust(rel) != "" {
		return "rust"
	}
	x := strings.ToLower(filepath.Ext(rel))
	switch x {
	case ".apk":
		return "apk"
	case ".h264":
		return "track"
	case ".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi":
		if deepMaster.MatchString(rel) {
			return "master"
		}
		if deepBlur.MatchString(rel) || personalTry.MatchString(rel) {
			return "preview"
		}
		return "video"
	case ".png", ".jpg", ".jpeg", ".webp", ".exr", ".tiff":
		if deepBlur.MatchString(rel) || personalTry.MatchString(rel) {
			return "test"
		}
		if strings.Contains(strings.ToLower(rel), "/frames/") || personalNumber.MatchString(strings.TrimSuffix(filepath.Base(rel), filepath.Ext(rel))) {
			return "sequence"
		}
		if size >= 16<<20 {
			return "asset"
		}
	case ".gguf", ".safetensors", ".onnx", ".ckpt", ".tflite", ".mlmodel", ".pt", ".pth":
		return "model"
	case ".dmg", ".ipsw", ".pkg", ".ipa", ".msi", ".exe", ".aab":
		return "installer"
	case ".tar", ".tgz", ".gz", ".rar", ".zip", ".7z", ".xz", ".img", ".iso":
		return "archive"
	case ".blend", ".psd", ".glb", ".fbx", ".obj", ".wav", ".npz", ".npy", ".aep", ".prproj", ".bin":
		if size >= 1<<20 {
			return "asset"
		}
	}
	return ""
}

type deepItem struct {
	notes                                           *DeepNotes
	mentions                                        int
	ref                                             DeepRef
	project, kind, family                           string
	path                                            string
	st                                              unix.Stat_t
	peer                                            *deepItem
	pkg                                             deepAPKIdentity
	support, open, anchor, source, numbered, output bool
}
type deepRun struct {
	*workRun
	result   DeepReview
	items    []*deepItem
	seen     map[uint64]bool
	dirs     map[uint64]bool
	buf      []byte
	maxUntil time.Time
}

func (d *deepRun) validPath(rel string) bool {
	p := d.e.rel(rel)
	return !protectedBy(d.e.userAvoid, p, false) && !protectedBy(d.e.trackReserve, p, false)
}
func (d *deepRun) present(x *deepItem) bool {
	fd, err := unix.Open(x.path, unix.O_EVTONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW_ANY|unix.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Ino != x.st.Ino || st.Dev != x.st.Dev || st.Size != x.st.Size || st.Ctim != x.st.Ctim || st.Mtim != x.st.Mtim || st.Btim != x.st.Btim || st.Flags != x.st.Flags || st.Uid != x.st.Uid {
		return false
	}
	a, ok := goalAttributes(fd, st.Ino)
	return ok && a.private == x.ref.Private
}

func (d *deepRun) inspect(ref DeepRef, support, strict bool) (*deepItem, string) {
	if !deepPath(ref.Path, false) || !d.validPath(ref.Path) || ref.Private < 0 {
		return nil, "protected"
	}
	kind := deepKind(ref.Path, ref.Size)
	if kind == "" {
		return nil, "protected"
	}
	path := d.e.rel(ref.Path)
	fd, err := unix.Open(path, unix.O_EVTONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW_ANY|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, "changed"
	}
	defer unix.Close(fd)
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Nlink != 1 || s.Dev != d.dev || s.Uid != uint32(os.Getuid()) || s.Flags&0x40028002 != 0 || s.Ino == 0 || s.Size != ref.Size || s.Ino != ref.Inode || s.Mtim.Sec != ref.Modified || s.Ctim.Sec != ref.Changed {
		return nil, "changed"
	}
	if d.seen[s.Ino] || d.reserved[s.Ino] || d.pauses[pauseKey(&goalFile{stat: s})] != 0 || d.e.choices.personalUnavailable || d.e.choices.personal[personalStamp(Fingerprint{Inode: s.Ino, Size: s.Size, ModTime: time.Unix(s.Mtim.Sec, s.Mtim.Nsec), ChangeNS: s.Ctim.Nano()})] {
		return nil, "protected"
	}
	alloc, ok := goalAttributes(fd, s.Ino)
	if !ok || alloc.private < 0 || alloc.private > s.Blocks*512 {
		return nil, "skipped"
	}
	if strict && ref.Private != alloc.private {
		return nil, "changed"
	}
	ref.Private = alloc.private
	d.seen[s.Ino] = true
	x := &deepItem{ref: ref, path: path, st: s, kind: kind, project: deepProject(ref.Path), support: support, open: !d.idle(path)}
	stem := strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))
	x.numbered = kind == "sequence" || kind == "test" && personalNumber.MatchString(stem)
	x.output = strings.Contains(strings.ToLower(ref.Path), "/outputs/") || deepMaster.MatchString(filepath.Base(ref.Path))
	return x, ""
}

func (d *deepRun) take(ref DeepRef, helper, strict bool) {
	x, reason := d.inspect(ref, helper, strict)
	if x != nil {
		if !helper && x.ref.Private == 0 {
			d.result.Shared++
			x.support = true
		}
		d.items = append(d.items, x)
		return
	}
	if helper {
		return
	}
	switch reason {
	case "protected":
		d.result.Protected++
	case "changed":
		d.result.Changed++
	default:
		d.result.Skipped++
	}
}
func deepScopeValid(s *DeepScope) bool {
	paths := map[string]bool{}
	ids := map[uint64]bool{}
	for _, g := range [][]DeepRef{s.Files, s.References} {
		for _, r := range g {
			if !deepPath(r.Path, false) || r.Inode == 0 || r.Size < 1 || r.Size >= 1<<47 || r.Modified <= 0 || r.Changed <= 0 || r.Private < 0 || r.Private >= 1<<47 || paths[r.Path] || ids[r.Inode] {
				return false
			}
			paths[r.Path] = true
			ids[r.Inode] = true
		}
	}
	return true
}

type deepBucket struct {
	refs  []DeepRef
	bytes int64
}

func (d *deepRun) discover(until time.Time) {
	// The time quota for walking is independent of the time for content proofs.
	// Prioritize known workspace roots, then descend from the standard roots.
	roots := append([]string{}, deepWorkspaces...)
	roots = append(roots, "Documents/ChatGPT", "Documents/Codex")
	roots = append(roots, personalRoots...)
	q := append([]string{}, roots...)
	sets := map[string]*deepBucket{}
	var count int
	for len(q) > 0 && time.Now().Before(until) && !d.stop() {
		rel := q[0]
		q = q[1:]
		if !deepPath(rel, true) || !d.validPath(rel) {
			continue
		}
		dir, err := (directoryScope{dev: d.dev, reserved: d.reserved, seen: d.dirs}).open(d.e.rel(rel), 0)
		if err != nil {
			if err != unix.ENOENT && err != errExcludedDirectory {
				d.result.Skipped++
				d.result.Limited = true
			}
			continue
		}
		for v, ok := range dir.records(d.buf, func() bool { return !time.Now().Before(until) || d.stop() }) {
			d.out.Visited++
			if d.out.Visited%12000 == 0 {
				d.e.inspectionProgress("volumeWalk", d.out.Visited, 0)
			}
			if !ok || v.dev != d.dev || v.uid != uint32(os.Getuid()) || v.flags&0x40028002 != 0 {
				continue
			}
			if v.kind == vmDirectory {
				if len(q) < 190000 {
					q = append(q, rel+"/"+v.name)
				} else {
					d.result.Limited = true
				}
				continue
			}
			if v.kind != vmRegular || v.links != 1 || !v.certain || v.alloc < 32768 || v.logical <= 0 || v.logical >= 1<<47 || v.mod <= 0 || v.change <= 0 {
				continue
			}
			path := rel + "/" + v.name
			kind := deepKind(path, v.logical)
			if kind == "" || !deepPath(path, false) {
				continue
			}
			if v.private == 0 && kind != "apk" && !strings.EqualFold(filepath.Ext(path), ".mp4") {
				continue
			}
			if count >= 220000 {
				d.result.Limited = true
				continue
			}
			key := deepProject(path) + "\000" + kind
			s := sets[key]
			if s == nil {
				s = &deepBucket{}
				sets[key] = s
			}
			s.bytes += v.private
			s.refs = append(s.refs, DeepRef{path, v.inode, v.logical, v.mod, v.change, v.private})
			count++
		}
		unix.Close(dir.fd)
		if dir.err != nil {
			d.result.Limited = true
			d.result.Skipped++
		}
	}
	if len(q) > 0 {
		d.result.Limited = true
	}
	keys := make([]string, 0, len(sets))
	for k := range sets {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		a, b := sets[keys[i]], sets[keys[j]]
		return largerFirst(a.bytes, b.bytes, keys[i], keys[j])
	})
	used := 0
	for _, key := range keys {
		g := sets[key]
		if g.bytes < 32<<20 && !strings.HasSuffix(key, "\000apk") && !strings.HasSuffix(key, "\000track") {
			continue
		}
		if used+len(g.refs) > 60000 {
			d.result.Limited = true
			continue
		}
		sort.Slice(g.refs, func(i, j int) bool { return g.refs[i].Path < g.refs[j].Path })
		for _, r := range g.refs {
			if time.Now().After(d.maxUntil) || d.stop() {
				d.result.Limited = true
				return
			}
			if used%512 == 0 {
				d.e.inspectionProgress("volumeCheck", 0, 0)
			}
			d.take(r, false, false)
			used++
		}
	}
}
func (d *deepRun) localMetadata(p string) bool {
	if !d.validPath(p) {
		return false
	}
	fd, err := unix.Open(d.e.rel(p), unix.O_EVTONLY|unix.O_NOFOLLOW_ANY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	var s unix.Stat_t
	return unix.Fstat(fd, &s) == nil && s.Dev == d.dev && s.Uid == uint32(os.Getuid()) && s.Mode&unix.S_IFMT == unix.S_IFREG && s.Flags&unix.SF_DATALESS == 0 && s.Size > 0
}
func (d *deepRun) readable(x *deepItem) bool {
	return !d.stop() && d.result.Activity && !x.open && d.present(x)
}
func (d *deepRun) file(x *deepItem) *os.File {
	if !d.readable(x) {
		return nil
	}
	fd, err := unix.Open(x.path, goalRead, 0)
	if err != nil {
		return nil
	}
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || !goalSame(x.st, s) || x.st.Ctim != s.Ctim {
		unix.Close(fd)
		return nil
	}
	return os.NewFile(uintptr(fd), "local-review")
}
func (d *deepRun) digest(ctx context.Context, x *deepItem) string {
	f := d.file(x)
	if f == nil {
		return ""
	}
	defer f.Close()
	hash := sha256.New()
	buf := make([]byte, 256<<10)
	var total int64
	for ctx.Err() == nil && total <= x.st.Size {
		n, err := f.Read(buf)
		if n > 0 {
			hash.Write(buf[:n])
			total += int64(n)
		}
		if err == io.EOF && total == x.st.Size && d.present(x) {
			return hex.EncodeToString(hash.Sum(nil))
		}
		if err != nil || n == 0 {
			break
		}
	}
	return ""
}
func (d *deepRun) avc(ctx context.Context, x, y *deepItem) bool {
	if x.st.Size > 2<<30 || y.st.Size > 3<<30 || ctx.Err() != nil {
		return false
	}
	a := d.file(x)
	if a == nil {
		return false
	}
	defer a.Close()
	b := d.file(y)
	if b == nil {
		return false
	}
	defer b.Close()
	r := trackRecipe{Bytes: x.st.Size, MovieSize: y.st.Size}
	return trackBytes(ctx, b, a, nil, &r) == nil && d.present(x) && d.present(y)
}
func deepKeeper(a, b *deepItem) bool {
	if a.support != b.support {
		return a.support
	}
	if a.output != b.output {
		return a.output
	}
	if a.ref.Private != b.ref.Private {
		return a.ref.Private < b.ref.Private
	}
	if a.ref.Modified != b.ref.Modified {
		return a.ref.Modified > b.ref.Modified
	}
	return a.ref.Path < b.ref.Path
}
func (d *deepRun) evidence(ctx context.Context) {
	sizes := map[int64][]*deepItem{}
	cargo := map[string]bool{}
	movies := map[string][]*deepItem{}
	apks := []*deepItem{}
	tracks := []*deepItem{}
	var packages int64
	for _, x := range d.items {
		if x.kind == "rust" {
			if _, seen := cargo[x.project]; !seen {
				cargo[x.project] = d.localMetadata(x.project+"/Cargo.toml") && d.localMetadata(x.project+"/Cargo.lock")
			}
			x.source = cargo[x.project]
			if !x.source {
				x.kind = "unresolved"
			} else {
				x.kind = deepCargoProof(x.path)
			}
		}
		if x.kind == "apk" {
			apks = append(apks, x)
			continue
		}
		if x.kind == "track" {
			tracks = append(tracks, x)
			continue
		}
		if strings.EqualFold(filepath.Ext(x.path), ".mp4") {
			movies[filepath.Dir(x.path)] = append(movies[filepath.Dir(x.path)], x)
		}
		if x.st.Size >= 128<<10 && (x.kind == "test" || x.kind == "video" || x.kind == "preview" || x.kind == "archive" || x.kind == "installer" || x.kind == "model" || x.kind == "asset") {
			sizes[x.st.Size] = append(sizes[x.st.Size], x)
		}
	}
	sort.SliceStable(apks, func(i, j int) bool { return apks[i].ref.Size > apks[j].ref.Size })
	byHash := map[string]*deepItem{}
	newest := map[string]*deepItem{}
	for i, x := range apks {
		if ctx.Err() != nil || packages+x.ref.Size > 48<<30 || i >= 500 {
			d.result.Limited = true
			break
		}
		if !d.readable(x) {
			continue
		}
		d.e.inspectionProgress("workCheck", i, 0)
		packages += x.ref.Size
		a, err := deepAPKProof(ctx, x.path)
		if err != nil || !d.present(x) {
			continue
		}
		x.pkg = a
		x.family = a.Package
		k := byHash[a.Digest]
		if k == nil || deepKeeper(x, k) {
			byHash[a.Digest] = x
		}
		k = newest[a.Package]
		if k == nil || a.Code > k.pkg.Code || a.Code == k.pkg.Code && deepKeeper(x, k) {
			newest[a.Package] = x
		}
	}
	for _, x := range apks {
		if x.pkg.Digest == "" {
			x.kind = "unresolved"
			continue
		}
		if peer := byHash[x.pkg.Digest]; peer != nil && peer != x {
			x.peer = peer
			x.kind = "sameAPK"
			peer.anchor = true
		} else if peer := newest[x.pkg.Package]; peer != nil && peer.pkg.Code > x.pkg.Code {
			x.peer = peer
			x.kind = "priorAPK"
			peer.anchor = true
		} else {
			x.kind = "latestAPK"
		}
	}
	// Match by stream structure and every byte, not a basename or duration.
	for _, x := range tracks {
		if x.support || x.open {
			continue
		}
		peers := movies[filepath.Dir(x.path)]
		sort.SliceStable(peers, func(a, b int) bool { return deepKeeper(peers[a], peers[b]) })
		for _, y := range peers {
			if ctx.Err() != nil {
				d.result.Limited = true
				break
			}
			if y.st.Size+2<<20 < x.st.Size*9/10 || y.st.Size > 2*x.st.Size+4<<20 {
				continue
			}
			d.e.inspectionProgress("volumeCheck", 0, 0)
			if d.avc(ctx, x, y) {
				x.peer = y
				x.kind = "restorable"
				y.anchor = true
				break
			}
		}
	}
	// One surviving reference per digest. No path replacement is attempted.
	ids := duplicateSizes(sizes, nil)
	var cost int64
	for i, z := range ids {
		if ctx.Err() != nil || cost >= 32<<30 || i > 15000 {
			d.result.Limited = true
			break
		}
		if i%64 == 0 {
			d.e.inspectionProgress("volumeCheck", 0, 0)
		}
		g := sizes[z]
		sort.SliceStable(g, func(i, j int) bool { return deepKeeper(g[i], g[j]) })
		by := map[string]*deepItem{}
		for _, x := range g {
			if x.anchor || x.open || ctx.Err() != nil || cost+x.st.Size > 32<<30 {
				if !x.anchor && !x.open {
					d.result.Limited = true
				}
				continue
			}
			cost += x.st.Size
			hash := d.digest(ctx, x)
			if hash == "" {
				continue
			}
			if peer := by[hash]; peer != nil {
				if !x.output && !x.numbered && x.kind != "test" {
					x.kind = "same"
					x.peer = peer
					peer.anchor = true
				}
			} else {
				by[hash] = x
			}
		}
	}
}

func (d *deepRun) finish() {
	d.result.Activity = d.handles() && d.result.Activity
	groups := map[string]*DeepRow{}
	for _, x := range d.items {
		if x.support {
			continue
		}
		if !d.present(x) {
			d.result.Changed++
			continue
		}
		busy := !d.result.Activity || x.open || !d.idle(x.path)
		if x.peer != nil && (!d.present(x.peer) || !d.idle(x.peer.path)) {
			x.peer = nil
			x.kind = "unresolved"
			busy = true
		}
		if x.anchor {
			x.kind = "anchor"
			x.peer = nil
		}
		m := DeepMember{File: x.ref, Code: x.pkg.Code, Version: x.pkg.Version}
		if !busy && !x.anchor {
			m.Mentions = x.mentions
		}
		if x.peer != nil {
			q := x.peer.ref
			m.Peer = &q
		}
		// Keep exact proof, same-family, and unknown material in separate rows.
		key := x.project + "\000" + x.kind + "\000" + x.family
		if busy {
			key += "\000busy"
		}
		if x.output {
			key += "\000delivery"
		}
		group := groups[key]
		age := int(max(0, d.now-max(x.st.Mtim.Sec, x.st.Btim.Sec)) / 86400)
		idle := int(max(0, d.now-max(x.st.Mtim.Sec, x.st.Btim.Sec, x.st.Atim.Sec)) / 86400)
		if group == nil {
			group = &DeepRow{Folder: x.project, Family: x.family, Kind: x.kind, Busy: busy, Days: age, Quiet: idle}
			groups[key] = group
		}
		if !busy && !x.anchor {
			group.Notes = x.notes
		}
		group.Source = group.Source || x.source
		group.Output = group.Output || x.output
		group.Numbered = group.Numbered || x.numbered
		group.Days = min(group.Days, age)
		group.Quiet = min(group.Quiet, idle)
		group.Bytes += x.ref.Private
		group.Members = append(group.Members, m)
	}
	for _, v := range groups {
		sort.Slice(v.Members, func(i, j int) bool {
			a, b := v.Members[i], v.Members[j]
			if a.Code != b.Code {
				return a.Code < b.Code
			}
			return a.File.Path < b.File.Path
		})
		d.result.Rows = append(d.result.Rows, *v)
	}
	sort.Slice(d.result.Rows, func(i, j int) bool {
		a, b := d.result.Rows[i], d.result.Rows[j]
		if a.Bytes != b.Bytes {
			return a.Bytes > b.Bytes
		}
		return a.Members[0].File.Path < b.Members[0].File.Path
	})
	d.result.Visited = d.out.Visited
	if d.out.Limited {
		d.result.Limited = true
	}
}
func inspectDeep(parent context.Context, e *Env, budget time.Duration, s *DeepScope) (*DeepReview, error) {
	if s != nil && !deepScopeValid(s) {
		return nil, errDeepScope
	}
	ctx, cancel := context.WithTimeout(parent, budget)
	defer cancel()
	unchanged := e.changeGuard([]string{filepath.Join(e.DataDir, "personal-holds-v1.json")}, time.Now().Add(budget), func() bool { return ctx.Err() == nil })
	run, err := newWorkRun(ctx, e, budget, 0, "picks")
	if err != nil {
		return nil, err
	}
	defer run.root.Close()
	d := &deepRun{workRun: run, seen: map[uint64]bool{}, dirs: map[uint64]bool{}, buf: make([]byte, 128<<10), maxUntil: time.Now().Add(budget * 7 / 10)}
	d.result = DeepReview{Schema: DeepSchema, At: d.now, Activity: d.handles(), Rows: []DeepRow{}}
	if s == nil {
		d.discover(time.Now().Add(budget * 44 / 100))
	} else {
		d.result.Requested = len(s.Files)
		for i, v := range [][]DeepRef{s.Files, s.References} {
			for j, f := range v {
				if d.stop() {
					return nil, errDeepScope
				}
				if j%256 == 0 {
					d.e.inspectionProgress("pickWalk", j, 0)
				}
				d.out.Visited++
				d.take(f, i == 1, true)
			}
		}
	}
	deadline := run.until.Add(-min(budget/5, 10*time.Second))
	proof, stop := context.WithDeadline(ctx, deadline)
	defer stop()
	d.e.inspectionProgress("volumeCheck", 0, 0)
	d.evidence(proof)
	d.notesForProjects(proof)
	if proof.Err() != nil {
		d.result.Limited = true
	}
	d.finish()
	if ctx.Err() != nil || run.guard() != nil || unchanged() != nil {
		return nil, errWorkChanged
	}
	return &d.result, nil
}
