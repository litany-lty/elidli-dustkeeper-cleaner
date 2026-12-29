package forage

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"dustkeeper/internal/strictjson"
)

const (
	legacyIDE        = "无法确认已安装的 IDE 版本，或存在多个在用版本"
	legacyReferences = "当前插件目录含链接、自定义路径或无法排除旧版引用"
	legacyPluginData = "插件结构或来源不明，或混有配置、缓存及其他数据"
	legacyPluginPeer = "未在当前 IDE 确认同一插件标识"
)

type legacyIDEFamily struct {
	title, profile, bundle, code string
}

var legacyFamilies = []legacyIDEFamily{
	{"IntelliJ IDEA", "IntelliJIdea", "com.jetbrains.intellij", "IU"},
	{"IntelliJ IDEA", "IdeaIC", "com.jetbrains.intellij.ce", "IC"},
	{"PyCharm", "PyCharm", "com.jetbrains.pycharm", "PY"},
	{"PyCharm", "PyCharmCE", "com.jetbrains.pycharm.ce", "PC"},
	{"GoLand", "GoLand", "com.jetbrains.goland", "GO"},
	{"WebStorm", "WebStorm", "com.jetbrains.webstorm", "WS"},
	{"PhpStorm", "PhpStorm", "com.jetbrains.phpstorm", "PS"},
	{"CLion", "CLion", "com.jetbrains.clion", "CL"},
	{"DataGrip", "DataGrip", "com.jetbrains.datagrip", "DB"},
	{"RubyMine", "RubyMine", "com.jetbrains.rubymine", "RM"},
	{"Rider", "Rider", "com.jetbrains.rider", "RD"},
}

var legacyVersion = regexp.MustCompile("^([2][0-9]{3})[.]([1-9][0-9]?)([.][0-9]+){0,2}$")

func legacySeries(v string) (string, int) {
	m := legacyVersion.FindStringSubmatch(v)
	if m == nil {
		return "", 0
	}
	year, _ := strconv.Atoi(m[1])
	minor, _ := strconv.Atoi(m[2])
	return m[1] + "." + m[2], year*100 + minor
}

type legacyInstalledIDE struct {
	family           legacyIDEFamily
	version, profile string
	series           int
	proofs           []Fingerprint
}

// The only non-home scope is the system Applications directory on a native
// host. Inspect the application identity and executable, never its settings.
func (r *legacyReview) appInfo(p string) (os.FileInfo, bool) {
	if r.e.insideHome(p) {
		return r.stat(p, true)
	}
	if !r.e.nativeUser() || !contains("/Applications", p) || protectedBy(r.deny, p, true) || r.stopped() {
		return nil, false
	}
	var info os.FileInfo
	dir := "/"
	for _, n := range strings.Split(strings.TrimPrefix(p, "/"), "/") {
		dir = filepath.Join(dir, n)
		var err error
		info, err = os.Lstat(dir)
		if err != nil || !legacyLocalStat(info) || !(info.IsDir() || dir == p && info.Mode().IsRegular()) {
			return nil, false
		}
	}
	return info, info != nil && legacyLocalVolume(p)
}

func (r *legacyReview) installedIDE(app string) *legacyInstalledIDE {
	marker := filepath.Join(app, "Contents/Info.plist")
	fi, ok := r.appInfo(marker)
	if !ok {
		return nil
	}
	b, plist, ok := r.readSmall(filePrint(marker, fi), 512<<10)
	if !ok {
		return nil
	}
	release, ok := boundedRelease(b, filepath.Base(app), r.deadline, false)
	if !ok || !legacyName(release.exe) {
		return nil
	}
	series, n := legacySeries(release.version)
	if n == 0 {
		return nil
	}
	bin := filepath.Join(app, "Contents/MacOS", release.exe)
	exe, ok := r.appInfo(bin)
	if !ok || !exe.Mode().IsRegular() || exe.Size() < 1 || exe.Mode()&0111 == 0 {
		return nil
	}
	product := filepath.Join(app, "Contents/Resources/product-info.json")
	fi, ok = r.appInfo(product)
	if !ok {
		return nil
	}
	b, jsonFP, ok := r.readSmall(filePrint(product, fi), 1<<20)
	if !ok {
		return nil
	}
	opts := strictjson.Defaults()
	opts.IntegerOnly = false
	opts.StrictStruct = false
	var fields map[string]any
	if strictjson.Unmarshal(b, &fields, opts) != nil {
		return nil
	}
	for _, f := range legacyFamilies {
		if strings.EqualFold(release.id, f.bundle) && fields["version"] == release.version &&
			fields["productCode"] == f.code && fields["dataDirectoryName"] == f.profile+series {
			return &legacyInstalledIDE{f, release.version, f.profile + series, n, []Fingerprint{plist, jsonFP, filePrint(bin, exe)}}
		}
	}
	return nil
}

