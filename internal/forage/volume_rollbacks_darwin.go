package forage

import (
	"archive/zip"
	"crypto/sha256"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"golang.org/x/sys/unix"
)

// Recovery packages are a different question from byte-identical ZIPs. An
// archive can have different compression, metadata and timestamps. Match it
// only to an independently discovered sibling backup; never construct a path
// on disk from the names in a ZIP. Do not extract or run anything.
const maxRollbackFiles = 1024
const maxRollbackPairs = 64

type backupWitness struct {
	row              *volumeBucket
	zipPath, appPath string
	before           map[string]unix.Stat_t
	result           VolumeBackup
}

func backupLabel(n string) bool {
	n = strings.ToLower(n)
	return hasAnySuffix(n, "-回退.zip", "-回滚.zip", "-备份.zip", "-rollback.zip", "-backup.zip", ".app.zip", "-previous.zip")
}
func backupBundle(n string) bool {
	return strings.HasSuffix(n, ".app.bak") || strings.HasSuffix(n, ".app.previous")
}
func (w *volumeWalk) noteRollback(a *volumeBucket, base string, v volumeEntry) {
	if v.logical <= 0 || v.logical > 256<<20 || v.links != 1 || !v.certain {
		return
	}
	archive := base == a.path && v.private > 0 && backupLabel(v.name)
	info := v.name == "Info.plist" && v.logical <= 512<<10 && filepath.Base(base) == "Contents" && filepath.Dir(filepath.Dir(base)) == a.path && backupBundle(filepath.Base(filepath.Dir(base)))
	if !archive && !info {
		return
	}
	rel := strings.TrimPrefix(a.path, w.e.Home)
	if !strings.HasPrefix(rel, "/") || strings.Contains(rel, "/.") || !volumeMayCompare(a, rel, "package.zip") {
		return
	}
	entry := volumeFile{v, a, base + "/" + v.name}
	if !backupName(v.name) || w.rollbackCount >= 512 {
		w.out.CompareLimited = true
		return
	}
	if archive {
		if !volumeMayCompare(a, rel, v.name) {
			return
		}
		a.rollbackZIP = append(a.rollbackZIP, entry)
	} else {
		if !backupName(filepath.Base(filepath.Dir(base))) {
			return
		}
		a.rollbackInfo = append(a.rollbackInfo, entry)
	}
	w.rollbackCount++
}

func backupName(n string) bool {
	if !volumeName(n) || !plainComponent(n) || volumeIgnore(n) {
		return false
	}
	p := strings.ToLower(n)
	if containsAny(p, "credential", "cookie", "keystore", "keychain", "secret", "wallet", "password", "application-local.", "token", "private-key", "session.") {
		return false
	}
	switch filepath.Ext(p) {
	case ".db", ".sqlite", ".sqlite3", ".pfx", ".jks", ".pem", ".key", ".env", ".kdbx", ".mobileprovision":
		return false
	}
	return true
}

type backupManifest struct {
	files map[string]*zip.File
	info  []byte
}

