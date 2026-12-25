// dustkeeper-pet is the forage side of Dustkeeper: it finds junk by itself
// ("找食物"), eats it into a stomach where it stays recoverable for a while
// ("吃"), and deletes it for good only afterwards ("消化").
//
//	dustkeeper-pet scan            找食物，生成菜单
//	dustkeeper-pet menu            看菜单
//	dustkeeper-pet disk            只读盘点磁盘
//	dustkeeper-pet release --ids X --confirm  立即删除选中的闲置缓存
//	dustkeeper-pet eat --snacks    吃掉所有零食（可再生缓存）
//	dustkeeper-pet eat --ids a,b   吃掉菜单里选中的几项
//	dustkeeper-pet feed 路径…       亲手喂她（拖到桌宠身上）
//	dustkeeper-pet stomach         看胃里有什么
//	dustkeeper-pet spit --id X     把胃里的一项吐出来（放回原处）
//	dustkeeper-pet digest          消化到期的（真正删除）
//	dustkeeper-pet digest --ids X  现在就消化这几项
//	dustkeeper-pet treat --kind rice 喂她一份点心（白米饭、蛋包饭、小鱼干、草莓巴菲）
//	dustkeeper-pet status          饱腹度、菜单、胃、磁盘
//	dustkeeper-pet tick            桌宠定时调用：消化到期的、饿了就去找吃的、自动吃零食
//
// Every command takes --json for machine output and --home to point at
// another home folder (tests).
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
	"time"

	"dustkeeper/internal/forage"
)

