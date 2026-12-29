package forage

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/assess"
)

const legacyCacheNote = "旧版记录缺少文件指纹，已暂停自动消化"

// A recognition result can never be decoded from a request or history.
// All paths are rebuilt beneath the recorded, private stomach entry.
type archiveProof struct {
	approved           bool
	kind, label, basis string
	protected          bool
	bytes              int64
	records            int
	stamp              string
	latest             time.Time
	snapshot           Fingerprint
	names              []string
	refs               []Fingerprint
}

func (e *Env) archiveKind(v Entry) string {
	if e.Config.held(v.ID) || v.State != StateInStomach || len(v.Bites) != 1 || !v.DigestPaused || v.Pending != "" || v.SnackMarker != "" || v.KeepPath != "" || v.KeepPrint != nil || v.ContentHash != "" || v.Bytes <= 0 || v.EatenAt.IsZero() || v.EatenAt.After(e.Now()) {
		return ""
	}
	b := v.Bites[0]
	if b.Gone || b.RestoredTo != "" || b.PendingTo != "" || b.Bytes != v.Bytes || !e.validBite(v.ID, b) || e.isProtected(b.Orig) || e.excludedStored(b.Stored) || !plainPath(b.Orig, true) || !plainPath(b.Stored, false) || e.inCheckout(b.Orig) {
		return ""
	}
	if v.Note != "" && !(v.Note == legacyCacheNote && b.Print == (Fingerprint{})) {
		return ""
	}
	if v.Kind == "fed" && v.Note == "" && v.Tier == TierMeal && filepath.Base(b.Orig) == "com.apple.metal" && e.blenderCachePath(b.Orig) {
		return "metal"
	}
	if v.Kind != KindCache && v.Kind != kindDiskCache {
		return ""
	}
	switch b.Orig {
	case e.rel("Library/Caches/go-build"), e.rel(".cache/go-build"):
		return "go"
	case e.rel(".gradle/caches"):
		return "gradle"
	case e.rel("Library/Caches/Quark"), e.rel("Library/Caches/com.microsoft.edgemac"), e.rel("Library/Caches/Chromium"), e.rel("Library/Caches/BraveSoftware/Brave-Browser"), e.rel("Library/Caches/Google/Chrome"):
		return "browser"
	}
	return ""
}

func archiveSafe(m Measure) bool {
	return m.Complete && m.Print.IsDir && m.Files > 0 && m.Files < 65536 && m.Bytes > 0 && m.Print.Tree != "" && !m.otherOwner && !m.Links && !m.HasUserState && !m.UnknownContent && m.Unsafe == "" && len(m.Repos) == 0
}

func archiveRootMatches(b Bite, fp Fingerprint, kind string) bool {
	// Only a genuinely old Go record with a completely absent fingerprint
	// can use the independent, content-addressed reconstruction below.
	if kind == "go" && b.Print == (Fingerprint{}) {
		return true
	}
	if b.Print.Tree == "" || b.Print.Path != b.Orig || b.Print.Inode == 0 || !b.Print.IsDir {
		return false
	}
	if kind == "metal" {
		fp.Tree = b.Print.Tree
	} // child ctimes may change, but never the old root or file mtimes
	return b.Print.matches(fp)
}

