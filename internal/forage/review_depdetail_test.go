package forage

import (
	"crypto/sha512"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"dustkeeper/internal/fsops"
)

func nodeDetailFixture(t *testing.T, count int) (*fixture, []Entry, *SpaceReview) {
	t.Helper()
	f := idleFixture(t)
	var entries []Entry
	out := &SpaceReview{}
	for i := 0; i < count; i++ {
		id := fmt.Sprintf("entry-%d", i)
		old := ".dustkeeper-pet/stomach/" + id + "/000-node_modules"
		live := fmt.Sprintf("projects/demo-%d/node_modules", i)
		nodeDetailFiles(t, f, old, "1.0.0")
		b := materialBite(t, f, old, live)
		entries = append(entries, Entry{ID: id, Kind: KindDeps, DigestPaused: true, Bites: []Bite{b}, Bytes: b.Bytes})
		out.Stored = append(out.Stored, StoredAdvice{EntryID: id, Kind: "keep", Path: b.Stored, Bytes: b.Bytes, inspected: true, Judgment: judgment("dependency_match", "", "", 5), Verdict: verdict("keep", "", "", 0)})
	}
	return f, entries, out
}

func nodeDetailFiles(t *testing.T, f *fixture, root, version string) {
	t.Helper()
	f.file(root+"/@scope/demo/package.json", 723)
	f.file(root+"/@scope/demo/dist/small.js", 2341)
	sum := sha512.Sum512([]byte("archive"))
	lock := fmt.Sprintf(`{"lockfileVersion":3,"packages":{"node_modules/@scope/demo":{"version":%q,"integrity":"sha512-%s"}}}`, version, base64.StdEncoding.EncodeToString(sum[:]))
	webWrite(t, f.p(root+"/.package-lock.json"), []byte(lock))
}

func TestNodeDetailOriginalOrPeer(t *testing.T) {
	for _, mode := range []string{"independent", "peers", "mixed", "partial", "extra", "wrongVersion", "stale", "protected", "expired"} {
		t.Run(mode, func(t *testing.T) {
			f, entries, out := nodeDetailFixture(t, 3)
			end := time.Now().Add(2 * time.Second)
			want := int64(0)
			for _, name := range []string{"package.json", "dist/small.js"} {
				info, err := os.Stat(filepath.Join(out.Stored[0].Path, "@scope/demo", name))
				if err != nil {
					t.Fatal(err)
				}
				want += diskBytes(info)
			}
			if mode == "independent" || mode == "mixed" {
				nodeDetailFiles(t, f, "projects/demo-1/node_modules", "1.0.0")
			}
			if mode == "independent" {
				entries = entries[1:2]
				out.Stored = out.Stored[1:2]
			}
			if mode != "mixed" && mode != "independent" && mode != "peers" {
				entries = entries[:2]
				out.Stored = out.Stored[:2]
				second := ".dustkeeper-pet/stomach/entry-1/000-node_modules"
				switch mode {
				case "wrongVersion":
					nodeDetailFiles(t, f, second, "2.0.0")
				case "partial":
					f.file(second+"/@scope/demo/dist/small.js", 2341, 'z')
				case "extra":
					f.file(second+"/@scope/demo/dist/extra.js", 12)
				case "stale":
					entries[1].Bites[0].Print.Inode++
				case "protected":
					f.env.Config.Protect = []string{f.p(second + "/@scope/demo/dist/small.js")}
					if err := f.env.loadProtection(); err != nil {
						t.Fatal(err)
					}
				case "expired":
					end = time.Now().Add(-time.Second)
				}
			}
			f.env.peerEvidence(out, entries, end)
			for i, r := range out.Stored {
				v := r.Verdict
				if r.Kind != "keep" || out.PriorityBytes != 0 || r.Reference != "" || strings.Contains(v.Note, "@scope") {
					t.Fatal(r)
				}
				switch mode {
				case "stale", "protected", "wrongVersion", "expired":
					if v.Kind != "keep" || v.EvidenceBytes != 0 {
						t.Fatal(v)
					}
				case "partial", "extra":
					if v.Kind != "peer" || v.EvidenceBytes <= 0 || mode == "partial" && v.EvidenceBytes >= want || strings.Contains(v.Note, "全部文件") {
						t.Fatal(v)
					}
				default:
					kind := "peer"
					if mode == "independent" || mode == "mixed" && i == 1 {
						kind = "matched_parts"
					}
					if v.Kind != kind || v.EvidenceBytes != want || !strings.Contains(v.Note, "1 个包") || !strings.Contains(v.Note, "未核实") {
						t.Fatal(i, v, want)
					}
				}
			}
		})
	}
}

