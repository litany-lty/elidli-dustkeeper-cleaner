package forage

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Simulates a second app opening its profile or the isolated original
// while our descriptor is pinned. A normal reader need not cooperate with
// flock. The original name must survive a veto, without a hidden orphan.
type webOpeningReader struct {
	fakeSys
	app, dir string
	mode     string
	sawPin   bool
}

func (p *webOpeningReader) Open(name string, recursive bool) (bool, bool) {
	if !recursive && strings.HasPrefix(filepath.Base(name), ".dustkeeper-") {
		if exists(name) {
			p.sawPin = true
		}
		if p.mode == "neighbor" {
			_ = os.WriteFile(filepath.Join(p.dir, "late_1"), []byte("new companion"), 0600)
		}
		if p.mode == "file" {
			return true, true
		}
		if p.mode == "unknown" {
			return false, false
		}
	}
	if name == p.app && recursive && p.mode == "app" {
		matches, _ := filepath.Glob(filepath.Join(p.dir, ".dustkeeper-*"))
		if len(matches) > 0 {
			p.sawPin = true
			return true, true
		}
	}
	return false, true
}
func TestWebReopensAfterPin(t *testing.T) {
	for _, mode := range []string{"app", "file", "unknown", "neighbor"} {
		t.Run(mode, func(t *testing.T) {
			x := makeWebTest(t)
			item := x.choice()
			p := &webOpeningReader{fakeSys: x.sys, app: x.app, dir: x.dir, mode: mode}
			x.env.Sys = p
			r, err := ApplyCare(x.env, []string{item.ID}, 0, 8*time.Second)
			if !p.sawPin || !exists(x.old) || !exists(x.medium) || err == nil && (r == nil || r.Deleted != 0) {
				t.Fatalf("reopened %s did not stop %v %v %+v", mode, p.sawPin, err, r)
			}
			entries, _ := os.ReadDir(x.dir)
			for _, d := range entries {
				if strings.HasPrefix(d.Name(), ".dustkeeper-") {
					t.Errorf("stranded pin")
				}
			}
			x.checkKept()
		})
	}
}

func TestWebPinReport(t *testing.T) {
	mine := fmt.Sprintf("p%d\x00\nf7\x00D0x23\x00i42\x00n/app/tmp\x00\n", os.Getpid())
	other := fmt.Sprintf("p%d\x00\nf6\x00D0x23\x00", os.Getpid()+1)
	samples := []struct {
		data string
		idle bool
	}{
		{mine, true}, {mine + other + "i8\x00n/other/tmp\x00\n", true},
		{"", false}, {mine + "?", false}, {mine + "x\x00", false},
		{strings.Replace(mine, "0x23", "0x24", 1), false},
		{mine + other + "i42\x00n/renamed\x00", false},
		{mine + other + "i9\x00n/APP/reading\x00", false},
		{mine + other + "i8\x00n/paired/Settings\x00", false},
		{mine + other + "i8\x00n/paired-copy/open\x00", true},
	}
	for i, sample := range samples {
		if got := webPinReport(strings.NewReader(sample.data), []string{"/app", "/paired"}, "/app/tmp", 0x23, 42); got != sample.idle {
			t.Errorf("case %d: %v", i, got)
		}
	}
}

func TestWebProbeReserve(t *testing.T) {
	for _, s := range []struct{ seconds, want int }{{-30, 0}, {0, 0}, {3, 0}, {4, 1}, {10, 7}, {30, 16}, {600, 16}} {
		if webProbeLimit(time.Duration(s.seconds)*time.Second) != s.want {
			t.Error("invalid pass size", s)
		}
	}
}