func (r *legacyReview) plugins() {
	base := r.e.rel("Library", "Application Support", "JetBrains")
	profiles, ok := r.listing(base, 512)
	if !ok {
		return
	}
	roots := []string{r.e.rel("Applications"), r.e.rel("Applications", "JetBrains"), r.e.rel("Applications", "JetBrains Toolbox")}
	if r.e.nativeUser() {
		roots = append(roots, "/Applications")
	}
	installed := map[string]*legacyInstalledIDE{}
	blocked := map[string]bool{}
	for _, root := range roots {
		if r.stopped() {
			return
		}
		if _, err := os.Lstat(root); os.IsNotExist(err) {
			continue
		}
		if _, ok := r.appInfo(root); !ok {
			r.skip(legacyIDE)
			return
		}
		apps, ok := apkEntries(root, 4096)
		if !ok {
			r.skip(legacyIDE)
			return
		}
		for _, app := range apps {
			if r.stopped() {
				return
			}
			name := app.Name()
			if !strings.HasSuffix(name, ".app") || !legacyName(name) {
				continue
			}
			for _, f := range legacyFamilies {
				if !strings.HasPrefix(strings.ToLower(name), strings.ToLower(f.title)) {
					continue
				}
				ide := r.installedIDE(filepath.Join(root, name))
				if ide == nil || ide.family.title != f.title {
					blocked[f.title] = true
				} else if prior := installed[ide.family.profile]; prior != nil {
					blocked[f.title] = true
				} else {
					installed[ide.family.profile] = ide
				}
				break
			}
		}
	}
	for _, f := range legacyFamilies {
		if r.stopped() {
			return
		}
		var older []string
		active := installed[f.profile]
		for _, d := range profiles {
			v, ok := strings.CutPrefix(d.Name(), f.profile)
			if !ok || v == "" || v[0] < '0' || v[0] > '9' {
				continue
			}
			series, n := legacySeries(v)
			if !d.IsDir() || n == 0 || series != v || active == nil || active.series < n {
				blocked[f.title] = true
				continue
			}
			if n < active.series {
				older = append(older, d.Name())
			}
		}
		if blocked[f.title] {
			r.skip(legacyIDE)
			continue
		}
		if active == nil || len(older) == 0 {
			continue
		}
		r.reviewProfiles(base, active, older)
	}
}

func (r *legacyReview) reviewProfiles(base string, ide *legacyInstalledIDE, older []string) {
	current := filepath.Join(base, ide.profile)
	currentInfo, ok := r.stat(current, false)
	if !ok {
		r.skip(legacyReferences)
		return
	}
	entries, ok := r.listing(current, 1024)
	if !ok {
		r.skip(legacyReferences)
		return
	}
	for _, d := range entries {
		name := strings.ToLower(d.Name())
		if name == "idea.properties" || strings.HasSuffix(name, ".vmoptions") || (d.Name() == "plugins" && !d.IsDir()) {
			r.skip(legacyReferences)
			return
		}
	}
	// An active plugin can be a symlink to an old folder, or contain a
	// nested link. Never follow it, even if it appears to stay under home.
	peers := map[string]int{}
	proofs := append([]Fingerprint{filePrint(current, currentInfo)}, ide.proofs...)
	if !r.activePlugins(filepath.Join(current, "plugins"), 0, peers, &proofs) {
		r.skip(legacyReferences)
		return
	}
	first := len(r.out.Items)
	for _, profile := range older {
		if r.stopped() {
			break
		}
		dir := filepath.Join(base, profile, "plugins")
		if _, ok := r.stat(dir, false); !ok {
			r.skip(legacyUnsafe)
			continue
		}
		if r.e.inCheckout(dir) {
			r.skip(legacyTracked)
			continue
		}
		groups, ok := r.listing(dir, 1024)
		if !ok {
			r.skip(legacyUnsafe)
			continue
		}
		r.e.inspectionProgress("legacyPlugins", len(r.out.Items), 0)
		for _, d := range groups {
			if r.stopped() {
				break
			}
			if !d.IsDir() || !legacyName(d.Name()) {
				r.skip(legacyPluginData)
				continue
			}
			p := filepath.Join(dir, d.Name())
			if protectedBy(r.deny, p, true) {
				r.skip(legacyUnsafe)
				continue
			}
			var group legacyPluginGroup
			if why := r.pluginFolder(p, 0, &group); why != "" {
				r.skip(why)
				continue
			}
			if group.id == "" || peers[group.id] != 1 {
				r.skip(legacyPluginPeer)
				continue
			}
			if !r.still(group.proofs) || r.busy(p, true) {
				r.skip(legacyChanged)
				continue
			}
			h := sha256.New()
			for _, fp := range group.proofs {
				fmt.Fprintf(h, "%s\x00%d:%d:%d:%d:%d:%t\n", fp.Path[len(p):], fp.Device, fp.Inode, fp.Size, fp.ModTime.UnixNano(), fp.ChangeNS, fp.IsDir)
			}
			r.add(LegacyDevItem{Kind: "ide_plugin", Project: profile, Group: d.Name(), Path: p, Files: group.files, Bytes: group.bytes,
				Fingerprint: hex.EncodeToString(h.Sum(nil)),
				Reason:      "旧 IDE 插件目录。回到旧版本时可能需重新安装，建议保留难以重新取得的插件。",
				Evidence: []string{
					fmt.Sprintf("已安装 %s %s，当前插件目录内有相同插件 ID，未见链接引用。", ide.family.title, ide.version),
					"整组只含 JAR 和已识别的原生库。指纹来自目录和文件元数据，不代表内容完全一致。",
				},
			}, group.activity, group.proofs)
		}
	}
	r.bind(first, proofs, "")
}

