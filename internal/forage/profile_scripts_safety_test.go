package forage

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestScriptFormatProof(t *testing.T) {
	// Independent Chromium base/hash/hash_unittest.cc ASCII test vectors.
	for i, expected := range []uint32{2394271580, 2806845956, 2484860346, 2794219650} {
		if scriptKeyHash([]byte("hello world"[:8+i])) != expected {
			t.Fatal("PersistentHash mismatch at", 8+i)
		}
	}
	const key = "_keyhttps://assets.example/site.js?ver=2 \nhttps://example.com/"
	used := indexFixtureNow
	valid := func(b []byte, id uint64) bool {
		return validJavaScriptPayload(bytes.NewReader(b), int64(len(b)), id, webIndexEntry{used: used, size: int64(len(b)+255) &^ 255})
	}
	for _, size := range []int{384, 4096, 4104, 15360, 16384, 16392} {
		b, id := scriptFixturePayload(key, size, used)
		if valid(b, id) != (size <= 16384) {
			t.Fatalf("invalid size decision %d", size)
		}
	}
	for _, bad := range []string{
		"1/0/https://assets.example/site.js",
		"https://assets.example/site.js",
		"file:///secret.js",
		"_keyfile:///secret.js \nhttps://example.com/",
		"_keyhttps://user:password@assets.example/site.js \nhttps://example.com/",
		"_keyhttps://assets.example/site.js#x \nhttps://example.com/",
		"_keyhttps://assets.example/site.wasm \nhttps://example.com/",
		"_keyhttps://assets.example/site.js \n",
		"_keyhttps://assets.example/site.js \nhttps://example.com/private",
		key + " \nhttps://example.com",
		key + " \nhttps://example.com https://example.com unknown",
		strings.Repeat("a", 64),
	} {
		b, id := scriptFixturePayload(bad, 8192, used)
		if valid(b, id) {
			t.Fatal("accepted a non-script key or unknown context")
		}
	}
	b, id := scriptFixturePayload(key+" \nhttps://example.com https://example.com", 8192, used)
	if !valid(b, id) {
		t.Fatal("known NIK refused")
	}
	ordinary, oid := indexFixturePayload("1/0/https://assets.example/site.js")
	if !validWebPayload(bytes.NewReader(ordinary), int64(len(ordinary)), oid, true) || valid(ordinary, oid) {
		t.Fatal("HTTP response mistaken for compiled code")
	}
	b, id = scriptFixturePayload(key, 8192, used)
	start := 24 + len(key)
	mid := start + 8192
	meta := mid + 24
	le := binary.LittleEndian
	for _, tc := range []struct {
		name   string
		pos    int
		repair bool
	}{
		{"persistent hash", 16, false}, {"outer key", 24, false}, {"stream1 CRC", start + 103, false}, {"stream0 CRC", meta + 8, false},
		{"Blink marker", start, true}, {"unknown Blink flags", start + 9, true}, {"V8 magic", start + 19, true}, {"V8 length", start + 36, true},
		{"unclosed entry", mid + 8, false}, {"bad metadata size", meta + 8, true}, {"footer digest", len(b) - 56, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			changed := bytes.Clone(b)
			changed[tc.pos] ^= 1
			if tc.repair {
				le.PutUint32(changed[mid+12:], crc32.ChecksumIEEE(changed[start:mid]))
				le.PutUint32(changed[len(changed)-12:], crc32.ChecksumIEEE(changed[meta:meta+12]))
			}
			if valid(changed, id) {
				t.Fatal("unverified record admitted")
			}
		})
	}
	if validJavaScriptPayload(bytes.NewReader(b), int64(len(b)), id, webIndexEntry{used: used.Add(-2 * time.Hour), size: int64(len(b)+255) &^ 255}) ||
		validJavaScriptPayload(bytes.NewReader(b), int64(len(b)), id, webIndexEntry{used: used, size: int64(len(b)+511) &^ 255}) {
		t.Fatal("mismatched index accepted")
	}
}

