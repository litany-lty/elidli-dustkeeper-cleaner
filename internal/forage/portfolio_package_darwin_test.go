package forage

import (
	"archive/zip"
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func makeArchive(t *testing.T, f *fixture, output string, entries map[string]string) {
	o, err := os.Create(f.file(output, 8))
	if err != nil {
		t.Fatal(err)
	}
	w := zip.NewWriter(o)
	for name, data := range entries {
		part, err := w.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := part.Write([]byte(data)); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if err := o.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestPortfolioComparePackage(t *testing.T) {
	const area = receiptProject + "/work/verify-show"
	const archive = receiptProject + "/outputs/show.zip"
	const scene = "show/scene.js"
	const html = "show/review.html"
	for _, what := range []string{"ok", "stale", "edit", "size", "distinct", "sibling", "resume", "link", "zipSlip", "fold", "move", "deny"} {
		t.Run(what, func(t *testing.T) {
			f, idx := dishFixture(t, area, dishPage, func(f *fixture) {
				f.file(area+"/"+scene, 8192)
				os.WriteFile(f.file(area+"/"+html, 100), []byte("<!doctype html><html><img src='run4/cue0.png'></html>"), 0644)
				name := "node_modules"
				if what == "link" {
					name = "unknown"
				}
				if err := os.Symlink("../../vendor", f.p(area+"/show/"+name)); err != nil {
					t.Fatal(err)
				}
			})
			members := map[string]string{scene: strings.Repeat("x", 8192)}
			switch what {
			case "size":
				members[scene] = "x"
			case "distinct":
				members[scene] = strings.Repeat("y", 8192)
			case "zipSlip":
				members["../demo"] = "x"
			case "fold":
				members["SHOW/scene.js"] = "z"
			case "deny":
				members["credentials.json"] = "z"
			case "move":
				delete(members, scene)
				members["other/scene.js"] = strings.Repeat("x", 8192)
			}
			makeArchive(t, f, archive, members)
			stamp := goalStat(t, f.p(archive))
			r := &idx.Threads[0].Events[0]
			r.Outputs = append(r.Outputs, idx.fileToken(archive, &stamp))
			r.Work = append(r.Work, idx.token("area", receiptProject+"/work/elsewhere"))
			saveReceipt(t, f, idx)
			if row := workArea(t, f); row.Study.Package != nil || row.Study.Ref != "" {
				t.Fatal("ordinary scan opened the archive")
			}
			report, err := InspectWorkPackages(context.Background(), f.env, time.Minute, false)
			if err != nil || !report.Packages || len(report.Rows) != 1 {
				t.Fatal(report, err)
			}
			s := report.Rows[0].Study
			switch what {
			case "ok", "stale", "edit", "sibling", "resume":
				if s.Policy != "final" || s.Ref == "" || s.Package == nil || !s.Package.Complete || s.Package.Matched != 2 {
					t.Fatalf("unexpected %+v %+v", s, s.Package)
				}
			default:
				if s.Ref != "" || s.Policy == "final" {
					t.Fatalf("incomplete archive authorised %+v", s)
				}
				return
			}
			plan, err := PreviewWorkDish(context.Background(), f.env, s.Ref, "final", time.Minute)
			if err != nil || len(plan.Portions) != 2 || plan.Files != 2 || plan.Keep != strings.TrimPrefix(archive, "Documents/") {
				t.Fatal(err, plan)
			}
			if what == "stale" {
				f.file(archive, 256)
				if _, err := StoreWorkDish(context.Background(), f.env, plan.Ticket, DishConsent("final"), time.Minute); err == nil {
					t.Fatal("changed zip accepted")
				}
				return
			}
			e := dishStage(t, f, plan)
			if st, err := os.Lstat(f.p(area + "/show/node_modules")); err != nil || st.Mode()&os.ModeSymlink == 0 {
				t.Fatal("link changed")
			}
			switch what {
			case "edit":
				f.file(archive, 12)
			case "sibling":
				f.file(dishPage, 33)
			case "resume":
				f.file(area+"/show/another.js", 22)
			}
			res, err := Digest(f.env, []string{e.ID})
			if err != nil || (res.Bytes == plan.Bytes) != (what == "ok") || res.Bytes != 0 && res.Bytes != plan.Bytes {
				t.Fatal(what, res, err)
			}
		})
	}
}
