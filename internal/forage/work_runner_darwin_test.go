package forage

import (
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWorkRunnerObservationOnly(t *testing.T) {
	for _, op := range []string{"download", "wrong-version", "missing-source", "external", "native", "script", "lockcase", "local"} {
		t.Run(op, func(t *testing.T) {
			f, _ := goalSetup(t)
			dir := f.p(".npm/_npx/bb00112233445566")
			root := `{"dependencies":{"tool":"^1.1.0"}}`
			pkg := `{"name":"tool","version":"1.1.0","resolved":"https://registry.npmjs.org/tool/-/tool-1.1.0.tgz","integrity":"sha512-` + base64.StdEncoding.EncodeToString(make([]byte, 64)) + `"}`
			installed := `{"name":"tool","version":"1.1.0","description":"example"}`
			expected := "incomplete"
			node := filepath.Join(dir, "node_modules", "tool")
			switch op {
			case "download":
				expected = "download"
			case "native":
				testWrite(t, filepath.Join(node, "local.node"), []byte("native"))
				expected = "native"
			case "local":
				pkg = strings.Replace(pkg, "https://registry.npmjs.org", "file:/tmp", 1)
			case "wrong-version":
				installed = strings.Replace(installed, "1.1.0", "1.2.0", 1)
			case "missing-source":
				pkg = strings.Replace(pkg, "sha512", "missing", 1)
			case "script":
				installed = strings.Replace(installed, `"name"`, `"scripts":{"install":"local"},"name"`, 1)
				expected = "native"
			case "lockcase":
				pkg = strings.Replace(pkg, `"version"`, `"version":"2.0","version"`, 1)
			case "external":
				bin := filepath.Join(dir, "node_modules/.bin")
				if err := os.MkdirAll(bin, 0755); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink("/tmp", filepath.Join(bin, "link")); err != nil {
					t.Fatal(err)
				}
			}
			testWrite(t, filepath.Join(dir, "package.json"), []byte(root))
			testWrite(t, filepath.Join(node, "package.json"), []byte(installed))
			testWrite(t, filepath.Join(dir, "package-lock.json"), []byte(`{"lockfileVersion":3,"packages":{"":`+root+`,"node_modules/tool":`+pkg+"}}"))
			a := auditLab(t, f, 0)
			if len(a.Observations) != 1 || a.Observations[0].Kind != "runner" || a.Observations[0].State != expected || ValidWorkConsent("runner", "download") {
				t.Fatal(a.Observations)
			}
		})
	}
}
func TestPackedGitIndex(t *testing.T) {
	entry := func(name, extension string, flags uint16) []byte {
		b := make([]byte, 12+(62+len(name)+8)&^7)
		copy(b, "DIRC\x00\x00\x00\x02\x00\x00\x00\x01")
		binary.BigEndian.PutUint16(b[72:], flags|uint16(len(name)))
		copy(b[74:], name)
		if extension != "" {
			b = append(b, []byte(extension+"\x00\x00\x00\x00")...)
		}
		h := sha1.Sum(b)
		return append(b, h[:]...)
	}
	good := entry("src/link", "TREE", 0)
	if !gitBuildUntracked(good, "build/cargo") {
		t.Fatal("ordinary path ending in link")
	}
	good[12]++
	for _, b := range [][]byte{good, entry("build/cargo/release/deps/obj", "", 0), entry("src/main", "link", 0), entry("src/main", "", 0x1000), entry("build", "", 0), entry("src/../file", "", 0)} {
		if gitBuildUntracked(b, "build/cargo") {
			t.Fatal("accepted unsafe index")
		}
	}
	for _, s := range []string{"cat dir/*.o", "echo --exclude=*.o ; cat *.o", "list(root.rglob('*.o'))", "cat release/deps/foo", "cat name.rcgu.o"} {
		if !packReferences([]byte(s)) {
			t.Fatal("unsafe reference", s)
		}
	}
}
