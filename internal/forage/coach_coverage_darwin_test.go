package forage

import (
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

func TestCoachDeveloperSources(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Now = time.Now
	cases := []struct{ folder, file, kind, label string }{
		{"Developer/Projects/App/work/preview", "proof.png", "workspace", "preview"},
		{"Developer/Projects/App/work/preview/.angular/cache", "19.0/pack.bin", "cache", "Angular"},
		{"Projects/Blog/.nuxt", "dist/chunk.js", "build", "Nuxt"},
		{"Code/Service/.mypy_cache", "3.12/typing.meta.json", "cache", "mypy"},
		{"Development/Site/.svelte-kit", "generated/client.js", "build", "SvelteKit"},
		{"Repos/Web/.turbo/cache", "cacheitem.tar.zst", "cache", "Turborepo"},
		{"workspace/App/.parcel-cache", "data.mdb", "cache", "Parcel"},
		{"dev/Web/.vite", "deps/chunk.js", "cache", "Vite"},
		{"PyCharmProjects/Api/.ruff_cache", "0.11/001.bin", "cache", "Ruff"},
		{"WebStormProjects/Site/.docusaurus", "routes.js", "build", "Docusaurus"},
		{"GoLandProjects/Api/build", "file.o", "build", "Api"},
		{"AndroidStudioProjects/Star/app/build", "classes/dex.bin", "build", "Star"},
		{"Code/Portal/node_modules", "some-package/index.js", "deps", "Node"},
		{"Code/Portal/node_modules/.vite", "deps/chunk.js", "cache", "Vite"},
		{"Documents/Api/.pytest_cache", "v/cache/nodeids", "cache", "pytest"},
		{"IdeaProjects/Mobile/.dart_tool/flutter_build", "ab/kernel.dill", "build", "Flutter"},
		{"Developer/Game/.godot/imported", "scene.ctex", "cache", "Godot"},
		{"Developer/Game/.godot/shader_cache", "ab/shader.bin", "cache", "Godot"},
		{".gradle/caches/8.10/generated-gradle-jars", "gradle-api.jar", "build", "Gradle"},
		{".gradle/caches/8.10/kotlin-dsl", "scripts/compiled.jar", "build", "Gradle"},
		{".gradle/caches/8.10/javacompile", "compiled/classes.bin", "build", "Gradle"},
		{"go/pkg/mod/cache/download", "example.org/demo/@v/v1.2.3.zip", "cache", "Go"},
		{"Library/pnpm/store", "v10/files/ab/00ffab", "deps", "pnpm"},
		{".bun/install/cache", "@studio/library-kit@1.2.3@@@1/entry.js", "deps", "Bun"},
		{"Library/Application Support/Adobe/Common/Media Cache Files", "wave.PEK", "cache", "Adobe"},
	}
	want := map[string]int{}
	for i, c := range cases {
		f.file(c.folder+"/"+c.file, (i+1)*4096)
		want[c.folder] = i
	}
	rows, limited := runCoachSources(t, f)
	for _, r := range rows {
		i, ok := want[r.Folder]
		c := cases[i]
		var sum int64
		for _, n := range r.Formats {
			sum += n
		}
		if !ok || c.kind != r.Kind || !strings.Contains(r.Label, c.label) || r.Files != 1 || r.Bytes != int64((i+1)*4096) || sum != r.Bytes || r.Recent != r.Bytes || r.Cold != 0 || len(r.Identity) != 32 || r.Limited {
			t.Errorf("unexpected source %+v", r)
		}
		delete(want, r.Folder)
	}
	if len(want) > 0 || limited {
		t.Fatalf("missing %v, limited %v", want, limited)
	}
}

func TestCoachDeveloperBoundaries(t *testing.T) {
	f, _ := goalSetup(t)
	f.env.Config.Protect = []string{"Projects/Protected", "~/Library/pnpm", "Code/Site/.angular/cache", "Developer/Game/.godot/imported"}
	const media = "Library/Application Support/Adobe/Common/Media Cache Files"
	const project = "Projects/Demo/work/short"
	for _, path := range []string{
		"Desktop/Projects/Studio/build/a.o", "Projects/Personal/Api/.mypy_cache/a.bin", "Projects/Protected/.nuxt/a.js",
		"Developer/Desktop/Studio/build/a.o", "Code/Docs/node_modules/module.js", "Projects/Blog/.nuxt/client/chunk.js",
		"Code/OneDrive - Office/build/a.o", "Projects/Library/Mobile Documents/Api/build/a.o", "Developer/Source/.ruff_cache/a.bin",
		"Projects/iCloud Drive/Demo/.nuxt/b.js", "Developer/Assets/build/scene.blend", "dev/Film/exports/frames/preview.png",
		"Developer/.hidden/.nuxt/a.js", "Developer/.venv/pkg/__pycache__/a.pyc", "Code/venv/.mypy_cache/cache.bin",
		"Code/virtualenvs/pkg/__pycache__/a.pyc", "Developer/Api/outputs/.turbo/cache/package.zip", "Projects/Media/成片/render/video.mov",
		"Developer/Game/.godot/imported/asset.ctex", "Developer/Game/.godot/editor/build/prefs.bin",
		"Code/Site/.angular/cache/pack.bin", "Code/Site/.angular/build/other.bin", "Projects/Web/.turbo/runs/build/trace",
		"Code/Tool/.dart_tool/package_config.json", "Projects/Test/.nuxt-copy/build/data.bin",
		"Projects/Example/cache/data.bin", "Developer/Temp/general.bin", "Projects/User/project/main.go",
		"Documents/Build/.not-a-cache/.vite/file.js", "Library/pnpm/store/v10/foo.bin", "go/pkg/mod/example.org/raw/build/source.o",
		".bun/install/global/node_modules/pkg/main.js", ".gradle/caches/unrelated/kotlin-dsl/out.jar",
		".bun/install/cache/@private/test@1.2.3/index.js", ".bun/install/cache/secrets@1.2.3/preferences.js",
		".bun/install/cache/name@example.org/a.js", "Projects/Tools/test@1.2.3/build/a.o",
		"Library/Application Support/Adobe/Common/Media Cache/data.cfa", media + "/video.mov", media + "/temp/wave.pek", media + "/original.psd",
		project + "/.godot/editor/metadata.bin", project + "/.godot/project.godot", project + "/.turbo/state.dat",
		project + "/.angular/metadata.json", project + "/.dart_tool/package_config.json",
	} {
		f.file(path, 16384)
	}
	if err := os.Symlink(f.p("Projects/Protected"), f.p("Repos")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.p("Projects/Protected"), f.p("Code/Alias")); err != nil {
		t.Fatal(err)
	}
	f.file(media+"/wave.cfa", 4096)
	f.file(project+"/frame.psd", 4096)
	f.file("Code/Analysis/.ruff_cache/runtime.safetensors", 4096)
	rows, limited := runCoachSources(t, f)
	if len(rows) != 3 || !limited || exists(f.env.DataDir) {
		t.Fatalf("unrelated content counted %+v", rows)
	}
	want := map[string]string{media: "cache", project: "workspace", "Code/Analysis/.ruff_cache": "runtime"}
	for _, r := range rows {
		if r.Kind != want[r.Folder] || r.Files != 1 || r.Bytes != 4096 {
			t.Errorf("scope leak %+v", r)
		}
		if r.Kind == "workspace" && r.Formats["source"] != r.Bytes || r.Kind == "runtime" && r.Formats["model"] != r.Bytes {
			t.Errorf("lost sensitive format %+v", r)
		}
	}
}

func TestCoachExtraRootsDoNotReserveSlots(t *testing.T) {
	f, _ := goalSetup(t)
	for i := range coachMaxSources {
		f.file(fmt.Sprintf("%s/scene-%03d/old.bin", coachTestTask, i), 16384)
	}
	f.file("Documents/App/build/original.o", 4096)
	for _, root := range []string{"Developer", "Projects", "Code", "Repos", "workspace", "dev", "Development", "PyCharmProjects"} {
		f.file(root+"/App/build/tiny.o", 4096)
	}
	f.file("Library/pnpm/store/v10/tiny.dat", 4096)
	// An equally sized store sorts before .codex by name alone.
	f.file(".bun/install/cache/widget@1.2.3/index.js", 16384)
	f.file("Code/Site/.parcel-cache/large.bin", 32768)
	rows, limited := runCoachSources(t, f)
	if !limited || len(rows) != coachMaxSources || rows[0].Folder != "Code/Site/.parcel-cache" || rows[len(rows)-1].Folder != "Documents/App/build" {
		t.Fatalf("extra roots displaced existing families %+v", rows)
	}
	for _, r := range rows[1 : len(rows)-1] {
		if !strings.HasPrefix(r.Folder, coachTestTask+"/") {
			t.Errorf("small optional root got a reserved slot %+v", r)
		}
	}
}
