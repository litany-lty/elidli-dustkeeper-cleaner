package forage

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const coachTestTask = ".codex/visualizations/2026/12/27/00000000-0000-0000-0000-000000000001"

func runCoachSources(t *testing.T, f *fixture) ([]CoachSource, bool) {
	t.Helper()
	rows, limited := coachSources(context.Background(), f.env, time.Now().Add(3*time.Second))
	seen := map[string]bool{}
	for i, r := range rows {
		if !filepath.IsLocal(r.Folder) || !plainPath(f.p(r.Folder), false) || filepath.Clean(r.Folder) != r.Folder || seen[r.Folder] ||
			r.Bytes <= 0 || r.Files < 1 || r.Recent < 0 || r.Cold < 0 || r.Recent+r.Cold > r.Bytes || r.Cost == "" || r.Label == "" || r.Reason == "" ||
			i > 0 && rows[i-1].Bytes < r.Bytes {
			t.Fatal("invalid source", r)
		}
		seen[r.Folder] = true
	}
	b, err := json.Marshal(rows)
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{f.home, "actionable", "ticket", "stage_id", "selector", "unlisted.mov"} {
		if strings.Contains(string(b), s) {
			t.Fatal("unexpected disclosure", s)
		}
	}
	return rows, limited
}

func TestCoachSourceRoutes(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = time.Now
	type route struct{ folder, tail, kind string }
	routes := []route{
		{coachTestTask, "unlisted.mov", "workspace"},
		{coachTestTask + "/ocean", "tmp/clip.glb", "workspace"},
		{coachTestTask + "/coast", "cache/go/ab/file.o", "workspace"},
		{".workbuddy/workspace/海棠", "drafts/out.mp4", "workspace"},
		{".minimax/bunny", "data/run.bin", "runtime"},
		{".minimax/spaces/Film", "shot.mp4", "workspace"},
		{".cache/whisper", "data.bin", "runtime"},
		{".cache/LocalEngine", "worker.safetensors", "runtime"},
		{"Documents/ChatGPT/风景/work/画面", "shot.png", "workspace"},
		{"Documents/ChatGPT/风景/work/画面/node_modules", "lib/index.js", "deps"},
		{"Documents/小程序/node_modules", "sub/pkg/a.ts", "deps"},
		{"Documents/Editor/app/build", "intermediates/classes/dex.bin", "build"},
		{"Documents/Rust/target", "release/deps/o.rlib", "build"},
		{"Documents/Blender/海洋/frames", "0001.png", "frames"},
		{"Documents/Blender/海洋/blendcache_海洋", "sim.bphys", "frames"},
		{"IdeaProjects/Studio/build", "app.o", "build"},
		{"WorkBuddy/Movie/renders", "preview.mp4", "frames"},
		{".gradle/caches/transforms-4", "ab/output/lib.jar", "build"},
		{".gradle/caches/8.12/transforms", "module/result.bin", "build"},
		{".npm/_npx", "abcd/node_modules/pkg/main.js", "deps"},
		{".npm/_cacache", "content-v2/sha512/aa/file", "cache"},
		{coachAppCache, "Cache/Cache_Data/f_000001", "cache"},
		{"Library/Caches/JetBrains/IDE2026.1/index", "ab/file.dat", "cache"},
		{"Library/Caches/Google/AndroidStudio2026.1/caches", "build.dat", "cache"},
		{"Library/Caches/Homebrew", "downloads/bottle.tar.gz", "cache"},
		{"Library/Caches/OtherEditor", "GPUCache/abcd", "cache"},
		{".cache/uv", "wheel/sample.whl", "cache"},
		{".cache/cycles", "kernel/file.metallib", "cache"},
	}
	want := map[string]CoachSource{}
	for i, p := range routes {
		path := f.file(p.folder+"/"+p.tail, 4096*(i+1))
		want[p.folder] = CoachSource{Kind: p.kind, Bytes: goalStat(t, path).Blocks * 512}
	}
	before := goalStat(t, f.p(coachTestTask+"/unlisted.mov"))
	rows, limited := runCoachSources(t, f)
	for _, r := range rows {
		ref, ok := want[r.Folder]
		var total int64
		for _, size := range r.Formats {
			total += size
		}
		if len(r.Identity) != 32 || r.Changing || total != r.Bytes {
			t.Errorf("missing source witness or classification: %+v", r)
		}
		if !ok || r.Bytes != ref.Bytes || r.Kind != ref.Kind || r.Files != 1 || r.Recent != r.Bytes || r.Cold != 0 || r.Limited || strings.Contains(r.Label, "00000000-") {
			t.Errorf("unexpected source %+v, expected %+v", r, ref)
		}
		delete(want, r.Folder)
	}
	for p := range want {
		t.Errorf("missing %s", p)
	}
	if limited {
		t.Error("unexpectedly partial")
	}
	if after := goalStat(t, f.p(coachTestTask+"/unlisted.mov")); after.Ctim != before.Ctim || after.Mtim != before.Mtim || after.Ino != before.Ino {
		t.Error("file changed")
	}
	if _, err := os.Lstat(f.env.DataDir); !os.IsNotExist(err) {
		t.Fatal("read-only walk created data")
	}
}

