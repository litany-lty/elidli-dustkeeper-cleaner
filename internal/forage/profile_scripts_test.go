package forage

import (
	"bytes"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const profileTestToken = "DE4021B4-C2A0-40C4-AF41-4AEB761E6FF9"

type profileFixture struct {
	*webTestEnv
	paired, cache, oldScript, recentScript, unknownScript string
}

// Use many independent URL-keyed entries. Chromium would deduplicate
// a single 1 MiB script into shared records, which we must never select.
const oldScriptCount = 64

func scriptFixtureMarker(t *testing.T, dir string, at time.Time) {
	t.Helper()
	marker := make([]byte, 24)
	le := binary.LittleEndian
	le.PutUint64(marker, 0xfcfb6d1ba7725c30)
	le.PutUint32(marker[8:], 9)
	webWrite(t, filepath.Join(dir, "index"), marker)
	idx := indexFixtureIndex(1)
	le.PutUint64(idx[48:], indexFixtureStamp(at.Add(-2*archiveDay)))
	le.PutUint64(idx[len(idx)-8:], indexFixtureStamp(at.Add(-time.Hour)))
	indexFixtureSeal(idx)
	webWrite(t, filepath.Join(dir, "index-dir/the-real-index"), idx)
}

func scriptFixturePayload(key string, size int, used time.Time) ([]byte, uint64) {
	le := binary.LittleEndian
	data := make([]byte, size)
	// Blink single-entry metadata and an arm64 V8 13.6 cache header.
	for i, v := range []uint32{3, 0x94e6031, 0, 0, 0xc0de0689, 0xdc338cfa, 0x10b7, 0x823df6f1, 0x027cb6c2, uint32(size - 48)} {
		le.PutUint32(data[4*i:], v)
	}
	for i := 48; i < len(data); i++ {
		data[i] = byte(i)
	}
	header := make([]byte, 24)
	le.PutUint64(header, 0xfcfb6d1ba7725c30)
	le.PutUint32(header[8:], 5)
	le.PutUint32(header[12:], uint32(len(key)))
	le.PutUint32(header[16:], scriptKeyHash([]byte(key)))
	meta := make([]byte, 12)
	le.PutUint64(meta, indexFixtureStamp(used.Add(-time.Hour)))
	le.PutUint32(meta[8:], uint32(size))
	if size <= 4096 {
		meta = append(meta, data...)
		data = nil
	}
	footer := func(b []byte, flags uint32) []byte {
		end := make([]byte, 24)
		le.PutUint64(end, 0xf4fa6f45970d41d8)
		le.PutUint32(end[8:], flags)
		le.PutUint32(end[12:], crc32.ChecksumIEEE(b))
		if flags == 3 {
			le.PutUint32(end[16:], uint32(len(b)))
		}
		return end
	}
	id := sha1.Sum([]byte(key))
	digest := sha256.Sum256([]byte(key))
	parts := [][]byte{header, []byte(key), data, footer(data, 1), meta, digest[:], footer(meta, 3)}
	return bytes.Join(parts, nil), le.Uint64(id[:])
}

func splitTest(t *testing.T, nested bool) *profileFixture {
	t.Helper()
	x := makeWebTest(t)
	at := x.env.Now()
	paired := x.app
	cache := x.p("Library/Caches/" + filepath.Base(x.app))
	sub := "Default"
	scriptFixtureMarker(t, filepath.Join(paired, sub, "GPUCache"), at)
	if nested {
		sub += "/Partitions/p-demo-1"
		scriptFixtureMarker(t, filepath.Join(paired, sub, "GPUCache"), at)
	}
	dest := filepath.Join(cache, sub, "Code Cache/js")
	scriptFixtureMarker(t, dest, at)
	f := &profileFixture{webTestEnv: x, paired: paired, cache: cache}
	idx := indexFixtureIndex(oldScriptCount + 2)
	le := binary.LittleEndian
	var total uint64
	for i := 0; i < oldScriptCount+2; i++ {
		used := at.Add(-40 * archiveDay)
		if i == oldScriptCount {
			used = at.Add(-archiveDay)
		}
		var b []byte
		var id uint64
		if i == oldScriptCount+1 {
			// An indexed, perfectly valid HTTP response under Code Cache/js.
			b, id = indexFixturePayload("1/0/https://invalid.example/old")
		} else {
			b, id = scriptFixturePayload(fmt.Sprintf("_keyhttps://invalid.example/%d.js \nhttps://invalid.example/", i), 15360, used)
		}
		path := filepath.Join(dest, fmt.Sprintf("%016x_0", id))
		webWrite(t, path, b)
		switch i {
		case 0:
			f.oldScript = path
		case oldScriptCount:
			f.recentScript = path
		case oldScriptCount + 1:
			f.unknownScript = path
		}
		rec := idx[40+24*i:]
		le.PutUint64(rec, id)
		le.PutUint64(rec[8:], indexFixtureStamp(used))
		size := (uint64(len(b)) + 255) &^ 255
		le.PutUint64(rec[16:], size)
		total += size
	}
	le.PutUint64(idx[28:], total)
	le.PutUint64(idx[len(idx)-8:], indexFixtureStamp(at.Add(-time.Hour)))
	indexFixtureSeal(idx)
	webWrite(t, filepath.Join(dest, "index-dir/the-real-index"), idx)
	webWrite(t, filepath.Join(dest, "not-a-cache.blend"), []byte("project"))
	webWrite(t, filepath.Join(dest, filepath.Base(x.unknown)), []byte("unindexed"))
	return f
}
func (x *profileFixture) enableProfile() {
	x.env.Config.AutoProfiles = true
	x.env.Config.AutoProfilesConsent = profileTestToken
}
func (x *profileFixture) pass(days int) *WebResult {
	x.t.Helper()
	if days > 0 {
		archiveAdvance(x.fixture, time.Duration(days)*archiveDay)
	}
	r, err := MaintainProfileScripts(x.env, 4*time.Second)
	if err != nil {
		x.t.Fatal(err)
	}
	return r
}
func TestProfileScriptIsolatedGrant(t *testing.T) {
	for _, nested := range []bool{true, false} {
		x := splitTest(t, nested)
		x.grant()
		if x.pass(0) != nil || !exists(x.oldScript) {
			t.Fatal("inherited grant")
		}
		x.enableProfile()
		x.env.Config.AutoProfilesConsent = strings.ToLower(webTestToken)
		if x.pass(0) != nil || x.env.Config.webConsent() != "" {
			t.Fatal("duplicated grant")
		}
		x.enableProfile()
		r := x.pass(0)
		if r == nil || r.Watching != oldScriptCount || r.Deleted != 0 {
			t.Fatalf("first: %+v", r)
		}
		if x.pass(0) != nil {
			t.Fatal("same visit counted twice")
		}
		if exists(x.env.webHistoryPath()) {
			t.Fatal("shared history")
		}
		if v := GetStatus(x.env); v.Profiles == nil || !v.AutoProfiles || v.Web != nil {
			t.Fatal("independent status", v.Profiles)
		}
		raw, err := os.ReadFile(filepath.Join(x.env.DataDir, "profile-scripts-watch.json"))
		if err != nil || strings.Contains(string(raw), x.home) || strings.Contains(string(raw), profileTestToken) || strings.Contains(string(raw), "p-demo") || strings.Contains(string(raw), "example") {
			t.Fatal("exposed path, key, or grant")
		}
		if x.pass(3).Deleted != 0 || x.pass(3).Deleted != 0 || !exists(x.oldScript) {
			t.Fatal("early action")
		}
		if v := x.pass(1); v.Count != oldScriptCount || v.Deleted <= 0 || exists(x.oldScript) {
			t.Fatal(v)
		}
		for _, p := range []string{x.old, x.recentScript, x.unknownScript, filepath.Join(filepath.Dir(x.oldScript), "not-a-cache.blend"), filepath.Join(filepath.Dir(x.oldScript), "index-dir/the-real-index")} {
			if !exists(p) {
				t.Fatal("unexpected loss", p)
			}
		}
	}
}

type profileBusy struct {
	fakeSys
	path string
}

func (s profileBusy) Open(p string, _ bool) (bool, bool) { return p == s.path, true }
func TestProfileScriptGuard(t *testing.T) {
	for _, f := range []string{"support busy", "cache busy", "protect support", "protect member", "protect project", "checkout", "link", "hardlink", "marker", "changed", "broken index", "revoked", "new consent", "gap", "rollback", "active observation"} {
		t.Run(f, func(t *testing.T) {
			x := splitTest(t, true)
			x.enableProfile()
			x.pass(0)
			x.pass(3)
			x.pass(3)
			n := 1
			switch f {
			case "support busy":
				x.env.Sys = profileBusy{x.sys, x.paired}
			case "cache busy":
				x.env.Sys = profileBusy{x.sys, x.cache}
			case "protect support":
				x.env.Config.Protect = []string{x.paired}
			case "protect member":
				x.env.Config.Protect = []string{x.oldScript}
			case "protect project":
				x.env.Config.ProjectRoots = []string{x.cache}
			case "checkout":
				webWrite(t, filepath.Join(x.cache, ".git", "index"), []byte("keep"))
			case "link":
				p := filepath.Dir(x.oldScript)
				if os.Rename(p, p+".real") != nil || os.Symlink(p+".real", p) != nil {
					t.Fatal("fixture")
				}
			case "hardlink":
				if os.Link(x.oldScript, x.p("linked")) != nil {
					t.Fatal("fixture")
				}
			case "marker":
				if os.Rename(x.paired+"/Default", x.paired+"/Previous") != nil {
					t.Fatal("fixture")
				}
			case "changed":
				webWrite(t, x.oldScript, []byte("do not remove"))
			case "broken index":
				webWrite(t, filepath.Join(filepath.Dir(x.oldScript), "index-dir/the-real-index"), []byte("broken"))
			case "revoked":
				x.env.Config.AutoProfiles = false
			case "new consent":
				x.env.Config.AutoProfilesConsent = "B729006F-CD4C-44F1-B495-B32D25DA8827"
			case "gap":
				n = 6
			case "rollback":
				archiveAdvance(x.fixture, -10*archiveDay)
			case "active observation":
				webWrite(t, x.env.webObservationPath(), []byte("unreadable"))
			}
			v := x.pass(n)
			if v != nil && v.Deleted != 0 || !exists(x.oldScript) || !exists(x.old) {
				t.Fatal("unexpected loss", v)
			}
		})
	}
}
