// dustkeeper-pet is the forage side of Dustkeeper: it finds junk by itself
// ("找食物"), eats it into a stomach where it stays recoverable for a while
// ("吃"), and deletes it for good only afterwards ("消化").
//
//	dustkeeper-pet scan            找食物，生成菜单
//	dustkeeper-pet menu            看菜单
//	dustkeeper-pet disk            只读盘点磁盘
//	dustkeeper-pet assist --json   本机只读查找与归类
//	dustkeeper-pet assist-mcp      仅提供查找工具的标准输入输出服务
//	dustkeeper-pet release --ids X --confirm  立即删除选中的闲置缓存
//	dustkeeper-pet eat --snacks    仅在本机明确开启后暂存可再生缓存，到期自动删除
//	dustkeeper-pet eat --ids a,b   吃掉菜单里选中的几项
//	dustkeeper-pet feed 路径…       亲手喂她（拖到桌宠身上）
//	dustkeeper-pet stomach         看胃里有什么
//	dustkeeper-pet spit --id X     把胃里的一项吐出来（放回原处）
//	dustkeeper-pet digest          仅删除本次授权下自动暂存且已到期的缓存
//	dustkeeper-pet digest --ids X --confirm  永久删除明确指定的暂存
//	dustkeeper-pet status          饱腹度、菜单、胃、磁盘
//	dustkeeper-pet tick            定时扫描，按本机授权自动暂存和清理到期零食
//
// The assist commands do not accept the general CLI's path or action flags.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"slices"
	"sort"
	"strings"
	"syscall"
	"time"

	"dustkeeper/internal/forage"
	"dustkeeper/internal/strictjson"
)

var version = "1.0.0-preview.1"

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }

// FlagSet keeps only the final value. An earlier, conflicting confirmation
// must never disappear when the caller repeats a flag with another spelling.
func singleFlags(fs *flag.FlagSet, args []string) (map[string]bool, bool) {
	seen := make(map[string]bool)
	for _, arg := range args {
		if !strings.HasPrefix(arg, "-") {
			continue
		}
		name, _, _ := strings.Cut(strings.TrimLeft(arg, "-"), "=")
		if name == "" || seen[name] {
			return nil, false
		}
		seen[name] = true
	}
	return seen, fs.NArg() == 0 && fs.NFlag() == len(seen)
}