func TestCoachSourceProtection(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = func() time.Time { return time.Now().Add(20 * 24 * time.Hour) }
	f.env.Config.Protect = []string{"Documents/Studio/build/café", "~/.workbuddy", "Documents/Excluded"}
	for _, bad := range []string{
		"Documents/Studio/build/cafe\u0301/a.bin", "Documents/Studio/build/private/stuff", "Documents/Studio/build/.env.local", "Documents/Studio/build/keys/key.pem",
		"Documents/Excluded/build/main.o", "Documents/Studio/build/.git/objects/ab", "Documents/Studio/build/outputs/library.a",
		"Documents/Secrets/build/a.bin", "Documents/OneDrive - Team/build/b.o", "Documents/Office/private/build/c.o", "Documents/客户资料/node_modules/x.js",
		"Documents/Bad\u202ename/build/unlisted.mov", "Documents/Bad\nname/build/x.o", "Documents/Studio/.hidden/build/x.o",
		"Documents/Studio/outputs/build/a.bin", "Documents/Studio/备份/build/b.o", "Documents/Credentials/build/a.bin", "Documents/Google Drive/frames/out.png",
		".workbuddy/workspace/demo/x.txt", ".codex/sessions/recording/a.bin", ".codex/visualizations/2026/02/31/00000000-0000-0000-0000-000000000001/shot/a.bin",
		coachTestTask + "/auth/log.bin", coachTestTask + "/conversations/preview.mp4", ".minimax/config/prefs.bin", ".minimax/sessions/a.mp4",
		"Library/Caches/com.apple.cloud/file.bin", "Library/Caches/JetBrains/IDE2026.1/LocalHistory/data", "Library/Caches/Codex/Default/Local Storage/db.bin",
		"Library/Caches/Codex/Default/Service Worker/CacheStorage/blob", "Library/Caches/Codex/Default/CacheStorage/answer", "Library/Caches/Codex/Default/Login Data", "Library/Caches/Codex/Default/IndexedDB/block", "Library/Caches/Google/Chrome/Default/Cache/file",
	} {
		f.file(bad, 16384)
	}
	base := "Documents/Studio/build/"
	good := f.file(base+"asset.o", 12831)
	hard := f.file(base+"origin.o", 32768)
	if err := os.Link(hard, f.p(base+"alias.o")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.p("Documents/Excluded"), f.p(base+"nested")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.p("Documents/Excluded"), f.p("Documents/pen")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.p("Documents/Studio"), f.p(".npm")); err != nil {
		t.Fatal(err)
	}
	rows, limited := runCoachSources(t, f)
	if len(rows) != 1 || !limited || !rows[0].Limited || rows[0].Folder != strings.TrimSuffix(base, "/") ||
		rows[0].Files != 1 || rows[0].Bytes != goalStat(t, good).Blocks*512 || rows[0].Cold != rows[0].Bytes || rows[0].Recent != 0 {
		t.Fatalf("protected files or links included: %+v", rows)
	}
}

