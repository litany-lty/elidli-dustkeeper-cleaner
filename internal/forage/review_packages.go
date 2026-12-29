package forage

import (
	"archive/zip"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"encoding/xml"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func (e *Env) offlineInstaller(b Bite, deadline time.Time) *Depth {
	if !contains(e.rel("Downloads"), b.Orig) || !locallyAvailable(b.Stored) || e.inCheckout(b.Orig) || !plainPath(b.Stored, false) || time.Now().After(deadline) {
		return nil
	}
	before, err := fingerprint(b.Stored)
	if err != nil {
		return nil
	}
	if b.Print.Inode != 0 {
		want := b.Print
		want.Tree = ""
		want.Device = before.Device
		if !want.matches(before) {
			return nil
		}
	}
	if !before.IsDir {
		st, err := os.Lstat(b.Stored)
		if err != nil || !st.Mode().IsRegular() || diskBytes(st) != b.Bytes {
			return nil
		}
	}
	var note string
	kind := "installer"
	switch strings.ToLower(filepath.Ext(b.Orig)) {
	case ".dmg":
		if before.IsDir || !packageShape(b.Stored, "dmg") {
			return nil
		}
		old, ok := readDiskApp(b.Stored, deadline)
		if !ok {
			return depth("hold", "已确认磁盘镜像格式，未能安全核实其中唯一的应用身份与版本。未挂载镜像，保留。", 0)
		}
		note = fmt.Sprintf("从镜像中核实 %s %s。", simpleAppLabel(old.name), old.version)
		live, ok := e.installedBundle(old, deadline, true)
		switch {
		case !ok || live.exe != old.exe:
			note += "未在标准应用目录确认同一应用，可能是仅有的离线安装包。"
			kind = "hold"
		case imagePrerelease.MatchString(old.version) && imagePrerelease.MatchString(live.version):
			note += "已装 " + live.version + "。两者均为预发布版，不能据此判断稳定性或回退需求，保留。"
			kind = "hold"
		case compareRelease(live.version, old.version) > 0:
			note += "本机已装 " + live.version + "，日常启动无需旧镜像，仍可留作版本回退。"
		case live.version == old.version && live.build != "" && old.build == live.build:
			note += "本机应用标识、版本与构建号相同，日常启动无需镜像。保留离线重装选择。"
		default:
			note += "已装 " + live.version + "，未确认已完成相应更新，保留。"
			kind = "hold"
		}
	case ".zip":
		if !e.nativeUser() || before.IsDir || !strings.HasSuffix(strings.ToLower(b.Orig), ".pkg.zip") {
			return nil
		}
		refs := packageDistribution(b.Stored, deadline)
		if len(refs) == 0 {
			return nil
		}
		for _, ref := range refs {
			p := filepath.Join("/private/var/db/receipts", ref.ID+".plist")
			if protectedBy(e.userAvoid, p, true) || !matchesReceipt(p, ref, deadline) {
				return nil
			}
		}
		note = fmt.Sprintf("包内列出的 %d 个组件均有标识和版本一致的本机安装收据。能确认安装过，不能仅凭收据证明组件仍完整，保留离线重装选项。", len(refs))
	case ".app":
		if !before.IsDir || !plainComponent(filepath.Base(b.Orig)) {
			return nil
		}
		old, ok := localApp(b.Stored, filepath.Base(b.Orig), deadline)
		if !ok || !strings.HasSuffix(old.id, ".installer") {
			return nil
		}
		// An installer has a version independent of the product it installs.
		if _, err := os.Lstat(filepath.Join(b.Stored, "Contents/Resources/payload")); !os.IsNotExist(err) {
			return nil
		}
		dirs := []string{e.rel("Applications")}
		if e.nativeUser() {
			dirs = append(dirs, "/Applications")
		}
		var match appRelease
		for _, root := range dirs {
			children, ok := apkEntries(root, 1024)
			if !ok {
				continue
			}
			for _, d := range children {
				name := d.Name()
				stem := strings.ToLower(simpleAppLabel(name))
				id := strings.TrimSuffix(old.id, ".installer")
				if !d.IsDir() || !strings.HasSuffix(name, ".app") || !plainComponent(name) || !strings.HasSuffix(strings.TrimSuffix(strings.TrimSuffix(strings.ToLower(id), ".mac"), ".macos"), "."+stem) {
					continue
				}
				path := filepath.Join(root, name)
				if protectedBy(e.userAvoid, path, true) {
					return nil
				}
				live, ok := localApp(path, name, deadline)
				if !ok || live.id != id || match.id != "" {
					return nil
				}
				match = live
			}
		}
		if match.id == "" {
			return nil
		}
		note = fmt.Sprintf("按安装器标识找到对应的 %s %s。安装器版本 %s 独立编号，未见标准内嵌安装包。日常启动不依赖此安装器，重装用途未排除。", simpleAppLabel(match.name), match.version, old.version)
	default:
		return nil
	}
	if time.Now().After(deadline) || !unchangedLocal(before) {
		return nil
	}
	return depth(kind, note, 0)
}
func localApp(dir, name string, deadline time.Time) (appRelease, bool) {
	return applicationAt(dir, name, deadline, false)
}

type distributionRef struct {
	ID      string `xml:"id,attr"`
	Version string `xml:"version,attr"`
	Name    string `xml:",chardata"`
}

func matchesReceipt(p string, r distributionRef, deadline time.Time) bool {
	f, fp, ok := localReviewFile(p, 256<<10)
	if !ok {
		return false
	}
	defer f.Close()
	for key, want := range map[string]string{"PackageIdentifier": r.ID, "PackageVersion": r.Version} {
		if time.Now().After(deadline) {
			return false
		}
		data, err := runQuiet(min(time.Second, time.Until(deadline)), "/usr/bin/plutil", "-extract", key, "raw", "-o", "-", p)
		if err != nil || data != want {
			return false
		}
	}
	return unchangedLocal(fp)
}

// Every ZIP reader starts with the same bounded, single-volume index.
// Local payload rules (APK, NPZ, installer, media, project) remain distinct.
// No archive member is ever used as a path to extract.
type zipDirectory struct {
	count         int
	start, length int64
}

func zipBounds(end []byte, size int64, entries int, indexLimit int64) (zipDirectory, bool) {
	le := binary.LittleEndian
	if len(end) < 22 || le.Uint32(end) != 0x06054b50 || le.Uint32(end[4:]) != 0 || int(le.Uint16(end[20:])) != len(end)-22 {
		return zipDirectory{}, false
	}
	d := zipDirectory{int(le.Uint16(end[10:])), int64(le.Uint32(end[16:])), int64(le.Uint32(end[12:]))}
	return d, d.count > 0 && d.count <= entries && int(le.Uint16(end[8:])) == d.count &&
		d.length >= 46*int64(d.count) && d.length <= indexLimit && d.start+d.length+int64(len(end)) == size
}

func zipIndex(r io.ReaderAt, size int64, entries int, indexLimit int64) (zipDirectory, bool) {
	var tail [22]byte
	if size < 22 || !goalArrayRead(r, tail[:], size-22) {
		return zipDirectory{}, false
	}
	return zipBounds(tail[:], size, entries, indexLimit)
}

func boundedZIP(r io.ReaderAt, size int64, entries int, indexLimit int64) (*zip.Reader, int64, bool) {
	d, ok := zipIndex(r, size, entries, indexLimit)
	if !ok {
		return nil, 0, false
	}
	z, err := zip.NewReader(r, size)
	return z, d.start, err == nil && len(z.File) == d.count
}

func indexedZip(f *os.File, size int64, limit int) (*zip.Reader, bool) {
	z, _, ok := boundedZIP(f, size, limit, min(4<<20, int64(limit)*1024))
	return z, ok
}

func packageDistribution(p string, deadline time.Time) []distributionRef {
	f, fp, ok := localReviewFile(p, 1<<30)
	if !ok {
		return nil
	}
	defer f.Close()
	z, ok := indexedZip(f, fp.Size, 1)
	if !ok {
		return nil
	}
	member := z.File[0]
	if !member.Mode().IsRegular() || !plainComponent(member.Name) || !strings.HasSuffix(member.Name, ".pkg") || member.UncompressedSize64 > 2<<30 {
		return nil
	}
	stream, err := member.Open()
	if err != nil {
		return nil
	}
	defer stream.Close()
	refs := distributionManifest(io.LimitReader(stream, 6<<20), member.UncompressedSize64)
	if !unchangedLocal(fp) || time.Now().After(deadline) {
		return nil
	}
	return refs
}

// XAR installers, distribution receipts and XIP product checks share
// the same framing. Read exactly the declared compressed span so a stream
// ending early cannot shift subsequent payload offsets.
func xarData(r io.Reader, length, size uint64) ([]byte, bool) {
	data := make([]byte, int(length))
	if _, err := io.ReadFull(r, data); err != nil {
		return nil, false
	}
	z, err := zlib.NewReader(bytes.NewReader(data))
	if err != nil {
		return nil, false
	}
	defer z.Close()
	raw, err := io.ReadAll(io.LimitReader(z, int64(size)+1))
	return raw, err == nil && uint64(len(raw)) == size
}
func xarIndex(r io.Reader, capacity, limit uint64) ([]byte, uint64, bool) {
	var h [28]byte
	be := binary.BigEndian
	if _, err := io.ReadFull(r, h[:]); err != nil || string(h[:4]) != "xar!" || be.Uint16(h[4:]) != 28 || be.Uint16(h[6:]) != 1 {
		return nil, 0, false
	}
	length, size := be.Uint64(h[8:]), be.Uint64(h[16:])
	if length == 0 || length > limit || size == 0 || size > 2*limit || 28+length >= capacity {
		return nil, 0, false
	}
	raw, ok := xarData(r, length, size)
	return raw, length, ok
}

func xarInstaller(f *os.File, size int64, kind string) bool {
	raw, _, ok := xarIndex(io.NewSectionReader(f, 0, size), uint64(size), 2<<20)
	var toc struct {
		XMLName xml.Name `xml:"xar"`
		Names   []string `xml:"toc>file>name"`
	}
	if !ok || xml.Unmarshal(raw, &toc) != nil {
		return false
	}
	var pkg, meta, content bool
	for _, name := range toc.Names {
		pkg = pkg || name == "Distribution" || name == "PackageInfo"
		meta = meta || name == "Metadata"
		content = content || name == "Content"
	}
	return kind == ".pkg" && pkg || kind == ".xip" && meta && content
}

func distributionManifest(r io.Reader, capacity uint64) []distributionRef {
	raw, length, ok := xarIndex(r, capacity, 1<<20)
	if !ok {
		return nil
	}
	var toc struct {
		XMLName xml.Name `xml:"xar"`
		Items   []struct {
			Name   string `xml:"name"`
			Type   string `xml:"type"`
			Offset uint64 `xml:"data>offset"`
			Length uint64 `xml:"data>length"`
			Size   uint64 `xml:"data>size"`
		} `xml:"toc>file"`
	}
	if xml.Unmarshal(raw, &toc) != nil || len(toc.Items) > 128 {
		return nil
	}
	known := map[string]bool{}
	idx := -1
	for i, x := range toc.Items {
		if !plainComponent(x.Name) || known[x.Name] {
			return nil
		}
		known[x.Name] = true
		if x.Name == "Distribution" && x.Type == "file" {
			idx = i
		}
	}
	if idx < 0 {
		return nil
	}
	f := toc.Items[idx]
	if f.Offset > 3<<20 || f.Length == 0 || f.Length > 256<<10 || f.Size == 0 || f.Size > 512<<10 || 28+length+f.Offset+f.Length > capacity {
		return nil
	}
	if _, err := io.CopyN(io.Discard, r, int64(f.Offset)); err != nil {
		return nil
	}
	text, ok := xarData(r, f.Length, f.Size)
	if !ok {
		return nil
	}
	var dist struct {
		XMLName xml.Name          `xml:"installer-gui-script"`
		Refs    []distributionRef `xml:"pkg-ref"`
	}
	if xml.Unmarshal(text, &dist) != nil || len(dist.Refs) == 0 || len(dist.Refs) > 24 {
		return nil
	}
	seen := map[string]bool{}
	for _, v := range dist.Refs {
		if seen[v.ID] || len(v.ID) > 190 || !bundleID.MatchString(v.ID) || !versionDigits.MatchString(v.Version) || !strings.HasPrefix(v.Name, "#") || !known[v.Name[1:]] || !strings.HasSuffix(v.Name, ".pkg") {
			return nil
		}
		seen[v.ID] = true
	}
	return dist.Refs
}
