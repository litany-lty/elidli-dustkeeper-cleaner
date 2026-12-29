package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/forage"
)

// Picker transfers must be bounded even on macOS pipes without read deadlines.
// The command exits on an unfinished transfer and never treats it as empty scope.
func pickerInput(ctx context.Context, limit int64, timeout time.Duration) ([]byte, error) {
	st, err := os.Stdin.Stat()
	if err != nil || st.Mode()&os.ModeNamedPipe == 0 {
		return nil, errors.New("只接受本次选择的本机清单管道")
	}
	data := make(chan []byte, 1)
	go func(r io.Reader) {
		value, err := io.ReadAll(io.LimitReader(r, limit+1))
		if err != nil || int64(len(value)) > limit {
			value = nil
		}
		data <- value
	}(os.Stdin)
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-time.After(timeout):
		return nil, errors.New("清单超时，请重试")
	case value := <-data:
		if len(value) == 0 {
			return nil, errors.New("只读清单不完整，请重新检查")
		}
		return value, nil
	}
}

// Only local foreground commands can bind these arguments. The read-only
// assist transport and private desktop guard do not use this registry.
type goalJob struct {
	ctx    context.Context
	env    *forage.Env
	budget time.Duration

	folder, policy, ref, ticket               string
	accept, kind, id                          string
	ids                                       []string
	folders                                   []string
	scope                                     []byte
	floor                                     int64
	confirmed                                 bool
	compare, history, tracks, packages, video bool
}

type goalTool struct {
	seconds int
	silence int // zero means synchronous. Never detach an operation that owes a receipt.
	options []string
	run     func(goalJob) (any, error)
}

