package forage

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"dustkeeper/internal/strictjson"
	"golang.org/x/sys/unix"
)

func (p workPiece) volume() volumeFile {
	s := p.stat
	return volumeFile{e: volumeEntry{generation: generationOf(s), name: p.name, inode: s.Ino, uid: s.Uid, kind: vmRegular, links: 1, dev: s.Dev, birth: s.Btim.Sec, mod: s.Mtim.Sec, change: s.Ctim.Sec, access: s.Atim.Sec, alloc: p.bytes, private: p.bytes, logical: s.Size, certain: true}, path: p.path}
}
func (r *workRun) signedBundle(p string) bool {
	if !plainPath(p, false) || r.stop() {
		return false
	}
	ctx, cancel := context.WithDeadline(r.ctx, minDeadline(r.until, 15*time.Second))
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/codesign", "--verify", "--deep", "--strict", p)
	cmd.WaitDelay = 100 * time.Millisecond
	return cmd.Run() == nil && ctx.Err() == nil
}

// Inspect executable names only. No command lines or unrelated process
// information are stored. Ambiguity keeps the package in place.
func (r *workRun) passive(v *verifiedWork) bool {
	if v.Kind == "packed" || v.Kind == "rust" || v.Kind == "rustobj" || v.Kind == "clang" {
		return r.toolIdle(v.Kind)
	}
	if v.Kind != "updater" && v.Kind != "offline" {
		return true
	}
	ctx, cancel := context.WithDeadline(r.ctx, minDeadline(r.until, 3*time.Second))
	defer cancel()
	cmd := exec.CommandContext(ctx, "/bin/ps", "-axo", "comm=")
	cmd.WaitDelay = 100 * time.Millisecond
	b, err := cmd.Output()
	if err != nil || len(b) == 0 || len(b) > 4<<20 || ctx.Err() != nil {
		return false
	}
	for _, s := range strings.Split(string(b), "\n") {
		line := strings.TrimSpace(s)
		name := strings.ToLower(filepath.Base(line))
		if v.Kind == "offline" {
			if strings.Contains(name, "pcdn") || strings.Contains(name, "p2pengine") {
				return false
			}
		} else if v.app == "" || strings.HasPrefix(line, v.app+"/") || strings.Contains(line, "/"+filepath.Base(v.app)+"/") || name == "shipit" || name == "squirrel.mac" || name == "installer" {
			return false
		}
	}
	return true
}
func (r *workRun) updaters() {
	root := r.e.rel("Library/Caches")
	names, ok := r.names(root, 10000)
	if !ok {
		return
	}
	for _, n := range names {
		if r.stop() {
			return
		}
		if !strings.HasSuffix(n, "-updater") || !goalComponent(n) || !backupName(n) {
			continue
		}
		d := filepath.Join(root, n)
		items, ok := r.names(d, 64)
		if !ok || !slices.Contains(items, "update.zip") {
			continue
		}
		if !r.idle(d) || !slices.Equal(items, []string{"pending", "update.zip"}) || !r.updatePair(d) {
			r.hold("updater", "仍在使用、待安装，或无法证明另有相同安装包且当前应用匹配。")
		}
	}
}

type updateRecord struct {
	File  string `json:"fileName"`
	Hash  string `json:"sha512"`
	Admin *bool  `json:"isAdminRightsRequired"`
}