func (e *Env) proveArchive(v Entry, obs assess.OpenObservation, deadline time.Time) *archiveProof {
	kind := e.archiveKind(v)
	if kind == "" || time.Now().After(deadline) {
		return nil
	}
	b := v.Bites[0]
	if e.reviewBusy(b, obs) {
		return nil
	}
	m := measure(b.Stored, deadline, nil)
	if !archiveSafe(m) || m.Bytes != b.Bytes || m.Newest.After(v.EatenAt) || !archiveRootMatches(b, m.Print, kind) {
		return nil
	}
	home, err := fingerprint(e.Home)
	if err != nil || home.Device != m.Print.Device {
		return nil
	}
	protected := false
	for _, p := range []string{b.Orig, b.Stored} {
		fp := m.Print
		fp.Path = p
		if hide, lower := e.choices.decision(fp, TierMaybe); hide || lower {
			return nil
		}
		if _, lower := e.choices.decision(fp, TierSnack); lower {
			protected = true
		}
	}
	proof := &archiveProof{approved: e.Config.approvedArchive(v.ID), kind: kind, protected: protected, latest: m.lastChange(), snapshot: m.Print}
	if proof.latest.Before(v.EatenAt) {
		proof.latest = v.EatenAt
	}
	var expected int64
	switch kind {
	case "metal":
		names, count, ok := e.archiveMetal(b, v.EatenAt, deadline, &proof.refs)
		if !ok {
			return nil
		}
		proof.names = names
		proof.records = count
		proof.label = "Blender 着色器"
		proof.basis = fmt.Sprintf("旧索引中 %d 条有效记录的范围已核实。只处理在新目录中找到相同编译记录的旧文件对，未核实的文件对和使用索引保留。", count)
	case "go":
		ev, recent := readCompilerLayout(e, filepath.Dir(b.Stored), b.Stored, true, deadline)
		if recent || ev.Bytes != m.Bytes || !proof.goOutputs(b.Stored, deadline) {
			return nil
		}
		if ev.recentAt.After(proof.latest) {
			proof.latest = ev.recentAt
		}
		proof.label = "Go 构建缓存"
		proof.basis = fmt.Sprintf("已从构建索引逐项核对 %d 个输出的内容校验值。只处理已验证的构建记录和输出，保留说明文件。", proof.records)
	case "browser":
		for _, part := range browserParts(b.Stored, e.Now(), deadline) {
			rel, err := filepath.Rel(b.Stored, part.Path)
			if err != nil || !filepath.IsLocal(rel) || !proof.browserPayloads(b.Stored, rel, deadline) {
				return nil
			}
			expected += part.Bytes
		}
		proof.label = "浏览器网页与代码缓存"
		proof.basis = fmt.Sprintf("核实了 %d 个浏览器缓存文件的格式和内部长度。保留索引、用户设置及其他文件。", proof.records)
	case "gradle":
		for _, part := range e.gradleCopies(b.Stored, deadline) {
			ref, err := fingerprint(part.Reference)
			if err != nil || !e.confirmGeneratedJar(part, deadline) || !unchangedLocal(ref) {
				return nil
			}
			rel, err := filepath.Rel(b.Stored, part.Path)
			if err != nil || !filepath.IsLocal(rel) {
				return nil
			}
			proof.names = append(proof.names, rel)
			proof.refs = append(proof.refs, ref)
			expected += part.Bytes
			proof.records++
		}
		proof.label = "Gradle 生成包"
		proof.basis = "同版本的生成包已在原位置重新出现，内容完全相同。只处理暂存副本，保留项目脚本和依赖。"
	}
	if len(proof.names) == 0 || len(proof.names) > 32768 {
		return nil
	}
	slices.Sort(proof.names)
	for i, rel := range proof.names {
		if rel == "." || !filepath.IsLocal(rel) || filepath.Clean(rel) != rel || i > 0 && rel == proof.names[i-1] || time.Now().After(deadline) {
			return nil
		}
		p := filepath.Join(b.Stored, rel)
		fi, err := os.Lstat(p)
		if err != nil || !fi.Mode().IsRegular() || fi.Sys().(*syscall.Stat_t).Nlink != 1 || fi.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
			return nil
		}
		proof.bytes += diskBytes(fi)
	}
	if expected != 0 && expected != proof.bytes || proof.bytes <= 0 || proof.bytes >= m.Bytes {
		return nil
	}
	if _, native := e.Sys.(realSystem); native {
		ctx, cancel := context.WithDeadline(context.Background(), deadline)
		defer cancel()
		if u := assess.ProbeLastUsed(ctx, b.Stored, nil); u.Status == "observed" && u.At.After(proof.latest) {
			proof.latest = u.At
		}
	} else if u, known := e.Sys.LastUsed(b.Stored); known && u.After(proof.latest) {
		proof.latest = u
	}
	after := measure(b.Stored, deadline, nil)
	if !archiveSafe(after) || !after.Print.matches(m.Print) || after.Bytes != m.Bytes || time.Now().After(deadline) || proof.latest.After(e.Now()) {
		return nil
	}
	// Include original identity, current whole tree (including retained files),
	// independently reconstructed subset, reference objects and visible use.
	h := sha256.New()
	enc := json.NewEncoder(h)
	if enc.Encode([]any{"archive-v1", v, proof.protected, proof.snapshot, proof.names, proof.refs, proof.latest.UnixNano(), proof.bytes}) != nil {
		return nil
	}
	if e.Config.approvedArchive(v.ID) {
		h.Write([]byte(e.Config.ArchiveApprovals[v.ID]))
	}
	proof.stamp = hex.EncodeToString(h.Sum(nil))
	return proof
}