func run(args []string, out, errw io.Writer) int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		fmt.Fprintln(out, usage)
		return 0
	}
	if args[0] == "version" || args[0] == "--version" {
		fmt.Fprintln(out, version)
		return 0
	}
	cmd, rest := args[0], args[1:]
	// Keep both read-only interfaces completely outside the mutation dispatcher.
	switch cmd {
	case "goal-guard":
		return desktopGuard(rest, out, errw)
	case "assist":
		return runAssist(rest, out)
	case "assist-mcp":
		if len(rest) != 0 {
			fmt.Fprintln(errw, "assist-mcp 不接受命令行参数")
			return 2
		}
		return serveAssist(os.Stdin, out)
	}
	if _, known := goalTools[cmd]; known {
		return runGoal(cmd, rest, out, errw)
	}
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(errw)
	asJSON := fs.Bool("json", false, "JSON 输出")
	var progress, snapshot bool
	if cmd == "feed" {
		fs.BoolVar(&snapshot, "snapshot", false, "从标准输入复核本轮拖入清单")
	}
	var workspace string
	var compareModels bool
	var recheckWeb []string
	if cmd == "care-plan" {
		fs.Func("recheck-web", "复核已选网页缓存，只按原范围重新列出，不沿用确认", func(value string) error {
			ids := splitIDs(value)
			if recheckWeb != nil || len(ids) == 0 || len(ids) > 96 || strings.Join(ids, ",") != value {
				return fmt.Errorf("只接受一份原缓存清单")
			}
			recheckWeb = ids
			return nil
		})
	}
	if cmd == "overview" {
		fs.StringVar(&workspace, "workspace", "", "本次只读检查的工作目录")
		fs.BoolVar(&compareModels, "compare-models", false, "本机核对同大小模型的完整内容")
	}
	if cmd == "care-plan" || cmd == "review-space" || cmd == "overview" {
		fs.BoolVar(&progress, "progress", false, "通过标准错误输出只读检查阶段与数量")
	}
	home := fs.String("home", "", "用户目录（默认当前用户）")
	defaultBudget := 20 * time.Second
	if cmd == "overview" || cmd == "review-space" || cmd == "archive-observe" || cmd == "web-observe" || cmd == "update-observe" || cmd == "update-preview" || cmd == "care-plan" || cmd == "care-apply" {
		defaultBudget = 65 * time.Second
	}
	budget := fs.Duration("budget", defaultBudget, "每个位置最多数多久")
	target := fs.Int64("target-bytes", 0, "达到这个可用空间后停止（字节）")
	ids := new(string)
	idsProvided := false
	fs.Func("ids", "逗号分隔的编号", func(v string) error {
		if idsProvided {
			return fmt.Errorf("请将编号放在同一个 --ids 参数内")
		}
		idsProvided = true
		*ids = v
		return nil
	})
	var duplicateArgs []string
	fs.Func("duplicates", "按菜单编号指定保留件和所选副本的 JSON", func(value string) error {
		duplicateArgs = append(duplicateArgs, value)
		return nil
	})
	id := fs.String("id", "", "编号")
	batch := fs.String("batch", "", "整顿的编号")
	rename := fs.Bool("rename", false, "同名时另存")
	always := fs.Bool("always", false, "永远保留")
	path := fs.String("path", "", "已保留的完整路径")
	snacks := fs.Bool("snacks", false, "仅在已开启自动暂存和到期清理时暂存零食")
	confirm := fs.Bool("confirm", false, "确认执行指定操作")
	data := fs.String("data", "", "鲸鱼娘自己的数据目录（默认 ~/.dustkeeper-pet）")
	if err := fs.Parse(rest); err != nil {
		return 2
	}
	if cmd == "feed" || cmd == "feed-preview" {
		desktop := os.Getenv("DUSTKEEPER_INTERFACE") == "desktop"
		// Flag parsing stops at the first positional argument. Never reinterpret
		// a misplaced or false snapshot marker as a legacy list of paths.
		if cmd == "feed-preview" || desktop || slices.ContainsFunc(rest, func(arg string) bool {
			key, _, _ := strings.Cut(arg, "=")
			return key == "-snapshot" || key == "--snapshot"
		}) {
			_, valid := singleFlags(fs, rest)
			if cmd == "feed-preview" {
				valid = valid && fs.NFlag() == 1
			} else {
				valid = valid && snapshot && *confirm && fs.NFlag() == 3
			}
			if !desktop || !valid || !*asJSON {
				return fail(out, errw, *asJSON, fmt.Errorf("只接受本次确认的本机拖入清单"))
			}
		}
	}
	only := func(allowed ...string) bool {
		valid := fs.NArg() == 0
		fs.Visit(func(f *flag.Flag) { valid = valid && slices.Contains(allowed, f.Name) })
		return valid
	}
	switch cmd {
	case "tick", "digest", "care-apply", "release", "stage-disk", "stage-frames":
		seen, valid := singleFlags(fs, rest)
		if cmd == "tick" {
			valid = valid && only("json", "home", "data", "budget") && *budget > 0 && *budget <= 2*time.Minute
		}
		if !valid || seen["home"] && *home == "" || seen["data"] && *data == "" {
			return fail(out, errw, *asJSON, fmt.Errorf("参数不明确或超出范围，未执行任何操作。请勿重复指定参数。"))
		}
	}
	switch cmd {
	case "protect-web":
		if !only("json", "id") || *id == "" {
			return fail(out, errw, *asJSON, fmt.Errorf("保护应用只接受当次方案编号"))
		}
	case "archive-observe", "archive-stop", "web-observe", "web-stop", "update-observe", "update-stop", "update-preview":
		if !only("json", "budget") || *budget <= 0 || *budget > 2*time.Minute {
			return fail(out, errw, *asJSON, fmt.Errorf("缓存观察只接受 --json 和不超过两分钟的 --budget"))
		}
	case "care-plan", "care-apply", "overview":
		extra := map[string][]string{
			"overview":   {"workspace", "compare-models", "progress"},
			"care-plan":  {"progress", "recheck-web"},
			"care-apply": {"ids", "target-bytes", "confirm"},
		}
		valid := only(append([]string{"json", "budget", "home", "data"}, extra[cmd]...)...)
		if cmd == "overview" && (!valid || *budget <= 0 || *budget > 2*time.Minute) {
			return fail(out, errw, *asJSON, fmt.Errorf("智能扫描只读，不能指定路径或执行清理，请设置两分钟内的检查时间"))
		}
		if !valid || cmd == "care-apply" && (!*confirm || *ids == "" || *ids != strings.Join(splitIDs(*ids), ",") || *target < 0) {
			return fail(out, errw, *asJSON, fmt.Errorf("空间管家只接受本轮方案编号，执行需 care-apply --ids 编号 --confirm 明确确认"))
		}
	default:
		if *target != 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("--target-bytes 只适用于 care-apply"))
		}
	}
	if *snacks && cmd != "eat" {
		return fail(out, errw, *asJSON, fmt.Errorf("--snacks 只适用于 eat"))
	}
	env, err := forage.NewEnvWithData(*home, *data)
	if err != nil {
		return fail(out, errw, *asJSON, err)
	}
	if progress {
		env.InspectionProgress = func(stage string, done, total int) {
			fmt.Fprintf(errw, "@inspect %s %d %d\n", stage, done, total)
		}
	}
	list := splitIDs(*ids)
	var choices map[string]forage.DuplicateChoice
	if len(duplicateArgs) > 0 {
		if cmd != "eat" || len(duplicateArgs) != 1 || len(list) == 0 || *snacks ||
			len(fs.Args()) != 0 || *path != "" || *id != "" || *batch != "" {
			return fail(out, errw, *asJSON, fmt.Errorf("请使用 eat --ids 编号,编号 --duplicates JSON 指定重复文件"))
		}
		if err := strictjson.Unmarshal([]byte(duplicateArgs[0]), &choices, strictjson.Defaults()); err != nil || len(choices) == 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("重复文件选择格式错误，需按编号提供 keep_path 和 paths"))
		}
	}
	emit := func(err error, v any, human func()) int {
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		if *asJSON {
			enc := json.NewEncoder(out)
			enc.SetEscapeHTML(false)
			enc.SetIndent("", "  ")
			_ = enc.Encode(v)
		} else {
			human()
		}
		return 0
	}
	switch cmd {
	case "stage-disk":
		valid := *confirm && only("home", "data", "json", "ids", "confirm") && *ids != "" && *ids == strings.Join(list, ",")
		if !valid {
			return fail(out, errw, *asJSON, fmt.Errorf("请用 stage-disk --ids 本次盘点的暂存编号 --confirm，不能传入路径"))
		}
		r, err := forage.StageDisk(env, list)
		return emit(err, r, func() { printEat(out, r) })
	case "overview", "disk":
		inspect := forage.Disk
		if cmd == "overview" {
			inspect = func(e *forage.Env, d time.Duration) (*forage.DiskReport, error) {
				return forage.CreatorOverview(e, d, workspace, compareModels)
			}
		}
		report, err := inspect(env, *budget)
		return emit(err, report, func() { printDisk(out, report) })
	case "stage-frames":
		if !*confirm || *id == "" || *path == "" || len(fs.Args()) != 0 || *ids != "" || *batch != "" || *always || *rename {
			return fail(out, errw, *asJSON, fmt.Errorf("请在磁盘急救中核对单组渲染帧和参考视频后再暂存"))
		}
		r, err := forage.StageFrames(env, *path, *id)
		return emit(err, r, func() { printEat(out, r) })
	case "relieve":
		if len(fs.Args()) != 0 || *path != "" || *ids != "" || *id != "" || *batch != "" || *confirm || *always || *rename {
			return fail(out, errw, *asJSON, fmt.Errorf("自动清理不接受指定路径或编号"))
		}
		r, err := forage.Relieve(env, *budget)
		return emit(err, r, func() {
			if !r.Ran {
				fmt.Fprintln(out, "未达到自动清理条件。")
				return
			}
			fmt.Fprintf(out, "自动清理 %d 项可再生缓存，共 %s。\n", r.DeletedCount, forage.HumanBytes(r.DeletedBytes))
			for _, s := range r.Skipped {
				fmt.Fprintln(out, "已跳过", s.Why)
			}
		})
	case "release":
		if !*confirm || len(list) == 0 || len(fs.Args()) != 0 || *path != "" || *id != "" || *batch != "" {
			return fail(out, errw, *asJSON, fmt.Errorf("请使用 release --ids 编号,编号 --confirm 确认立即删除选定的闲置缓存"))
		}
		r, err := forage.Release(env, list)
		return emit(err, r, func() {
			fmt.Fprintf(out, "已删除 %d 项缓存，文件共 %s。\n", r.DeletedCount, forage.HumanBytes(r.DeletedBytes))
			for _, item := range r.Skipped {
				fmt.Fprintf(out, "已跳过 %s：%s\n", item.ID, item.Why)
			}
		})
	case "preview":
		m, err := forage.Preview(env, *budget)
		return emit(err, m, func() { printMenu(out, m) })
	case "scan":
		m, err := forage.Scan(env, *budget)
		return emit(err, m, func() { printMenu(out, m) })
	case "menu":
		m, err := forage.LoadMenu(env)
		return emit(err, m, func() { printMenu(out, m) })
	case "eat":
		if !*snacks && len(list) == 0 || len(fs.Args()) != 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("要说吃什么：--snacks 或 --ids 编号,编号"))
		}
		r, err := forage.EatWithDuplicates(env, list, *snacks, choices)
		return emit(err, r, func() { printEat(out, r) })
	case "feed", "feed-preview":
		if snapshot || cmd == "feed-preview" {
			raw, err := pickerInput(context.Background(), forage.FeedScopeLimit, 5*time.Second)
			if err != nil {
				return fail(out, errw, true, err)
			}
			if cmd == "feed-preview" {
				items, err := forage.PreviewFeed(env, raw)
				return emit(err, items, nil)
			}
			r, err := forage.FeedSnapshot(env, raw)
			return emit(err, r, func() { printEat(out, r) })
		}
		paths := fs.Args()
		if len(paths) == 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("要喂什么：feed 路径 路径…"))
		}
		r, err := forage.Feed(env, paths)
		return emit(err, r, func() { printEat(out, r) })
	case "update-observe", "update-stop", "update-preview":
		var result *forage.UpdateObservation
		var err error
		if cmd == "update-preview" {
			result, err = forage.PreviewUpdates(env, *budget)
		} else {
			result, err = forage.ObserveUpdates(env, *budget, cmd == "update-stop")
		}
		return emit(err, result, func() {
			if cmd == "update-stop" {
				fmt.Fprintln(out, "旧更新观察已停止，所有文件保留。")
				return
			}
			if cmd == "update-preview" {
				fmt.Fprintf(out, "可观察 %d 组旧更新。本次未开始观察。\n", len(result.Groups))
				return
			}
			fmt.Fprintf(out, "仅观察 %d 组旧更新，至 %s 自动停止，不会删除。\n", len(result.Groups), result.Until.Format("2006-01-02 15:04"))
		})
	case "web-observe", "web-stop":
		result, err := forage.ObserveWeb(env, *budget, cmd == "web-stop")
		return emit(err, result, func() {
			if cmd == "web-stop" || result == nil || result.Until.IsZero() {
				fmt.Fprintln(out, "应用缓存观察已停止。")
				return
			}
			fmt.Fprintf(out, "仅观察 %d 个应用缓存文件，共 %s，至 %s 自动停止。不删除文件。\n", result.Watching, forage.HumanBytes(result.ObservedBytes), result.Until.Format("2006-01-02 15:04"))
		})
	case "archive-observe", "archive-stop":
		r, err := forage.ObserveArchives(env, *budget, cmd == "archive-stop")
		return emit(err, r, func() { fmt.Fprintf(out, "旧缓存观察 %d 组，未删除文件。\n", r.Watching) })
	case "care-plan":
		plan, err := forage.PlanCareRecheck(env, *budget, recheckWeb)
		return emit(err, plan, func() {
			fmt.Fprintf(out, "可用 %s，%d 个缓存可供确认。仅检查，未删除文件。\n", forage.HumanBytes(plan.Free), len(plan.Choices))
			for _, x := range plan.Choices {
				fmt.Fprintln(out, x.ID, x.Title, forage.HumanBytes(x.Bytes), x.Path, x.Reason)
			}
			for _, x := range plan.Deferred {
				fmt.Fprintln(out, "保留", x.Title, forage.HumanBytes(x.Bytes), x.Reason)
			}
			if plan.Report.Limited {
				fmt.Fprintln(out, "部分结果，未完成核对的项目已保留。")
			}
		})
	case "care-apply":
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		result, err := forage.ApplyCareContext(ctx, env, list, *target, *budget)
		return emit(err, result, func() {
			fmt.Fprintf(out, "完整处理 %d 组，部分处理 %d 组，合计 %s。未开始 %d 组。%s\n", result.Count, len(result.Partial), forage.HumanBytes(result.Deleted), result.Stopped, result.Reason)
			for _, part := range result.Partial {
				fmt.Fprintf(out, "已处理 %d 个文件，剩余 %d 个。%s\n", part.Files, part.Remaining, part.Why)
			}
			if result.Staged > 0 {
				fmt.Fprintf(out, "%d 组留在胃里，可恢复。\n", result.Staged)
			}
			if result.After != nil {
				fmt.Fprintln(out, "处理前可用", forage.HumanBytes(result.Before), "处理后可用", forage.HumanBytes(*result.After))
			}
			for _, x := range result.Skipped {
				fmt.Fprintln(out, "跳过", x.ID, x.Why)
			}
		})
	case "review-space":
		if *id != "" || *ids != "" || *path != "" || *batch != "" || *confirm || *always || *rename || len(fs.Args()) != 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("只读复核不接受指定文件或操作参数"))
		}
		report, err := forage.ReviewSpace(env, *budget)
		return emit(err, report, func() {
			fmt.Fprintf(out, "胃里建议核对 %.2f GB，临时目录建议核对 %.1f MB。仅供复核，未删除文件。\n", float64(report.PriorityBytes)/1e9, float64(report.TemporaryBytes)/1e6)
			for _, x := range report.Stored {
				fmt.Fprintln(out, x.Title, x.Reason, x.Reference)
				for _, part := range x.Details {
					fmt.Fprintln(out, "  其中", part.Path, forage.HumanBytes(part.Bytes), part.Reason)
				}
			}
			for _, folder := range report.Workspaces {
				label := ""
				if !folder.Exact {
					label = "至少 "
				}
				fmt.Fprintln(out, folder.Path, label+forage.HumanBytes(folder.Bytes), folder.Reason)
			}
			for _, x := range report.Temporary {
				fmt.Fprintln(out, x.Path, x.Reason, x.Reference)
			}
			for _, note := range report.Notes {
				fmt.Fprintln(out, note)
			}
		})
	case "review-stored":
		if *id == "" || *ids != "" || *batch != "" || *confirm || *always || *rename || len(fs.Args()) != 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("请用 review-stored --id 编号 [--path 保留件] 核对一项暂存"))
		}
		r, err := forage.ReviewStored(env, *id, *path, *budget)
		return emit(err, r, func() { fmt.Fprintln(out, r.Message) })
	case "audit":
		issues, err := forage.Audit(env)
		return emit(err, map[string]any{"issues": issues}, func() {
			fmt.Fprintf(out, "已核账，%d 项需要查看。\n", len(issues))
			for _, issue := range issues {
				fmt.Fprintf(out, "%s  %s\n", issue.Path, issue.Why)
			}
		})
	case "stomach":
		es, err := forage.InStomach(env)
		if es == nil {
			es = []forage.Entry{}
		}
		return emit(err, es, func() { printStomach(out, es) })
	case "spit":
		r, err := forage.Restore(env, *id, *batch, *rename)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		payload := map[string]any{"skipped": r.Skipped, "restored_paths": r.RestoredPaths}
		if *id != "" {
			payload["entry"] = r.Entries[0]
		} else {
			payload["entries"] = r.Entries
		}
		return emit(nil, payload, func() {
			for _, p := range r.RestoredPaths {
				fmt.Fprintln(out, "已恢复", p)
			}
			for _, s := range r.Skipped {
				fmt.Fprintf(out, "没放回 %s：%s\n", s.Path, s.Why)
			}
		})
	case "ignore":
		ignored, err := forage.Ignore(env, list, *always)
		return emit(err, map[string]any{"ignored": ignored}, func() { fmt.Fprintf(out, "已保留 %d 项。\n", len(ignored)) })
	case "protect-web":
		app, err := forage.ProtectWebApp(env, *id)
		return emit(err, map[string]string{"path": app}, func() { fmt.Fprintln(out, "已保护应用缓存") })
	case "project-guards":
		guards, err := forage.ProjectGuards(env)
		return emit(err, map[string]any{"paths": guards}, func() { fmt.Fprintln(out, "只读检查项目保护范围") })
	case "protected":
		paths, err := forage.Protected(env)
		return emit(err, map[string]any{"paths": paths}, func() {
			for _, p := range paths {
				fmt.Fprintln(out, p)
			}
		})
	case "protect-path":
		return emit(forage.ProtectPath(env, *path), map[string]bool{"ok": true}, func() { fmt.Fprintln(out, "已保护所选位置") })
	case "unprotect":
		return emit(forage.Unprotect(env, *path), map[string]bool{"ok": true}, func() { fmt.Fprintln(out, "已取消保留", *path) })
	case "space":
		menu, err := forage.LoadMenu(env)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		if menu.Space == nil {
			return fail(out, errw, *asJSON, fmt.Errorf("还没有空间记录，先运行 scan"))
		}
		return emit(nil, menu.Space, func() {
			fmt.Fprintf(out, "已盘点 %s。\n", forage.HumanBytes(menu.Space.TotalBytes))
			for _, item := range menu.Space.Items {
				delta := ""
				if item.DeltaBytes > 0 {
					delta = "  +" + forage.HumanBytes(item.DeltaBytes)
				}
				if item.DeltaBytes < 0 {
					delta = "  -" + forage.HumanBytes(-item.DeltaBytes)
				}
				approx := ""
				if !item.Exact {
					approx = "≥"
				}
				fmt.Fprintf(out, "%s  %s%s%s  %s\n", item.Name, approx, forage.HumanBytes(item.Bytes), delta, item.Path)
			}
		})
	case "digest":
		// A scheduled pass must carry neither a selection nor a confirmation.
		// Never reinterpret an empty or malformed selection as a scheduled pass.
		valid := only("json", "home", "data")
		if idsProvided {
			valid = only("json", "home", "data", "ids", "confirm") && *confirm && len(list) > 0 && *ids == strings.Join(list, ",")
			seen := map[string]bool{}
			for _, key := range list {
				if seen[key] || key == "." || key == ".." || strings.ContainsAny(key, "/\n\r\t") {
					valid = false
				}
				seen[key] = true
			}
		}
		if !valid {
			return fail(out, errw, *asJSON, fmt.Errorf("永久删除暂存需 digest --ids 编号,编号 --confirm；到期检查请省略这两项"))
		}
		r, err := forage.Digest(env, list)
		return emit(err, r, func() {
			fmt.Fprintf(out, "已删除 %d 项，文件共 %s。\n", len(r.Digested), forage.HumanBytes(r.Bytes))
			for _, s := range r.Errors {
				fmt.Fprintf(out, "  %s 没消化掉：%s\n", s.Path, s.Why)
			}
		})
	case "status":
		s := forage.GetStatus(env)
		return emit(nil, s, func() { printStatus(out, s) })
	case "tick":
		r := tick(env, *budget)
		return emit(nil, r, func() {
			for _, l := range r.Log {
				fmt.Fprintln(out, l)
			}
			printStatus(out, r.Status)
		})
	default:
		fmt.Fprintln(errw, usage)
		return 2
	}
}

