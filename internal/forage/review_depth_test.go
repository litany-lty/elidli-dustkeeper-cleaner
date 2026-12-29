package forage

import (
	"archive/zip"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDepthVideoRequiresIndependentKeeper(t *testing.T) {
	for _, mode := range []string{"ok", "restored", "unrelated", "changed", "protected", "recent", "linked"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			orig := f.file("Downloads/talk (1).mp4", 108244)
			entry := holdFixture(t, f, orig, KindDuplicate)
			name := "Downloads/talk.mp4"
			if mode == "unrelated" {
				name = "Downloads/else.mp4"
			}
			keeper := f.file(name, 108244)
			if mode != "recent" {
				archiveAdvance(f, 10*archiveDay)
			}
			entry.Bites[0].Print = Fingerprint{}
			check, _ := fingerprint(keeper)
			row := StoredAdvice{Kind: "verified_copy", Reference: keeper, checked: check, Judgment: judgment("copy_legacy", "", "", 10)}
			switch mode {
			case "changed":
				webWrite(t, keeper, bytes.Repeat([]byte{99}, 108244))
			case "protected":
				f.env.Config.Protect = []string{keeper}
				f.env.loadProtection()
			case "restored":
				f.file("Downloads/talk (1).mp4", 1)
			case "linked":
				if err := os.Link(keeper, keeper+".more"); err != nil {
					t.Fatal(err)
				}
			}
			d := f.env.ordinaryCopies(entry, &row, time.Now().Add(time.Second))
			if (d != nil) != (mode == "ok") || d != nil && d.Bytes != entry.Bytes || !exists(keeper) || !exists(entry.Bites[0].Stored) {
				t.Fatal(d)
			}
		})
	}
}
func TestDepthHistoryRemainsPrivate(t *testing.T) {
	f := idleFixture(t)
	entry := holdFixture(t, f, f.file("Downloads/note.md", 4548), "ai_report")
	row := manualReview(t, f).Stored[0]
	if d := row.Depth; d == nil || d.Kind != "personal" || d.Bytes != 0 || !strings.Contains(d.Note, "未读取正文") {
		t.Fatal(row)
	}
	webWrite(t, entry.Bites[0].Stored, []byte("changed"))
	if d := manualReview(t, f).Stored[0].Depth; d == nil || d.Kind != "hold" {
		t.Fatal(d)
	}
}
func TestDepthManifest(t *testing.T) {
	compress := func(v string) []byte {
		var b bytes.Buffer
		w := zlib.NewWriter(&b)
		w.Write([]byte(v))
		w.Close()
		return b.Bytes()
	}
	for _, mode := range []string{"ok", "unsafe", "repeated", "excess", "wrongarchive", "corrupt"} {
		t.Run(mode, func(t *testing.T) {
			ref := `<pkg-ref id="org.test.audio" version="1.2">#Plugin.pkg</pkg-ref>`
			switch mode {
			case "unsafe":
				ref = strings.ReplaceAll(ref, "org.test.audio", "../unauthorized")
			case "repeated":
				ref += ref
			case "wrongarchive":
				ref = strings.ReplaceAll(ref, "Plugin", "Other")
			}
			s := "<installer-gui-script>" + ref + "</installer-gui-script>"
			doc := compress(s)
			toc := fmt.Sprintf("<xar><toc><file><name>Plugin.pkg</name></file><file><name>Distribution</name><type>file</type><data><offset>0</offset><length>%d</length><size>%d</size></data></file></toc></xar>", len(doc), len(s))
			tocData := compress(toc)
			var h [28]byte
			copy(h[:], "xar!")
			be := binary.BigEndian
			be.PutUint16(h[4:], 28)
			be.PutUint16(h[6:], 1)
			be.PutUint64(h[8:], uint64(len(tocData)))
			be.PutUint64(h[16:], uint64(len(toc)))
			if mode == "excess" {
				be.PutUint64(h[16:], 1<<40)
			}
			data := append(append(h[:], tocData...), doc...)
			if mode == "corrupt" {
				data = data[:len(data)-2]
			}
			got := distributionManifest(bytes.NewReader(data), uint64(len(data)))
			if (len(got) == 1) != (mode == "ok") {
				t.Fatal(got)
			}
		})
	}
}
func TestDepthOnlyReadsNestedLibraries(t *testing.T) {
	f := idleFixture(t)
	for _, mode := range []string{"ok", "duplicate", "escape", "missing"} {
		p := filepath.Join(f.home, mode+".jar")
		var z bytes.Buffer
		w := zip.NewWriter(&z)
		write := func(name string) {
			x, err := w.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store})
			if err != nil {
				t.Fatal(err)
			}
			x.Write([]byte("fixture"))
		}
		write("BOOT-INF/lib/common.jar")
		if mode == "duplicate" {
			write("BOOT-INF/lib/common.jar")
		}
		if mode == "escape" {
			write("BOOT-INF/lib/../escape.jar")
		}
		if mode != "missing" {
			write("BOOT-INF/classes/first.class")
		}
		if err := w.Close(); err != nil {
			t.Fatal(err)
		}
		webWrite(t, p, z.Bytes())
		got := bootLibraries(p, time.Now().Add(time.Second))
		if (got != nil) != (mode == "ok") || got != nil && (got.classes != 1 || len(got.libs) != 1) {
			t.Fatal(mode, got)
		}
	}
}
func TestDepthReleaseChannelIsSeparate(t *testing.T) {
	raw := bundleFixture("org.test.editor", "3.1.0-rc.2", "123")
	end := time.Now().Add(time.Second)
	if _, ok := releaseFromPlist(raw, "Editor.app", end); ok {
		t.Fatal("prerelease entered updater")
	}
	if r, ok := imageReleaseFromPlist(raw, "Editor.app", end); !ok || compareRelease(r.version, "2.0") != 0 {
		t.Fatal("image release not isolated")
	}
}
