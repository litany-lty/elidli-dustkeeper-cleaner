package forage

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"hash/crc32"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// A handoff can cite one screenshot in a directory which also contains
// thousands of tests. Even with a precise citation, isolate only superseded
// numbered test runs with a matching pose/state record for every picture.
// Never stage the records or claim the old scene can be regenerated exactly.
var shotRun = regexp.MustCompile(`^([A-Za-z]{2,32})([0-9]{1,5})$`)
var shotFile = regexp.MustCompile(`^(step|stop|cue|p)[0-9]{1,4}(\.[0-9]+)?\.png$`)
var textReference = regexp.MustCompile(`(?i)\.(?:html?|md|ts|tsx|js|jsx|mjs|cjs|lua|py|swift|txt|sh|zsh|json|jsonl|csv|tsv|css|svg|xml|yaml|yml|toml|ini|ffconcat|edl|fcpxml|gltf|rs|go|vue|rb|cpp|mm)$`)
var refPrivate = regexp.MustCompile(`(?i)secret|password|credentials?|api[-_]?key|keychain|auth|account|application-local|cookie|token|history|session|private|\.env|antigravity|密钥|密码|凭据`)

type studyFence struct {
	walk   *taskWalk
	stamps map[string]string
	read   int64
	last   time.Time
}

func (z *studyFence) check() bool {
	if z.walk.stop() {
		return false
	}
	if time.Since(z.last) > 1*time.Second {
		z.last = time.Now()
		if z.walk.out.Packages && z.walk.focus == "" {
			z.walk.g.e.inspectionProgress("workCheck", int(z.walk.packageRead>>20), 0)
		} else {
			z.walk.g.e.inspectionProgress("workCheck", int(z.read>>20), 0)
		}
		if z.walk.guard() != nil {
			return false
		}
	}
	return true
}
func (z *studyFence) readFile(p string, limit int64) ([]byte, int64, bool) {
	w := z.walk
	if !z.check() || refPrivate.MatchString(filepath.Base(p)) || !taskName(filepath.Base(p)) {
		return nil, 0, false
	}
	s, ok := w.standalone(p)
	if !ok || s.Size > limit || z.read+s.Size > 6<<30 || s.Mode&0022 != 0 {
		return nil, 0, false
	}
	fd, err := unix.Open(p, goalRead, 0)
	if err != nil {
		return nil, 0, false
	}
	file := os.NewFile(uintptr(fd), "review-file")
	defer file.Close()
	var t unix.Stat_t
	if unix.Fstat(fd, &t) != nil || taskStamp(&s) != taskStamp(&t) {
		return nil, 0, false
	}
	at, ok := goalAttributes(fd, t.Ino)
	if !ok {
		return nil, 0, false
	}
	z.read += s.Size
	b, err := io.ReadAll(io.LimitReader(file, s.Size+1))
	if err != nil || int64(len(b)) != s.Size || unix.Fstat(fd, &t) != nil || taskStamp(&s) != taskStamp(&t) || !goalLive(p, s, true) {
		return nil, 0, false
	}
	z.stamps[p] = taskStamp(&s)
	return b, at.private, true
}
func (z *studyFence) directory(p string, limit int) ([]string, bool) {
	w := z.walk
	if !z.check() || !w.folder(p) || protectedBy(w.g.e.userAvoid, p, true) {
		return nil, false
	}
	d, err := (directoryScope{dev: w.g.dev, reserved: w.reserved, forbidMode: 0022, forbidFlags: ^uint32(0)}).read(p, nil, limit)
	if err != nil {
		return nil, false
	}
	d.Close()
	if len(d.names) == 0 {
		return nil, false
	}
	z.stamps[p] = taskStamp(&d.st)
	sort.Strings(d.names)
	return d.names, true
}
func (z *studyFence) stable() bool {
	if !z.check() {
		return false
	}
	for p, mark := range z.stamps {
		var s unix.Stat_t
		if unix.Lstat(p, &s) != nil || taskStamp(&s) != mark || s.Flags != 0 || s.Mode&0022 != 0 {
			return false
		}
	}
	return true
}