type tickResult struct {
	Sorting  *forage.SortResult    `json:"sorting,omitempty"`
	Profiles *forage.WebResult     `json:"profile_scripts_watch,omitempty"`
	Web      *forage.WebResult     `json:"web_watch,omitempty"`
	Archives *forage.ArchiveResult `json:"archives,omitempty"`
	Digested *forage.DigestResult  `json:"digested,omitempty"`
	Scanned  bool                  `json:"scanned"`
	Found    int                   `json:"found"`
	Renewal  *forage.RenewalResult `json:"renewal,omitempty"`
	Ate      *forage.EatResult     `json:"ate,omitempty"`
	Status   forage.Status         `json:"status"`
	Log      []string              `json:"log"`
	Errors   []string              `json:"errors"`
}

// tick is what the desktop pet calls every so often.
func tick(env *forage.Env, budget time.Duration) tickResult {
	r := tickResult{Log: []string{}, Errors: []string{}}
	// A scan can outlast a toggle. Never start a new automatic move in
	// this tick using a grant that arrived while the job was running.
	initial := env.Config
	if d, err := forage.Digest(env, nil); err != nil {
		r.Errors = append(r.Errors, "消化: "+err.Error())
	} else if len(d.Digested) > 0 || len(d.Errors) > 0 {
		for _, skip := range d.Errors {
			r.Errors = append(r.Errors, "消化: "+skip.Why)
		}
		r.Digested = d
		r.Log = append(r.Log, fmt.Sprintf("已删除 %d 项，文件共 %s", len(d.Digested), forage.HumanBytes(d.Bytes)))
	}
	s := forage.GetStatus(env)
	stale := !s.Menu.Exists || !s.Menu.Fresh || (s.Menu.ScannedAt != nil && env.Now().Sub(*s.Menu.ScannedAt) > 12*time.Hour)
	hungry := s.Mood == "hungry" || s.Mood == "starving"
	if stale || (hungry && s.Menu.ScannedAt != nil && env.Now().Sub(*s.Menu.ScannedAt) > 3*time.Hour) {
		m, err := forage.Scan(env, budget)
		if err != nil {
			r.Errors = append(r.Errors, "找食物: "+err.Error())
		} else {
			r.Scanned = true
			r.Found = len(m.Candidates)
			r.Log = append(r.Log, fmt.Sprintf("找到 %d 样吃的", len(m.Candidates)))
		}
	}
	if initial.AutoSnacks && s.AutoSnacks && initial.AutoSnacksConsent == env.Config.AutoSnacksConsent && len(r.Errors) == 0 {
		if s2 := forage.GetStatus(env); s2.AutoSnacks && s2.Menu.Fresh && s2.Menu.Totals[forage.TierSnack].Count > 0 {
			if a, err := forage.Eat(env, nil, true); err != nil {
				r.Errors = append(r.Errors, "吃零食: "+err.Error())
			} else if len(a.Eaten) > 0 {
				r.Ate = a
				r.Log = append(r.Log, fmt.Sprintf("吃了 %d 样零食，%s", len(a.Eaten), forage.HumanBytes(a.Bytes)))
			}
		}
	}
	if initial.AutoRenewable && initial.AutoRenewableConsent == env.Config.AutoRenewableConsent && len(r.Errors) == 0 {
		res, err := forage.MaintainRenewable(env, budget)
		if err != nil {
			r.Errors = append(r.Errors, "闲置缓存检查未完成，暂时保留")
		} else if res != nil {
			r.Renewal = res
			r.Log = append(r.Log, fmt.Sprintf("闲置缓存已处理 %d 项，观察中 %d 项", res.Count, res.Watching))
		}
	}
	if (s.AutoArchives || s.Archives != nil) && initial.AutoArchives == env.Config.AutoArchives && initial.AutoArchivesConsent == env.Config.AutoArchivesConsent && len(r.Errors) == 0 {
		result, err := forage.MaintainArchives(env, budget)
		if result != nil {
			r.Archives = result
		}
		if err != nil {
			r.Errors = append(r.Errors, "旧缓存复核未完成，已停止后续操作")
		}
	}
	if err := forage.MaintainUpdateObservation(env, budget); err != nil {
		r.Errors = append(r.Errors, "旧更新暂未完成复核，保留全部文件")
	}
	if !initial.AutoWeb && !env.Config.AutoWeb && !initial.AutoProfiles && !env.Config.AutoProfiles {
		if _, err := forage.MaintainWebObservation(env, budget); err != nil {
			r.Errors = append(r.Errors, "未能复核仅观察的应用缓存，文件继续保留")
		}
	}
	if initial.AutoWeb && initial.AutoWebConsent == env.Config.AutoWebConsent && len(r.Errors) == 0 {
		result, err := forage.MaintainWeb(env, budget)
		r.Web = result
		if err != nil {
			r.Errors = append(r.Errors, "应用缓存复核未完成，已停止后续清理")
		}
	}
	if initial.AutoProfiles && initial.AutoProfilesConsent == env.Config.AutoProfilesConsent && len(r.Errors) == 0 {
		result, err := forage.MaintainProfileScripts(env, budget)
		r.Profiles = result
		if err != nil {
			r.Errors = append(r.Errors, "应用脚本缓存未能完整核实，已停下后续清理")
		}
	}
	if initial.AutoSort && initial.AutoSortConsent == env.Config.AutoSortConsent && len(r.Errors) == 0 {
		result, err := forage.MaintainSorting(env, budget)
		if err != nil {
			r.Errors = append(r.Errors, "闲置文件托管中断，请核对胃里的记录")
		} else if result != nil {
			r.Sorting = result
			r.Log = append(r.Log, fmt.Sprintf("闲置托管：观察 %d 项，暂存 %d 项，已清理 %d 项", result.Watching, result.Staged, result.Cleared))
		}
	}
	r.Status = forage.GetStatus(env)
	return r
}