// Gather deployment identifiers, not plugin names or plugin settings. Only
// a descriptor in a top-level plugin's lib/ directory can identify a peer.
func (r *legacyReview) activePlugins(dir string, depth int, peers map[string]int, proofs *[]Fingerprint) bool {
	if depth > 12 || r.stopped() {
		return false
	}
	info, ok := r.stat(dir, false)
	if !ok || !info.IsDir() {
		return false
	}
	*proofs = append(*proofs, filePrint(dir, info))
	entries, ok := r.listing(dir, 4096)
	if !ok {
		return false
	}
	for _, d := range entries {
		if !legacyName(d.Name()) && d.Name() != ".DS_Store" {
			return false
		}
		p := filepath.Join(dir, d.Name())
		if d.IsDir() {
			if !r.activePlugins(p, depth+1, peers, proofs) {
				return false
			}
			continue
		}
		fi, ok := r.stat(p, true)
		if !ok || !fi.Mode().IsRegular() {
			return false
		}
		fp := filePrint(p, fi)
		if depth == 2 && filepath.Base(dir) == "lib" && strings.HasSuffix(d.Name(), ".jar") {
			id, ok := r.pluginJar(fp)
			if ok && id != "" {
				peers[id]++
				*proofs = append(*proofs, fp)
			}
		}
	}
	return true
}

type legacyPluginGroup struct {
	id       string
	activity legacyActivity
	proofs   []Fingerprint
	files    int
	bytes    int64
}

func (r *legacyReview) pluginFolder(dir string, depth int, g *legacyPluginGroup) string {
	if depth > 10 || len(g.proofs) > 2048 {
		return legacyPluginData
	}
	fi, ok := r.stat(dir, true)
	if !ok || !fi.IsDir() {
		return legacyUnsafe
	}
	if why := r.observe(dir, fi, &g.activity); why != "" {
		return why
	}
	g.proofs = append(g.proofs, filePrint(dir, fi))
	entries, ok := r.listing(dir, 2048)
	if !ok || len(entries) == 0 {
		return legacyPluginData
	}
	for _, d := range entries {
		if !legacyName(d.Name()) || len(g.proofs) > 2048 {
			return legacyPluginData
		}
		p := filepath.Join(dir, d.Name())
		if d.IsDir() {
			if depth == 0 && d.Name() != "lib" && d.Name() != "bin" && d.Name() != "native" {
				return legacyPluginData
			}
			if why := r.pluginFolder(p, depth+1, g); why != "" {
				return why
			}
			continue
		}
		fi, ok := r.stat(p, true)
		if !ok || !fi.Mode().IsRegular() || fi.Size() <= 0 || fi.Size() > 512<<20 || diskBytes(fi) <= 0 {
			return legacyUnsafe
		}
		if why := r.observe(p, fi, &g.activity); why != "" {
			return why
		}
		fp := filePrint(p, fi)
		switch filepath.Ext(p) {
		case ".jar":
			id, ok := r.pluginJar(fp)
			if !ok {
				return legacyPluginData
			}
			if id != "" {
				if depth != 1 || filepath.Base(dir) != "lib" || g.id != "" {
					return legacyPluginData
				}
				g.id = id
			}
		case ".dylib", ".so", ".jnilib", ".dll":
			if !legacyNative(fp) {
				return legacyPluginData
			}
		default:
			return legacyPluginData
		}
		g.files++
		g.bytes += diskBytes(fi)
		g.proofs = append(g.proofs, fp)
	}
	return ""
}

