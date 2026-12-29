package forage

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func sortZip(t *testing.T, name string, fill byte) []byte {
	t.Helper()
	var out bytes.Buffer
	zw := zip.NewWriter(&out)
	w, err := zw.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write(bytes.Repeat([]byte{fill}, 32768)); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return out.Bytes()
}

func sortPackageFile(t *testing.T, f *fixture, rel string, fill byte) string {
	t.Helper()
	var data []byte
	if filepath.Ext(rel) == ".dmg" {
		// Pad the gap between the data fork and the metadata, not the trailer.
		d := diskFixture(t, "valid")
		trailer := d[len(d)-512:]
		pos := binary.BigEndian.Uint64(trailer[216:])
		binary.BigEndian.PutUint64(trailer[216:], pos+32768)
		data = append(data, d[:pos]...)
		data = append(data, bytes.Repeat([]byte{fill}, 32768)...)
		data = append(data, d[pos:]...)
	} else {
		data = sortZip(t, "installer.bin", fill)
	}
	p := f.file(rel, 1)
	if err := os.WriteFile(p, data, 0644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestSortRejectPackageImpostors(t *testing.T) {
	for _, name := range []string{"fake.zip", "fake.dmg", "fake.pkg", "fake.apk", "fake.xip", "fake.tar.gz", "fake.7z", "fake.rar", "paused.zip", "resume.zip", "account.zip", "wrong.apk", "short.zip"} {
		t.Run(name, func(t *testing.T) {
			f := sortFixture(t)
			path := f.file("Downloads/"+name, 32768)
			var data []byte
			switch name {
			case "paused.zip", "resume.zip":
				sortPackageFile(t, f, "Downloads/"+name, 'x')
				if name == "paused.zip" {
					f.file("Downloads/"+name+".aria2", 10)
				}
			case "account.zip":
				data = sortZip(t, "docs/合同.pdf", 'x')
			case "wrong.apk":
				data = sortZip(t, "setup.bin", 'x')
			case "short.zip":
				data = sortZip(t, "setup.bin", 'x')[:32768]
			}
			if data != nil {
				if err := os.WriteFile(path, data, 0644); err != nil {
					t.Fatal(err)
				}
			}
			sortPass(t, f, 0)
			if name == "resume.zip" {
				f.file("Downloads/"+name+".crdownload", 10)
			}
			if r := sortPass(t, f, 25); r.Staged != 0 || !exists(path) {
				t.Fatal("staged uncertain download", r)
			}
		})
	}
}

func TestSortNoDeliveryFromMentions(t *testing.T) {
	for _, code := range []string{"print('delivery.mp4')", "src='delivery.mp4'", "open('delivery.mp4','rb')", "out='other.mp4' # 'delivery.mp4'", "out='delivery.mp4' + '.bak'", "out='delivery.mp4'\nout='other.mp4'"} {
		if writesProof("Path('work/proof.rgba').write_bytes(frames)\n"+code, "proof.rgba") {
			t.Errorf("accepted %s", code)
		}
	}
}

type sortPathSys struct {
	sortSys
	active           string
	opens, busyAfter int
}

func (s *sortPathSys) Open(p string, dir bool) (bool, bool) {
	if p == s.active {
		s.opens++
		return s.opens > s.busyAfter, true
	}
	return false, true
}

func TestSortProjectObservation(t *testing.T) {
	for _, changed := range []string{"older-video", "render.py", "delivery.mp4", "project", "paused-video", "active-folder"} {
		t.Run(changed, func(t *testing.T) {
			f := sortFixture(t)
			p := sortProof(t, f)
			video := f.p("Movies/demo/delivery.mp4")
			if changed == "older-video" {
				old := time.Now().Add(-48 * time.Hour)
				if err := os.Chtimes(f.p("Movies/demo/render.py"), old, old); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(video, old, old); err != nil {
					t.Fatal(err)
				}
			}
			sortPass(t, f, 0)
			switch changed {
			case "project":
				f.env.Sys = &sortPathSys{sortSys: f.env.Sys.(sortSys), active: f.p("Movies/demo")}
			case "render.py", "delivery.mp4":
				f.env.Sys = &sortPathSys{sortSys: f.env.Sys.(sortSys), active: f.p("Movies/demo/" + changed)}
			case "active-folder":
				updated := f.env.Now().Add(-time.Hour)
				if err := os.Chtimes(filepath.Dir(p), updated, updated); err != nil {
					t.Fatal(err)
				}
			case "paused-video":
				f.file("Movies/demo/delivery.mp4.aria2", 32)
			}
			if r := sortPass(t, f, 25); r.Staged != 0 || r.Watching != 0 || !exists(p) {
				t.Fatal("stale project evidence", r)
			}
		})
	}
}

func TestSortKeeperBusyOnFinalCheck(t *testing.T) {
	f := sortFixture(t)
	p := sortPackageFile(t, f, "Downloads/installer.zip", 'x')
	sortPass(t, f, 0)
	if r := sortPass(t, f, 25); r.Staged != 1 {
		t.Fatal(r)
	}
	entries, err := InStomach(f.env)
	if err != nil || len(entries) != 1 {
		t.Fatal(err)
	}
	sortPackageFile(t, f, "Downloads/installer.zip", 'x')
	s := &sortPathSys{sortSys: f.env.Sys.(sortSys), active: p, busyAfter: 1}
	f.env.Sys = s
	if r := sortPass(t, f, 31*24); r.Cleared != 0 || !exists(p) || !exists(entries[0].Bites[0].Stored) || s.opens < 2 {
		t.Fatal("missing fresh activity check", s.opens, r)
	}
}

func TestSortReobserveChangedOpenRecord(t *testing.T) {
	f := sortFixture(t)
	p := sortPackageFile(t, f, "Downloads/installer.zip", 'x')
	if r := sortPass(t, f, 0); r.Watching != 1 {
		t.Fatal(r)
	}
	f.env.Sys = sortSys{used: time.Now().Add(24 * time.Hour)}
	if r := sortPass(t, f, 25); r.Staged != 0 || r.Watching != 1 || !exists(p) {
		t.Fatal("open date changed", r)
	}
	if r := sortPass(t, f, 24); r.Staged != 1 || exists(p) {
		t.Fatal("did not resume after fresh observations", r)
	}
}

func TestSortObservationSurvivesRestartWithoutReadingPackage(t *testing.T) {
	f := sortFixture(t)
	p := sortPackageFile(t, f, "Downloads/installer.zip", 'a')
	ancient := time.Now().Add(-180 * 24 * time.Hour)
	if err := os.Chtimes(p, ancient, ancient); err != nil {
		t.Fatal(err)
	}
	getAccess := func() time.Time {
		info, err := os.Lstat(p)
		if err != nil {
			t.Fatal(err)
		}
		return accessTime(info.Sys().(*syscall.Stat_t))
	}
	before := getAccess()
	if r := sortPass(t, f, 0); r.Watching != 1 || !before.Equal(getAccess()) {
		t.Fatal("first pass opened the package", r)
	}
	// Rebuild the environment with only the persisted history and consent.
	old := f.env
	f.env = &Env{Home: old.Home, DataDir: old.DataDir, Now: old.Now, Sys: old.Sys, Config: old.Config}
	if r := sortPass(t, f, 25); r.Staged != 1 || exists(p) {
		t.Fatal("lost persisted observation", r)
	}
}

func TestSortExpiryNeedsIdleKeeper(t *testing.T) {
	for _, risk := range []string{"resuming", "changed-recently", "protected", "hardlink"} {
		t.Run(risk, func(t *testing.T) {
			f := sortFixture(t)
			p := sortPackageFile(t, f, "Downloads/a.zip", 'k')
			sortPass(t, f, 0)
			if r := sortPass(t, f, 25); r.Staged != 1 {
				t.Fatal(r)
			}
			entries, err := InStomach(f.env)
			if err != nil || len(entries) != 1 {
				t.Fatal(err)
			}
			sortPackageFile(t, f, "Downloads/a.zip", 'k')
			switch risk {
			case "resuming":
				f.file("Downloads/a.zip.crdownload", 8192)
			case "changed-recently":
				fi, err := os.Lstat(p)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(p, f.env.Now().Add(31*24*time.Hour-time.Minute), fi.ModTime()); err != nil {
					t.Fatal(err)
				}
			case "protected":
				f.env.Config.Protect = []string{p}
			case "hardlink":
				if err := os.Link(p, p+".link"); err != nil {
					t.Fatal(err)
				}
			}
			if r := sortPass(t, f, 31*24); r.Cleared != 0 || !exists(p) || !exists(entries[0].Bites[0].Stored) {
				t.Fatal("uncertain keeper", r)
			}
		})
	}
}

func TestSortVideoSampleSizes(t *testing.T) {
	for _, tc := range []struct {
		name  string
		n     uint32
		valid bool
	}{{"valid", 2048, true}, {"empty", 0, false}, {"oversized", 3 << 20, false}} {
		t.Run(tc.name, func(t *testing.T) {
			v := exampleMovie("vide")
			// The single test track ends in stsz. Replace the fixed size
			// with one variable-length entry and update its enclosing boxes.
			for _, box := range []string{"moov", "trak", "mdia", "minf", "stbl", "stsz"} {
				i := bytes.Index(v, []byte(box)) - 4
				binary.BigEndian.PutUint32(v[i:], binary.BigEndian.Uint32(v[i:])+4)
			}
			binary.BigEndian.PutUint32(v[len(v)-8:], 0)
			binary.BigEndian.PutUint32(v[len(v)-4:], 1)
			v = binary.BigEndian.AppendUint32(v, tc.n)
			if deliveredMovie(bytes.NewReader(v), int64(len(v))) != tc.valid {
				t.Fatal("invalid stsz judgment")
			}
		})
	}
}

type sortLostUse struct {
	sortSys
	reads int
}

func (s *sortLostUse) LastUsed(path string) (time.Time, bool) {
	s.reads++
	if s.reads > 3 {
		return time.Time{}, false
	}
	return s.sortSys.LastUsed(path)
}

func TestSortPostReadLostUsage(t *testing.T) {
	f := sortFixture(t)
	p := sortPackageFile(t, f, "Downloads/valid.zip", 'x')
	sys := &sortLostUse{sortSys: f.env.Sys.(sortSys)}
	f.env.Sys = sys
	sortPass(t, f, 0)
	if r := sortPass(t, f, 25); r.Staged != 0 || !exists(p) {
		t.Fatal("usage disappeared during verification", r)
	}
}
