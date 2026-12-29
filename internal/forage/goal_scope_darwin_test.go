package forage

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const goalSampleDir = "Documents/Studio/Sample"

func scopeCount(rows []GoalScopeReason, code string) int {
	for _, v := range rows {
		if v.Code == code && v.Reason != "" {
			return v.Count
		}
	}
	return 0
}

func TestGoalFolderReadOnly(t *testing.T) {
	f, g := goalSetup(t)
	const n = goalMinSize + 101
	a := f.file(goalSampleDir+"/a.png", n)
	b := f.file(goalSampleDir+"/b.png", n)
	c := f.file(goalSampleDir+"/cut/c.png", n)
	middle := f.file(goalSampleDir+"/d.png", n)
	large := f.file(goalSampleDir+"/large.mp4", goalFolderLarge)
	f.file("Documents/Studio/Unselected/outside.png", n)
	fd, err := os.OpenFile(middle, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, err = fd.WriteAt([]byte("y"), n/2)
	if fd.Close() != nil || err != nil {
		t.Fatal("could not prepare middle mismatch")
	}
	beforeA, beforeB := goalStat(t, a), goalStat(t, b)
	var stages []string
	f.env.InspectionProgress = func(stage string, done, total int) {
		stages = append(stages, stage)
	}
	report, err := InspectGoalFolder(f.env, f.p(goalSampleDir), 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if report.Folder != f.p(goalSampleDir) || report.Limited || report.Matched != 2 || report.Compared != 4 ||
		report.Read != 4*n || len(report.Files) != 3 || report.Visited != 6 || report.Scope == nil {
		t.Fatalf("wrong evidence: %+v", report)
	}
	for i, want := range []string{b, c, large} {
		row := report.Files[i]
		if row.Path != want || row.Bytes != goalStat(t, want).Blocks*512 || row.Usage == "" ||
			i < 2 && row.Counterpart != a || i == 2 && row.Counterpart != "" {
			t.Fatalf("unexpected row: %+v", row)
		}
		if _, _, err := parseGoalIDs([]string{row.Path}, f.env.Now()); err == nil {
			t.Fatal("report path became a sharing selector")
		}
	}
	if stages[0] != "goalWalk" || stages[len(stages)-1] != "goalFinish" || !strings.Contains(strings.Join(stages, ","), "goalCompare") {
		t.Fatal(stages)
	}
	payload, err := json.Marshal(report)
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{`"id"`, "stage_id", "G1.", "choices", "saving_bytes", "revision", "outside.png", "d.png", "hash"} {
		if strings.Contains(string(payload), forbidden) {
			t.Fatalf("unexpected %q in folder report", forbidden)
		}
	}
	if _, err := os.Lstat(f.env.DataDir); !os.IsNotExist(err) || f.env.userAvoid != nil || f.env.creatorFolderOnce != "" {
		t.Fatal("ad hoc inspection changed state")
	}
	if !goalLive(a, beforeA, true) || !goalLive(b, beforeB, true) {
		t.Fatal("file identity or content changed")
	}
	goalExpect(t, g, 0)
}

func TestGoalFolderRejectsUnsafeSelections(t *testing.T) {
	f, _ := goalSetup(t)
	root := f.p(goalSampleDir)
	file := f.file(goalSampleDir+"/clip.mp4", goalMinSize)
	f.file("Documents/Repository/.git/HEAD", 1)
	f.env.Config.Protect = []string{"Documents/DoNotRead"}
	unsafe := []string{
		"Documents", "Pictures", "Music", "Desktop", "Downloads", "Movies", "Documents/Codex", "Documents/ChatGPT",
		"Applications/App", "Library/Folder", "Library/Mobile Documents/x", "Public/item", ".secret/subfolder",
		"Documents/DoNotRead/cut", "Documents/Repository/cut", "Documents/Backup/cut", "Documents/Private/test",
		"Documents/CloudStorage/Folder", "Documents/Mobile Documents/Folder", "OneDrive - Studio/Folder",
		"Google Drive/Folder", "Dropbox (Work)/Folder", "iCloud Drive/Folder", "Documents/Studio/demo.app/Info",
		"Documents/Studio/cut.photoslibrary/test", "Documents/Studio/cut.sparsebundle/test", "Documents/Studio/node_modules/x",
		"Documents/Studio/\u202etest", "Documents/Studio/bad\\name", "Documents/Studio/hidden.icloud", "Documents/shared/cut",
	}
	for _, item := range unsafe {
		if err := os.MkdirAll(f.p(item), 0755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(f.p("Documents/shared"), 0777); err != nil {
		t.Fatal(err)
	}
	link := f.p("Documents/alias")
	if err := os.Symlink(filepath.Dir(root), link); err != nil {
		t.Fatal(err)
	}
	paths := []string{"", ".", "Sample", f.home, filepath.Dir(f.home), file, root + "/", root + "/../Sample", link, link + "/Sample"}
	for _, item := range unsafe {
		paths = append(paths, f.p(item))
	}
	f.env.InspectionProgress = func(string, int, int) { t.Fatal("inspection began for denied path") }
	for _, path := range paths {
		if r, err := InspectGoalFolder(f.env, path, time.Second); r != nil || err == nil || strings.Contains(err.Error(), f.home) {
			t.Fatalf("unsafe selector %q: %+v %v", path, r, err)
		}
	}
	for _, budget := range []time.Duration{0, -time.Second, 10*time.Minute + 1} {
		if _, err := InspectGoalFolder(f.env, root, budget); err == nil {
			t.Fatal("accepted invalid time budget")
		}
	}
}

type scopeBusySys struct {
	fakeSys
	busy string
}

func (s scopeBusySys) Open(path string, _ bool) (bool, bool) {
	return path == s.busy, true
}

func TestGoalFolderFiltersAndCoverage(t *testing.T) {
	f, _ := goalSetup(t)
	r := goalSampleDir + "/"
	a := f.file(r+"a.png", goalMinSize)
	b := f.file(r+"b.png", goalMinSize)
	f.env.Sys = scopeBusySys{f.sys, f.file(r+"busy.png", goalMinSize)}
	f.env.Config.Protect = []string{r + "protected-child"}
	for _, rel := range []string{"protected-child/p.png", "versioned/c.png", "assets/source.png", "untrusted.sqlite",
		".hidden/p.png", "OneDrive - Studio/d.png", "download.mp4", strings.Repeat("level/", 12) + "deep.png"} {
		f.file(r+rel, goalMinSize)
	}
	f.file(r+"versioned/.git/config", 16)
	f.file(r+"download.mp4.part", 16)
	hard := f.file(r+"hard.png", goalMinSize)
	if os.Link(hard, hard+"2.png") != nil || os.Symlink(a, f.p(r+"indirect.png")) != nil {
		t.Fatal("links")
	}
	report, err := InspectGoalFolder(f.env, f.p(goalSampleDir), 5*time.Second)
	if err != nil || !report.Limited || report.Matched != 1 || report.Compared != 2 || report.Read != 2*goalMinSize ||
		len(report.Files) != 1 || report.Files[0].Path != b || report.Files[0].Counterpart != a {
		t.Fatalf("protected path contributed evidence: %+v %v", report, err)
	}
	for _, code := range []string{"busy", "protected", "not_local", "directory_guard", "excluded", "file_type", "file_guard", "depth_limit"} {
		if scopeCount(report.Scope, code) <= 0 {
			t.Fatalf("missing scope %s: %+v", code, report.Scope)
		}
	}
	if report.Scope[0].Code != "depth_limit" {
		t.Fatalf("a routine exclusion obscured the actual limit: %+v", report.Scope)
	}
	raw, _ := json.Marshal(report.Scope)
	if strings.Contains(string(raw), f.home) || strings.Contains(string(raw), "protected-child") {
		t.Fatal("skipped path disclosed")
	}
}

func TestGoalFolderRechecks(t *testing.T) {
	for _, change := range []string{"selection", "file", "protection", "retarget", "repo", "pending", "unknown", "late"} {
		t.Run(change, func(t *testing.T) {
			f, _ := goalSetup(t)
			dir := f.p(goalSampleDir)
			a := f.file(goalSampleDir+"/a.jpg", goalMinSize)
			b := f.file(goalSampleDir+"/cut/b.jpg", goalMinSize)
			link := f.p("Documents/Excluded")
			switch change {
			case "unknown":
				f.env.Sys = nil
			case "retarget":
				if err := os.Symlink(f.file("Documents/Other/c.jpg", 16), link); err != nil {
					t.Fatal(err)
				}
				f.env.Config.Protect = []string{link}
			case "late":
				probes := 0
				f.env.Sys = goalZipSys{f.sys, func(path string) (bool, bool) {
					if path == b {
						probes++
						if probes == 2 {
							if err := os.WriteFile(a, []byte("changed"), 0644); err != nil {
								t.Fatal(err)
							}
						}
					}
					return false, true
				}}
			}
			f.env.InspectionProgress = func(stage string, _, _ int) {
				if stage != "goalFinish" {
					return
				}
				switch change {
				case "selection":
					if os.Rename(dir, dir+"-former") != nil || os.Symlink(dir+"-former", dir) != nil {
						t.Fatal("cannot swap selection")
					}
				case "file":
					if err := os.WriteFile(b, []byte("changed"), 0644); err != nil {
						t.Fatal(err)
					}
				case "protection":
					f.env.Config.Protect = []string{b}
				case "retarget":
					if os.Rename(link, link+"-former") != nil || os.Symlink(b, link) != nil {
						t.Fatal("could not retarget protection")
					}
				case "repo":
					f.file(goalSampleDir+"/cut/.git/HEAD", 32)
				case "pending":
					f.file(".dustkeeper-pet/goal-pending/note", 32)
				}
			}
			r, err := InspectGoalFolder(f.env, dir, 5*time.Second)
			switch change {
			case "file", "repo", "unknown":
				if err != nil || r.Matched != 0 || len(r.Files) != 0 || !r.Limited {
					t.Fatalf("unstable match: %+v %v", r, err)
				}
				if change == "unknown" && (r.Read != 0 || scopeCount(r.Scope, "handles") != 1) {
					t.Fatal("read content without checking use")
				}
			default:
				if r != nil || err == nil {
					t.Fatal("selection or guard changed, but results were returned")
				}
			}
		})
	}
}

func TestGoalFolderLimits(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalSampleDir+"/x.png", goalMinSize)
	r, err := InspectGoalFolder(f.env, f.p(goalSampleDir), time.Nanosecond)
	if err != nil || !r.Limited || scopeCount(r.Scope, "time_limit") != 1 || r.Visited != 0 || r.Read != 0 || r.Files == nil {
		t.Fatalf("expired: %+v %v", r, err)
	}
	s := goalFolderScan{reader: g, folder: f.p(goalSampleDir)}
	g.plan.Visited = goalFolderVisits
	if !s.full() || !s.full() || scopeCount(g.plan.Scope, "visit_limit") != 1 {
		t.Fatal("incorrect visit cap")
	}
	g.plan = &GoalPlan{}
	s.items = make([]goalFolderItem, goalFolderFiles)
	if !s.full() || scopeCount(g.plan.Scope, "file_limit") != 1 {
		t.Fatal("incorrect inventory cap")
	}
	g.plan = &GoalPlan{Read: goalFolderBytes - goalMinSize}
	s.items = []goalFolderItem{{stat: unix.Stat_t{Size: goalMinSize}}, {stat: unix.Stat_t{Size: goalMinSize}}}
	s.compare()
	if g.plan.Read != goalFolderBytes-goalMinSize || !g.plan.Limited || scopeCount(g.plan.Scope, "read_limit") != 2 {
		t.Fatal("a lone digest cannot establish a pair")
	}
}

func TestGoalFolderResultLimit(t *testing.T) {
	f, _ := goalSetup(t)
	for i := 0; i < goalFolderRows+3; i++ {
		f.file(fmt.Sprintf("%s/photo-%03d.jpg", goalSampleDir, i), goalMinSize)
	}
	r, err := InspectGoalFolder(f.env, f.p(goalSampleDir), 10*time.Second)
	if err != nil || !r.Limited || len(r.Files) != goalFolderRows || r.Matched != goalFolderRows+2 || scopeCount(r.Scope, "result_limit") != 2 {
		t.Fatalf("incorrect display limit: %+v %v", r, err)
	}
}

func TestGoalScopeReasons(t *testing.T) {
	f, g := goalSetup(t)
	for _, code := range []string{"time_limit", "visit_limit", "read_limit", "file_limit"} {
		scan := *g
		scan.plan = &GoalPlan{}
		switch code {
		case "time_limit":
			scan.deadline = time.Now().Add(-time.Second)
		case "visit_limit":
			scan.plan.Visited = goalMaxVisits
		case "read_limit":
			scan.plan.Read = goalMaxRead
		case "file_limit":
			scan.files = make([]*goalFile, 90000)
		}
		if !scan.stopped() || !scan.stopped() || !scan.plan.Limited || scopeCount(scan.plan.Scope, code) != 1 {
			t.Fatalf("wrong cause: %+v", scan.plan.Scope)
		}
		if !strings.Contains(scan.blockedReason(), scan.plan.Scope[0].Reason) {
			t.Fatal("budget exhaustion should not be reported as an open-file error")
		}
	}
	f.file(goalProject+"work/"+strings.Repeat("deeper/", 12)+"clip.mov", goalMinSize)
	goalExpect(t, g, 0)
	if !g.plan.Limited || scopeCount(g.plan.Scope, "depth_limit") != 1 {
		t.Fatalf("missing depth reason: %+v", g.plan.Scope)
	}
	p := GoalPlan{}
	r := &DiskReport{Notes: []string{"网页缓存", "大文件与近期变动检查超时", "仅显示占用最大的 250 个文件。", "private-name 无法读取。"},
		Items: []DiskItem{{Origin: "创作工作区", Path: "/private-name"}}}
	p.explain(r, goalPrivate)
	p.explainScope(r)
	raw, _ := json.Marshal(p.Scope)
	if !p.OverviewLimited || p.Limited || len(p.Scope) != 4 || strings.Contains(string(raw), "private-name") {
		t.Fatalf("overview should be independent and redacted: %s", raw)
	}
	p.noteScope("protected", "保护项目", 50)
	p.orderScope()
	if !strings.HasPrefix(p.Scope[0].Code, "overview_") {
		t.Fatal("missing overview reason in compact view")
	}
	p.limitOnce("time_limit", "超时")
	p.orderScope()
	if p.Scope[0].Code != "time_limit" {
		t.Fatal("scan timeout should lead")
	}
}

func TestGoalScopeRevision(t *testing.T) {
	f, g := goalSetup(t)
	f.file(goalProject+"outputs/original.png", goalMinSize)
	b := f.file(goalProject+"work/second.png", goalMinSize)
	first := goalExpect(t, g, 1)[0]
	now := f.env.Now().Add(time.Minute)
	f.env.Now = func() time.Time { return now }
	second := goalExpect(t, g, 1)[0]
	if first.Revision == "" || first.Revision != second.Revision || first.ID == second.ID {
		t.Fatal("renewed ticket should preserve the identity of an unchanged pair")
	}
	if _, _, err := parseGoalIDs([]string{first.Revision}, now); err == nil {
		t.Fatal("revision accepted as a sharing selector")
	}
	if os.Rename(b, b+".old") != nil {
		t.Fatal("fixture rename")
	}
	f.file(goalProject+"work/second.png", goalMinSize)
	if third := goalExpect(t, g, 1)[0]; third.Revision == first.Revision {
		t.Fatal("same-name replacement inherited an earlier selection")
	}
}
