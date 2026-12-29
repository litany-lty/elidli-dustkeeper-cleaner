package forage

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Read-only observations cannot be submitted to StoreWorkDish. A separate
// preview is reconstructed on the host; tickets bind the policy, time,
// scope, full measured trees, actual outputs and dependency witnesses.
var observation = regexp.MustCompile(`^[0-9a-f]{24}\.[0-9a-f]{64}$`)

type dishPlan struct {
	WorkDish
	item    Candidate
	scope   string
	trail   map[string]string
	outputs []Fingerprint
	w       *taskWalk
	a       *taskDir
}

func previewWorkDish(ctx context.Context, e *Env, ref, policy string, budget time.Duration) (*WorkDish, error) {
	p, err := planDish(ctx, e, ref, policy, e.Now().Unix(), budget)
	if err != nil {
		return nil, err
	}
	return &p.WorkDish, nil
}
func planDish(ctx context.Context, e *Env, ref, policy string, issued int64, budget time.Duration) (*dishPlan, error) {
	if ctx == nil || e == nil || !observation.MatchString(ref) || DishConsent(policy) == "" || !dishFresh(e, issued) || ctx.Err() != nil {
		return nil, errDish
	}
	plan := &dishPlan{}
	_, err := scanWithStudy(ctx, e, budget, false, policy == "final", false, ref[:24], func(w *taskWalk, a *taskDir) error {
		if a.Study == nil || a.study.Ref != ref || a.study.Guard != "" || !slices.Contains(a.study.Modes, policy) || a.Layout != "" || a.Open || a.Paused || a.Updated || a.Ambiguous && !a.study.verifiedCopy || !w.out.ActivityKnown || w.out.Limited || w.out.Stale || a.study.LinkedOutput || a.study.missingOutput || len(a.study.outputKeys) == 0 || a.Delivery == 0 || a.study.watch || !dishFresh(e, issued) {
			return errDish
		}
		if !a.study.CaptureReview && (!a.ReviewFirst || a.Web && !a.study.verifiedCopy || a.Cited || a.Incomplete || a.SiblingActive || a.Stopped || a.Continued) {
			return errDish
		}
		plan.w = w
		plan.a = a
		plan.scope = a.bucket.path
		if !ordinaryWorkshop(w.g.e, a.bucket.path) || !w.folder(plan.scope) || protectedBy(w.g.e.userAvoid, plan.scope, true) || w.g.e.inCheckout(plan.scope) {
			return errDish
		}
		plan.WorkDish = WorkDish{Policy: policy, Ref: ref, Issued: issued, Folder: a.Folder, Keep: a.Example}
		z := &studyFence{walk: w, stamps: map[string]string{}}
		output := w.g.e.rel("Documents", a.Example)
		for _, key := range a.study.outputKeys {
			pr, ok := w.found[key]
			if !ok || !w.checkProof(key, pr) || pr.base != a.base {
				return errDish
			}
			path := w.g.e.rel(pr.rel)
			st, ok := w.standalone(path)
			if !ok || w.idx.fileToken(pr.rel, &st) != key || max(st.Ctim.Sec, st.Mtim.Sec) > w.out.ScannedAt-86400 || w.g.e.inCheckout(path) {
				return errDish
			}
			if !strings.HasPrefix(path, filepath.Dir(filepath.Dir(plan.scope))+"/outputs/") {
				return errDish
			}
			f, err := fingerprint(path)
			if err != nil || f.Size == 0 {
				return errDish
			}
			z.stamps[path] = taskStamp(&st)
			plan.outputs = append(plan.outputs, f)
		}
		if len(plan.outputs) != a.Results {
			return errDish
		}
		plan.item = Candidate{Kind: kindWorkDish, Tier: TierMeal, Title: "作品 · " + a.Output, Exact: true, KeepPath: output}
		var parts []dishPart
		switch policy {
		case "edit":
			if !a.study.CaptureReview {
				for _, fp := range plan.outputs {
					if !z.formatOK(fp.Path) {
						return errHeldDish
					}
				}
			}
			plan.Effect = "只暂存列出的旧试片。工程、母版和成果留在原位。引用旧路径的脚本可能需要先恢复。"
			if a.study.CaptureReview {
				var err error
				parts, err = z.shots(a, output)
				if err != nil {
					return err
				}
				plan.Effect = "仅暂存旧测试截图。保留每组姿态数据、末轮截图和已知引用。动态引用可能漏检，重看这些画面需恢复或重跑。"
			} else {
				if a.study.notTrial && a.study.cleanParts == 0 {
					return errHeldDish
				}
				for _, part := range a.study.parts {
					if !z.formatOK(part.path) || !trialFile.MatchString(filepath.Base(part.path)) || cleanPart.MatchString(strings.TrimPrefix(part.path, plan.scope+"/")) {
						return errDish
					}
					parts = append(parts, part)
				}
			}
		case "final", "retire":
			if policy == "final" && a.study.verifiedCopy {
				if !a.study.Package.Complete || len(a.study.verifiedFiles) == 0 || a.Results != len(a.study.AllExamples) {
					return errDish
				}
				parts = a.study.verifiedFiles
				for key, stamp := range a.study.witnesses {
					z.stamps[key] = stamp
				}
				output = a.study.evidence
				plan.Keep = strings.TrimPrefix(output, e.rel("Documents")+"/")
				plan.item.KeepPath = output
				plan.Effect = "仅暂存逐字节核对通过的验证副本。保留交付包、独立成果、目录和链接。旧工作路径会缺文件，重用前请先恢复。"
				break
			}
			// Never allow a general directory move on the basis of a folder name.
			// The entire work area must be a complete trial-only inventory.
			if a.study.CaptureReview || a.study.notTrial || a.study.unsafe || a.study.hasMaster || a.study.hasCore || a.Partial || a.study.huge || a.Results != 1 || a.Files > 2048 || a.Exclusive <= 0 || a.study.Policy == "edit" || !standaloneResult.MatchString(output) {
				return errHeldDish
			}
			if !z.formatOK(output) {
				return errHeldDish
			}
			if err := safeTrialTree(w, a, z); err != nil {
				return err
			}
			parts = []dishPart{{a.bucket.path, a.Exclusive}}
			plan.Effect = "暂存这一份试制工作目录，保留独立交付物。之后要改这版，先恢复工作目录。"
			if policy == "retire" {
				if a.study.Policy != "retire" || !directTrial(a.bucket.path, output) {
					return errHeldDish
				}
				fd, err := unix.Open(output, goalRead, 0)
				if err != nil {
					return errDish
				}
				attr, ok := goalAttributes(fd, plan.outputs[0].Inode)
				unix.Close(fd)
				if !ok {
					return errDish
				}
				parts = append(parts, dishPart{output, attr.private})
				plan.Keep = ""
				plan.item.KeepPath = ""
				plan.Effect = "连同交付试片一起暂存。原位置和分享链接会失效，胃里可恢复。永久清理后将失去整项测试。"
			}
		}
		if len(parts) == 0 || len(parts) > 768 {
			return errHeldDish
		}
		sort.Slice(parts, func(i, j int) bool { return parts[i].path < parts[j].path })
		for i, part := range parts {
			p := part.path
			if i > 0 && overlaps(parts[i-1].path, p) || len(filepath.Base(p)) > 220 || !plainPath(p, false) || (!contains(plan.scope, p) && !(policy == "retire" && p == output)) || protectedBy(w.g.e.userAvoid, p, true) || w.g.workBusy[pathKey(p)] {
				return errDish
			}
			if policy == "edit" || a.study.verifiedCopy {
				st, ok := w.standalone(p)
				if !ok || !w.g.e.goalAncestors(&goalFile{path: p, stat: st}) || st.Mode&0022 != 0 || max(st.Mtim.Sec, st.Ctim.Sec, st.Btim.Sec) > w.out.ScannedAt-3*86400 {
					return errDish
				}
				if !a.study.CaptureReview && !a.study.verifiedCopy && (!trialFile.MatchString(filepath.Base(p)) || !standaloneResult.MatchString(p)) {
					return errDish
				}
			}
			m := measure(p, w.g.deadline, nil)
			if !soundDish(m) || m.lastChange().Unix() > w.out.ScannedAt-86400 || m.Files > 2048 || m.Print.Device != fileDevice(w.g.dev) || m.Bytes < part.private || part.private < 0 || w.stop() {
				return errDish
			}
			if p == plan.scope && m.Files != a.Files {
				return errDish
			}
			if (policy == "edit" || a.study.verifiedCopy) && m.Print.IsDir {
				return errDish
			}
			plan.Portions = append(plan.Portions, WorkPortion{strings.TrimPrefix(p, e.rel("Documents")+"/"), m.Files, m.Bytes})
			plan.Files += m.Files
			plan.Bytes += m.Bytes
			plan.Private += part.private
			plan.item.Paths = append(plan.item.Paths, p)
			plan.item.Prints = append(plan.item.Prints, m.Print)
		}
		if plan.Private <= 0 || !z.stable() || !plan.current(ctx) {
			return errDish
		}
		plan.trail = z.stamps
		proof, ok := plan.makeProof()
		if !ok {
			return errDish
		}
		plan.item.dish = proof
		plan.item.Bytes = plan.Bytes
		plan.item.Reason = plan.Effect
		plan.item.ContentHash = policy
		if policy != "retire" {
			f, err := fingerprint(output)
			if err != nil {
				return errDish
			}
			plan.item.KeepPrint = &f
		}
		payload, err := json.Marshal([]any{plan.WorkDish, plan.item.Prints, plan.outputs, plan.trail, plan.item.dish})
		if err != nil {
			return errDish
		}
		plan.Ticket = fmt.Sprintf("P1.%d.%s.%s.%x", issued, policy, ref, sha256.Sum256(payload))
		plan.item.ID = plan.Ticket
		return nil
	})
	if err != nil {
		return nil, err
	}
	return plan, nil
}
func safeTrialTree(w *taskWalk, a *taskDir, z *studyFence) error {
	root := a.bucket.path
	n := 0
	err := filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil || w.stop() || !taskName(d.Name()) || d.Type()&os.ModeSymlink != 0 || !plainPath(p, false) || protectedBy(w.g.e.userAvoid, p, false) {
			return errDish
		}
		if d.IsDir() {
			if !w.folder(p) || p != root && (!checkDir.MatchString(d.Name()) || filepath.Dir(p) != root) {
				return errDish
			}
			return nil
		}
		if !d.Type().IsRegular() || z != nil && !z.formatOK(p) || volumeRole(&a.bucket, filepath.Dir(p), d.Name()) == "frames" || (!trialFile.MatchString(d.Name()) && !checkShot.MatchString(d.Name())) || cleanPart.MatchString(strings.TrimPrefix(p, root+"/")) {
			return errDish
		}
		if st, ok := w.standalone(p); !ok || st.Mode&0022 != 0 || st.Mode&0111 != 0 {
			return errDish
		}
		n++
		return nil
	})
	if err != nil || n != a.Files || n == 0 {
		return errDish
	}
	return nil
}
func ordinaryWorkshop(e *Env, path string) bool {
	base := e.rel("Documents") + "/"
	if !strings.HasPrefix(path, base) || filepath.Clean(path) != path {
		return false
	}
	p := strings.Split(strings.TrimPrefix(path, base), "/")
	if len(p) < 3 || len(p) > 5 || p[len(p)-2] != "work" {
		return false
	}
	for _, v := range p {
		if !taskName(v) || !goalComponent(v) || refPrivate.MatchString(v) {
			return false
		}
	}
	if p[0] == "ChatGPT" {
		return len(p) == 4
	}
	if p[0] == "Codex" {
		return len(p) == 5
	}
	return len(p) == 3 && originSafe(p[0])
}
func dishFresh(e *Env, n int64) bool {
	at := e.Now().Unix()
	return n > 0 && n <= at && at-n < int64(dishLife/time.Second)
}
func (p *dishPlan) current(ctx context.Context) bool {
	w := p.w
	if ctx.Err() != nil || w.stop() || !dishFresh(w.g.e, p.Issued) || goalInterrupted(w.g.e) || !w.g.trackOpened(w.g.e.Home) || w.g.workBusy[pathKey(p.scope)] {
		return false
	}
	if _, real := w.g.e.Sys.(realSystem); !real {
		busy, known := w.g.e.Sys.Open(p.scope, true)
		if !known || busy {
			return false
		}
	}
	for _, f := range p.outputs {
		a, err := fingerprint(f.Path)
		if err != nil || !a.matches(f) || w.g.workBusy[pathKey(f.Path)] {
			return false
		}
	}
	marks := w.marks()
	for _, t := range w.byBase[p.a.base] {
		for _, r := range t.Events {
			for _, set := range [][]string{r.Work, r.Cited} {
				for _, k := range set {
					if k == p.a.key && (t.State != "ended" || t.Mark == "" || marks[t.Key] != t.Mark) {
						return false
					}
				}
			}
		}
	}
	return ctx.Err() == nil && !w.stop()
}
func storeWorkDish(ctx context.Context, env *Env, ticket, consent string, budget time.Duration) (*WorkStored, error) {
	parts := strings.Split(ticket, ".")
	if len(parts) != 6 || parts[0] != "P1" || !taskHash(parts[5]) || consent == "" || DishConsent(parts[2]) != consent {
		return nil, errDish
	}
	at, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil || !dishFresh(env, at) {
		return nil, errDish
	}
	e := *env
	unlock, err := e.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	guard := e.changeGuard([]string{e.configPath(), e.preferencesPath(), e.pausePath(), filepath.Join(e.DataDir, taskIndexName)}, time.Now().Add(budget), func() bool { return ctx.Err() == nil && dishFresh(&e, at) })
	plan, err := planDish(ctx, &e, parts[3]+"."+parts[4], parts[2], at, budget)
	if err != nil || plan.Ticket != ticket || guard() != nil || !plan.current(ctx) {
		return nil, errDish
	}
	e = *plan.w.g.e
	// Intent is persisted by serve before any rename. Once we have moved a
	// file, our own parent timestamp advances. Never weaken sibling checks.
	i := 0
	var last time.Time
	e.dishGuard = func(path string, fp Fingerprint) bool {
		if i >= len(plan.item.Paths) || plan.item.Paths[i] != path || !fp.matches(plan.item.Prints[i]) || guard() != nil || goalInterrupted(&e) || !plainPath(path, false) {
			return false
		}
		if !plan.upToDate(i) {
			return false
		}
		if plan.Policy == "retire" || time.Since(last) > time.Second || i%20 == 0 {
			if !plan.current(ctx) {
				return false
			}
			last = time.Now()
		}
		if plan.item.KeepPath != "" {
			f, err := fingerprint(plan.item.KeepPath)
			if err != nil || !plan.item.KeepPrint.matches(f) {
				return false
			}
		}
		m := measure(path, plan.w.g.deadline, nil)
		if !soundDish(m) || !m.Print.matches(fp) || guard() != nil {
			return false
		}
		i++
		return true
	}
	// For retiring a standalone test keep its delivery until the work has
	// moved. A failed first step must not put the delivery at risk.
	if plan.Policy == "retire" && len(plan.item.Paths) == 2 && plan.item.Paths[0] != plan.scope {
		plan.item.Paths[0], plan.item.Paths[1] = plan.item.Paths[1], plan.item.Paths[0]
		plan.item.Prints[0], plan.item.Prints[1] = plan.item.Prints[1], plan.item.Prints[0]
	}
	res, err := serve(&e, nil, []Candidate{plan.item}, nil)
	if err != nil {
		return nil, errors.New("请查看胃里的恢复记录，已停止后续操作")
	}
	out := &WorkStored{Note: "已保留原位，请重新核对。"}
	if len(res.Eaten) == 1 {
		x := res.Eaten[0]
		out.Stored = len(x.Bites)
		out.Bytes = x.Bytes
		out.Paused = x.DigestPaused
		out.Note = "已移到胃里，暂存不释放空间。可恢复，或在胃里另行确认永久清理。"
		if out.Stored != len(plan.Portions) {
			out.Note = "检测到变化，已停止。部分内容暂存在胃里，请先核对或恢复。"
		}
	}
	return out, nil
}
func (e *Env) heldWorkDish(x *Entry, b *Bite) bool {
	if !x.DigestPaused || x.Tier != TierMeal || x.Kind != kindWorkDish || x.SnackMarker != "" || x.SortMarker != "" || b.Print.Tree == "" || b.Print.Path != b.Orig || !plainPath(b.Orig, true) || protectedBy(e.userAvoid, b.Orig, true) || protectedBy(e.trackReserve, b.Orig, true) || !strings.HasPrefix(b.Orig, e.rel("Documents")+"/") {
		return false
	}
	if _, err := os.Lstat(b.Orig); !os.IsNotExist(err) {
		return false
	}
	if x.ContentHash == "retire" {
		return len(x.Bites) == 2 && x.KeepPrint == nil && x.KeepPath == "" && x.Bites[0].Print.IsDir && !x.Bites[1].Print.IsDir && ordinaryWorkshop(e, x.Bites[0].Orig) && directTrial(x.Bites[0].Orig, x.Bites[1].Orig)
	}
	if x.ContentHash != "edit" && x.ContentHash != "final" || x.KeepPrint == nil || x.KeepPath != x.KeepPrint.Path || protectedBy(e.userAvoid, x.KeepPath, true) || !plainPath(x.KeepPath, false) {
		return false
	}
	keep, err := fingerprint(x.KeepPath)
	if err != nil || !keep.matches(*x.KeepPrint) || keep.IsDir {
		return false
	}
	root := b.Orig
	for root != e.Home && root != "/" && !ordinaryWorkshop(e, root) {
		root = filepath.Dir(root)
	}
	if !ordinaryWorkshop(e, root) || !strings.HasPrefix(x.KeepPath, filepath.Dir(filepath.Dir(root))+"/outputs/") {
		return false
	}
	if x.ContentHash == "edit" {
		return !b.Print.IsDir && (shotFile.MatchString(filepath.Base(b.Orig)) || trialFile.MatchString(filepath.Base(b.Orig)))
	}
	if x.Dish != nil && x.Dish.VerifiedCopy {
		return !b.Print.IsDir && len(x.Bites) <= 512 && verificationArea.MatchString(filepath.Base(root)) && strings.EqualFold(filepath.Ext(x.KeepPath), ".zip") && root == x.Dish.Scope && workMemberName(strings.TrimPrefix(b.Orig, root+"/"))
	}
	return len(x.Bites) == 1 && b.Print.IsDir && root == b.Orig
}
