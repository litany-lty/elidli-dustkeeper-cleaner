package forage

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"math/rand"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func goalZipSample(t *testing.T, dir, ext string, method uint16, second string) (*goalScan, *DiskReport, []byte) {
	t.Helper()
	f, g := goalSetup(t)
	data := make([]byte, goalMinSize+513)
	_, _ = rand.New(rand.NewSource(42)).Read(data)
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	for i, name := range []string{"mux" + ext, second} {
		h := &zip.FileHeader{Name: name, Method: method}
		if name == "link" {
			h.SetMode(os.ModeSymlink | 0777)
		}
		stream, err := w.CreateHeader(h)
		if err != nil {
			t.Fatal(err)
		}
		payload := data
		if i > 0 {
			payload = data[:512]
		}
		if _, err := stream.Write(payload); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	base := f.p(dir)
	if err := os.MkdirAll(base, 0755); err != nil {
		t.Fatal(err)
	}
	report := &DiskReport{}
	for i, name := range []string{"edit" + ext, "download.zip"} {
		p, content := filepath.Join(base, name), data
		if i > 0 {
			content = buf.Bytes()
		}
		if err := os.WriteFile(p, content, 0644); err != nil {
			t.Fatal(err)
		}
		report.Items = append(report.Items, DiskItem{Path: p, Origin: "创作工作区", Exact: true, Bytes: goalStat(t, p).Blocks * 512})
	}
	if err := g.e.goalGuard(); err != nil {
		t.Fatal(err)
	}
	return g, report, buf.Bytes()
}

func TestGoalZipReadOnly(t *testing.T) {
	for _, tc := range []struct {
		dir, ext string
		method   uint16
	}{
		{goalProject + "work/render", ".h264", zip.Store},
		{chatWork + "/demo/work", ".f32le", zip.Deflate},
	} {
		t.Run(tc.ext, func(t *testing.T) {
			g, report, raw := goalZipSample(t, tc.dir, tc.ext, tc.method, "other.f32le")
			track, pack := report.Items[0].Path, report.Items[1].Path
			z, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
			if err != nil || len(z.File) != 2 || z.File[0].Flags != 8 || z.File[0].ExternalAttrs != 0 || len(z.File[0].Extra) != 0 {
				t.Fatal("expected ordinary streaming ZIP with data descriptors", err)
			}
			if err := unix.Setxattr(pack, "com.apple.quarantine", []byte("0081;00000000;Fixture;"), 0); err != nil {
				t.Fatal(err)
			}
			beforeTrack, beforePack := goalStat(t, track), goalStat(t, pack)
			if got := g.zipEvidence(report); len(got) != 1 || got[track] != pack {
				t.Fatalf("missing evidence: %v, bytes read %d", got, g.plan.Read)
			}
			if !goalLive(track, beforeTrack, true) || !goalLive(pack, beforePack, true) || len(g.files) != 0 || len(g.plan.Choices) > 0 || g.plan.Saving != 0 || g.plan.OverviewSavings != 0 || g.plan.Matched != 0 || g.plan.Read < beforeTrack.Size+beforePack.Size {
				t.Fatal("changed files, sharing state or unaccounted read", g.plan.Read)
			}
			if files, err := os.ReadDir(filepath.Dir(pack)); err != nil || len(files) != 2 {
				t.Fatal("extracted a member", err)
			}
		})
	}
}

func TestGoalZipInvalid(t *testing.T) {
	for _, second := range []string{"../x", "/absolute", "nested/file", `..\x`, "MUX.h264", "link", ".secret", "C:part"} {
		t.Run(second, func(t *testing.T) {
			g, r, _ := goalZipSample(t, goalProject+"work", ".h264", zip.Store, second)
			if len(g.zipEvidence(r)) > 0 {
				t.Fatal("accepted unsafe member")
			}
		})
	}
	g, r, raw := goalZipSample(t, goalProject+"work", ".h264", zip.Store, "other.f32le")
	le := binary.LittleEndian
	central := int(le.Uint32(raw[len(raw)-6:]))
	descriptor := 30 + len("mux.h264") + goalMinSize + 513
	for name, offset := range map[string]int{
		"encrypted": central + 8, "local flag": 6, "local name": 30, "member payload": goalMinSize / 2,
		"unrelated payload": central - 32, "descriptor length": descriptor + 8, "CRC": central + 16, "volume": central + 34,
		"overlapping records": central + 42, "entry count": len(raw) - 12, "method": central + 10,
	} {
		t.Run(name, func(t *testing.T) {
			changed := bytes.Clone(raw)
			changed[offset] ^= 1
			if err := os.WriteFile(r.Items[1].Path, changed, 0644); err != nil {
				t.Fatal(err)
			}
			if len(g.zipEvidence(r)) > 0 {
				t.Fatal("accepted malformed ZIP")
			}
		})
	}
}

type goalZipSys struct {
	fakeSys
	probe func(string) (bool, bool)
}

func (s goalZipSys) Open(p string, _ bool) (bool, bool) { return s.probe(p) }

func TestGoalZipGuards(t *testing.T) {
	for _, dir := range []string{"Downloads", goalProject + "outputs", goalProject + "work/outputs", goalProject + "work/assets", codexWork + "/bogus/project/work", chatWork + "/p/other/work"} {
		t.Run(dir, func(t *testing.T) {
			g, r, _ := goalZipSample(t, dir, ".h264", zip.Store, "other.f32le")
			if len(g.zipEvidence(r)) > 0 || g.plan.Read > 0 {
				t.Fatal("read outside workspace")
			}
		})
	}
	for _, name := range []string{"missing", "origin", "inexact", "size", "protected", "busy", "unknown", "recent", "symlink", "hardlink", "partial", "other dir", "midflight", "middle byte", "limited", "timeout"} {
		t.Run(name, func(t *testing.T) {
			g, r, _ := goalZipSample(t, goalProject+"work", ".h264", zip.Store, "other.f32le")
			a, z := r.Items[0].Path, r.Items[1].Path
			must := func(err error) {
				if err != nil {
					t.Fatal(err)
				}
			}
			switch name {
			case "missing":
				r.Items = r.Items[:1]
			case "origin":
				r.Items[1].Origin = "自选工作区"
			case "inexact":
				r.Items[0].Exact = false
			case "size":
				r.Items[1].Bytes += 512
			case "protected":
				g.e.userAvoid = []string{pathKey(z)}
			case "busy", "unknown":
				g.e.Sys = goalZipSys{probe: func(path string) (bool, bool) { return path == z && name == "busy", path != z || name != "unknown" }}
			case "recent":
				g.cutoff = time.Now().Add(-time.Hour).UnixNano()
			case "symlink":
				must(os.Rename(z, z+".other"))
				must(os.Symlink(z+".other", z))
			case "hardlink":
				must(os.Link(a, a+".other"))
			case "partial":
				must(os.WriteFile(z+".part", []byte("downloading"), 0644))
			case "other dir":
				must(os.Mkdir(filepath.Dir(z)+"/sub", 0755))
				r.Items[1].Path = filepath.Dir(z) + "/sub/test.zip"
				must(os.Rename(z, r.Items[1].Path))
			case "midflight":
				g.e.Sys = goalZipSys{probe: func(path string) (bool, bool) {
					if path == z && g.plan.Read > 0 {
						must(os.Chmod(a, 0600))
					}
					return false, true
				}}
			case "middle byte":
				data, err := os.ReadFile(a)
				must(err)
				data[len(data)/2] ^= 1
				must(os.WriteFile(a, data, 0644))
			case "limited":
				g.plan.Read = goalMaxRead - 300
			case "timeout":
				g.deadline = time.Now().Add(-time.Second)
			}
			got := g.zipEvidence(r)
			if len(got) > 0 || g.plan.Read > goalMaxRead {
				t.Fatal("ignored guard", got, g.plan.Read)
			}
			if name == "midflight" && goalStat(t, a).Mode&0777 != 0600 {
				t.Fatal("did not reach final identity check")
			}
			if name != "midflight" && name != "middle byte" && name != "limited" && g.plan.Read != 0 {
				t.Fatal("unexpected read", g.plan.Read)
			}
		})
	}
}

// Keep the large streaming fixture out of ordinary unit-test runs.
// go test -run '^$' -bench '^BenchmarkGoalZipStream$' -benchtime=1x ./internal/forage
func BenchmarkGoalZipStream(b *testing.B) {
	const video, audio = (257 << 20) + 12345, 31 << 20
	must := func(err error) {
		b.Helper()
		if err != nil {
			b.Fatal(err)
		}
	}
	home, err := filepath.EvalSymlinks(b.TempDir())
	must(err)
	env := &Env{Home: home, DataDir: filepath.Join(home, ".dustkeeper-pet"), Sys: fakeSys{}, Config: defaultConfig(), Now: time.Now}
	dev, err := goalVolume(env)
	if err != nil {
		b.Skip("requires local APFS")
	}
	dir := env.rel(goalProject + "work/render")
	must(os.MkdirAll(dir, 0755))
	trackPath, zipPath := filepath.Join(dir, "track.h264"), filepath.Join(dir, "tracks.zip")
	raw, err := os.Create(trackPath)
	must(err)
	output, err := os.Create(zipPath)
	must(err)
	zw := zip.NewWriter(output)
	chunk := bytes.Repeat([]byte{0x41, 0x21, 0x05, 0x00}, 1<<16)
	for i, n := range []int{video, audio} {
		name := []string{"video.h264", "audio.f32le"}[i]
		w, err := zw.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store})
		must(err)
		for n > 0 {
			block := chunk[:min(n, len(chunk))]
			_, err = w.Write(block)
			must(err)
			if i == 0 {
				_, err = raw.Write(block)
				must(err)
			}
			n -= len(block)
		}
	}
	must(zw.Close())
	must(output.Close())
	must(raw.Close())
	must(unix.Setxattr(zipPath, "com.apple.quarantine", []byte("0081;00000000;Fixture;"), 0))

	must(env.goalGuard())
	report := &DiskReport{}
	for _, p := range []string{trackPath, zipPath} {
		var st unix.Stat_t
		must(unix.Lstat(p, &st))
		report.Items = append(report.Items, DiskItem{Path: p, Bytes: st.Blocks * 512, Origin: "创作工作区", Exact: true})
	}
	b.SetBytes(2*video + audio)
	var n int64
	for b.Loop() {
		g := goalScan{e: env, dev: dev, plan: &GoalPlan{}, cutoff: time.Now().Add(24 * time.Hour).UnixNano(), deadline: time.Now().Add(time.Minute)}
		got := g.zipEvidence(report)
		n = g.plan.Read
		if got[trackPath] != zipPath || n < 2*video+audio || n > 2<<30 {
			b.Fatal("incomplete stream")
		}
	}
	b.ReportMetric(float64(n), "read-B/op")
}
