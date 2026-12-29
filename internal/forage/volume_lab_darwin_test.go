package forage

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

const labVolumeTest = ".codex/visualizations/2026/12/27/f54c620a-8781-4b40-ab82-c0a53f51b4a6/isolated-build"

func volumeLabGo(t *testing.T, f *fixture, p string) string {
	t.Helper()
	for i := 0; i < 256; i++ {
		if err := os.MkdirAll(f.p(fmt.Sprintf("%s/%02x", p, i)), 0755); err != nil {
			t.Fatal(err)
		}
	}
	compilerFixtureFile(f, p+"/README", "This directory holds cached build artifacts from the Go build system.\n", 0)
	compilerFixtureFile(f, p+"/trim.txt", "1700000000", 0)
	last := ""
	for i, blob := range []string{"", strings.Repeat("Q", 192<<10)} {
		output := fmt.Sprintf("%x", sha256.Sum256([]byte(blob)))
		a := strings.Repeat(fmt.Sprintf("%02x", i), 32)
		compilerFixtureFile(f, p+"/"+a[:2]+"/"+a+"-a", fmt.Sprintf("v1 %s %s %20d %20d\n", a, output, len(blob), time.Now().UnixNano()), 0)
		last = p + "/" + output[:2] + "/" + output + "-d"
		f.file(last, len(blob), 'Q')
	}
	return last
}
func TestVolumePrivateCompilerEvidence(t *testing.T) {
	for _, flag := range []string{"exact", "changed", "extra", "opened", "protected", "git", "link", "self", "recent", "nodate", "plain", "paused", "hidden", "links", "moved", "emptyBucket"} {
		t.Run(flag, func(t *testing.T) {
			f, _ := goalSetup(t)
			top := labVolumeTest
			if flag == "nodate" {
				top = strings.Replace(top, "2026/12/27", "2026/02/30", 1)
			}
			root := top + "/draft/buildcache"
			if flag == "hidden" {
				root = top + "/.private/buildcache"
			}
			blob := volumeLabGo(t, f, root)
			switch flag {
			case "changed":
				f.file(blob, 192<<10, 'T')
			case "extra":
				f.file(root+"/keep.txt", 4)
			case "opened":
				f.env.Sys = usageBusy{f.sys, f.p(top)}
			case "protected":
				f.env.Config.Protect = []string{blob}
			case "git":
				f.file(top+"/.git/HEAD", 4)
			case "link":
				if err := os.Symlink(f.p(blob), f.p(root+"/link")); err != nil {
					t.Fatal(err)
				}
			case "recent":
				f.env.Now = time.Now
			case "paused":
				id := goalStat(t, f.p(blob))
				b, _ := json.Marshal(goalPauses{pauseKey(&goalFile{stat: id}): f.env.Now().Unix()})
				if err := os.MkdirAll(f.env.DataDir, 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(f.env.pausePath(), b, 0600); err != nil {
					t.Fatal(err)
				}
			case "links":
				if err := os.Link(f.p(blob), f.p(top+"/extra")); err != nil {
					t.Fatal(err)
				}
			case "moved":
				if err := os.Rename(f.p(root+"/trim.txt"), f.p(top+"/trim.txt")); err != nil {
					t.Fatal(err)
				}
			case "emptyBucket":
				if err := os.Rename(f.p(root+"/1a"), f.p(top+"/1a")); err != nil {
					t.Fatal(err)
				}
			case "self":
				f.file(root+"/.env", 20)
			}
			old := goalStat(t, f.p(blob))
			r := atlasTestRun(t, f, flag != "plain")
			b, _ := json.Marshal(r)
			if strings.Contains(string(b), "isolated-build") || strings.Contains(string(b), "f54c620a") {
				t.Fatal("leaked a task")
			}
			row := atlasTestFind(t, r, "scratch", ".codex/visualizations")
			valid := flag == "exact" || flag == "recent"
			if strings.Contains(row.Detail, "Go 构建缓存") != valid || flag == "recent" && !strings.Contains(row.Detail, "最近 72 小时") {
				t.Fatalf("%s %+v", flag, row.Detail)
			}
			cur := goalStat(t, f.p(blob))
			if old.Ctim != cur.Ctim || old.Ino != cur.Ino || len(r.Matches) > 0 || r.Overlap != 0 || !r.ReadOnly {
				t.Fatal("unexpected behavior")
			}
		})
	}
}
func TestVolumeWorkspaceModuleSignatures(t *testing.T) {
	for _, flag := range []string{"exact", "source", "stamp", "temp", "unguarded", "fake", "notSDK", "badPCM"} {
		t.Run(flag, func(t *testing.T) {
			f, _ := goalSetup(t)
			base := "Documents/Studio/work/Research"
			root := base + "/home/.cache/clang/ModuleCache"
			if flag != "unguarded" {
				f.file("Documents/Studio/outputs/example.png", 10)
			}
			f.file(root+"/modules.timestamp", 0)
			for _, p := range []string{"A", "B", "C"} {
				compilerFixtureFile(f, root+"/ABCDEF1234/"+p+"-ABCDEF.pcm", "\xcf\xfa\xed\xfe__clangast\x00CPCH", 64000)
				compilerFixtureFile(f, root+"/"+p+"-ABCDEF.swiftmodule", "---\npath: /path/to/SDK/Contents/Developer/sample\ndependencies:\n", 100)
			}
			switch flag {
			case "source":
				f.file(root+"/Original.swift", 128)
			case "badPCM":
				compilerFixtureFile(f, root+"/ABCDEF1234/B-ABCDEF.pcm", "\xcf\xfa\xed\xfe__clangast\x00NONE", 64000)
			case "notSDK":
				compilerFixtureFile(f, root+"/A-ABCDEF.swiftmodule", "---\npath: /local/private/Notes\ndependencies:\n", 100)
			case "fake":
				compilerFixtureFile(f, root+"/C-ABCDEF.swiftmodule", "---\npath: /path/to/SDK/Contents/Developer/sample\nhello:\n", 100)
			case "stamp":
				f.file(root+"/modules.timestamp", 128)
			case "temp":
				f.file(root+"/Swift-ABCDEF.swiftmodule", 12)
			}
			r := atlasTestRun(t, f, true)
			row := atlasTestFind(t, r, "work", base)
			if strings.Contains(row.Detail, "Swift / Clang") != (flag == "exact") || len(r.Matches) != 0 || row.Overlap != 0 || row.Evidence != "" {
				t.Fatalf("%s %+v", flag, row)
			}
			if checked, _ := readCompilerLayout(f.env, f.p(base), f.p(root), false, time.Now().Add(3*time.Second)); checked.Bytes > 0 {
				t.Fatal("unindexed modules became executable")
			}
		})
	}
}

func TestVolumeRecheckCompilerBeforeReporting(t *testing.T) {
	for _, flag := range []string{"resume", "changed", "zeroBudget", "canceled", "success"} {
		t.Run(flag, func(t *testing.T) {
			f, g := goalSetup(t)
			dir := labVolumeTest + "/cache/go"
			blob := volumeLabGo(t, f, dir)
			bucket := &volumeBucket{path: f.p(".codex/visualizations"), VolumeRow: VolumeRow{Area: "home", Folder: ".codex/visualizations", Kind: "scratch", Private: 1 << 20}}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			w := volumeWalk{ctx: ctx, e: f.env, open: map[string]bool{}, now: f.env.Now().Unix(), dev: g.dev, until: time.Now().Add(10 * time.Second), out: &VolumeMap{Compared: true, ActivityKnown: true}, guard: func() error { return nil }}
			w.noteLab(bucket, f.p(dir), "go", goalStat(t, f.p(dir)).Ino)
			if flag == "zeroBudget" {
				w.read = 64 << 30
			}
			if flag == "canceled" {
				cancel()
			}
			w.inspectLabs()
			if flag == "zeroBudget" || flag == "canceled" {
				if !w.out.CompareLimited || len(w.labs) > 0 || w.read > 64<<30 {
					t.Fatal("budget or cancellation ignored")
				}
				return
			}
			if len(w.labs) != 1 || w.read < 192<<10 || w.labs[0].bytes <= 0 {
				t.Fatal("missing proof")
			}
			if flag == "resume" {
				w.open[pathKey(f.p(labVolumeTest))] = true
			}
			if flag == "changed" {
				f.file(blob, 192<<10, 'M')
			}
			w.finishLabs()
			if (bucket.labNote != "") != (flag == "success") {
				t.Fatal("stale or missing conclusion", flag, bucket.labNote)
			}
		})
	}
}