func (r *workRun) updatePair(d string) bool {
	pending := filepath.Join(d, "pending")
	meta := filepath.Join(pending, "update-info.json")
	v := r.newGroup("updater", d, d)
	if !r.anchorDirs(v, pending) || !r.anchor(v, meta, false) {
		return false
	}
	var index updateRecord
	opts := strictjson.Defaults()
	opts.MaxBytes = 8192
	opts.StrictStruct = true
	if strictjson.Unmarshal(r.small(meta, 8192), &index, opts) != nil || index.Admin == nil || *index.Admin || !goalComponent(index.File) || !backupName(index.File) || !strings.HasSuffix(index.File, ".zip") {
		return false
	}
	names, ok := r.names(pending, 8)
	if !ok || len(names) != 2 || !slices.Contains(names, index.File) || !slices.Contains(names, "update-info.json") {
		return false
	}
	keep := filepath.Join(pending, index.File)
	if !r.anchor(v, keep, false) {
		return false
	}
	zipPath := filepath.Join(d, "update.zip")
	part, ok := r.piece(zipPath, 1, 1<<30, nil)
	if !ok || part.stat.Size != v.anchors[keep].Size || part.stat.Ino == v.anchors[keep].Ino || r.zipEvidence(part.volume()) != volumeUpdateInstalled {
		return false
	}
	a, st, ok := r.witness(zipPath, 1<<30)
	if !ok {
		return false
	}
	defer a.Close()
	b, s2, ok := r.witness(keep, 1<<30)
	if !ok {
		return false
	}
	defer b.Close()
	if !part.volume().match(st, r.dev) || !goalSame(s2, v.anchors[keep]) {
		return false
	}
	h := sha512.New()
	left, right := make([]byte, 256<<10), make([]byte, 256<<10)
	for remain := st.Size; remain > 0; {
		n := min(remain, int64(len(left)))
		if r.stop() {
			return false
		}
		if _, err := io.ReadFull(a, left[:n]); err != nil {
			return false
		}
		if _, err := io.ReadFull(b, right[:n]); err != nil || !bytes.Equal(left[:n], right[:n]) {
			return false
		}
		h.Write(left[:n])
		remain -= n
	}
	if base64.StdEncoding.EncodeToString(h.Sum(nil)) != index.Hash {
		return false
	}
	archive, ok := applicationZIP(a, st.Size)
	if !ok {
		return false
	}
	for _, x := range archive.files {
		n := strings.TrimSuffix(x.Name, "/")
		if n == "" || filepath.Clean(n) != n || x.Flags&1 != 0 || !filepath.IsLocal(n) {
			return false
		}
	}
	appName := archive.name
	app, ok := r.installed(appName)
	if !ok || !r.idle(app) || !r.signedBundle(app) {
		return false
	}
	v.app = app
	info := filepath.Join(app, "Contents/Info.plist")
	pkg, ok := imageReleaseFromPlist(r.small(info, 512<<10), appName, r.until)
	if !ok {
		return false
	}
	for _, p := range []string{app, info, filepath.Join(app, "Contents/MacOS", pkg.exe), filepath.Join(app, "Contents/_CodeSignature/CodeResources")} {
		var w unix.Stat_t
		if !plainPath(p, false) || unix.Lstat(p, &w) != nil || w.Dev != r.dev || r.reserved[w.Ino] || protectedBy(r.e.userAvoid, p, false) {
			return false
		}
		v.anchors[p] = w
	}
	if !r.unchanged(a, st) || !r.unchanged(b, s2) || !v.stable() || !r.passive(v) || r.zipEvidence(part.volume()) != volumeUpdateInstalled {
		return false
	}
	v.pieces = []workPiece{part}
	v.Evidence = fmt.Sprintf("%s %s 已核签。两个 ZIP 逐字节相同，且与更新索引的 SHA-512 一致。", appName, pkg.version)
	v.Retain = "只去掉外层 update.zip，保留 pending 中的安装包、更新记录和当前应用。"
	r.add(v)
	return true
}