func profileRename(t *testing.T, a, b string) {
	t.Helper()
	if err := os.Rename(a, b); err != nil {
		t.Fatal(err)
	}
}

func TestProfileScriptMissingProof(t *testing.T) {
	for _, mode := range []string{"empty GPU", "invalid marker", "missing real index", "corrupt index", "other partition", "partition link", "GPU link", "GPU hardlink", "unsafe GPU", "missing default GPU", "support project", "WASM", "HTTP directory", "threshold"} {
		t.Run(mode, func(t *testing.T) {
			x := splitTest(t, true)
			x.enableProfile()
			part := filepath.Join(x.paired, "Default/Partitions/p-demo-1")
			gpu := filepath.Join(part, "GPUCache")
			js := filepath.Dir(x.oldScript)
			marker := filepath.Join(gpu, "index")
			var err error
			switch mode {
			case "empty GPU":
				profileRename(t, gpu, gpu+".old")
				err = os.Mkdir(gpu, 0700)
			case "invalid marker":
				webWrite(t, marker, []byte("proof"))
			case "missing real index":
				profileRename(t, gpu+"/index-dir", gpu+"/backup")
			case "corrupt index":
				webWrite(t, gpu+"/index-dir/the-real-index", []byte("bad index"))
			case "other partition":
				profileRename(t, part, part+"-different")
			case "partition link":
				profileRename(t, part, part+".old")
				err = os.Symlink(part+".old", part)
			case "GPU link":
				profileRename(t, gpu, gpu+".old")
				err = os.Symlink(gpu+".old", gpu)
			case "GPU hardlink":
				err = os.Link(marker, x.p("linked"))
			case "unsafe GPU":
				err = os.Chmod(gpu, 0777)
			case "missing default GPU":
				profileRename(t, x.paired+"/Default/GPUCache", x.paired+"/Default/old")
			case "support project":
				webWrite(t, part+"/package.json", []byte("{}"))
			case "WASM":
				profileRename(t, js, filepath.Join(filepath.Dir(js), "wasm"))
			case "HTTP directory":
				profileRename(t, js, js+".old")
				profileRename(t, x.dir, js)
			case "threshold":
				// 63 eligible scripts plus an indexed HTTP entry cannot
				// reach the 1 MiB minimum on this 4 KiB allocation fixture.
				profileRename(t, x.oldScript, x.oldScript+".old")
			}
			if err != nil {
				t.Fatal(err)
			}
			for _, day := range []int{0, 3, 4} {
				if r := x.pass(day); r == nil || r.Watching != 0 || r.Deleted != 0 || r.ObservedBytes != 0 {
					t.Fatal("missing evidence supplied a candidate", r)
				}
			}
		})
	}
}