// Deadlines are in seconds. Synchronous commands perform their own
// cancellation checks and finish accounting even when interrupted.
var goalTools = map[string]goalTool{
	"goal-workspace": {300, 600, nil, func(j goalJob) (any, error) { return forage.ReviewWorkspace(j.env, j.budget) }},
	"goal-usage":     {300, 600, nil, func(j goalJob) (any, error) { return forage.MeasureGoalUsage(j.env, j.budget) }},
	"goal-plan":      {300, 600, nil, func(j goalJob) (any, error) { return forage.PlanGoal(j.env, j.budget) }},
	"legacy-review":  {300, 600, nil, func(j goalJob) (any, error) { return forage.ReviewLegacyDev(j.env, j.budget) }},
	"goal-folder":    {300, 600, []string{"folder"}, func(j goalJob) (any, error) { return forage.InspectGoalFolder(j.env, j.folder, j.budget) }},
	"goal-audit":     {300, 0, nil, func(j goalJob) (any, error) { return forage.AuditWork(j.ctx, j.env, j.budget) }},
	"goal-tracks":    {300, 0, nil, func(j goalJob) (any, error) { return forage.ListTracks(j.ctx, j.env, j.budget) }},
	"goal-objects":   {300, 0, nil, func(j goalJob) (any, error) { return forage.ListObjects(j.ctx, j.env, j.budget) }},
	"goal-volume":    {300, 35, []string{"compare-content"}, func(j goalJob) (any, error) { return forage.InspectVolume(j.ctx, j.env, j.budget, j.compare) }},
	"coach-plan":     {6, 15, nil, func(j goalJob) (any, error) { return forage.PlanCoach(j.ctx, j.env, j.budget) }},
	"coach-sources":  {6, 15, nil, func(j goalJob) (any, error) { return forage.InspectCoach(j.ctx, j.env, j.budget) }},
	"coach-twins":    {35, 60, nil, func(j goalJob) (any, error) { return forage.PlanTwins(j.ctx, j.env, j.budget) }},
	"coach-review": {90, 20, []string{"selected"}, func(j goalJob) (any, error) {
		if j.folder != "" {
			return forage.InspectCoachFolder(j.ctx, j.env, j.budget, j.folder)
		}
		return forage.InspectCoachReview(j.ctx, j.env, j.budget)
	}},
	"goal-tasks": {300, 35, []string{"compare-tracks", "compare-packages", "video-metadata"}, func(j goalJob) (any, error) {
		return forage.InspectWorkDetails(j.ctx, j.env, j.budget, j.video, j.packages, j.tracks)
	}},
	"goal-picks": {35, 0, []string{"focus", "history"}, func(j goalJob) (any, error) {
		if j.history {
			return forage.ProjectHistory(j.ctx, j.env, j.budget, j.folders)
		}
		return forage.PersonalChoices(j.ctx, j.env, j.budget, j.folders)
	}},
	"goal-deep": {180, 55, []string{"focus"}, func(j goalJob) (any, error) { return forage.DeepInspect(j.ctx, j.env, j.budget, j.scope) }},
	"goal-project-preview": {300, 45, []string{"ref", "policy"}, func(j goalJob) (any, error) {
		return forage.PreviewWorkDish(j.ctx, j.env, j.ref, j.policy, j.budget)
	}},
	"goal-picture-plan": {300, 0, nil, func(j goalJob) (any, error) { return forage.ReviewPictures(j.ctx, j.env, j.scope, "", 0, j.budget) }},
	"goal-picture-share": {300, 0, []string{"confirm-file-id-change", "target-bytes"}, func(j goalJob) (any, error) {
		return forage.ReviewPictures(j.ctx, j.env, j.scope, j.accept, j.floor, j.budget)
	}},
	"goal-project-store":  {300, 0, []string{"ticket", "accept"}, func(j goalJob) (any, error) { return forage.StoreWorkDish(j.ctx, j.env, j.ticket, j.accept, j.budget) }},
	"goal-restore-track":  {300, 0, []string{"id", "confirm-restore"}, func(j goalJob) (any, error) { return forage.RestoreTrack(j.ctx, j.env, j.id, j.budget) }},
	"goal-restore-object": {300, 0, []string{"id", "confirm-restore"}, func(j goalJob) (any, error) { return forage.RestoreObject(j.ctx, j.env, j.id, j.budget) }},
	"coach-clear-twins":   {120, 0, []string{"ids", "accept"}, func(j goalJob) (any, error) { return forage.ApplyTwins(j.ctx, j.env, j.ids, j.accept, j.budget) }},
	"goal-clear": {300, 0, []string{"ids", "kind", "accept", "target-bytes"}, func(j goalJob) (any, error) {
		return forage.ClearWork(j.ctx, j.env, j.kind, j.accept, j.ids, j.floor, j.budget)
	}},
	"goal-trim":  {300, 0, []string{"ids", "confirm-frame-loss", "target-bytes"}, func(j goalJob) (any, error) { return forage.TrimRenders(j.ctx, j.env, j.ids, j.floor, j.budget) }},
	"goal-share": {300, 0, []string{"ids", "confirm-sharing", "target-bytes"}, func(j goalJob) (any, error) { return forage.ShareGoal(j.ctx, j.env, j.ids, j.floor, j.budget) }},
}

