package forage

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestCreatorSourcesAndEvidence(t *testing.T) {
	f := newFixture(t)
	blob := strings.Repeat("a", 64)
	a := f.file(".ollama/models/blobs/sha256-"+blob, 2<<20)
	manifest := f.file(".ollama/models/manifests/host/lib/sample/latest", 1)
	if err := os.WriteFile(manifest, []byte("{\"layers\":[{\"digest\":\"sha256:"+blob+"\"}]}"), 0600); err != nil {
		t.Fatal(err)
	}
	b := f.file(".lmstudio/models/test/name/model.gguf", 2<<20)
	d := f.file(".cache/huggingface/hub/models--A--B/blobs/"+blob, 2<<20, 'a')
	link := f.p(".cache/huggingface/hub/models--A--B/snapshots/version/part.safetensors")
	if err := os.MkdirAll(filepath.Dir(link), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../../blobs/"+blob, link); err != nil {
		t.Fatal(err)
	}
	c := f.file("Documents/ComfyUI/models/checkpoints/a.safetensors", 2<<20)
	wf := f.file("Documents/ComfyUI/user/default/workflows/scene.json", 1)
	if err := os.WriteFile(wf, []byte("{\"nodes\":[{\"widgets_values\":[\"a.safetensors\",\"private prompt\"]}]}"), 0600); err != nil {
		t.Fatal(err)
	}
	fd, err := os.OpenFile(c, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, err = fd.WriteAt([]byte("y"), (2<<20)-1)
	fd.Close()
	if err != nil {
		t.Fatal(err)
	}
	v := f.file("Documents/ComfyUI/output/clip.mp4", 17<<20)
	f.file("Documents/ComfyUI/output/preview/image.png", 9<<20)
	f.file("Documents/ComfyUI/output/preview/another.png", 9<<20)
	for _, verify := range []bool{false, true} {
		r, err := CreatorOverview(f.env, 8*time.Second, "", verify)
		if err != nil {
			t.Fatal(err)
		}
		lookup := map[string]DiskItem{}
		for _, row := range r.Items {
			if row.Origin == "" {
				continue
			}
			if !row.ReviewOnly || row.Actionable || row.StageID != "" {
				t.Fatal(row)
			}
			lookup[row.Path] = row
		}
		if len(lookup) != 6 || lookup[d].RefCount != 1 || lookup[a].RefCount != 1 || !lookup[c].Mentioned || lookup[v].Category != "视频" || lookup[f.p("Documents/ComfyUI/output/preview")].FileCount != 2 {
			t.Fatal(lookup)
		}
		if (lookup[a].Duplicate > 0) != verify || lookup[a].Duplicate != lookup[b].Duplicate || lookup[c].Duplicate != 0 || lookup[d].Duplicate != 0 {
			t.Fatal("incorrect match", lookup)
		}
		summary := assistSummary(r, f.home, "models", nil)
		data, _ := json.Marshal(summary)
		if summary.Matched != 4 || strings.Contains(string(data), blob) || strings.Contains(string(data), "prompt") || strings.Contains(string(data), f.home) {
			t.Fatal(string(data))
		}
		if verify && assistSummary(r, f.home, "duplicates", nil).Matched != 2 {
			t.Fatal("expected a pair")
		}
	}
}

func TestCreatorCustomFolderIsOneShotAndReadOnly(t *testing.T) {
	f := newFixture(t)
	p := f.file("Documents/private-work/checkpoint.gguf", 2<<20)
	dir := filepath.Dir(p)
	q := f.file("Documents/private-work/hidden/keep.gguf", 2<<20)
	f.env.Config.Protect = []string{filepath.Dir(q)}
	link := filepath.Join(dir, "also.gguf")
	if err := os.Symlink(q, link); err != nil {
		t.Fatal(err)
	}
	for _, reject := range []string{f.home, filepath.Dir(q), link, f.p(".ssh"), filepath.Dir(f.home), p} {
		if _, err := CreatorOverview(f.env, time.Second, reject, true); err == nil {
			t.Fatal("accepted", reject)
		}
	}
	r, err := CreatorOverview(f.env, time.Second, dir, true)
	if err != nil || len(r.Items) != 1 || r.Items[0].Path != p || r.Items[0].StageID != "" || r.Items[0].Duplicate != 0 {
		t.Fatal(r, err)
	}
	normal, err := Overview(f.env, time.Second)
	if err != nil || len(normal.Items) != 0 {
		t.Fatal(normal, err)
	}
	if _, err := os.Lstat(f.env.DataDir); !os.IsNotExist(err) {
		t.Fatal("inspection persisted state")
	}
}

func TestCreatorLandmarksOnly(t *testing.T) {
	f := newFixture(t)
	f.file("Documents/Studio/work/cut.mp4", 17<<20)
	f.file("Documents/ChatGPT/movie/outputs/movie.mp4", 17<<20)
	f.file("Documents/Studio/work/.hidden/private.mp4", 17<<20)
	f.file("Documents/ComfyUI/venv/test.safetensors", 2<<20)
	f.file(".lmstudio/models/internal/one.gguf", 2<<20)
	f.env.Config.Protect = []string{".lmstudio/models"}
	r, err := CreatorOverview(f.env, 4*time.Second, "", false)
	if err != nil || len(r.Items) != 2 {
		t.Fatal(r, err)
	}
	for _, v := range r.Items {
		if v.Group != "creator" || v.StageID != "" || !v.ReviewOnly {
			t.Fatal(v)
		}
	}
}

func TestCreatorOverlapDoesNotBypassProtection(t *testing.T) {
	f := newFixture(t)
	model := f.file("Desktop/ComfyUI/models/component.bin", 2<<20)
	f.file(".ollama/models/blobs/sha256-"+strings.Repeat("f", 64)+"-partial-0", 2<<20)
	f.file(".cache/huggingface/hub/models--A--B/blobs/missing.incomplete", 2<<20)
	f.file(".lmstudio/models/two/test.gguf", 2<<20)
	f.file(".lmstudio/models/two/test.gguf.aria2", 32)
	f.file("Documents/ComfyUI/models/only.gguf", 2<<20, 'q')
	home, err := os.Lstat(model)
	if err != nil {
		t.Fatal(err)
	}
	fp := filePrint(model, home)
	f.env.Now = func() time.Time { return time.Now().Add(100 * 24 * time.Hour) }
	if why := f.env.diskFileHold(fp, home); !strings.Contains(why, "模型") {
		t.Fatal("model missed", why)
	}
	p := f.file("Documents/Studio/work/frames/frame0001.png", 17<<20)
	dir := filepath.Dir(p)
	cache := f.p(".cache/example")
	scan := DiskReport{Items: []DiskItem{
		{Category: "二进制数据", Group: "review", Path: model, Bytes: 2 * mb, Exact: true, inventory: &fp},
		{Group: "sequence", Path: dir, Bytes: 17 * mb, Exact: true},
		{Group: "review", Path: cache, Bytes: 5 * mb, Exact: true, Composition: &CacheBreakdown{Main: "模型权重", Bytes: 3 * mb}},
	}}
	if err := f.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	f.env.compareModels = true
	scan.inspectCreators(f.env, time.Now().Add(5*time.Second))
	var total int64
	for _, item := range scan.Items {
		if item.Path == p || item.Duplicate != 0 {
			t.Fatal("frames or partial", item)
		}
		if item.Path == model && (item.Category != "模型数据块" || !item.ReviewOnly || item.Origin != "ComfyUI") {
			t.Fatal("unprotected", item)
		}
		if item.isModel() {
			total += item.Bytes
		}
	}
	if total != 7*mb {
		t.Fatal("unexpected weight total", total, scan.Items)
	}
}