// Bound both the central directory and expanded payload before reading the
// first member. A sidecar in __MACOSX is never counted as a matched file.
func (w *volumeWalk) backupManifest(f *os.File, size int64) (backupManifest, bool) {
	var empty backupManifest
	if size > 256<<20 {
		return empty, false
	}
	z, _, ok := boundedZIP(f, size, 3072, 1<<20)
	if !ok || len(z.File) < 3 {
		return empty, false
	}
	seen := map[string]bool{}
	out := backupManifest{files: map[string]*zip.File{}}
	app := ""
	var total uint64
	for _, m := range z.File {
		if w.stop() || len(m.Name) > 2048 || !filepath.IsLocal(m.Name) || strings.ContainsRune(m.Name, '\\') || m.Flags&1 != 0 ||
			m.Method != zip.Deflate && m.Method != zip.Store || m.UncompressedSize64 > 256<<20 || m.CompressedSize64 > uint64(size) {
			return empty, false
		}
		dir := m.Mode().IsDir()
		if !dir && !m.Mode().IsRegular() || dir && m.UncompressedSize64 != 0 {
			return empty, false
		}
		name := strings.TrimSuffix(m.Name, "/")
		key := pathKey(name)
		if seen[key] || filepath.Clean(name) != name {
			return empty, false
		}
		seen[key] = true
		total += m.UncompressedSize64
		if total > 512<<20 {
			return empty, false
		}
		if dir && name == "__MACOSX" {
			continue
		}
		if strings.HasPrefix(name, "__MACOSX/") {
			if !dir && (!strings.HasPrefix(filepath.Base(name), "._") || m.UncompressedSize64 > 1<<20) {
				return empty, false
			}
			continue
		}
		parts := strings.Split(name, "/")
		if len(parts) > 32 || !strings.HasSuffix(parts[0], ".app") {
			return empty, false
		}
		for _, part := range parts {
			if !backupName(part) {
				return empty, false
			}
		}
		if app == "" {
			app = parts[0]
		}
		if parts[0] != app || len(parts) > 1 && parts[1] != "Contents" {
			return empty, false
		}
		if dir {
			continue
		}
		if len(parts) < 3 || len(out.files) >= maxRollbackFiles || m.UncompressedSize64 == 0 {
			return empty, false
		}
		out.files[strings.Join(parts[1:], "/")] = m
	}
	meta := out.files["Contents/Info.plist"]
	if meta == nil || meta.UncompressedSize64 > 512<<10 || out.files["Contents/_CodeSignature/CodeResources"] == nil {
		return empty, false
	}
	data, ok := zipPayload(meta, 512<<10)
	if !ok {
		return empty, false
	}
	release, ok := imageReleaseFromPlist(data, app, w.until)
	if !ok || release.build == "" || out.files["Contents/MacOS/"+release.exe] == nil {
		return empty, false
	}
	out.info = data
	return out, true
}

func (w *volumeWalk) mayCheckBundle(path string) bool {
	if w.stop() || w.open[pathKey(path)] || protectedBy(w.e.userAvoid, path, true) || !plainPath(path, false) {
		return false
	}
	if _, real := w.e.Sys.(realSystem); !real && w.e.Sys != nil {
		busy, ok := w.e.Sys.Open(path, true)
		if busy || !ok {
			return false
		}
	}
	return true
}

// Enumerate every ordinary file on disk via non-following handles. Reject
// links, unreadable subtrees, mixed ownership, live activity or a mismatch,
// including any extra file even when it is not mentioned in the ZIP.
func (w *volumeWalk) matchBackup(b *backupWitness, m backupManifest, dir, rel string) bool {
	if w.stop() || len(b.before) > maxRollbackFiles*2 || len(rel) > 2048 || strings.Count(rel, "/") > 30 {
		return false
	}
	d, err := (directoryScope{dev: w.dev, reserved: w.reserved, forbidFlags: ^uint32(0)}).read(dir, nil, 0)
	if err != nil {
		return false
	}
	defer d.Close()
	b.before[dir] = d.st
	for name := range d.entries(64, w.stop) {
		if w.stop() || !backupName(name) || len(b.before) > maxRollbackFiles*2 {
			return false
		}
		p := filepath.Join(dir, name)
		tail := filepath.Join(rel, name)
		if rel == "" && name != "Contents" {
			return false
		}
		st, err := d.member(name)
		if err != nil || st.Flags != 0 || w.reserved[st.Ino] {
			return false
		}
		if st.Mode&unix.S_IFMT == unix.S_IFDIR {
			if !w.matchBackup(b, m, p, tail) || b.before[p].Ino != st.Ino {
				return false
			}
			continue
		}
		zipped := m.files[tail]
		if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || zipped == nil || st.Size <= 0 || st.Size != int64(zipped.UncompressedSize64) {
			return false
		}
		local, got, ok := w.witness(p, 256<<20)
		if !ok {
			return false
		}
		if !goalSame(st, got) || got.Ctim != st.Ctim {
			local.Close()
			return false
		}
		stream, err := zipped.Open()
		if err != nil {
			local.Close()
			return false
		}
		packed, ok := w.hashReader(stream, st.Size)
		stream.Close()
		if !ok {
			local.Close()
			return false
		}
		hash, ok := w.hashReader(local, st.Size)
		valid := ok && hash == packed && w.unchanged(local, got)
		local.Close()
		if !valid {
			return false
		}
		b.before[p] = st
		b.result.Files++
	}
	return d.err == nil
}
func (w *volumeWalk) backupStillMatches(b *backupWitness) bool {
	if !w.mayCheckBundle(b.zipPath) || !w.mayCheckBundle(b.appPath) || w.guard() != nil {
		return false
	}
	for p, old := range b.before {
		var st unix.Stat_t
		if w.stop() || unix.Lstat(p, &st) != nil || old.Dev != st.Dev || old.Ino != st.Ino || old.Gen != st.Gen ||
			old.Mode != st.Mode || old.Uid != st.Uid || old.Btim != st.Btim || old.Mtim != st.Mtim || old.Ctim != st.Ctim ||
			old.Size != st.Size || old.Nlink != st.Nlink || old.Flags != st.Flags || old.Blocks != st.Blocks {
			return false
		}
	}
	return true
}

