package forage

import (
	"os"
	"path/filepath"
	"testing"
)

func TestFeedBlenderCacheRoundTrip(t *testing.T) {
	fx := newFixture(t)
	ext, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	base := filepath.Join(ext, "C", "org.blenderfoundation.blender")
	cache := filepath.Join(base, "com.apple.metal")
	if err := os.MkdirAll(cache, 0755); err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(cache, "shader.bin")
	if err := os.WriteFile(marker, []byte("compiled shader"), 0644); err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(base, "com.apple.other")
	if err := os.MkdirAll(other, 0755); err != nil {
		t.Fatal(err)
	}
	fx.env.blenderCacheOverride = base

	r, err := Feed(fx.env, []string{cache, other})
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Eaten) != 1 || len(r.Skipped) != 1 || r.Skipped[0].Title != "com.apple.other" {
		t.Fatalf("eaten %d, skipped %+v", len(r.Eaten), r.Skipped)
	}
	if exists(cache) || !exists(other) {
		t.Fatal("wrong paths moved")
	}
	if _, skipped, err := Spit(fx.env, r.Eaten[0].ID); err != nil || len(skipped) != 0 {
		t.Fatalf("restore blender cache: %v %+v", err, skipped)
	}
	if b, err := os.ReadFile(marker); err != nil || string(b) != "compiled shader" {
		t.Fatal("blender cache was not restored")
	}

	again, err := Feed(fx.env, []string{cache})
	if err != nil || len(again.Eaten) != 1 {
		t.Fatalf("feed again: %v %+v", err, again)
	}
	if _, err := Digest(fx.env, []string{again.Eaten[0].ID}); err != nil {
		t.Fatal(err)
	}
	if exists(cache) {
		t.Fatal("digest did not remove the blender cache")
	}
}