func (p *archiveProof) goOutputs(root string, deadline time.Time) bool {
	var left int64 = 2 << 30
	buckets, ok := apkEntries(root, 264)
	if !ok {
		return false
	}
	for _, d := range buckets {
		if !d.IsDir() {
			continue
		}
		if !goBucket.MatchString(d.Name()) {
			return false
		}
		files, ok := apkEntries(filepath.Join(root, d.Name()), 32768)
		if !ok {
			return false
		}
		for _, name := range files {
			rel := filepath.Join(d.Name(), name.Name())
			if time.Now().After(deadline) || len(p.names) >= 32768 || len(name.Name()) != 66 || !goBuild.accepts(rel) {
				return false
			}
			if strings.HasSuffix(name.Name(), "-d") {
				file := filepath.Join(root, rel)
				fp, err := fingerprint(file)
				if err != nil || fp.Size > left || fp.Size < 0 {
					return false
				}
				h := sha256.New()
				if fp.Size > 0 {
					f, before, ok := localReviewFile(file, left)
					if !ok {
						return false
					}
					n, err := io.Copy(h, io.LimitReader(f, fp.Size+1))
					f.Close()
					if err != nil || !fp.matches(before) || n != fp.Size || !unchangedLocal(fp) {
						return false
					}
				}
				if hex.EncodeToString(h.Sum(nil)) != name.Name()[:64] {
					return false
				}
				left -= fp.Size
				p.records++
			}
			p.names = append(p.names, rel)
		}
	}
	return p.records >= 2
}

func (p *archiveProof) browserPayloads(root, rel string, deadline time.Time) bool {
	folder := filepath.Join(root, rel)
	files, ok := apkEntries(folder, 32000)
	if !ok {
		return false
	}
	for _, entry := range files {
		name := entry.Name()
		if name == "index" || name == "index-dir" {
			continue
		}
		if time.Now().After(deadline) || !simplePayload.MatchString(name) {
			return false
		}
		f, fp, ok := localReviewFile(filepath.Join(folder, name), 512<<20)
		if !ok {
			return false
		}
		var header [24]byte
		_, err := io.ReadFull(f, header[:])
		f.Close()
		n := int64(binary.LittleEndian.Uint32(header[12:16]))
		if err != nil || binary.LittleEndian.Uint64(header[:8]) != 0xfcfb6d1ba7725c30 || binary.LittleEndian.Uint32(header[8:12]) != 5 || n < 1 || n > 65536 || n+24 >= fp.Size || !unchangedLocal(fp) {
			return false
		}
		p.names = append(p.names, filepath.Join(rel, name))
		p.records++
	}
	return true
}

// The complete independent comparison was performed by gradleCopies.
// Verify the expected archive container, independent local keeper and scope.
func (e *Env) confirmGeneratedJar(part ReviewEvidence, deadline time.Time) bool {
	if e.isProtected(part.Reference) || time.Now().After(deadline) || part.Bytes <= 0 {
		return false
	}
	f, fp, ok := localReviewFile(part.Reference, 1<<30)
	if !ok {
		return false
	}
	defer f.Close()
	var header [4]byte
	_, err := io.ReadFull(f, header[:])
	return err == nil && string(header[:]) == "PK\x03\x04" && unchangedLocal(fp)
}