func (w *volumeWalk) compareBackup(v volumeFile, apps map[[32]byte]string) (backupWitness, bool) {
	var empty backupWitness
	if !w.mayCheckBundle(v.path) {
		return empty, false
	}
	f, st, ok := w.witness(v.path, 256<<20)
	if !ok {
		return empty, false
	}
	defer f.Close()
	if !v.match(st, w.dev) {
		return empty, false
	}
	attr, ok := goalAttributes(int(f.Fd()), st.Ino)
	if !ok || attr.private != v.e.private {
		return empty, false
	}
	manifest, ok := w.backupManifest(f, st.Size)
	if !ok {
		return empty, false
	}
	root := apps[sha256.Sum256(manifest.info)]
	if root == "" || !w.mayCheckBundle(root) {
		return empty, false
	}
	b := backupWitness{row: v.a, appPath: root, zipPath: v.path, before: map[string]unix.Stat_t{v.path: st},
		result: VolumeBackup{Archive: v.e.name, Bundle: filepath.Base(root), Private: v.e.private}}
	if !w.matchBackup(&b, manifest, root, "") || b.result.Files != len(manifest.files) || !w.unchanged(f, st) || !w.backupStillMatches(&b) {
		return empty, false
	}
	return b, true
}

func (w *volumeWalk) checkRollbacks() {
	var items []*volumeBucket
	total := 0
	for _, a := range w.buckets {
		if len(a.rollbackZIP) > 0 && len(a.rollbackInfo) > 0 {
			items = append(items, a)
			total += len(a.rollbackZIP)
		}
	}
	sort.Slice(items, func(i, j int) bool { return items[i].Folder < items[j].Folder })
	limit := min(total, maxRollbackPairs)
	if limit == 0 {
		return
	}
	done := 0
	budget := min(int64(64<<30), w.read+12<<30)
	for _, a := range items {
		apps := map[[32]byte]string{}
		for _, meta := range a.rollbackInfo {
			root := filepath.Dir(filepath.Dir(meta.path))
			if !w.mayCheckBundle(root) || !meta.stable(w) {
				continue
			}
			data := w.small(meta.path, 512<<10)
			if len(data) == 0 || !meta.stable(w) {
				continue
			}
			key := sha256.Sum256(data)
			if _, dup := apps[key]; dup {
				apps[key] = ""
			} else {
				apps[key] = root
			}
		}
		sort.Slice(a.rollbackZIP, func(i, j int) bool { return a.rollbackZIP[i].e.name < a.rollbackZIP[j].e.name })
		for _, v := range a.rollbackZIP {
			if done >= limit || w.stop() || w.read >= budget || w.guard() != nil {
				w.out.CompareLimited = true
				return
			}
			w.e.inspectionProgress("volumeBackup", done, limit)
			done++
			if b, ok := w.compareBackup(v, apps); ok {
				w.rollbackChecks = append(w.rollbackChecks, b)
			}
		}
	}
}
func (w *volumeWalk) finishRollbacks() {
	for i := range w.rollbackChecks {
		b := &w.rollbackChecks[i]
		if w.backupStillMatches(b) {
			b.row.Backups = append(b.row.Backups, b.result)
		}
	}
}