func TestCoachSourceRecoveryAndVeto(t *testing.T) {
	f, _ := goalSetup(t)
	path := f.file("Documents/Studio/target/job/a.bin", 32768)
	fp, err := fingerprint(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	if err := saveLedger(f.env, &Ledger{Entries: []Entry{{ID: "old", State: StateSpat, Bites: []Bite{{RestoredTo: fp.Path, Print: fp}}}}}); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Dir(path), f.p("Documents/Studio/target/moved")); err != nil {
		t.Fatal(err)
	}
	f.file("Documents/Studio/target/job/replacement.bin", 32768)
	f.file("Documents/Studio/target/stay/accounted.bin", 32768)
	if err := writeJSON(f.env.preferencesPath(), preferences{Paths: map[string]choice{f.p("Documents/Studio/target/stay"): {Count: 1}}}); err != nil {
		t.Fatal(err)
	}
	paused := goalStat(t, f.file("Documents/Studio/target/busy.bin", 4096))
	if err := writeJSON(f.env.pausePath(), goalPauses{pauseKey(&goalFile{stat: paused}): f.env.Now().Unix()}); err != nil {
		t.Fatal(err)
	}
	if rows, _ := runCoachSources(t, f); len(rows) != 0 {
		t.Fatal("overrode protection", rows)
	}
	f.file("Documents/Studio/target/visible.bin", 16384)
	if rows, _ := runCoachSources(t, f); len(rows) != 1 || rows[0].Files != 1 || rows[0].Bytes != 16384 || !rows[0].Limited {
		t.Fatal("lost remaining files", rows)
	}
	if err := writeJSON(f.env.pausePath(), goalPauses{"invalid": 1}); err != nil {
		t.Fatal(err)
	}
	if rows, partial := runCoachSources(t, f); !partial || len(rows) != 0 {
		t.Fatal("ignored unreadable protection", rows)
	}
}

func TestCoachSourceTimes(t *testing.T) {
	const day = int64(86400)
	w := coachWalk{now: 100 * day, seen: map[uint64]bool{}}
	v := volumeEntry{name: "a.bin", certain: true, alloc: 4096, private: 0, logical: 1 << 20, links: 1, birth: day, access: day, mod: day, change: day}
	row := &coachBucket{}
	w.account(row, v, 0)
	v.access = w.now - day
	w.account(row, v, 0)
	v.access = day
	v.change = w.now - day
	w.account(row, v, 0)
	v.change = day
	v.mod = w.now - 1
	w.account(row, v, 0)
	v.mod = w.now - day
	w.account(row, v, 0)
	v.mod = day
	v.access = 0
	w.account(row, v, 0)
	v.access = w.now + 1
	w.account(row, v, 0)
	if row.Files != 7 || row.Bytes != 7*4096 || row.Cold != 4096 || row.Recent != 4096 || !row.Limited {
		t.Fatal(row)
	}
}