// Validate the ZIP against one independently discovered sibling. Count
// ordinary files in both directions, and refuse resource forks or arbitrary
// payload inside AppleDouble records.
func benignAppleDouble(x *zip.File) bool {
	if x.UncompressedSize64 != 82 && x.UncompressedSize64 != 163 {
		return false
	}
	f, err := x.Open()
	if err != nil {
		return false
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, 164))
	if err != nil || uint64(len(b)) != x.UncompressedSize64 {
		return false
	}
	return knownAppleDouble(b)
}
func knownAppleDouble(b []byte) bool {
	// Narrow ditto layout: exactly two descriptors, no gap or resource
	// fork, zero FinderInfo, at most one fixed-size system provenance tag.
	if len(b) != 82 && len(b) != 163 {
		return false
	}
	be := binary.BigEndian
	if be.Uint32(b) != 0x00051607 || be.Uint32(b[4:]) != 0x00020000 || string(b[8:24]) != "Mac OS X        " ||
		be.Uint16(b[24:]) != 2 || be.Uint32(b[26:]) != 9 || be.Uint32(b[30:]) != 50 ||
		be.Uint32(b[34:]) != uint32(len(b)-50) || be.Uint32(b[38:]) != 2 ||
		be.Uint32(b[42:]) != uint32(len(b)) || be.Uint32(b[46:]) != 0 || len(bytes.Trim(b[50:82], "\x00")) != 0 {
		return false
	}
	if len(b) == 82 {
		return true
	}
	return string(b[82:88]) == "\x00\x00ATTR" && be.Uint32(b[88:]) == 0 && be.Uint32(b[92:]) == 163 &&
		be.Uint32(b[96:]) == 152 && be.Uint32(b[100:]) == 11 && len(bytes.Trim(b[104:118], "\x00")) == 0 &&
		be.Uint16(b[118:]) == 1 && be.Uint32(b[120:]) == 152 && be.Uint32(b[124:]) == 11 && be.Uint16(b[128:]) == 0 &&
		b[130] == 21 && string(b[131:152]) == "com.apple.provenance\x00" && b[152] == 1 && b[153] == 2
}
func knownZIPExtra(b []byte) bool {
	seen := map[uint16]bool{}
	for len(b) > 0 {
		if len(b) < 4 {
			return false
		}
		tag := binary.LittleEndian.Uint16(b)
		n := int(binary.LittleEndian.Uint16(b[2:]))
		if n > len(b)-4 || seen[tag] {
			return false
		}
		seen[tag] = true
		switch tag {
		case 0x5855:
			if n != 8 {
				return false
			}
		case 0x5455:
			if n != 5 || b[4]&1 == 0 || b[4]&^byte(7) != 0 {
				return false
			}
		case 0x7875:
			if n != 11 || b[4] != 1 || b[5] != 4 || b[10] != 4 {
				return false
			}
		default:
			return false
		}
		b = b[4+n:]
	}
	return true
}
func (r *workRun) packedModes(p workPiece, b *backupWitness) bool {
	f, st, ok := r.witness(p.path, 256<<20)
	if !ok {
		return false
	}
	defer f.Close()
	if !p.volume().match(st, r.dev) {
		return false
	}
	z, _, ok := boundedZIP(f, st.Size, 3072, 1<<20)
	if !ok || z.Comment != "" {
		return false
	}
	app := ""
	for _, m := range z.File {
		if !strings.HasPrefix(m.Name, "__MACOSX/") && strings.HasSuffix(m.Name, ".app/Contents/Info.plist") && strings.Count(m.Name, "/") == 2 {
			app, _, _ = strings.Cut(m.Name, "/")
		}
	}
	if app == "" {
		return false
	}
	for _, m := range z.File {
		if m.Comment != "" || r.stop() || !knownZIPExtra(m.Extra) {
			return false
		}
		n := strings.TrimSuffix(m.Name, "/")
		if n == "__MACOSX" && m.Mode().IsDir() {
			continue
		}
		side := strings.HasPrefix(n, "__MACOSX/")
		if side {
			n = strings.TrimPrefix(n, "__MACOSX/")
		}
		if side && !m.Mode().IsDir() {
			name, ok := strings.CutPrefix(filepath.Base(n), "._")
			if !ok || !backupName(name) || !benignAppleDouble(m) {
				return false
			}
			n = filepath.Join(filepath.Dir(n), name)
		}
		top, tail, _ := strings.Cut(n, "/")
		if top != app || tail != "" && !filepath.IsLocal(tail) {
			return false
		}
		st, found := b.before[filepath.Join(b.appPath, tail)]
		if !found || !side && (m.Mode().IsDir() != (st.Mode&unix.S_IFMT == unix.S_IFDIR) || st.Mode&07777 != uint16(m.Mode().Perm()) || m.Mode()&(os.ModeSetuid|os.ModeSetgid|os.ModeSticky) != 0) {
			return false
		}
	}
	return r.unchanged(f, st)
}
func canonicalBuild(version, build string) string {
	if !versionDigits.MatchString(version) || !versionDigits.MatchString("0."+build) {
		return ""
	}
	normalize := func(s string) string {
		fields := strings.Split(s, ".")
		for i := range fields {
			fields[i] = strings.TrimLeft(fields[i], "0")
			if fields[i] == "" {
				fields[i] = "0"
			}
		}
		for len(fields) > 1 && fields[len(fields)-1] == "0" {
			fields = fields[:len(fields)-1]
		}
		return strings.Join(fields, ".")
	}
	return normalize(version) + "/" + normalize(build)
}
func (r *workRun) rollbacks(d string, names []string) {
	for p := d; p != r.e.Home; p = filepath.Dir(p) {
		if !r.e.eligibleFolder(p, r.dev) {
			r.hold("rollback", "所在目录受保护或有版本库，保留回退包。")
			return
		}
	}
	if !r.idle(d) {
		r.hold("rollback", "所在目录有活动，保留回退包。")
		return
	}
	apps := map[[32]byte]string{}
	type release struct {
		appRelease
		path string
	}
	var builds []release
	for _, n := range names {
		if !backupBundle(n) || !backupName(n) {
			continue
		}
		p := filepath.Join(d, n)
		if !r.directory(p) || !r.mayCheckBundle(p) {
			continue
		}
		data := r.small(filepath.Join(p, "Contents/Info.plist"), 512<<10)
		item, ok := imageReleaseFromPlist(data, n, r.until)
		if !ok || item.build == "" {
			continue
		}
		h := sha256.Sum256(data)
		if _, exists := apps[h]; exists {
			apps[h] = ""
			continue
		}
		apps[h] = p
		builds = append(builds, release{item, p})
		if len(builds) > 256 {
			r.report.Limited = true
			return
		}
	}
	checked := 0
	for _, n := range names {
		if r.stop() {
			return
		}
		if !backupLabel(n) || !backupName(n) || strings.HasSuffix(strings.ToLower(n), ".app.zip") {
			continue
		}
		checked++
		if checked > maxRollbackPairs {
			r.report.Limited = true
			return
		}
		p := filepath.Join(d, n)
		piece, ok := r.piece(p, 7, 256<<20, nil)
		if !ok {
			r.hold("rollback", "近期有变化或无法核实文件独占。")
			continue
		}
		b, ok := r.compareBackup(piece.volume(), apps)
		if !ok || !r.packedModes(piece, &b) {
			r.hold("rollback", "缺少逐文件相同的备份应用，或归档内另有数据。")
			continue
		}
		var old appRelease
		for _, item := range builds {
			if item.path == b.appPath {
				old = item.appRelease
			}
		}
		newer := map[string]bool{}
		for _, item := range builds {
			if old.id != "" && item.id == old.id && (compareRelease(item.version, old.version) > 0 || item.version == old.version && compareRelease("0."+item.build, "0."+old.build) > 0) {
				key := canonicalBuild(item.version, item.build)
				if key == "" || newer[key] || !r.signedBundle(item.path) {
					continue
				}
				added := map[string]unix.Stat_t{}
				for _, x := range []string{"", "Contents", "Contents/Info.plist", "Contents/_CodeSignature/CodeResources", filepath.Join("Contents/MacOS", item.exe)} {
					p := filepath.Join(item.path, x)
					var s unix.Stat_t
					if !plainPath(p, false) || unix.Lstat(p, &s) != nil || s.Dev != r.dev || s.Uid != uint32(os.Getuid()) || s.Flags != 0 || r.reserved[s.Ino] || protectedBy(r.e.userAvoid, p, false) {
						break
					}
					added[p] = s
				}
				cur, ok := imageReleaseFromPlist(r.small(filepath.Join(item.path, "Contents/Info.plist"), 512<<10), item.name, r.until)
				if len(added) != 5 || !ok || cur != item.appRelease {
					continue
				}
				for p, s := range added {
					b.before[p] = s
				}
				newer[key] = true
				if len(newer) >= 3 {
					break
				}
			}
		}
		if len(newer) < 3 || !r.signedBundle(b.appPath) || !r.backupStillMatches(&b) {
			r.hold("rollback", "保留最近三版，或签名、版本顺序无法确认。")
			continue
		}
		v := r.newGroup("rollback", p, d)
		delete(b.before, p)
		v.anchors = b.before
		v.pieces = []workPiece{piece}
		v.Evidence = fmt.Sprintf("已核对备份签名、%d 个文件的内容和权限，另有至少三版更新备份。", b.result.Files)
		v.Retain = "保留 " + filepath.Base(b.appPath) + "。删除后会少一份可携带的回退 ZIP。"
		r.add(v)
	}
}

