package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func overviewForTest(t *testing.T, env *Env) *DiskReport {
	t.Helper()
	r, err := Overview(env, 5*time.Second)
	if err != nil || r.Web == nil {
		t.Fatal(err, r)
	}
	return r
}

func TestOverviewPreservesWebBoundary(t *testing.T) {
	x := makeWebTest(t)
	choice := x.choice()
	r := overviewForTest(t, x.env)
	if exists(x.env.DataDir) {
		t.Fatal("read-only inventory wrote state")
	}
	var selected []string
	for _, it := range r.Items {
		if !it.Actionable {
			continue
		}
		if it.ID != choice.ID || it.Bytes != choice.Bytes || it.Group != "web_cache" || !it.ReviewOnly || !it.Exact || it.StageID != "" {
			t.Fatal(it, choice)
		}
		selected = append(selected, it.ID)
	}
	if len(selected) != 1 {
		t.Fatal(selected)
	}
	if _, err := StageDisk(x.env, selected); err == nil {
		t.Fatal("web directory gained staging ticket")
	}
	res, err := ApplyCare(x.env, selected, 0, 5*time.Second)
	if err != nil || res.Count != 1 || res.Deleted != choice.Bytes {
		t.Fatal(err, res)
	}
	x.checkKept()
}
func TestOverviewExcludesWatchedWeb(t *testing.T) {
	x := makeWebTest(t)
	startWebObservation(t, x)
	r := overviewForTest(t, x.env)
	if len(r.Web.Observed) == 0 {
		t.Fatal("lost watch boundary")
	}
	var offered, watched int64
	for _, it := range r.Web.Observed {
		watched += it.Bytes
	}
	for _, it := range r.Items {
		if it.Group == "web_cache" {
			offered += it.Bytes
		}
	}
	if watched <= 0 || offered+watched > r.Web.Bytes {
		t.Fatal(r.Web, offered)
	}
	x.checkKept()
}
func TestOverviewCacheRoundTrip(t *testing.T) {
	f := idleFixture(t)
	f.python39("Library/Caches/com.apple.python/Users/test/runner.cpython-39.pyc")
	r := overviewForTest(t, f.env)
	if len(r.Items) != 1 || !r.Items[0].Actionable || r.Items[0].StageID != "h."+r.Items[0].ID {
		t.Fatal(r)
	}
	it := r.Items[0]
	res, err := StageDisk(f.env, []string{it.StageID})
	if err != nil || len(res.Eaten) != 1 || !res.Eaten[0].DigestPaused || exists(it.Path) {
		t.Fatal(res, err)
	}
	if _, _, err = Spit(f.env, res.Eaten[0].ID); err != nil || !exists(it.Path) {
		t.Fatal(err)
	}
	if overviewForTest(t, f.env).Items[0].Actionable {
		t.Fatal("restored cache reoffered")
	}
}

func TestDiskSelectionFollowsObjectAndConsent(t *testing.T) {
	for _, mode := range []string{"new-object", "in-place", "resume", "active", "unknown", "checkout", "protection", "link", "late", "future", "duplicate", "wrong-kind", "roundtrip"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			p := f.file("Downloads/saved.mov", 65536)
			items, _, _ := largeFiles(f.env, time.Now().Add(2*time.Second), 8192)
			if len(items) != 1 || items[0].ReviewOnly || items[0].inventory == nil {
				t.Fatal(items)
			}
			fp := *items[0].inventory
			id := diskFileID(f.env.Now(), fp, items[0].Bytes)
			ids := []string{id}
			reject := false
			switch mode {
			case "new-object", "in-place":
				if mode == "new-object" {
					if err := os.Rename(p, p+".original"); err != nil {
						t.Fatal(err)
					}
				}
				f.file("Downloads/saved.mov", 65536, 77)
				if err := os.Chtimes(p, fp.ModTime, fp.ModTime); err != nil {
					t.Fatal(err)
				}
			case "resume":
				f.file("Downloads/saved.mov.aria2", 1)
			case "active":
				f.env.Sys = sortSys{busy: true}
			case "unknown":
				f.env.Sys = sortSys{unknown: true}
			case "checkout":
				f.file("Downloads/.git/HEAD", 4)
			case "protection":
				f.env.Config.Protect = []string{"Downloads/saved.mov"}
			case "link":
				if err := os.Link(p, p+".link"); err != nil {
					t.Fatal(err)
				}
			case "late":
				archiveAdvance(f, 16*time.Minute)
				reject = true
			case "future":
				archiveAdvance(f, -time.Minute)
				reject = true
			case "duplicate":
				ids = append(ids, id)
				reject = true
			case "wrong-kind":
				ids[0] = "w." + id[2:]
				reject = true
			}
			res, err := stageDisk(f.env, ids, 8192)
			if reject {
				if err == nil || !exists(p) {
					t.Fatal("invalid selection accepted", res)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if mode == "roundtrip" {
				if len(res.Eaten) != 1 || !res.Eaten[0].DigestPaused || exists(p) {
					t.Fatal(res)
				}
				if _, _, err := Spit(f.env, res.Eaten[0].ID); err != nil || !exists(p) {
					t.Fatal(err)
				}
				l, err := loadLedger(f.env)
				if err != nil {
					t.Fatal(err)
				}
				f.env.choices.rememberRestores(l)
				items, _, _ = largeFiles(f.env, time.Now().Add(time.Second), 8192)
				if len(items) != 1 || !items[0].ReviewOnly {
					t.Fatal("restore did not protect", items)
				}
			} else if len(res.Eaten) > 0 || len(res.Skipped) != 1 || !exists(p) {
				t.Fatal("unsafe move", res)
			}
		})
	}
}