func TestNodeDetailNoPrivateOrSubstitutedFiles(t *testing.T) {
	for _, mode := range []string{"config", "hidden", "aria", "hardlink", "symlink", "checkout", "unsafe", "malformed"} {
		t.Run(mode, func(t *testing.T) {
			f, entries, out := nodeDetailFixture(t, 2)
			for i, r := range out.Stored {
				p := filepath.Join(r.Path, "@scope/demo/dist")
				src := filepath.Join(p, "small.js")
				var err error
				switch mode {
				case "config":
					err = os.Rename(src, filepath.Join(p, "settings.js"))
				case "hidden":
					err = os.Rename(src, filepath.Join(p, ".hidden.js"))
				case "unsafe":
					err = os.Chmod(src, 0666)
				case "checkout":
					err = os.Mkdir(filepath.Join(p, ".git"), 0700)
				case "aria":
					err = os.WriteFile(src+".aria2", []byte("x"), 0600)
				case "hardlink":
					err = os.Link(src, f.p(fmt.Sprintf("other-%d", i)))
				case "symlink":
					other := f.p(fmt.Sprintf("elsewhere-%d", i))
					if err = os.Rename(src, other); err == nil {
						err = os.Symlink(other, src)
					}
				case "malformed":
					webWrite(t, filepath.Join(r.Path, ".package-lock.json"), []byte(`{"lockfileVersion":3,"packages":{"node_modules/@scope/demo":{"version":"1","integrity":"sha512-bad"}}}`))
				}
				if err != nil {
					t.Fatal(err)
				}
			}
			f.env.peerEvidence(out, entries, time.Now().Add(2*time.Second))
			for _, r := range out.Stored {
				if strings.Contains(r.Verdict.Note, "全部文件") || mode == "malformed" && r.Verdict.EvidenceBytes != 0 ||
					mode != "malformed" && !strings.Contains(r.Verdict.Note, "1 个同版本") {
					t.Fatal(r.Verdict)
				}
			}
		})
	}
}

func TestPythonDetailIsMetadataOnly(t *testing.T) {
	f, old, live := materialFixture(t, "venv")
	for i, root := range []string{old, live} {
		f.file(root+materialSite+"example/mod.py", 19234, byte(i+1))
		f.file(root+materialSite+"example/__pycache__/mod.cpython-312.pyc", 22222, byte(i+1))
		f.file(root+materialSite+"example-1.0.dist-info/RECORD", 17)
	}
	b := materialBite(t, f, old, live)
	info, err := os.Stat(f.p(old + materialNative))
	if err != nil {
		t.Fatal(err)
	}
	n, note := f.env.materialEvidence(b, time.Now().Add(time.Second))
	if n != diskBytes(info) || !strings.Contains(note, "脚本及类型声明") || !strings.Contains(note, "字节码") ||
		!strings.Contains(note, "1 个同名的包版本目录") || !strings.Contains(note, "仅确认路径和大小一致") || strings.Contains(note, "example") {
		t.Fatal(n, note)
	}
}

func TestNodeDetailRevalidate(t *testing.T) {
	for _, mode := range []string{"file", "dir", "lock", "timeout", "limit"} {
		t.Run(mode, func(t *testing.T) {
			_, _, out := nodeDetailFixture(t, 2)
			end := time.Now().Add(2 * time.Second)
			s := nodeScan{materialScan: materialScan{entries: 200, dirs: 20, pairs: 20, remaining: 1 << 20, deadline: end}}
			for i, r := range out.Stored {
				c := openNodeCopy(r.Path, i, false, end)
				if c == nil {
					t.Fatal("no root")
				}
				defer c.root.Close()
				s.pair[i], s.roots[i] = c, c.root
			}
			if mode == "limit" {
				s.pairs = 1
			}
			s.walk([2]*fsops.Dir{}, "", "", 0)
			if !s.valid(end) || len(s.found) == 0 {
				t.Fatal("missing initial evidence")
			}
			if mode == "limit" {
				if len(s.found) != 1 || len(s.pair[0].exact) > 0 {
					t.Fatal("incomplete package certified")
				}
				return
			}
			dist := filepath.Join(out.Stored[1].Path, "@scope/demo/dist")
			switch mode {
			case "timeout":
				end = time.Now().Add(-time.Second)
			case "file":
				if err := os.WriteFile(filepath.Join(dist, "small.js"), make([]byte, 2341), 0644); err != nil {
					t.Fatal(err)
				}
			case "lock":
				if err := os.WriteFile(s.pair[1].manifest.Path, []byte("changed"), 0644); err != nil {
					t.Fatal(err)
				}
			case "dir":
				if err := os.Rename(dist, dist+"-old"); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(dist+"-old", dist); err != nil {
					t.Fatal(err)
				}
			}
			if s.valid(end) {
				t.Fatal("stale evidence retained")
			}
		})
	}
}
