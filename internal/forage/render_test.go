package forage

import (
	"os"
	"strings"
	"testing"
	"time"
)

func TestRenderInventoryIsReadOnlyAndScoped(t *testing.T) {
	fx := newFixture(t)
	base := "Documents/Codex/2026-01-30/demo/"
	work := base + "work/first/"
	proof := fx.file(work+"work/proof.rgba", 16384)
	fx.file(work+"render.py", 30)
	fx.file(work+"delivery.mp4", 60)
	fx.age(work, 1)
	fx.file(base+"outputs/final.rgba", 16384)
	fx.file("Documents/private/work/frame.rgba", 16384)
	fx.file("Documents/Codex/not-a-date/demo/work/file.rgba", 16384)
	fx.file(base+"work/private/a.rgba", 16384)
	fx.file(base+"work/outputs/final.mp4", 16384)
	fx.file("Desktop/Protected.app/demo", 16384)
	fx.file("Downloads/partial.dmg", 16384)
	movie := fx.file("Movies/a.mp4", 16384)
	if err := os.Link(movie, fx.p("Desktop/hardlink.mp4")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(fx.p(work), fx.p("Desktop/link")); err != nil {
		t.Fatal(err)
	}
	fx.env.Config.Protect = []string{base + "work/private"}
	if err := fx.env.loadProtection(); err != nil {
		t.Fatal(err)
	}
	items, _, notes := largeFiles(fx.env, time.Now().Add(time.Second), 8192)
	if len(items) != 2 || len(notes) != 0 {
		t.Fatalf("unexpected review coverage: %+v %v", items, notes)
	}
	for _, item := range items {
		if item.Actionable || item.ID != "" || !item.Exact {
			t.Fatalf("review item gained deletion rights: %+v", item)
		}
		switch item.Path {
		case proof:
			if item.Group != "proof" || !strings.Contains(item.Reason, "脚本") || !fx.env.isProtected(item.Path) {
				t.Fatalf("review and cleanup protection disagree: %+v", item)
			}
		case fx.p("Downloads/partial.dmg"):
			if !strings.Contains(item.Reason, "写入") {
				t.Fatalf("fresh download: %+v", item)
			}
		default:
			t.Fatalf("unexpected item: %+v", item)
		}
	}
	if _, err := os.Stat(fx.env.DataDir); !os.IsNotExist(err) {
		t.Fatalf("inventory wrote state: %v", err)
	}
	if items, _, notes := largeFiles(fx.env, time.Now().Add(-time.Second), 0); len(items) > 0 || len(notes) == 0 {
		t.Fatalf("deadline ignored: %+v %v", items, notes)
	}
}