func runGoal(cmd string, args []string, out, errw io.Writer) int {
	tool := goalTools[cmd]
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(errw)
	jsonOut := fs.Bool("json", false, "输出结构化清单")
	progress := fs.Bool("progress", false, "输出无路径进度")
	var j goalJob
	var focus, selected bool
	var raw string
	fs.DurationVar(&j.budget, "budget", time.Duration(tool.seconds)*time.Second, "核查时限")
	fields := map[string]struct {
		value any
		help  string
	}{
		"folder":                 {&j.folder, "仅预览此本机工作目录"},
		"ref":                    {&j.ref, "本轮的作品观察编号"},
		"policy":                 {&j.policy, "仅核对指定范围"},
		"ticket":                 {&j.ticket, "本轮具体暂存清单"},
		"accept":                 {&j.accept, "只接受该类对应的具体后果"},
		"kind":                   {&j.kind, "仅限所选的一类工作项目"},
		"id":                     {&j.id, "仅限已保存的一个恢复编号"},
		"ids":                    {&raw, "本轮逐项确认的编号"},
		"selected":               {&selected, "仅核对本次从标准输入指定的本机工作目录"},
		"focus":                  {&focus, "只读复核选中范围"},
		"history":                {&j.history, "按项目核对历史版本和旧渲染，只读"},
		"compare-content":        {&j.compare, "只读核实工作区同内容文件和安装证据"},
		"compare-tracks":         {&j.tracks, "只读核对 H.264 与同目录 MP4，包含连续片段"},
		"compare-packages":       {&j.packages, "只读比对交付包与工作文件内容，不解压落盘"},
		"video-metadata":         {&j.video, "只读核对同轮 MP4 视频规格"},
		"target-bytes":           {&j.floor, "达到可用空间目标后停手"},
		"confirm-file-id-change": {&j.accept, "同意共享这一批相同图片并改变副本文件编号"},
		"confirm-restore":        {&j.confirmed, "从已核实的保留文件恢复到原位置"},
		"confirm-frame-loss":     {&j.confirmed, "确认永久清理选中帧，接受重剪可能需要补渲"},
		"confirm-sharing":        {&j.confirmed, "同意仅共享所选工作副本"},
	}
	for _, name := range tool.options {
		field := fields[name]
		switch v := field.value.(type) {
		case *string:
			fs.StringVar(v, name, "", field.help)
		case *bool:
			fs.BoolVar(v, name, false, field.help)
		case *int64:
			fs.Int64Var(v, name, 0, field.help)
		default:
			return fail(out, errw, true, errors.New("目标工具定义无效"))
		}
	}
	if fs.Parse(args) != nil {
		return 2
	}
	bad := func(err error) int { return fail(out, errw, *jsonOut, err) }
	if tool.run == nil {
		return bad(errors.New("未知目标操作"))
	}
	seen, ok := singleFlags(fs, args)
	if !ok || !*jsonOut || j.budget <= 0 || j.budget > 10*time.Minute {
		return bad(errors.New("目标模式只接受 --json、有效预算和本轮选择"))
	}
	if cmd == "coach-clear-twins" && len(raw) > 128*113 {
		return bad(errors.New("请选择本轮核对的重复下载，明确确认仅永久删除所选暂存件"))
	}
	j.ids = splitIDs(raw)
	if fs.Lookup("ids") != nil && (raw == "" || raw != strings.Join(j.ids, ",")) || fs.Lookup("target-bytes") != nil && j.floor <= 0 {
		return bad(errors.New("请核对本轮所选编号及可用空间目标"))
	}
	switch {
	case cmd == "goal-folder" && !strings.HasPrefix(j.folder, "/"):
		return bad(errors.New("请选择本机工作目录"))
	case cmd == "goal-project-preview" && (j.ref == "" || forage.DishConsent(j.policy) == "") || cmd == "goal-project-store" && (j.ticket == "" || j.accept == ""):
		return bad(errors.New("请指定一个作品和本轮确认的处理范围"))
	case cmd == "goal-clear" && !forage.ValidWorkConsent(j.kind, j.accept):
		return bad(errors.New("请逐项选择同一类、明确确认其影响并指定目标。"))
	case cmd == "coach-clear-twins" && j.accept != forage.TwinConsent:
		return bad(errors.New("请选择本轮核对的重复下载，明确确认仅永久删除所选暂存件"))
	case cmd == "goal-picture-share" && !strings.HasPrefix(j.accept, "I1."):
		return bad(errors.New("须核对本批图片、文件编号变化和空间目标"))
	case cmd == "goal-restore-object" && (!j.confirmed || len(j.id) != 46 || !strings.HasPrefix(j.id, "O1.")),
		cmd == "goal-restore-track" && (!j.confirmed || len(j.id) != 46 || !strings.HasPrefix(j.id, "T1.")):
		return bad(errors.New("需要恢复记录编号和 --confirm-restore 确认"))
	case cmd == "goal-trim" && !j.confirmed:
		return bad(errors.New("需要本轮镜头范围、停止目标和永久清理确认"))
	case cmd == "goal-share" && !j.confirmed:
		return bad(errors.New("需要本轮编号、目标可用空间和 --confirm-sharing 单独确认"))
	case cmd == "coach-review" && (j.budget > 150*time.Second || seen["selected"] && !selected):
		return bad(errors.New("请确认本次工作目录和检查时限"))
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	j.ctx = ctx
	var err error
	switch {
	case selected:
		var p []byte
		p, err = pickerInput(ctx, 768, min(j.budget, 3*time.Second))
		j.folder = string(p)
	case focus && cmd == "goal-picks":
		var p []byte
		p, err = pickerInput(ctx, 512*1024, 5*time.Second)
		if err == nil && (json.Unmarshal(p, &j.folders) != nil || len(j.folders) == 0) {
			err = errors.New("请重新核对文件夹")
		}
	case focus || cmd == "goal-picture-plan" || cmd == "goal-picture-share":
		j.scope, err = pickerInput(ctx, forage.DeepScopeLimit, 15*time.Second)
	}
	if err != nil {
		return bad(err)
	}
	j.env, err = forage.NewEnv("")
	if err != nil {
		return bad(err)
	}
	if *progress {
		j.env.InspectionProgress = func(stage string, done, total int) { fmt.Fprintf(errw, "@inspect %s %d %d\n", stage, done, total) }
	}
	var payload any
	if tool.silence == 0 {
		payload, err = tool.run(j)
	} else {
		timeout := time.Duration(tool.silence) * time.Second
		if cmd == "coach-twins" {
			timeout = min(j.budget+time.Second, timeout)
		}
		payload, err = runGoalInspection(ctx, j.env, j.budget, func(c context.Context, e *forage.Env, d time.Duration) (any, error) {
			job := j
			job.ctx, job.env, job.budget = c, e, d
			return tool.run(job)
		}, timeout)
	}
	if err != nil {
		return bad(err)
	}
	if json.NewEncoder(out).Encode(payload) != nil {
		return 1
	}
	return 0
}

// A macOS privacy decision can hold an openat call indefinitely. Run this
// read-only task on its own goroutine. The CLI main returns through os.Exit
// on cancellation, without waiting on the kernel call or publishing stale
// results. Never use this for a mutation that may still owe a receipt.
func runReadOnlyVolume(parent context.Context, env *forage.Env, budget time.Duration, compare bool, inspect func(context.Context, *forage.Env, time.Duration, bool) (*forage.VolumeMap, error), silence time.Duration) (*forage.VolumeMap, error) {
	return runGoalInspection(parent, env, budget, func(ctx context.Context, e *forage.Env, d time.Duration) (*forage.VolumeMap, error) {
		return inspect(ctx, e, d, compare)
	}, silence)
}

func runGoalInspection[T any](parent context.Context, env *forage.Env, budget time.Duration, inspect func(context.Context, *forage.Env, time.Duration) (T, error), silence time.Duration) (T, error) {
	type result struct {
		report T
		err    error
	}
	type step struct {
		name        string
		done, total int
	}
	ctx, cancel := context.WithTimeout(parent, budget+3*time.Second)
	defer cancel()
	var zero T
	if ctx.Err() != nil {
		return zero, ctx.Err()
	}
	work := *env
	progress := make(chan step, 8)
	work.InspectionProgress = func(stage string, done, total int) {
		select {
		case progress <- step{stage, done, total}:
		case <-ctx.Done():
		}
	}
	final := make(chan result, 1)
	go func() {
		data, err := inspect(ctx, &work, budget)
		final <- result{data, err}
	}()
	timer := time.NewTimer(silence)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return zero, ctx.Err()
		case <-timer.C:
			return zero, errors.New("有目录长时间未响应，已中止只读盘点。文件没有变动。")
		case p := <-progress:
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timeout := silence
			if p.name == "volumeCompare" || p.name == "volumeBackup" || p.name == "volumeCheck" {
				timeout *= 3
			}
			timer.Reset(timeout)
			if env.InspectionProgress != nil {
				env.InspectionProgress(p.name, p.done, p.total)
			}
		case out := <-final:
			if ctx.Err() != nil {
				return zero, ctx.Err()
			}
			return out.report, out.err
		}
	}
}