var offlinePart = regexp.MustCompile(`^20000000[A-F0-9]{40}\.dat$`)

func (r *workRun) parts() {
	root := r.e.rel("Documents/pcdn_ng")
	if !r.directory(root) {
		return
	}
	data, meta := filepath.Join(root, "data"), filepath.Join(root, "meta")
	files, ok := r.names(data, 2048)
	if !ok || len(files) == 0 {
		return
	}
	why := "分片格式、使用时间或索引无法完整确认，保留整组。"
	names, a := r.names(root, 4)
	idx, b := r.names(meta, 4)
	if !a || !b || !slices.Equal(names, []string{"data", "meta"}) || !slices.Equal(idx, []string{"newmyself.dat", "report.dat"}) || !r.indexPair(meta) || !r.idle(root) {
		r.hold("offline", why)
		return
	}
	v := r.newGroup("offline", data, root)
	for _, n := range idx {
		p := filepath.Join(meta, n)
		if !r.anchor(v, p, false) || max(v.anchors[p].Ctim.Sec, v.anchors[p].Mtim.Sec) > r.stamp-90*86400 {
			r.hold("offline", why)
			return
		}
	}
	for _, n := range files {
		if !offlinePart.MatchString(n) {
			r.hold("offline", why)
			return
		}
		p, ok := r.piece(filepath.Join(data, n), 90, 16777896, nil)
		if !ok || p.stat.Atim.Sec > r.stamp-90*86400 {
			r.hold("offline", why)
			return
		}
		v.pieces = append(v.pieces, p)
	}
	if !r.passive(v) {
		r.hold("offline", "下载服务仍在运行或状态不明。")
		return
	}
	var total int64
	for _, p := range v.pieces {
		total += p.bytes
	}
	r.hold("offline", fmt.Sprintf("疑似 %d 份闲置下载分片，占 %.2f GiB。仅凭文件名和索引不能确认是否能重新下载，请在原应用管理离线内容。", len(v.pieces), float64(total)/(1<<30)))
}