// Static references are vetoes only. Absence of a match never proves that
// dynamically assembled paths will not be used. Preview discloses this.
func (z *studyFence) references(a *taskDir, output string, root []string) (map[string]bool, bool) {
	veto := map[string]bool{}
	// Compare only the bounded set of names which actually exist. Arbitrary
	// base64 substrings must never exhaust the reference budget.
	possible := map[string]bool{}
	for _, n := range root {
		if shotRun.MatchString(n) {
			possible[strings.ToLower(n)] = true
		}
	}
	var total int64
	seen := 0
	scan := func(p string, html bool) bool {
		seen++
		if seen > 4096 {
			return false
		}
		b, _, ok := z.readFile(p, 80<<20)
		if !ok || !utf8.Valid(b) || bytes.IndexByte(b, 0) >= 0 {
			return false
		}
		total += int64(len(b))
		if total > 512<<20 {
			return false
		}
		if html && !bytes.Contains(bytes.ToLower(b[:min(1024, len(b))]), []byte("<html")) && !bytes.Contains(bytes.ToLower(b[:min(1024, len(b))]), []byte("<!doctype html")) {
			return false
		}
		// Parse ASCII runs once. Skip long, contiguous base64 payloads.
		fields := func(data []byte) bool {
			for pos := 0; pos < len(data); {
				if pos&65535 == 0 && !z.check() {
					return false
				}
				start := pos
				for pos < len(data) && asciiWord(data[pos]) {
					pos++
				}
				if pos-start >= 3 && pos-start <= 37 {
					part := strings.ToLower(string(data[start:pos]))
					if possible[part] {
						veto[part] = true
					}

				}
				pos++
			}
			return true
		}
		if !fields(b) {
			return false
		}
		if bytes.IndexByte(b, '%') >= 0 {
			// Decode valid byte escapes even in a page with unrelated CSS percentages.
			for step := 0; step < 2; step++ {
				out := make([]byte, 0, len(b))
				for i := 0; i < len(b); i++ {
					if b[i] == '%' && i+2 < len(b) {
						if part, er := url.PathUnescape(string(b[i : i+3])); er == nil {
							out = append(out, part...)
							i += 2
							continue
						}
					}
					out = append(out, b[i])
				}
				if bytes.Equal(out, b) {
					break
				}
				if !fields(out) {
					return false
				}
				b = out
			}
		}
		return true
	}
	if !scan(output, true) {
		return nil, false
	}
	// Include nested scripts, manifests and pages. Readlink is a metadata
	// veto only: never descend through a link, even to a sibling directory.
	checked := 0
	err := filepath.WalkDir(a.bucket.path, func(p string, d os.DirEntry, err error) error {
		checked++
		if err != nil || !z.check() || checked > 20000 {
			return errDish
		}
		if p == a.bucket.path {
			return nil
		}
		n := d.Name()
		if d.Type()&os.ModeSymlink != 0 {
			s, err := os.Readlink(p)
			if err != nil || textReference.MatchString(n) {
				return errDish
			}
			for _, seg := range strings.Split(s, "/") {
				if possible[strings.ToLower(seg)] {
					veto[strings.ToLower(seg)] = true
				}
			}
			return nil
		}
		if d.IsDir() {
			if !taskName(n) || refPrivate.MatchString(n) || !z.walk.folder(p) || protectedBy(z.walk.g.e.userAvoid, p, true) {
				return errDish
			}
			return nil
		}
		if textReference.MatchString(n) && (!d.Type().IsRegular() || !scan(p, false)) {
			return errDish
		}
		return nil
	})
	if err != nil {
		return nil, false
	}
	return veto, true
}
func asciiWord(c byte) bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}
func imageCheck(b []byte) (uint64, bool) {
	if len(b) < 57 || !bytes.Equal(b[:8], []byte("\x89PNG\r\n\x1a\n")) {
		return 0, false
	}
	var dim uint64
	data := false
	for i, n := 8, 0; i+12 <= len(b) && n < 4096; n++ {
		end := i + 8 + int(binary.BigEndian.Uint32(b[i:]))
		if end+4 > len(b) || crc32.ChecksumIEEE(b[i+4:end]) != binary.BigEndian.Uint32(b[end:]) {
			return 0, false
		}
		switch string(b[i+4 : i+8]) {
		case "IHDR":
			if i != 8 || end != i+21 {
				return 0, false
			}
			w, h := binary.BigEndian.Uint32(b[i+8:]), binary.BigEndian.Uint32(b[i+12:])
			if min(w, h) < 128 || max(w, h) > 4096 {
				return 0, false
			}
			dim = uint64(w)<<32 | uint64(h)
		case "IDAT":
			data = data || end > i+8
		case "IEND":
			return dim, dim != 0 && data && end == i+8 && end+4 == len(b)
		case "acTL", "eXIf", "iTXt", "zTXt", "tEXt":
			return 0, false
		}
		i = end + 4
	}
	return 0, false
}
func (z *studyFence) runFiles(dir string) ([]dishPart, bool) {
	names, ok := z.directory(dir, 257)
	if !ok {
		return nil, false
	}
	available := map[string]bool{}
	for _, n := range names {
		available[n] = true
	}
	if !available["errors.json"] {
		return nil, false
	}
	b, _, ok := z.readFile(dir+"/errors.json", 256<<10)
	if !ok || string(bytes.TrimSpace(b)) != "[]" {
		return nil, false
	}
	var parts []dishPart
	var wh uint64
	for _, n := range names {
		if !shotFile.MatchString(n) {
			continue
		}
		side := strings.TrimSuffix(n, ".png") + ".json"
		if !available[side] {
			return nil, false
		}
		b, _, ok := z.readFile(dir+"/"+side, 256<<10)
		var states map[string]json.RawMessage
		if !ok || json.Unmarshal(b, &states) != nil || len(states) != 2 || !stateObject(states["pose"]) || !stateObject(states["state"]) {
			return nil, false
		}
		p := dir + "/" + n
		raw, private, ok := z.readFile(p, 16<<20)
		if !ok || private <= 0 {
			return nil, false
		}
		dim, ok := imageCheck(raw)
		if !ok || wh != 0 && dim != wh {
			return nil, false
		}
		wh = dim
		parts = append(parts, dishPart{p, private})
	}
	return parts, len(parts) >= 4 && len(parts)*2+1 == len(names)
}
func (z *studyFence) shots(a *taskDir, output string) ([]dishPart, error) {
	w := z.walk
	root, ok := z.directory(a.bucket.path, 4096)
	if !ok {
		return nil, errDish
	}
	refs, ok := z.references(a, output, root)
	if !ok {
		return nil, errHeldDish
	}
	type set struct {
		name, kind string
		number     int
		time       int64
		parts      []dishPart
	}
	families := map[string][]set{}
	for _, n := range root {
		match := shotRun.FindStringSubmatch(n)
		if match == nil || !originSafe(n) || cleanPart.MatchString(n) {
			continue
		}
		dir := filepath.Join(a.bucket.path, n)
		if !a.study.galleries[dir] {
			continue
		}
		if a.study.protected[w.idx.token("work-child", "Documents/"+a.Folder+"/"+strings.ToLower(n))] {
			continue
		}
		items, ok := z.runFiles(dir)
		if !ok {
			continue
		}
		var latest int64
		for _, part := range items {
			var st unix.Stat_t
			if unix.Lstat(part.path, &st) != nil {
				return nil, errDish
			}
			latest = max(latest, st.Ctim.Nano(), st.Mtim.Nano(), st.Btim.Nano())
		}
		k := strings.ToLower(match[1])
		num, _ := strconv.Atoi(match[2])
		families[k] = append(families[k], set{n, k, num, latest, items})
	}
	var parts []dishPart
	for _, sets := range families {
		highest, last := -1, int64(0)
		for _, r := range sets {
			highest = max(highest, r.number)
			last = max(last, r.time)
		}
		for _, r := range sets {
			if r.number == highest || r.time == last || refs[strings.ToLower(r.name)] {
				continue
			}
			if r.time/int64(time.Second) > w.out.ScannedAt-7*86400 {
				continue
			}
			parts = append(parts, r.parts...)
		}
	}
	if !z.stable() {
		return nil, errDish
	}
	sort.Slice(parts, func(i, j int) bool { return parts[i].path < parts[j].path })
	return parts, nil
}
