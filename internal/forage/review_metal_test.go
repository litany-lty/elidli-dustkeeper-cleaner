package forage

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func metalSample(t *testing.T) (*fixture, Entry, Bite) {
	t.Helper()
	f := newFixture(t)
	const stored = ".dustkeeper-pet/stomach/unit/000-com.apple.metal"
	const orig = "C/org.blenderfoundation.blender/com.apple.metal"
	f.env.blenderCacheOverride = filepath.Dir(f.p(orig))
	for _, name := range []string{"77_8/functions.data", "77_8/functions.list", "92/libraries.data", "92/libraries.list", "archiveUsage.db/data.mdb", "archiveUsage.db/lock.mdb"} {
		f.file(stored+"/"+name, 4096, 'a')
		// Equal names and sizes with different bytes are not a verified copy.
		f.file(orig+"/"+name, 4096, 'b')
	}
	f.file(stored+"/77_8/functions1.data", 8192)
	f.file(stored+"/77_8/functions1.list", 4096)
	m := measure(f.p(stored), time.Now().Add(time.Second), nil)
	if !m.Complete || m.Bytes == 0 {
		t.Fatal(m)
	}
	m.Print.Path = f.p(orig)
	b := Bite{Stored: f.p(stored), Orig: f.p(orig), Bytes: m.Bytes, Print: m.Print}
	v := Entry{ID: "unit", Kind: "fed", Bytes: m.Bytes, Bites: []Bite{b}, EatenAt: m.NewestChange, DigestPaused: true, State: StateInStomach}
	return f, v, b
}

func TestMetalDetailEvidence(t *testing.T) {
	for _, tc := range []struct{ name, count string }{
		{"77_8/functions.data", "编译数据 1 个、编译清单 0 个、使用索引 0 个"},
		{"92/libraries.list", "编译数据 0 个、编译清单 1 个、使用索引 0 个"},
		{"archiveUsage.db/data.mdb", "编译数据 0 个、编译清单 0 个、使用索引 1 个"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, v, b := metalSample(t)
			deadline := time.Now().Add(2 * time.Second)
			if why, detail := metalDetail(v, b, deadline); why != "" || detail != nil {
				t.Fatal("unchanged file", why, detail)
			}
			p := filepath.Join(b.Stored, tc.name)
			before := v.EatenAt.Add(-time.Hour)
			time.Sleep(5 * time.Millisecond)
			if err := os.Chtimes(p, before, before); err != nil {
				t.Fatal(err)
			}
			if explainMetalChange(v, b, deadline) == "" {
				t.Fatal("sample must model a changed entry")
			}
			stored, newDir := measure(b.Stored, deadline, nil), measure(b.Orig, deadline, nil)
			why, detail := metalDetail(v, b, deadline)
			if !strings.Contains(why, tc.count) || !strings.Contains(why, "3 对和 2 对") ||
				!strings.Contains(why, "相对路径相同的有 2 对，其中 0 对长度不同") ||
				!strings.Contains(why, "未比对内容") || !strings.Contains(why, "保留整组") || len(detail) != 4 {
				t.Fatal(why, detail)
			}
			if !strings.Contains(why, displaySize(detail[0].Bytes)) || detail[0].Path != p || detail[0].Kind != "metal_changed" || !strings.Contains(detail[0].Reason, "修改时间未晚于暂存") {
				t.Fatal(detail[0])
			}
			seen := map[string]bool{}
			kinds := map[string]int{}
			var bytes int64
			for _, d := range detail {
				if seen[d.Path] || !contains(b.Stored, d.Path) || !exists(d.Path) || d.Reference != "" || d.Bytes <= 0 {
					t.Fatal(d)
				}
				kinds[d.Kind]++
				seen[d.Path] = true
				bytes += d.Bytes
			}
			if bytes != v.Bytes || kinds["metal_index"] != 1 || kinds["metal_pairs"] != 2 || kinds["metal_changed"] != 1 {
				t.Fatal(detail)
			}
			if !stored.Print.matches(measure(b.Stored, deadline, nil).Print) || !newDir.Print.matches(measure(b.Orig, deadline, nil).Print) {
				t.Fatal("review modified a tree")
			}
			f.file("C/org.blenderfoundation.blender/com.apple.metal/92/libraries.data", 4097)
			if why, _ := metalDetail(v, b, deadline); !strings.Contains(why, "其中 1 对长度不同") {
				t.Fatal(why)
			}
		})
	}
}

func TestMetalDetailIncomplete(t *testing.T) {
	for _, mode := range []string{"single", "index", "hardlink", "symlink", "unknown", "empty", "unreadable", "swapped", "expired", "bytes", "legacy", "alias"} {
		t.Run(mode, func(t *testing.T) {
			f, v, b := metalSample(t)
			v.EatenAt = v.EatenAt.Add(-time.Hour)
			deadline := time.Now().Add(time.Second)
			p := filepath.Join(b.Orig, "77_8/functions.list")
			var err error
			switch mode {
			case "single":
				err = os.Rename(p, f.p("omitted"))
			case "index":
				err = os.Rename(filepath.Join(b.Orig, "archiveUsage.db/data.mdb"), f.p("omitted"))
			case "hardlink":
				err = os.Link(p, f.p("other"))
			case "symlink":
				if err = os.Rename(p, f.p("other")); err == nil {
					err = os.Symlink(f.p("other"), p)
				}
			case "unknown":
				err = os.WriteFile(filepath.Join(b.Orig, "92/scene.blend"), []byte("scene"), 0600)
			case "empty":
				err = os.Truncate(p, 0)
			case "unreadable":
				err = os.Chmod(p, 0200)
			case "swapped":
				b.Print.Inode++
			case "expired":
				deadline = time.Now().Add(-time.Second)
			case "bytes":
				v.Bytes++
				b.Bytes++
			case "legacy":
				b.Print.Tree = ""
			case "alias":
				b.Stored = b.Orig
			}
			if err != nil {
				t.Fatal(err)
			}
			if why, detail := metalDetail(v, b, deadline); why != "" || detail != nil {
				t.Fatal(why, detail)
			}
		})
	}
}

func TestMetalDetailStaysHeld(t *testing.T) {
	f, v, b := metalSample(t)
	deadline := time.Now().Add(2 * time.Second)
	p := filepath.Join(b.Stored, "77_8/functions.data")
	after := v.EatenAt.Add(time.Hour)
	time.Sleep(5 * time.Millisecond)
	if err := os.Chtimes(p, after, after); err != nil {
		t.Fatal(err)
	}
	why, detail := metalDetail(v, b, deadline)
	if why == "" || len(detail) == 0 || !strings.Contains(detail[0].Reason, "修改时间也晚于暂存") {
		t.Fatal(why, detail)
	}
	for _, protected := range []string{"", p, filepath.Join(b.Orig, "92/libraries.list")} {
		if protected != "" {
			f.env.avoid = []string{pathKey(protected)}
			f.env.userAvoid = f.env.avoid
		}
		r := f.env.reviewOne(v, f.env.reviewOpen(context.Background()), exportIndex{}, deadline)
		if !r.Changed || r.Kind != "keep" || r.Reference != "" || (protected == "") != (len(r.Details) > 0) {
			t.Fatal(protected, r)
		}
	}
}