var version = "0.9.0"

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }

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
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(errw)
	asJSON := fs.Bool("json", false, "JSON 输出")
	home := fs.String("home", "", "用户目录（默认当前用户）")
	budget := fs.Duration("budget", 20*time.Second, "每个位置最多数多久")
	ids := fs.String("ids", "", "逗号分隔的编号")
	id := fs.String("id", "", "编号")
	batch := fs.String("batch", "", "整顿的编号")
	rename := fs.Bool("rename", false, "同名时另存")
	always := fs.Bool("always", false, "永远保留")
	path := fs.String("path", "", "已保留的完整路径")
	snacks := fs.Bool("snacks", false, "吃掉所有零食")
	confirm := fs.Bool("confirm", false, "确认执行指定操作")
	data := fs.String("data", "", "鲸鱼娘自己的数据目录（默认 ~/.dustkeeper-pet）")
	kind := fs.String("kind", "rice", "投喂的东西：rice 白米饭、omurice 蛋包饭、fish 小鱼干、parfait 草莓巴菲")
	if err := fs.Parse(rest); err != nil {
		return 2
	}
	env, err := forage.NewEnvWithData(*home, *data)
	if err != nil {
		return fail(out, errw, *asJSON, err)
	}
	list := splitIDs(*ids)
	emit := func(v any, human func()) int {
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
	case "disk":
		report, err := forage.Disk(env, *budget)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(report, func() { printDisk(out, report) })
	case "stage-frames":
		if !*confirm || *id == "" || *path == "" || len(fs.Args()) != 0 || *snacks || *ids != "" || *batch != "" || *always || *rename {
			return fail(out, errw, *asJSON, fmt.Errorf("请在磁盘急救中核对单组渲染帧和参考视频后再暂存"))
		}
		r, err := forage.StageFrames(env, *path, *id)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() { printEat(out, r) })
	case "relieve":
		if len(fs.Args()) != 0 || *path != "" || *ids != "" || *id != "" || *batch != "" || *confirm || *snacks || *always || *rename {
			return fail(out, errw, *asJSON, fmt.Errorf("自动清理不接受指定路径或编号"))
		}
		r, err := forage.Relieve(env, *budget)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() {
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
		if !*confirm || len(list) == 0 || len(fs.Args()) != 0 || *snacks || *path != "" || *id != "" || *batch != "" {
			return fail(out, errw, *asJSON, fmt.Errorf("请使用 release --ids 编号,编号 --confirm 确认立即删除选定的闲置缓存"))
		}
		r, err := forage.Release(env, list)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() {
			fmt.Fprintf(out, "已删除 %d 项缓存，文件共 %s。\n", r.DeletedCount, forage.HumanBytes(r.DeletedBytes))
			for _, item := range r.Skipped {
				fmt.Fprintf(out, "已跳过 %s：%s\n", item.ID, item.Why)
			}
		})
	case "scan":
		m, err := forage.Scan(env, *budget)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(m, func() { printMenu(out, m) })
	case "menu":
		m, err := forage.LoadMenu(env)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(m, func() { printMenu(out, m) })
	case "eat":
		if !*snacks && len(list) == 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("要说吃什么：--snacks 或 --ids 编号,编号"))
		}
		r, err := forage.Eat(env, list, *snacks)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() { printEat(out, r) })
	case "feed":
		paths := fs.Args()
		if len(paths) == 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("要喂什么：feed 路径 路径…"))
		}
		r, err := forage.Feed(env, paths)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() { printEat(out, r) })
	case "audit":
		issues, err := forage.Audit(env)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(map[string]any{"issues": issues}, func() {
			fmt.Fprintf(out, "已核账，%d 项需要查看。\n", len(issues))
			for _, issue := range issues {
				fmt.Fprintf(out, "%s  %s\n", issue.Path, issue.Why)
			}
		})
	case "stomach":
		es, err := forage.InStomach(env)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		if es == nil {
			es = []forage.Entry{}
		}
		return emit(es, func() { printStomach(out, es) })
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
		return emit(payload, func() {
			for _, p := range r.RestoredPaths {
				fmt.Fprintln(out, "已恢复", p)
			}
			for _, s := range r.Skipped {
				fmt.Fprintf(out, "没放回 %s：%s\n", s.Path, s.Why)
			}
		})
	case "ignore":
		ignored, err := forage.Ignore(env, list, *always)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(map[string]any{"ignored": ignored}, func() { fmt.Fprintf(out, "已保留 %d 项。\n", len(ignored)) })
	case "protected":
		paths, err := forage.Protected(env)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(map[string]any{"paths": paths}, func() {
			for _, p := range paths {
				fmt.Fprintln(out, p)
			}
		})
	case "unprotect":
		if err := forage.Unprotect(env, *path); err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(map[string]bool{"ok": true}, func() { fmt.Fprintln(out, "已取消保留", *path) })
	case "space":
		menu, err := forage.LoadMenu(env)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		if menu.Space == nil {
			return fail(out, errw, *asJSON, fmt.Errorf("还没有空间记录，先运行 scan"))
		}
		return emit(menu.Space, func() {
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
		var idsProvided bool
		fs.Visit(func(f *flag.Flag) {
			if f.Name == "ids" {
				idsProvided = true
			}
		})
		if len(fs.Args()) > 0 || *id != "" || *batch != "" || idsProvided && len(list) == 0 {
			return fail(out, errw, *asJSON, fmt.Errorf("请用 --ids 指定要消化的编号"))
		}
		r, err := forage.Digest(env, list)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() {
			fmt.Fprintf(out, "已删除 %d 项，文件共 %s。\n", len(r.Digested), forage.HumanBytes(r.Bytes))
			for _, s := range r.Errors {
				fmt.Fprintf(out, "  %s 没消化掉：%s\n", s.Path, s.Why)
			}
		})
	case "treat":
		r, err := forage.Treat(env, *kind)
		if err != nil {
			return fail(out, errw, *asJSON, err)
		}
		return emit(r, func() {
			switch {
			case r.Eaten:
				fmt.Fprintf(out, "吃掉了%s，饱腹度 %d（今天第 %d 份）\n", r.Name, r.Fullness, r.TreatsToday)
			case r.Refused == "full":
				fmt.Fprintf(out, "吃不下了，饱腹度 %d\n", r.Fullness)
			default:
				fmt.Fprintf(out, "今天已经吃了 %d 份，不能再吃了\n", r.TreatsToday)
			}
		})
	case "status":
		s := forage.GetStatus(env)
		return emit(s, func() { printStatus(out, s) })
	case "tick":
		r := tick(env, *budget)
		return emit(r, func() {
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
	Digested *forage.DigestResult `json:"digested,omitempty"`
	Scanned  bool                 `json:"scanned"`
	Found    int                  `json:"found"`
	Ate      *forage.EatResult    `json:"ate,omitempty"`
	Status   forage.Status        `json:"status"`
	Log      []string             `json:"log"`
	Errors   []string             `json:"errors"`
}

// tick is what the desktop pet calls every so often.
func tick(env *forage.Env, budget time.Duration) tickResult {
	r := tickResult{Log: []string{}, Errors: []string{}}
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
	if env.Config.AutoSnacks && len(r.Errors) == 0 {
		if s2 := forage.GetStatus(env); s2.Menu.Fresh && s2.Menu.Totals[forage.TierSnack].Count > 0 {
			if a, err := forage.Eat(env, nil, true); err != nil {
				r.Errors = append(r.Errors, "吃零食: "+err.Error())
			} else if len(a.Eaten) > 0 {
				r.Ate = a
				r.Log = append(r.Log, fmt.Sprintf("吃了 %d 样零食，%s", len(a.Eaten), forage.HumanBytes(a.Bytes)))
			}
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
	forage.TierSnack: "零食（可再生缓存，会自动吃）",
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

  scan                 找食物，生成菜单
  menu                 看上次的菜单
  disk                 只读盘点磁盘，查看渲染工程、闲置缓存与大文件
  stage-frames --path 目录 --id 参考视频票据 --confirm  暂存一组已核对的帧，暂停自动消化
  relieve              仅在已开启且空间不足时自动删除可再生缓存
  release --ids X --confirm  立即删除指定的闲置缓存，无法撤回
  eat --snacks         吃掉所有零食（可再生缓存）
  eat --ids a,b        吃掉菜单里的几项
  feed 路径…           亲手喂她吃（暂存，永久删除需确认）
  stomach              看胃里有什么（还能吐出来的）
  audit                核对暂存文件和账本
  spit --id X          把胃里的一项放回原处，同名时加 --rename 另存
  spit --batch X       撤销整顿，同名时加 --rename 另存
  ignore --ids a,b     略过选中的几项，加 --always 永远保留
  protected            查看永远保留的路径
  unprotect --path 路径 取消永远保留
  space                查看上次盘点的空间和变化
  digest               仅自动消化到期的可再生零食
  digest --ids X       现在就消化这几项
  treat --kind rice    喂她一份点心：rice 白米饭、omurice 蛋包饭、fish 小鱼干、parfait 草莓巴菲
  status               饱腹度、菜单、胃、磁盘
  tick                 桌宠定时调用

  通用参数：--json  --home 目录  --data 目录  --budget 20s`
