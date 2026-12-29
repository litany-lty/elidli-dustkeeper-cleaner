package forage

import (
	"context"
	"errors"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// A plan is a read-only snapshot. Only verified, regenerable caches have
// short-lived selectors. Neither the review nor a chat message grants consent.
type CareChoice struct {
	Mature   *WebSubset       `json:"mature,omitempty"`
	Revision string           `json:"revision,omitempty"`
	IdleDays int              `json:"idle_days,omitempty"`
	Files    int              `json:"files,omitempty"`
	Forecast *RenewalForecast `json:"forecast,omitempty"`
	ID       string           `json:"id"`
	Title    string           `json:"title"`
	Path     string           `json:"path"`
	Kind     string           `json:"kind"`
	Bytes    int64            `json:"bytes"`
	Reason   string           `json:"reason"`
	Impact   string           `json:"impact,omitempty"`
}

type CareHold struct {
	// A matching rule is for navigation only. No ID, no authority, no date
	// guarantee. The maintenance pass must still build a fresh proof.
	Rule       string `json:"rule,omitempty"`
	RetryAfter int64  `json:"retry_after,omitempty"`
	ColdBytes  int64  `json:"cold_bytes,omitempty"`
	ColdFiles  int    `json:"cold_files,omitempty"`
	Title      string `json:"title"`
	Bytes      int64  `json:"bytes"`
	Reason     string `json:"reason"`
}

// Cost hints refine recommendations, never eligibility or consent.
func careImpact(f cacheFormat) string {
	switch f {
	case npmDownloads, pipDownloads, cargoDownloads, homebrewDownloads:
		return "offline"
	case cyclesKernels, goBuild:
		return "compile"
	case chromeHTTP:
		return "network"
	case pythonBytecode, chromeGPU, chromeCode:
		return "local"
	default:
		return "manual"
	}
}

func describeHold(t diskTarget, m Measure, why string) CareHold {
	h := CareHold{Title: t.title, Bytes: m.Bytes, Reason: why}
	if strings.HasPrefix(why, "最近 3 天内") && m.Complete && !m.HasUserState && !m.otherOwner &&
		m.Unsafe == "" && !m.Links && !m.UnknownContent && len(m.Repos) == 0 && m.coldBytes > 0 && m.coldBytes <= m.Bytes {
		h.ColdBytes = m.coldBytes
		h.ColdFiles = m.coldFiles
		h.Reason += " 其中有 " + HumanBytes(m.coldBytes) + " 的文件至少 30 天未改动，不能证明已停用，不拆分清理。"
	}
	return h
}

type CarePlan struct {
	Web      WebSurvey    `json:"web"`
	Report   *SpaceReview `json:"report"`
	Free     int64        `json:"free_bytes"`
	Choices  []CareChoice `json:"choices"`
	Deferred []CareHold   `json:"deferred"`
	Expires  time.Time    `json:"expires_at"`
}

func careReady(l *Ledger) bool {
	for _, v := range l.Entries {
		if v.Pending != "" {
			return false
		}
	}
	return true
}

// Snapshot protections before adding the ledger-derived reservations.
// An interrupted transaction blocks review without attempting recovery.
func (e *Env) reviewLedger(pending error) (*Ledger, Env, error) {
	l, err := loadLedger(e)
	if err != nil {
		return nil, Env{}, err
	}
	if !careReady(l) {
		return nil, Env{}, pending
	}
	before := *e
	e.choices.rememberRestores(l)
	return l, before, nil
}

func (e *Env) careCaches(p *CarePlan, at, deadline time.Time, history renewalHistory) {
	for _, t := range e.diskTargets(deadline) {
		if time.Now().After(deadline) {
			break
		}
		if t.format == "" {
			continue
		}
		m := measureTree(t.path, deadline, nil, t.format, nil, at)
		if why := e.cacheRisk(t.path, m, at, deadline); why != "" {
			if m.Complete && m.Bytes >= 32*mb {
				held := describeHold(t, m, why)
				if strings.HasPrefix(why, "最近 3 天内") && m.Print.Path == t.path && !m.lastChange().After(at) {
					held.RetryAfter = m.lastChange().Add(diskIdle).Unix()
					if e.Config.directCache(t.format) {
						held.Rule = "renewable"
					}
				}
				p.Deferred = append(p.Deferred, held)
			}
			continue
		}
		p.Choices = append(p.Choices, CareChoice{Revision: releaseID(time.Unix(1, 0), m), Forecast: e.renewalHome(t, m, deadline).forecast(history, at), ID: "h." + releaseID(at, m), Title: t.title, Path: t.path, Kind: "home_cache", Bytes: m.Bytes,
			Reason: "格式核验通过，至少 72 小时未改动，未发现占用。下次使用可能重新生成或下载。", Impact: careImpact(t.format)})
	}
	sort.SliceStable(p.Deferred, func(i, j int) bool { return p.Deferred[i].Bytes > p.Deferred[j].Bytes })
}

// Bind both the old object in the ledger and the newly generated tree.
// A remounted, replaced or edited tree must be reviewed again.
func (e *Env) gpuChoice(v Entry, at, deadline time.Time) (string, bool) {
	if v.State != StateInStomach || v.Kind != "fed" || len(v.Bites) != 1 || v.Note != "" || !v.DigestPaused || v.Pending != "" {
		return "", false
	}
	b := v.Bites[0]
	if b.Gone || b.Print.Tree == "" || b.Print.Path != b.Orig || b.Bytes != v.Bytes || !e.validBite(v.ID, b) || e.isProtected(b.Orig) || e.excludedStored(b.Stored) {
		return "", false
	}
	if hidden, restored := e.choices.decision(b.Print, TierSnack); hidden || restored {
		return "", false
	}
	home, err := fingerprint(e.Home)
	if err != nil || b.Print.Device != home.Device || !plainPath(b.Orig, false) {
		return "", false
	}
	live := measure(b.Orig, deadline, nil)
	if !live.Complete || live.Links || live.Unsafe != "" || live.Print.Device != home.Device || live.Print.Tree == "" || live.Print.sameObject(b.Print) {
		return "", false
	}
	fp := b.Print
	fp.Path = b.Stored
	fp.Tree += "|" + v.ID + "|" + releaseID(at, live)
	return "g." + releaseID(at, Measure{Bytes: b.Bytes, Print: fp}), true
}

func compilerTitle(kind string) string {
	switch kind {
	case "swift_modules":
		return "Swift 编译缓存"
	case "clang_modules":
		return "Clang 编译缓存"
	case "go_build":
		return "Go 构建缓存"
	}
	return ""
}

// First level below /private/tmp, without following aliases or accepting
// a workspace root from the caller.
func (e *Env) compilerRoot(path string) string {
	base := e.compilerBase()
	if base == "" {
		return ""
	}
	return compilerUnder(base, path)
}

func compilerUnder(base, path string) string {
	rel, err := filepath.Rel(base, path)
	if err != nil || !filepath.IsLocal(rel) || filepath.Clean(path) != path {
		return ""
	}
	head, _, ok := strings.Cut(rel, "/")
	if !ok || strings.HasPrefix(head, ".") {
		return ""
	}
	return filepath.Join(base, head)
}

func PlanCare(env *Env, budget time.Duration) (*CarePlan, error) {
	return PlanCareRecheck(env, budget, nil)
}

// PlanCareRecheck is a read-only scan. Prior IDs can only constrain the web
// groups already in a new plan. Selection and confirmation belong to the caller.
func PlanCareRecheck(env *Env, budget time.Duration, previous []string) (*CarePlan, error) {
	return planCare(env, budget, previous, false)
}

// The landing panel needs only the fixed cache inventory and the web
// inspection. Skip document indexing, temporary jobs and stomach forensics.
// Keep the exact same evidence, expiry and application paths as full plans.
func PlanCoach(ctx context.Context, env *Env, budget time.Duration) (*CarePlan, error) {
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if budget <= 0 || budget > 12*time.Second {
		return nil, errors.New("快速核对最多检查 12 秒")
	}
	p, err := planCare(env, budget, nil, true)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return p, err
}

func planCare(env *Env, budget time.Duration, previous []string, quick bool) (*CarePlan, error) {
	if budget <= 0 {
		return nil, errors.New("请留出复核时间")
	}
	e := *env
	if err := e.refreshProtection(); err != nil {
		return nil, err
	}
	l, snapshot, err := e.reviewLedger(errors.New("上次操作尚未完成，请先在胃里核对记录"))
	if err != nil {
		return nil, err
	}
	at := e.Now()
	deadline := time.Now().Add(budget)
	p := &CarePlan{Choices: []CareChoice{}, Deferred: []CareHold{}, Expires: at.Add(releaseLifetime)}
	done := make(chan struct{})
	webDone := make(chan struct{})
	var web []CareChoice
	var survey WebSurvey
	go func() { defer close(webDone); web, survey = e.webPlan(at, deadline) }()
	var history renewalHistory
	if e.Config.renewableConsent() != "" {
		history, _ = e.readRenewal()
	}
	go func() { defer close(done); e.careCaches(p, at, deadline, history) }()
	var r *SpaceReview
	if quick {
		r = &SpaceReview{ScannedAt: at, Stored: []StoredAdvice{}, Temporary: []ReviewEvidence{}, Workspaces: []WorkspaceAdvice{}, Notes: []string{"只核对指定缓存，未扫描作品或暂存。"}}
	} else {
		r, err = ReviewSpace(&e, budget)
	}
	e.inspectionProgress("caches", 0, 0)
	<-done
	<-webDone
	e.inspectionProgress("finish", 0, 0)
	if len(previous) > 0 {
		var checkErr error
		web, checkErr = e.recheckWebChoices(web, previous, at, deadline)
		if checkErr != nil {
			return nil, checkErr
		}
	}
	p.Web = survey
	p.Choices = append(p.Choices, web...)
	if err != nil {
		return nil, err
	}
	p.Report = r
	entries := map[string]Entry{}
	for _, v := range l.Entries {
		entries[v.ID] = v
	}
	for _, advice := range r.Stored {
		if advice.Kind != "rebuilt_cache" || advice.Changed {
			continue
		}
		if id, ok := e.gpuChoice(entries[advice.EntryID], at, deadline); ok {
			p.Choices = append(p.Choices, CareChoice{ID: id, Title: advice.Title, Path: advice.Path, Kind: advice.Kind, Bytes: advice.Bytes, Reason: advice.Reason, Impact: "rebuilt"})
		}
	}
	for _, item := range r.Temporary {
		root, title := e.compilerRoot(item.Path), compilerTitle(item.Kind)
		if root == "" || title == "" || time.Now().After(deadline) {
			continue
		}
		if m, err := e.reviewedCompiler(root, item, at, deadline); err == nil {
			var fc *RenewalForecast
			impact := "compile"
			reason := item.Reason
			if !item.manualOnly {
				fc = m.proof().forecast(history, at)
			} else {
				impact = "manual"
				reason += " 工作区含特殊资料或未完整核对，只接受本次手动确认。"
			}
			p.Choices = append(p.Choices, CareChoice{Revision: m.stable, Forecast: fc, ID: m.id, Title: title, Path: item.Path, Kind: item.Kind, Bytes: item.Bytes, Reason: "仅处理已验证的编译产物，保留工作目录及其他文件。" + reason, Impact: impact})
		}
	}
	if time.Now().After(deadline) {
		r.Limited = true
		r.Notes = append(r.Notes, "本轮时间有限，只列出已核实的缓存。")
	}
	if !snapshot.reviewUnchanged(l) || e.Now().After(p.Expires) {
		return nil, errors.New("复核期间清单或保护设置有变化，请重试")
	}
	sort.SliceStable(p.Choices, func(i, j int) bool { return p.Choices[i].Bytes > p.Choices[j].Bytes })
	p.Free, err = freeSpace(e.Home)
	if err != nil {
		return nil, err
	}
	return p, nil
}

// All foreground operations treat a free-space reading as a blocking
// boundary. A cancellation, policy edit or expiry during that call revokes
// the proposed operation, even when the numeric target is still unmet.
type capacityCheck func() error

func (c capacityCheck) reason() string {
	if err := c(); err != nil {
		return err.Error()
	}
	return ""
}

func (e *Env) capacity(ctx context.Context, target, reserve int64, read func(string) (int64, error), current func() error) capacityCheck {
	live := func() error {
		if ctx.Err() != nil {
			return errCareCancelled
		}
		return current()
	}
	return func() error {
		if err := live(); err != nil {
			return err
		}
		free, err := read(e.Home)
		if issue := live(); issue != nil {
			return issue
		}
		if err != nil || free < 0 {
			return errCareReading
		}
		if free < reserve {
			return errors.New("可用空间不足，先保留系统写入空间。")
		}
		if target > 0 && free >= target {
			return errCareEnough
		}
		return nil
	}
}

// The application holds a separate step only for a confirmed manual
// operation. Its cancellation, protection and capacity probes are local.
type careStep struct {
	removedFilesBytes int64
	verifyKeeper      func() bool
	ready             func() error
	halt              error
	done, total       int
	staged            bool
}

func (s *careStep) before() error {
	if s == nil {
		return nil
	}
	if s.halt == nil {
		s.halt = s.ready()
	}
	return s.halt
}
func (s *careStep) counted() {
	if s != nil {
		s.done++
	}
}

type CarePart struct {
	ID        string `json:"id"`
	Files     int    `json:"files"`
	Remaining int    `json:"remaining"`
	Bytes     int64  `json:"bytes"`
	Why       string `json:"why"`
}
type CareResult struct {
	Operation string        `json:"operation_id,omitempty"`
	Reason    string        `json:"reason,omitempty"`
	Files     int           `json:"files,omitempty"`
	Staged    int           `json:"staged,omitempty"`
	Partial   []CarePart    `json:"partial,omitempty"`
	Deleted   int64         `json:"deleted_bytes"`
	Count     int           `json:"deleted_count"`
	Before    int64         `json:"before_bytes"`
	After     *int64        `json:"after_bytes,omitempty"`
	Target    int64         `json:"target_bytes"`
	Stopped   int           `json:"stopped"`
	Skipped   []ReleaseSkip `json:"skipped"`
}

func ApplyCare(env *Env, ids []string, target int64, budget time.Duration) (*CareResult, error) {
	return ApplyCareContext(context.Background(), env, ids, target, budget)
}
func ApplyCareContext(ctx context.Context, env *Env, ids []string, target int64, budget time.Duration) (*CareResult, error) {
	return applyCareWithContext(ctx, env, ids, target, budget, freeSpace)
}

func applyCare(env *Env, ids []string, target int64, budget time.Duration, readFree func(string) (int64, error)) (*CareResult, error) {
	return applyCareWithContext(context.Background(), env, ids, target, budget, readFree)
}
func applyCareWithContext(ctx context.Context, env *Env, ids []string, target int64, budget time.Duration, readFree func(string) (int64, error)) (*CareResult, error) {
	if budget <= 0 || target < 0 {
		return nil, errors.New("无效的复核时间或可用空间目标")
	}
	batch, valid := selectDisk(ids, "hcwg", 256, env.Now())
	if !valid {
		return nil, errors.New("请选择同一份有效方案中的缓存，方案 15 分钟后失效")
	}
	before, err := readFree(env.Home)
	if err != nil {
		return nil, err
	}
	r := &CareResult{Before: before, Target: target, Skipped: []ReleaseSkip{}}
	if ctx.Err() != nil || target > 0 && before >= target {
		r.Reason = errCareEnough.Error()
		if ctx.Err() != nil {
			r.Reason = errCareCancelled.Error()
		}
		r.After = &before
		r.Stopped = len(ids)
		return r, nil
	}
	e := *env
	unlock, err := e.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	ledger, err := loadLedger(&e)
	if err != nil {
		return nil, err
	}
	if !careReady(ledger) {
		return nil, errors.New("发现未完成的操作，请先核对暂存记录")
	}
	deadline := time.Now().Add(budget)
	r.Operation = e.operationID
	sources := e.resolveDisk(batch, ledger, deadline, 0)
	ready := e.capacity(ctx, target, 0, readFree, func() error {
		if batch.rows[0].expired(e.Now()) || time.Now().After(deadline) {
			return errCareTimeout
		}
		return nil
	})
	for i, ticket := range batch.rows {
		id := ticket.id
		step := &careStep{ready: ready}
		e.step = step
		apply := func() (int64, error) {
			if err := ready(); err != nil {
				return 0, err
			}
			if err := e.refreshProtection(); err != nil {
				return 0, err
			}
			l, snapshot, err := e.reviewLedger(errCareChanged)
			if err != nil {
				return 0, errors.New("暂存记录有变化，已跳过")
			}
			src, ok := sources[ticket.original.key]
			if !ok {
				return 0, errCareChanged
			}
			// Config and preference edits revoke an in-flight decision even
			// during a long group. The ledger changes when we stage a cache.
			paths := []string{e.configPath(), e.preferencesPath()}
			if id[0] == 'c' || id[0] == 'w' {
				paths = append(paths, e.ledgerPath())
			}
			protect := e.changeGuard(paths, deadline, func() bool { return true })
			step.ready = func() error {
				if err := ready(); err != nil {
					return err
				}
				if protect() != nil {
					return errCareChanged
				}
				return nil
			}
			check := func() error {
				if err := ready(); err != nil {
					return err
				}
				if !snapshot.reviewUnchanged(l) {
					return errCareChanged
				}
				return nil
			}
			return e.careOne(src, ticket, deadline, l, check)
		}
		n, issue := apply()
		if step.halt != nil {
			issue = step.halt
		}
		r.Deleted += n
		r.Files += step.done
		if step.staged && n == 0 {
			r.Staged++
		}
		part := issue != nil && (n > 0 || step.done > 0)
		next := i
		if step.staged && n == 0 && !part && step.halt != nil {
			next++
		}
		if part {
			r.Partial = append(r.Partial, CarePart{id, step.done, max(0, step.total-step.done), n, issue.Error()})
			next++
		}
		if errors.Is(issue, errCareEnough) || errors.Is(issue, errCareCancelled) || step.halt != nil && !errors.Is(issue, errCareReading) && !errors.Is(issue, errCareTimeout) {
			r.Reason = issue.Error()
			r.Stopped = len(ids) - next
			break
		}
		if errors.Is(issue, errCareReading) || errors.Is(issue, errCareTimeout) {
			r.Reason = issue.Error()
			for _, remaining := range ids[next:] {
				r.Skipped = append(r.Skipped, ReleaseSkip{remaining, issue.Error()})
			}
			break
		}
		if part {
			r.Reason = "部分完成，后续组已暂停"
			r.Stopped = len(ids) - next
			break
		}
		if issue != nil {
			r.Skipped = append(r.Skipped, ReleaseSkip{id, issue.Error()})
		} else if n > 0 {
			r.Count++
		}
	}
	if after, err := readFree(e.Home); err == nil {
		r.After = &after
	}
	if r.Deleted > 0 || r.Staged > 0 || r.Files > 0 {
		appendLog(&e, "care_receipt", map[string]any{
			"bytes": r.Deleted, "completed": r.Count, "partial": len(r.Partial), "skipped": len(r.Skipped),
			"stopped": r.Stopped, "staged": r.Staged, "files": r.Files,
		})
	}
	return r, nil
}

var (
	errCareCancelled = errors.New("已按要求停止后续处理")
	errCareTimeout   = errors.New("方案超时，请重新检查")
	errCareReading   = errors.New("无法确认剩余空间，已停止")
	errCareEnough    = errors.New("已达到可用空间目标")
	errCareChanged   = errors.New("缓存、占用或保护状态有变化，未通过复核")
)

func (e *Env) careOne(src diskSource, ticket diskTicket, deadline time.Time, l *Ledger, check func() error) (int64, error) {
	id, at := ticket.id, ticket.at
	switch id[0] {
	case 'w':
		loc := src.web
		if e.webBusy(loc, e.webOpen(deadline)) {
			return 0, errWebBusy
		}
		proof, err := e.webProof(loc, ticket, deadline, webApply)
		if err != nil {
			return 0, err
		}
		return e.finishWeb(proof, deadline, "", l, check)
	case 'h':
		t := src.cache
		m, why := e.selectedCache(t, ticket.original, deadline)
		if why != "" || e.cacheRisk(t.path, m, e.Now(), deadline) != "" {
			return 0, errCareChanged
		}
		if err := check(); err != nil {
			return 0, err
		}
		c := cacheCandidate(t, m, strings.TrimPrefix(id, "h."), "空间管家 · 手动确认的闲置缓存")
		res, err := releaseChosen(e, []Candidate{c}, &ReleaseResult{}, nil)
		if err != nil {
			if res != nil {
				return res.DeletedBytes, err
			}
			return 0, err
		}
		if len(res.Skipped) > 0 {
			return res.DeletedBytes, errors.New(res.Skipped[0].Why)
		}
		if res.DeletedCount != 1 {
			return res.DeletedBytes, errCareChanged
		}
		return res.DeletedBytes, nil
	case 'c':
		hint := src.compiler
		root := e.compilerRoot(hint.Path)
		n, err := e.clearCompilerVerified(root, hint, at, deadline, id, check)
		if n > 0 {
			appendLog(e, "clear_compiler", map[string]any{"kind": hint.Kind, "bytes": n, "complete": err == nil})
		}
		if err == nil && n != hint.Bytes {
			err = errors.New("处理了部分缓存，已停止并保留其余文件")
		}
		return n, err
	case 'g':
		for _, v := range l.Entries {
			if v.ID != src.entryID || v.State != StateInStomach || v.Kind != "fed" || len(v.Bites) != 1 {
				continue
			}
			ctx, cancel := context.WithDeadline(context.Background(), deadline)
			defer cancel()
			advice := e.reviewOne(v, e.reviewOpen(ctx), exportIndex{}, deadline)
			if advice.Kind != "rebuilt_cache" || advice.Changed {
				return 0, errCareChanged
			}
			if got, ok := e.gpuChoice(v, at, deadline); !ok || got != id || e.reviewBusy(v.Bites[0], e.reviewOpen(ctx)) {
				return 0, errCareChanged
			}
			if err := check(); err != nil {
				return 0, err
			}
			if e.step != nil {
				e.step.verifyKeeper = func() bool {
					got, ok := e.gpuChoice(v, at, deadline)
					return ok && got == id && ctx.Err() == nil
				}
			}
			d, err := digestLocked(e, []string{v.ID}, nil, nil)
			if err != nil {
				if d != nil {
					return d.Bytes, err
				}
				return 0, err
			}
			if len(d.Errors) > 0 {
				return d.Bytes, errors.New(d.Errors[0].Why)
			}
			if len(d.Digested) != 1 {
				return d.Bytes, errCareChanged
			}
			return d.Bytes, nil
		}
	}
	return 0, errCareChanged
}