func TestProfileScriptIdentityRestarts(t *testing.T) {
	for _, mode := range []string{"app", "support", "default", "partition", "cache partition", "GPU", "GPU marker", "real index", "script index"} {
		t.Run(mode, func(t *testing.T) {
			x := splitTest(t, true)
			x.enableProfile()
			if a := x.pass(0); a.Watching != oldScriptCount {
				t.Fatal(a)
			}
			x.pass(3)
			x.pass(3)
			e := *x.env
			e.profileScripts = true
			deadline := time.Now().Add(4 * time.Second)
			locations := e.webLocations(deadline)
			if len(locations) != 1 {
				t.Fatal("missing paired location")
			}
			s, err := e.inspectWeb(locations[0], e.Now(), deadline)
			if err != nil || len(s.items) != oldScriptCount || !e.webIdentityCurrent(s) {
				t.Fatal("missing initial proof", err)
			}
			part := "/Default/Partitions/p-demo-1"
			gpu := x.paired + part + "/GPUCache"
			replaceRoot := func(path, child string) {
				profileRename(t, path, path+".old")
				if err := os.Mkdir(path, 0700); err != nil {
					t.Fatal(err)
				}
				profileRename(t, filepath.Join(path+".old", child), filepath.Join(path, child))
			}
			replaceFile := func(path string) {
				b, err := os.ReadFile(path)
				if err != nil {
					t.Fatal(err)
				}
				profileRename(t, path, path+".old")
				webWrite(t, path, b)
			}
			switch mode {
			case "app":
				replaceRoot(x.cache, "Default")
			case "support":
				replaceRoot(x.paired, "Default")
			case "default":
				replaceRoot(x.cache+"/Default", "Partitions")
			case "partition":
				replaceRoot(x.paired+part, "GPUCache")
			case "cache partition":
				replaceRoot(x.cache+part, "Code Cache")
			case "GPU":
				profileRename(t, gpu, gpu+".old")
				scriptFixtureMarker(t, gpu, x.env.Now())
			case "GPU marker":
				replaceFile(gpu + "/index")
			case "real index":
				replaceFile(gpu + "/index-dir/the-real-index")
			case "script index":
				replaceFile(filepath.Dir(x.oldScript) + "/index-dir/the-real-index")
			}
			if e.webIdentityCurrent(s) {
				t.Fatal("replaced paired identity still current")
			}
			if r := x.pass(1); r.Watching != oldScriptCount || r.Deleted != 0 || !exists(x.oldScript) {
				t.Fatal("inherited elapsed time", r)
			}
			e.Now = x.env.Now
			h, err := e.readWebHistory()
			if err != nil || len(h.Seen) != oldScriptCount {
				t.Fatal("no replacement history", err)
			}
			for _, v := range h.Seen {
				if v.Checks != 1 || v.First != e.Now().UnixNano() {
					t.Fatal("old watch survived replacement")
				}
			}
		})
	}
}

