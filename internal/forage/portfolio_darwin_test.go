package forage

import (
	"context"
	"fmt"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const dishTrial = receiptProject + "/work/render-test1"
const dishTestMovie = receiptProject + "/outputs/preview.mp4"
const dishPage = receiptProject + "/outputs/review.html"

func dishFixture(t *testing.T, work, output string, build func(*fixture)) (*fixture, *taskIndex) {
	t.Helper()
	f, _ := goalSetup(t)
	now := time.Now().Add(21 * 24 * time.Hour)
	f.env.Now = func() time.Time { return now }
	build(f)
	if output == dishPage {
		if err := os.WriteFile(f.file(output, 100), []byte("<!doctype html><html><img src='run4/cue0.png'></html>"), 0644); err != nil {
			t.Fatal(err)
		}
	} else {
		dishMovie(f, output)
	}
	st := goalStat(t, f.p(output))
	log := goalStat(t, f.file(sampleLog, 4096))
	partial := false
	idx := &taskIndex{Version: 1, At: now.Unix(), Salt: strings.Repeat("b", 32), Partial: &partial}
	at := time.Now().Unix()
	r := taskTurn{Start: at - 60, End: at + 60, State: "delivery", Partial: &partial, Work: []string{idx.token("area", work)}, Cited: []string{}, Outputs: []string{idx.fileToken(output, &st)}}
	idx.Threads = []taskThread{{Key: idx.token("thread", "00000000-0000-0000-0000-000000000001"), Base: idx.token("base", receiptProject), Mark: idx.token("mark", taskStamp(&log)), State: "ended", Partial: &partial, Events: []taskTurn{r}}}
	saveReceipt(t, f, idx)
	return f, idx
}
func dishMovie(f *fixture, p string) {
	unit := avcTestNALs(4, avcTestIDR)
	data := avcTestMovie{width: 4, chunks: [][][]byte{{unit, unit, unit, unit, unit}}}.build()
	if err := os.WriteFile(f.file(p, 8), data, 0644); err != nil {
		f.t.Fatal(err)
	}
}
func sampleTrial(f *fixture) { dishMovie(f, dishTrial+"/preview.mp4") }
func workArea(t *testing.T, f *fixture) TaskArea {
	t.Helper()
	rs, err := InspectTasks(context.Background(), f.env, time.Minute)
	if err != nil || len(rs.Rows) != 1 || rs.Rows[0].Study == nil {
		t.Fatalf("inventory %v %v", rs, err)
	}
	return rs.Rows[0]
}
func dishPreview(t *testing.T, f *fixture, policy string) *WorkDish {
	t.Helper()
	a := workArea(t, f)
	if a.Study.Policy != policy || a.Study.Ref == "" {
		t.Fatalf("no proposal %#v %#v", a, a.Study)
	}
	out, err := PreviewWorkDish(context.Background(), f.env, a.Study.Ref, policy, time.Minute)
	if err != nil || out.Files == 0 || out.Ticket == "" || out.Private == 0 {
		t.Fatalf("plan %v %v", out, err)
	}
	return out
}
func dishStage(t *testing.T, f *fixture, plan *WorkDish) Entry {
	t.Helper()
	out, err := StoreWorkDish(context.Background(), f.env, plan.Ticket, DishConsent(plan.Policy), time.Minute)
	if err != nil || !out.Paused || out.Stored != len(plan.Portions) || out.Bytes != plan.Bytes {
		t.Fatalf("stage %+v %v", out, err)
	}
	items, err := InStomach(f.env)
	if err != nil || len(items) != 1 || items[0].Dish == nil || items[0].Kind != kindWorkDish || !items[0].DigestPaused {
		t.Fatalf("stored %v %v", items, err)
	}
	x := items[0]
	if out, err := Digest(f.env, nil); err != nil || out.Bytes != 0 {
		t.Fatal("must never auto-release", err, out)
	}
	return x
}

func TestPortfolioScopeAndReceipt(t *testing.T) {
	for _, tc := range []struct{ work, output, policy string }{
		{sampleWork, sampleOutput, "final"}, {dishTrial, dishTestMovie, "retire"},
	} {
		t.Run(tc.policy, func(t *testing.T) {
			f, _ := dishFixture(t, tc.work, tc.output, func(f *fixture) { dishMovie(f, tc.work+"/preview.mp4") })
			p := dishPreview(t, f, tc.policy)
			if (p.Keep == "") != (tc.policy == "retire") {
				t.Fatal("misleading delivery status")
			}
			for _, bad := range []struct{ receipt, accept string }{
				{p.Ref, DishConsent(tc.policy)}, {p.Ticket, "pause-trials"}, {p.Ticket + "1", DishConsent(tc.policy)},
				{strings.Replace(p.Ticket, "."+tc.policy+".", ".edit.", 1), DishConsent("edit")},
			} {
				if _, err := StoreWorkDish(context.Background(), f.env, bad.receipt, bad.accept, time.Minute); err == nil {
					t.Fatal("accepted tamper")
				}
			}
			e := dishStage(t, f, p)
			if _, err := StoreWorkDish(context.Background(), f.env, p.Ticket, DishConsent(tc.policy), time.Minute); err == nil {
				t.Fatal("replay")
			}
			if _, err := os.Stat(f.p(tc.output)); (err == nil) != (tc.policy == "final") {
				t.Fatal("delivery mismatch")
			}
			res, err := Digest(f.env, []string{e.ID})
			if err != nil || len(res.Digested) != 1 || res.Bytes != p.Bytes {
				t.Fatal("digest", res, err)
			}
		})
	}
}
func TestPortfolioRejectChangedEvidence(t *testing.T) {
	for _, action := range []string{"changedOutput", "sibling", "age", "history", "side", "hidden", "restore", "lateOriginal", "busy", "gone"} {
		t.Run(action, func(t *testing.T) {
			f, _ := dishFixture(t, dishTrial, dishTestMovie, sampleTrial)
			p := dishPreview(t, f, "retire")
			switch action {
			case "changedOutput":
				f.file(dishTestMovie, 54321)
			case "sibling":
				f.file(dishTrial+"/master.mov", 8092)
			case "hidden":
				f.file(dishTrial+"/.editing", 20)
			case "age":
				at := f.env.Now().Add(dishLife)
				f.env.Now = func() time.Time { return at }
			case "busy":
				f.env.Sys = dishBusy{f.sys}
			default:
				e := dishStage(t, f, p)
				switch action {
				case "restore":
					if _, err := Restore(f.env, e.ID, "", false); err != nil {
						t.Fatal(err)
					}
					for _, b := range e.Bites {
						if _, err := os.Stat(b.Orig); err != nil {
							t.Fatal(err)
						}
					}
					return
				case "side":
					if err := os.WriteFile(e.Bites[1].Stored, []byte("changed"), 0600); err != nil {
						t.Fatal(err)
					}
				case "lateOriginal":
					f.file(dishTrial+"/preview.mp4", 81920)
				case "history":
					f.file(sampleLog, 8192)
				case "gone":
					if err := os.Remove(e.Bites[1].Stored); err != nil {
						t.Fatal(err)
					}
				}
				res, err := Digest(f.env, []string{e.ID})
				if err == nil && res.Bytes != 0 {
					t.Fatal("released part of changed set", res.Bytes)
				}
				if _, err := os.Stat(e.Bites[0].Stored); err != nil {
					t.Fatal("unrelated bite lost")
				}
				return
			}
			if o, err := StoreWorkDish(context.Background(), f.env, p.Ticket, DishConsent(p.Policy), time.Minute); err == nil && o.Stored > 0 {
				t.Fatal("stale stage")
			}
			if _, err := os.Stat(f.p(dishTrial + "/preview.mp4")); err != nil {
				t.Fatal(err)
			}
		})
	}
}

type dishBusy struct{ fakeSys }

func (dishBusy) Open(string, bool) (bool, bool) { return true, true }

func shotFixture(t *testing.T) *fixture {
	f, _ := dishFixture(t, sampleWork, dishPage, func(f *fixture) {
		for i := 1; i <= 6; i++ {
			base := fmt.Sprintf("%s/run%d/", sampleWork, i)
			os.WriteFile(f.file(base+"errors.json", 20), []byte("[]"), 0644)
			for j := 0; j < 4; j++ {
				name := fmt.Sprintf("%scue%d", base, j)
				os.WriteFile(f.file(name+".json", 50), []byte(`{"pose":{"x":1},"state":{"ok":true}}`), 0644)
				file, err := os.Create(f.p(name + ".png"))
				if err != nil {
					t.Fatal(err)
				}
				im := image.NewNRGBA(image.Rect(0, 0, 160, 200))
				for m := range im.Pix {
					im.Pix[m] = byte(m*i + j)
				}
				if err := png.Encode(file, im); err != nil {
					t.Fatal(err)
				}
				file.Close()
			}
		}
		os.WriteFile(f.file(sampleWork+"/scripts/a.js", 12), []byte("url('%72un3/cue2.png');"), 0644)
		os.WriteFile(f.p(sampleWork+"/run5/errors.json"), []byte("[1]"), 0644)
		if err := os.Symlink("../run2", f.p(sampleWork+"/scripts/alias")); err != nil {
			t.Fatal(err)
		}
	})
	return f
}
func TestPortfolioPoseReferences(t *testing.T) {
	for _, action := range []string{"release", "keep", "sidecar", "sibling", "restore"} {
		t.Run(action, func(t *testing.T) {
			f := shotFixture(t)
			p := dishPreview(t, f, "edit")
			if p.Files != 4 || len(p.Portions) != 4 {
				t.Fatal(p.Portions)
			}
			for _, part := range p.Portions {
				if !strings.Contains(part.Path, "/run1/") || !strings.HasSuffix(part.Path, ".png") {
					t.Fatal("wrong screenshot", part)
				}
			}
			if action == "keep" {
				f.file(sampleWork+"/scripts/new.js", 230)
				if _, err := StoreWorkDish(context.Background(), f.env, p.Ticket, DishConsent(p.Policy), time.Minute); err == nil {
					t.Fatal("old preview replayed")
				}
				return
			}
			x := dishStage(t, f, p)
			switch action {
			case "sidecar":
				f.file(sampleWork+"/run1/cue3.json", 230)
			case "sibling":
				f.file(sampleWork+"/scripts/new.js", 230)
			case "restore":
				if _, err := Restore(f.env, x.ID, "", false); err != nil {
					t.Fatal(err)
				}
				if _, err := os.Stat(f.p(sampleWork + "/run1/cue3.png")); err != nil {
					t.Fatal(err)
				}
				return
			}
			res, err := Digest(f.env, []string{x.ID})
			if err != nil || (res.Bytes == p.Bytes) != (action == "release") || res.Bytes != 0 && res.Bytes != p.Bytes {
				t.Fatal(action, res, err)
			}
			for _, rel := range []string{"run1/cue0.json", "run1/errors.json", "run6/cue0.png", "run5/cue2.png", "run4/cue3.png", "run3/cue0.png", "run2/cue3.png", "scripts/a.js"} {
				if _, err := os.Stat(filepath.Join(f.p(sampleWork), rel)); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestPortfolioUnknownEditorIsAdvisory(t *testing.T) {
	for _, test := range []struct{ area, extra, want string }{
		{"nightshot", "", "final"}, {"test-render1", "", "retire"}, {"test-render2", "master.mov", "edit"}, {"test-render3", "only-script.py", "edit"},
	} {
		t.Run(test.area, func(t *testing.T) {
			f, _ := goalSetup(t)
			at := time.Now().Add(45 * 24 * time.Hour)
			f.env.Now = func() time.Time { return at }
			const base = "Documents/NewStudio/film/"
			work := base + "work/" + test.area
			dishMovie(f, work+"/preview.mp4")
			if test.extra != "" {
				f.file(work+"/"+test.extra, 12000)
			}
			dishMovie(f, base+"outputs/"+test.area+".mp4")
			a := workArea(t, f)
			if a.Study.Ref != "" || a.Study.Policy != test.want || a.Delivery != 0 || a.ReviewFirst || a.Study.Guard == "" || a.Layout != "paired" {
				t.Fatalf("local proposal %s %+v %+v", test.want, a, a.Study)
			}
		})
	}
}

func TestPortfolioRejectDisguisedTrials(t *testing.T) {
	f, _ := dishFixture(t, dishTrial, dishTestMovie, func(f *fixture) { f.file(dishTrial+"/preview.mp4", 13000) })
	s := workArea(t, f).Study
	if s.Ref == "" {
		t.Fatal("test must reach format check")
	}
	for _, mode := range []string{"final", "retire"} {
		if _, err := PreviewWorkDish(context.Background(), f.env, s.Ref, mode, time.Minute); err == nil {
			t.Fatal("renamed file accepted", mode)
		}
	}
}