func splitIDs(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func fail(out, errw io.Writer, asJSON bool, err error) int {
	if asJSON {
		b, _ := json.Marshal(map[string]string{"error": err.Error()})
		fmt.Fprintln(out, string(b))
	} else {
		fmt.Fprintln(errw, "出错了:", err)
	}
	return 1
}

var tierName = map[forage.Tier]string{
	forage.TierSnack: "零食（可再生缓存，自动暂存需开启）",
	forage.TierMeal:  "正餐（很可能没用，确认后吃）",
	forage.TierMaybe: "看不准（默认不吃，你决定）",
}

func printDisk(out io.Writer, report *forage.DiskReport) {
	fmt.Fprintf(out, "磁盘可用 %s / 共 %s\n", forage.HumanBytes(report.FreeBytes), forage.HumanBytes(report.TotalBytes))
	for _, item := range report.Items {
		label := "仅查看"
		if item.Actionable {
			label = item.ID
		}
		size := forage.HumanBytes(item.Bytes)
		if !item.Exact {
			size = "≥ " + size
		}
		fmt.Fprintf(out, "[%s] %s  %s\n  %s\n  %s\n", label, size, item.Title, item.Path, item.Reason)
		if item.StageID != "" {
			fmt.Fprintf(out, "  可暂存编号 %s\n", item.StageID)
		}
		if f := item.Frames; f != nil {
			fmt.Fprintf(out, "  %s · %d 帧 · %d 个参考视频\n", f.Source, f.Count, len(f.Videos))
		}
	}
	if len(report.RecentWork) > 0 {
		fmt.Fprintln(out, "近 24 小时有变动的工作文件（按当前占用排序，含共享空间）")
		for _, work := range report.RecentWork {
			fmt.Fprintf(out, "  %s · %d 个文件  %s\n    最大文件 %s  %s\n", forage.HumanBytes(work.Bytes), work.Files, work.Path, forage.HumanBytes(work.LargestBytes), work.LargestPath)
		}
	}
	for _, note := range report.Notes {
		fmt.Fprintln(out, note)
	}
}

func printMenu(out io.Writer, m *forage.Menu) {
	fmt.Fprintf(out, "菜单（%s 找的，用了 %.0f 秒）\n", m.ScannedAt.Local().Format("01-02 15:04"), float64(m.DurationMs)/1000)
	byTier := map[forage.Tier][]forage.Candidate{}
	for _, c := range m.Candidates {
		byTier[c.Tier] = append(byTier[c.Tier], c)
	}
	for _, t := range []forage.Tier{forage.TierSnack, forage.TierMeal, forage.TierMaybe} {
		cs := byTier[t]
		if len(cs) == 0 {
			continue
		}
		var sum int64
		for _, c := range cs {
			sum += c.Bytes
		}
		fmt.Fprintf(out, "\n■ %s：%d 样，共 %s\n", tierName[t], len(cs), forage.HumanBytes(sum))
		sort.SliceStable(cs, func(i, j int) bool { return cs[i].Bytes > cs[j].Bytes })
		for _, c := range cs {
			approx := ""
			if !c.Exact {
				approx = "≥"
			}
			fmt.Fprintf(out, "  [%s] %s%-9s %s\n      %s\n", c.ID, approx, forage.HumanBytes(c.Bytes), c.Title, c.Reason)
			for i, p := range c.Paths {
				if i == 3 {
					fmt.Fprintf(out, "      …还有 %d 个\n", len(c.Paths)-3)
					break
				}
				fmt.Fprintf(out, "      · %s\n", p)
			}
		}
	}
	if len(m.Candidates) == 0 {
		fmt.Fprintln(out, "\n没找到吃的。电脑挺干净的。")
	}
	if len(m.Notes) > 0 {
		fmt.Fprintln(out, "\n备注：")
		for _, n := range m.Notes {
			fmt.Fprintln(out, "  ·", n)
		}
	}
}

func printEat(out io.Writer, r *forage.EatResult) {
	fmt.Fprintf(out, "吃了 %d 样，共 %s。饱腹度 %d。\n", len(r.Eaten), forage.HumanBytes(r.Bytes), r.Fullness)
	for _, e := range r.Eaten {
		when := e.DigestAt.Local().Format("01-02 15:04") + " 消化"
		if e.DigestPaused {
			when = "等待确认"
		}
		fmt.Fprintf(out, "  [%s] %s（%s，%s）\n", e.ID, e.Title, forage.HumanBytes(e.Bytes), when)
	}
	for _, s := range r.Skipped {
		fmt.Fprintf(out, "  没吃 %s %s：%s\n", s.Title, s.Path, s.Why)
	}
}

func printStomach(out io.Writer, es []forage.Entry) {
	if len(es) == 0 {
		fmt.Fprintln(out, "胃里是空的。")
		return
	}
	var sum int64
	for _, e := range es {
		sum += e.Bytes
	}
	fmt.Fprintf(out, "胃里有 %d 样，共 %s（消化前都能吐出来）：\n", len(es), forage.HumanBytes(sum))
	for _, e := range es {
		when := e.DigestAt.Local().Format("01-02 15:04") + " 消化"
		if e.DigestPaused {
			when = "暂停自动消化"
		}
		fmt.Fprintf(out, "  [%s] %s  %s，%s  %s\n", e.ID, e.Title, forage.HumanBytes(e.Bytes), when, e.BatchID)
	}
}

func printStatus(out io.Writer, s forage.Status) {
	fmt.Fprintf(out, "鲸鱼娘：%s（饱腹度 %d/100）\n", s.MoodText, s.Fullness)
	if s.LastMealAt != nil {
		fmt.Fprintf(out, "上一顿：%s\n", s.LastMealAt.Local().Format("01-02 15:04"))
	}
	t := s.Menu.Totals
	fmt.Fprintf(out, "菜单：零食 %d 样 %s · 正餐 %d 样 %s · 看不准 %d 样 %s\n",
		t[forage.TierSnack].Count, forage.HumanBytes(t[forage.TierSnack].Bytes),
		t[forage.TierMeal].Count, forage.HumanBytes(t[forage.TierMeal].Bytes),
		t[forage.TierMaybe].Count, forage.HumanBytes(t[forage.TierMaybe].Bytes))
	fmt.Fprintf(out, "胃里：%d 样 %s\n", s.Stomach.Count, forage.HumanBytes(s.Stomach.Bytes))
	if s.Disk.Total > 0 {
		fmt.Fprintf(out, "磁盘：剩 %s / 共 %s\n", forage.HumanBytes(s.Disk.Free), forage.HumanBytes(s.Disk.Total))
	}
}

const usage = `dustkeeper-pet —— 会自己找垃圾吃的鲸鱼娘

  preview              只读预览，不写入菜单或账本
  scan                 找食物，生成菜单
  menu                 看上次的菜单
  disk                 只读盘点磁盘，查看渲染工程、闲置缓存与大文件
  coach-plan --json     只读复核指定缓存，跳过工程、暂存和文档检索
  coach-twins --json    只读核对保留件和胃里同目录的重复下载
  coach-clear-twins     仅按本轮复核编号和单独的永久删除确认处理所选暂存副本
  coach-review --json   本机只读核对工作文件内容、批量图片及构建安装包，不提供执行编号
  coach-sources --json  只读查看主要空间来源，不提供执行编号
  overview             只读合并磁盘与已核验的网页缓存
  assist --json [--query 关键词] [--scope all|cache|large|cold|projects|frames|review|models|duplicates|creative|videos|renderCaches|savings|legacy] [--budget 时长]
                       仅返回只读分组，不接受通用路径或操作参数
  assist --json --scope savings
                       只估算可共享副本，限时 120 秒，不接受关键词，不返回文件路径或操作编号
  assist-mcp           标准输入输出，仅提供 assist 只读工具，不接受命令行参数
  stage-disk --ids X --confirm  仅暂存盘点中选中的完整文件或可再生缓存
  stage-frames --path 目录 --id 参考视频票据 --confirm  暂存一组已核对的帧，暂停自动消化
  relieve              须单独开启，空间不足时仅删除本轮核对的可再生缓存
  release --ids X --confirm  立即删除指定的闲置缓存，无法撤回
  eat --snacks         仅在本机明确开启后暂存可再生缓存，到期自动删除
  eat --ids a,b        仅暂存指定条目，永久删除需另行确认
  eat --ids a --duplicates '{"a":{"keep_path":"...","paths":["..."]}}'  只暂存所选副本
  feed 路径…           亲手喂她吃（暂存，永久删除需确认）
  stomach              看胃里有什么（还能吐出来的）
  update-preview       预览能独立核实的旧更新包
  update-observe       仅观察首批已被取代的更新 30 天，不删除文件
  update-stop          停止旧更新观察，保留文件
  web-observe          仅观察首轮符合条件的应用缓存 30 天，不授权删除
  web-stop             停止本轮应用缓存观察
  archive-observe      仅观察旧暂存缓存 30 天，不启用清理
  archive-stop         停止仅观察，清空观察进度
  goal-picture-plan --json       管道输入本机复查范围，核对相同的试渲图片和帧
  goal-picture-share --json --confirm-file-id-change 本批核对码 --target-bytes 可用空间
                      需本人另行确认，用同一管道范围共享相同图片，保留路径但改变副本文件编号
  goal-deep --json [--focus]            只读按独占空间核对项目，--focus 从管道读取本机范围清单
  goal-picks --history --json           只读核对项目历史版本、渲染和对比图
  goal-picks --json                     只读列出适合本人判断的文件，不产生执行凭据
  goal-audit --json                     只读核实工作缓存、更新包、回退包和可重建视频裸流
  goal-objects --json                   查看可恢复的编译副本
  goal-restore-object --json --id 恢复编号 --confirm-restore  从保留的共享库副本还原，拒绝覆盖
  goal-tracks --json                    列出本机视频恢复记录
  goal-restore-track --json --id 恢复编号 --confirm-restore   从保留的 MP4 恢复裸流，拒绝覆盖
  goal-clear --json --kind 类别 --ids 本轮编号 --accept 风险确认 --target-bytes 目标可用空间
  goal-volume --json [--compare-content]  只读盘点本机占用。可选核实大文件内容，结果不用于自动清理
  goal-workspace --json  只读核实工作区、生成记录及剪辑引用。旧渲染帧须另行决定
  goal-trim --json --ids 本轮编号 --target-bytes 可用空间 --confirm-frame-loss
                       永久清理所选渲染帧，重新剪辑可能要补渲
  goal-project-preview --json --ref 观察编号 --policy edit|final|retire  仅预览单个作品的暂存范围
  goal-project-store --json --ticket 复核编号 --accept 指定影响  按确认暂存到胃里，不释放空间
  goal-tasks --json [--video-metadata] [--compare-packages] [--compare-tracks]
                       只读核对作品、交付和续做，按需比较归档及视频流
  goal-usage --json    仅统计本机创作工作区的占用和近期变化，不产生操作编号
  goal-folder --json --folder 本机目录  只读比对自选工作目录，不提供操作编号
  legacy-review --json  仅核对历史运行包和旧版开发插件，不返回操作编号
  assist --json --scope legacy
                       仅报告上述两类的匿名汇总，不接受关键词
  goal-plan --json     目标模式，深查同一项目的工作副本，不修改文件
  goal-share --json --ids 本轮编号 --target-bytes 可用空间 --confirm-sharing
                       仅按确认的工作副本共享 APFS 数据，达到目标停止
  care-plan            只读检查并列出可再生缓存方案，有效期 15 分钟
  care-plan --recheck-web 编号,编号   仅以原缓存范围复核对应组，需重新核对新方案
  care-apply --ids X --confirm [--target-bytes N]  永久清理指定缓存，可设停止目标
  review-space         在本机只读复核暂存和临时工作目录
  review-stored --id 编号 [--path 保留件]   只读复核暂存指纹和副本内容
  audit                核对暂存文件和账本
  spit --id X          把胃里的一项放回原处，同名时加 --rename 另存
  spit --batch X       撤销整顿，同名时加 --rename 另存
  ignore --ids a,b     略过选中的几项，加 --always 永远保留
  protect-web --id 编号 保护本轮方案中该应用的全部网页及代码缓存
  protect-path --path 路径 保护主目录里的文件或文件夹
  protected            查看永远保留的路径
  unprotect --path 路径 取消永远保留
  space                查看上次盘点的空间和变化
  digest               仅删除本次授权下自动暂存且已到期的缓存
  digest --ids X --confirm  永久删除指定的暂存，无法撤回
  status               饱腹度、菜单、胃、磁盘
  tick                 桌宠定时调用

  默认关闭自动暂存和低空间清理。两项须分别在本机设置中确认开启。
  关闭自动暂存后，已暂存的零食将保留，重新开启不会追溯删除。

  通用参数：--json  --home 目录  --data 目录  --budget 20s`