func TestCoachSourceBudgetAndVariety(t *testing.T) {
	f, _ := goalSetup(t)
	for i := range coachMaxSources + 5 {
		f.file(fmt.Sprintf("%s/scene-%03d/file.mov", coachTestTask, i), 8192)
	}
	f.file("Documents/App/build/asset.o", 4096)
	rows, limited := runCoachSources(t, f)
	if !limited || len(rows) != coachMaxSources || rows[len(rows)-1].Folder != "Documents/App/build" {
		t.Fatal("missed smaller family", rows)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if got, partial := coachSources(ctx, f.env, time.Now().Add(time.Second)); len(got) != 0 || !partial {
		t.Fatal("ignored cancellation", got)
	}
	if got, partial := coachSources(context.Background(), f.env, time.Now()); len(got) != 0 || !partial {
		t.Fatal("ignored deadline", got)
	}
	f.env.Config.Protect = []string{"~"}
	if got, partial := runCoachSources(t, f); len(got) != 0 || !partial {
		t.Fatal("ignored whole-home exclusion", got)
	}
}

// Force a page boundary without depending on disk speed or sleep. The first
// page must not be delivered under a replaced folder, or counted twice.
func TestCoachSourceResumeAndChange(t *testing.T) {
	for _, action := range []string{"resume", "write", "activeCache", "link", "replaceAfterScan"} {
		t.Run(action, func(t *testing.T) {
			f, g := goalSetup(t)
			f.env.Now = func() time.Time { return time.Now().Add(24 * 20 * time.Hour) }
			const count = 450
			for i := range count {
				f.file(fmt.Sprintf("%s/f_%06x", coachAppCache, i), 4096)
			}
			dir := f.p(coachAppCache)
			st := goalStat(t, dir)
			q := &coachQueue{base: coachAppCache}
			defer q.close()
			d := coachDir{rel: coachAppCache, ino: st.Ino}
			w := coachWalk{ctx: context.Background(), env: f.env, dev: g.dev, uid: st.Uid, now: f.env.Now().Unix(),
				until: time.Now().Add(2 * time.Second), seen: map[uint64]bool{}, buf: make([]byte, 64<<10)}
			kind := "cache"
			if action == "write" {
				kind = "workspace"
			}
			if !w.bucket(q, &d, kind, "本机缓存") {
				t.Fatal("missing source")
			}
			w.read(q, d, time.Time{})
			if q.page == nil || d.row.Files == 0 || d.row.Files >= count {
				t.Fatalf("missing first page %d", d.row.Files)
			}
			replace := func() {
				if err := os.Rename(dir, dir+".old"); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(dir+".old", dir); err != nil {
					t.Fatal(err)
				}
			}
			switch action {
			case "write", "activeCache":
				f.file(coachAppCache+"/active.bin", 8192)
			case "link":
				replace()
			}
			w.read(q, d, w.until)
			if q.page != nil {
				t.Fatal("cursor left open")
			}
			if action == "replaceAfterScan" {
				replace()
			}
			rows := w.result()
			if action == "resume" {
				if len(rows) != 1 || rows[0].Files != count || rows[0].Bytes != count*4096 || w.limited {
					t.Fatal("lost or duplicate pages", rows)
				}
			} else if action == "activeCache" {
				if len(rows) != 1 || !rows[0].Limited || rows[0].Cold != 0 || rows[0].Files < 1 || rows[0].Files > count+1 {
					t.Fatal("stale idle claim", rows)
				}
			} else if len(rows) != 0 || !w.limited {
				t.Fatal("published stale source", rows)
			}
		})
	}
}

func TestCoachSourceChangedExclusion(t *testing.T) {
	f, _ := goalSetup(t)
	f.file("Documents/Editor/build/library.o", 16384)
	f.env.fromDisk = true
	f.env.Now = func() time.Time {
		f.env.Now = time.Now
		if err := writeJSON(f.env.configPath(), Config{Protect: []string{"Documents/Editor"}}); err != nil {
			t.Fatal(err)
		}
		return time.Now()
	}
	if rows, partial := runCoachSources(t, f); len(rows) != 0 || !partial {
		t.Fatal("published old protection snapshot", rows)
	}
	if rows, _ := runCoachSources(t, f); len(rows) != 0 {
		t.Fatal("ignored new exclusion", rows)
	}
}

func TestCoachSourceInspectionGuard(t *testing.T) {
	for _, action := range []string{"count", "cancel", "recovery"} {
		t.Run(action, func(t *testing.T) {
			f, _ := goalSetup(t)
			f.file("Documents/Editor/build/cache.bin", 8192)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			seen := 0
			f.env.InspectionProgress = func(stage string, done, total int) {
				if stage != "volumeWalk" || done <= seen || total != 0 {
					t.Fatal("unexpected progress", stage, done, total)
				}
				seen = done
				switch action {
				case "cancel":
					cancel()
				case "recovery":
					if err := os.MkdirAll(filepath.Join(f.env.DataDir, trackDir), 0700); err != nil {
						t.Fatal(err)
					}
				}
			}
			rows, partial := coachSources(ctx, f.env, time.Now().Add(30*time.Second))
			if seen == 0 {
				t.Fatal("no progress")
			}
			if action == "count" {
				if len(rows) != 1 || partial {
					t.Fatal("unexpected limited source", rows)
				}
			} else if len(rows) != 0 || !partial {
				t.Fatal("stale results", rows)
			}
		})
	}
}