func TestScriptLegacyObservationHold(t *testing.T) {
	x := splitTest(t, false)
	// Exercise the ordinary Application Support code-cache policy. This
	// fixture has neither a split grant nor any automatic web grant yet.
	js := filepath.Join(x.app, "Code Cache/js")
	if err := os.MkdirAll(filepath.Dir(js), 0700); err != nil {
		t.Fatal(err)
	}
	profileRename(t, filepath.Dir(x.oldScript), js)
	scriptFixtureMarker(t, filepath.Join(x.app, "GPUCache"), x.env.Now())
	before, err := PlanCare(x.env, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	var original string
	for _, c := range before.Choices {
		if c.Path == js && c.Files == oldScriptCount {
			original = c.ID
		}
	}
	if original == "" {
		t.Fatal("ordinary script batch missing")
	}
	h, err := ObserveWeb(x.env, 5*time.Second, false)
	if err != nil || h.Watching != oldScriptCount+1 {
		t.Fatal("could not establish read-only hold", h, err)
	}
	members, err := x.env.webObservationMembers()
	if err != nil {
		t.Fatal(err)
	}
	x.grant()
	deadline := time.Now().Add(4 * time.Second)
	var matched bool
	for _, loc := range x.env.webLocations(deadline) {
		if loc.path != js {
			continue
		}
		s, err := x.env.inspectWeb(loc, x.env.Now(), deadline)
		if err != nil || len(s.items) != oldScriptCount {
			t.Fatal("expected verified scripts", err)
		}
		for _, item := range s.items {
			old := webStamp(s.loc, s.dir, item.file, item.used)
			if old == item.stamp || !members[old] || members[item.stamp] {
				t.Fatal("fixture did not exercise the legacy stamp")
			}
		}
		matched = true
	}
	if !matched {
		t.Fatal("missing JS location")
	}
	plan, err := PlanCare(x.env, 5*time.Second)
	if err != nil || len(plan.Choices) != 0 || len(plan.Web.Observed) != 2 {
		t.Fatal("script hold disappeared", err)
	}
	result, err := ApplyCare(x.env, []string{original}, 0, 5*time.Second)
	if err != nil || result.Deleted != 0 || !exists(filepath.Join(js, filepath.Base(x.oldScript))) {
		t.Fatal("held script deleted", result, err)
	}
	if result := x.step(0); result != nil {
		t.Fatal("automatic scope ignored hold", result)
	}
}

func TestScriptBlockMarker(t *testing.T) {
	x := splitTest(t, false)
	x.enableProfile()
	gpu := filepath.Join(x.paired, "Default/GPUCache")
	profileRename(t, gpu, gpu+".simple")
	le := binary.LittleEndian
	header := make([]byte, 368+4*65536)
	le.PutUint32(header, 0xc103cac3)
	le.PutUint32(header[4:], 0x30000)
	le.PutUint32(header[8:], 1)
	le.PutUint64(header[40:], indexFixtureStamp(x.env.Now().Add(-time.Hour)))
	le.PutUint64(header[48:], 512)
	webWrite(t, gpu+"/index", header)
	data := make([]byte, 8192+36*1024)
	le.PutUint32(data, 0xc104cac3)
	le.PutUint32(data[4:], 0x20000)
	le.PutUint32(data[12:], 36)
	le.PutUint32(data[16:], 1)
	le.PutUint32(data[20:], 1024)
	webWrite(t, gpu+"/data_0", data)
	if r := x.pass(0); r.Watching != oldScriptCount || r.Deleted != 0 {
		t.Fatal("clean marker rejected", r)
	}
	for _, off := range []int{0, 4, 8, 12, 16, 20, 56} {
		b := bytes.Clone(data)
		b[off] ^= 1
		webWrite(t, gpu+"/data_0", b)
		if r := x.pass(1); r.Watching != 0 || r.Deleted != 0 {
			t.Fatal("bad rankings block", off, r)
		}
	}
	webWrite(t, gpu+"/data_0", data)
	for _, off := range []int{0, 4, 8, 28, 32, 56} {
		b := bytes.Clone(header)
		b[off] ^= 1
		webWrite(t, gpu+"/index", b)
		if r := x.pass(1); r.Watching != 0 || r.Deleted != 0 {
			t.Fatal("bad v3 header", off, r)
		}
	}
}

type scriptMarkerRace struct {
	fakeSys
	t        *testing.T
	marker   string
	isolated string
}

func (s *scriptMarkerRace) Open(path string, recursive bool) (bool, bool) {
	if !recursive && s.isolated == "" && strings.HasPrefix(filepath.Base(path), ".dustkeeper-") && exists(path) {
		s.isolated = path
		data, err := os.ReadFile(s.marker)
		if err != nil {
			s.t.Fatal(err)
		}
		profileRename(s.t, s.marker, s.marker+".previous")
		webWrite(s.t, s.marker, data)
	}
	return false, true
}

func TestProfileScriptMarkerReplacedDuringPin(t *testing.T) {
	x := splitTest(t, true)
	x.enableProfile()
	x.pass(0)
	x.pass(3)
	x.pass(3)
	dir := filepath.Dir(x.oldScript)
	before, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	sys := &scriptMarkerRace{fakeSys: x.sys, t: t, marker: x.paired + "/Default/Partitions/p-demo-1/GPUCache/index"}
	x.env.Sys = sys
	r := x.pass(1)
	if sys.isolated == "" || exists(sys.isolated) || r.Deleted != 0 || r.Count != 0 || r.Skipped == 0 {
		t.Fatal("replaced GPU marker did not veto the final unlink", r)
	}
	after, err := os.ReadDir(dir)
	if err != nil || len(after) != len(before) {
		t.Fatal("failed to restore the isolated script", err)
	}
	for i, f := range before {
		if f.Name() != after[i].Name() {
			t.Fatal("unrestored script or hidden orphan")
		}
	}
}