func (r *legacyReview) pluginJar(fp Fingerprint) (string, bool) {
	if r.stopped() {
		return "", false
	}
	f, before, ok := localReviewFile(fp.Path, 512<<20)
	if !ok {
		return "", false
	}
	defer f.Close()
	if !fp.matches(before) {
		return "", false
	}
	z, ok := indexedZip(f, fp.Size, 32000)
	if !ok {
		return "", false
	}
	var id string
	isJar := false
	for i, member := range z.File {
		if i%128 == 0 && r.stopped() || !legacyZipMember(member) {
			return "", false
		}
		if member.Name == "META-INF/MANIFEST.MF" || strings.HasSuffix(member.Name, ".class") {
			isJar = true
		}
		if !strings.EqualFold(member.Name, "META-INF/plugin.xml") {
			continue
		}
		if id != "" || member.Name != "META-INF/plugin.xml" {
			return "", false
		}
		raw, ok := zipPayload(member, 512<<10)
		var descriptor struct {
			XMLName  xml.Name `xml:"idea-plugin"`
			IDs      []string `xml:"id"`
			Versions []string `xml:"version"`
		}
		if !ok || xml.Unmarshal(raw, &descriptor) != nil || len(descriptor.IDs) != 1 ||
			len(descriptor.Versions) != 1 || !legacyName(descriptor.IDs[0]) ||
			strings.TrimSpace(descriptor.Versions[0]) == "" {
			return "", false
		}
		id = descriptor.IDs[0]
	}
	return id, (id != "" || isJar) && unchangedLocal(fp) && !r.stopped()
}

func legacyNative(fp Fingerprint) bool {
	f, before, ok := localReviewFile(fp.Path, 512<<20)
	if !ok {
		return false
	}
	defer f.Close()
	var data [64]byte
	if !fp.matches(before) {
		return false
	}
	if _, err := f.ReadAt(data[:], 0); err != nil || !unchangedLocal(fp) {
		return false
	}
	be, le := binary.BigEndian, binary.LittleEndian
	ext := filepath.Ext(fp.Path)
	magic := be.Uint32(data[:4])
	if ext == ".dll" {
		offset := int64(le.Uint32(data[60:64]))
		if string(data[:2]) != "MZ" || offset < 64 {
			return false
		}
		_, err := f.ReadAt(data[:24], offset)
		return err == nil && string(data[:4]) == "PE\x00\x00" && le.Uint16(data[22:24])&0x2000 != 0
	}
	if ext == ".so" && magic == 0x7f454c46 {
		return (data[4] == 1 || data[4] == 2) && data[6] == 1 &&
			(data[5] == 1 && le.Uint16(data[16:18]) == 3 || data[5] == 2 && be.Uint16(data[16:18]) == 3)
	}
	// Universal Mach-O shares its first four bytes with Java classes.
	// Require a bounded slice table and a real dylib or bundle header.
	check := func(b []byte) bool {
		order := binary.ByteOrder(le)
		if be.Uint32(b[:4]) == 0xfeedfacf {
			order = be
		} else if be.Uint32(b[:4]) != 0xcffaedfe {
			return false
		}
		kind := order.Uint32(b[12:16])
		return kind == 6 || kind == 8
	}
	if magic != 0xcafebabe && magic != 0xcafebabf {
		return check(data[:])
	}
	n := be.Uint32(data[4:8])
	if n == 0 || n > 16 {
		return false
	}
	width := 20
	if magic == 0xcafebabf {
		width = 32
	}
	for i := 0; i < int(n); i++ {
		if _, err := f.ReadAt(data[:width], int64(8+i*width)); err != nil {
			return false
		}
		off, size := uint64(be.Uint32(data[8:12])), uint64(be.Uint32(data[12:16]))
		if width == 32 {
			off, size = be.Uint64(data[8:16]), be.Uint64(data[16:24])
		}
		if off < uint64(8+int(n)*width) || off >= uint64(fp.Size) || size < 32 || size > uint64(fp.Size)-off {
			return false
		}
		if _, err := f.ReadAt(data[:32], int64(off)); err != nil || !check(data[:]) {
			return false
		}
	}
	return unchangedLocal(fp)
}