type measuredOpen struct {
	fakeSys
	calls int
	last  time.Time
}

func (s *measuredOpen) LastUsed(string) (time.Time, bool) {
	s.calls++
	if s.calls > 2 {
		return time.Time{}, false
	}
	return s.last, true
}

func TestOpenBudgetForOlderFiles(t *testing.T) {
	f := newFixture(t)
	s := &measuredOpen{last: time.Now().Add(-100 * 24 * time.Hour)}
	f.env.Sys = s
	var items []DiskItem
	for i := 0; i < 250; i++ {
		p := f.file(fmt.Sprintf("Downloads/clip%d.mov", i), 4096)
		items = append(items, DiskItem{Path: p, Title: filepath.Base(p), Bytes: 4096})
	}
	describeLargeFiles(f.env, items, time.Now().Add(4*time.Second))
	if s.calls != 0 {
		t.Fatal("redundant last-open calls", s.calls)
	}
	for _, it := range items {
		if it.Activity != "recent" || it.Actionable {
			t.Fatal(it)
		}
	}
	archiveAdvance(f, 95*24*time.Hour)
	describeLargeFiles(f.env, items[:3], time.Now().Add(time.Second))
	if items[0].Activity != "cold" || items[1].Activity != "cold" || items[2].Activity != "unknown" {
		t.Fatal(items[:3])
	}
}
func TestFormatHintsNeverAssignUnconditionalVideo(t *testing.T) {
	for names, expect := range map[string]string{
		"book.m4b audio.opus": "音频", "tmp.vdb water.bgeo.sc": "渲染与中间文件", "frame.psb camera.NEF layers.kra": "图片与设计",
		"seg123.ts 004.ts": "视频", "types.d.ts index.tsx paper.ipynb": "代码与笔记本", "index.ts": "类型待确认",
		"project.blend2 project.BLEND99": "工程与模型", "weights.gguf.aria2 download.td": "未完成下载",
		"bundle.7z.001 backup.z01": "压缩包", "table.ndjson sample.duckdb": "数据与数据库",
		"pytorch_model-00001-of-00012.bin adapter_model.bin file.tflite": "AI 模型",
		"photos.bin": "二进制数据", "my.blend.bad name.blend0 unknown.xyz": "其他大文件",
	} {
		for _, name := range strings.Fields(names) {
			if got := largeCategory(name); got != expect {
				t.Errorf("%s: %s", name, got)
			}
		}
	}
}

func TestCacheBreakdownIsLocalAndAdvisory(t *testing.T) {
	f := newFixture(t)
	f.file("Library/Caches/Example Beta/Default/Partitions/example-name/Cache/Cache_Data/a1b2c3", 128<<10)
	f.file("Library/Caches/Example Beta/Default/Code Cache/js/other", 64<<10)
	f.file("Library/Caches/Example Beta/Default/Service Worker/Cache/Cache_Data/file", 32<<10)
	r := overviewForTest(t, f.env)
	if len(r.Items) != 1 {
		t.Fatal(r.Items)
	}
	x := r.Items[0]
	if x.Composition == nil || x.Composition.Main != "网页资源缓存" || x.Composition.Bytes != 128<<10 || x.Composition.Files != 3 ||
		x.Composition.Recent != x.Bytes || x.Actionable || !x.ReviewOnly || x.StageID != "" || strings.Contains(x.Reason, "example-name") {
		t.Fatal(x, x.Composition)
	}
	if footprintClass("Service Worker/Cache/Cache_Data/resource") != "本地记录与离线内容" {
		t.Fatal("misclassified offline files")
	}
	archiveAdvance(f, 40*archiveDay)
	x = overviewForTest(t, f.env).Items[0]
	if x.Composition.Recent != 0 || x.StageID != "" || x.Actionable {
		t.Fatal("age alone exposed authorisation", x)
	}
}
func TestBlenderScopedStaging(t *testing.T) {
	for _, mode := range []string{"stale", "recent", "busy", "ok"} {
		t.Run(mode, func(t *testing.T) {
			f := idleFixture(t)
			cache := "C/org.blenderfoundation.blender"
			f.env.blenderCacheOverride = f.p(cache)
			marker := f.file(cache+"/com.apple.metal/shader.bin", 65536)
			if mode == "recent" {
				f.env.Now = time.Now
			}
			r := overviewForTest(t, f.env)
			if len(r.Items) != 1 || r.Items[0].Group != "render_cache" || r.Items[0].Actionable {
				t.Fatal(r.Items)
			}
			id := r.Items[0].StageID
			if mode == "recent" {
				if id != "" {
					t.Fatal("recent Blender cache got a ticket")
				}
				return
			}
			if !strings.HasPrefix(id, "b.") {
				t.Fatal(id)
			}
			if mode == "stale" {
				f.file(cache+"/com.apple.metal/new.bin", 32768)
			}
			if mode == "busy" {
				f.env.Sys = sortSys{busy: true}
			}
			res, err := StageDisk(f.env, []string{id})
			if err != nil {
				t.Fatal(err)
			}
			if mode == "ok" {
				if len(res.Eaten) != 1 || exists(marker) || !res.Eaten[0].DigestPaused || res.Eaten[0].Kind != "fed" {
					t.Fatal(res)
				}
				if _, _, err = Spit(f.env, res.Eaten[0].ID); err != nil || !exists(marker) {
					t.Fatal(err)
				}
			} else if len(res.Eaten) > 0 || !exists(marker) {
				t.Fatal("unsafe Blender move", res)
			}
		})
	}
}
