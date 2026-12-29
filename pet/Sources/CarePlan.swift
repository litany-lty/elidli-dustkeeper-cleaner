import Foundation

enum CareGoal: Hashable {
    case explore, gain(Int64), floor(Int64)

    func target(free: Int64) -> Int64 {
        switch self {
        case .explore: return 0
        case .gain(let n): return free + min(n, Int64.max - free)
        case .floor(let n): return n
        }
    }

    var label: String {
        switch self {
        case .explore: return "看看能腾多少"
        case .gain(let n): return "腾出 " + Fmt.bytes(n)
        case .floor(let n): return "留足 " + Fmt.bytes(n)
        }
    }
}

/// Local grammar. A request can start an inspection, never an operation.
struct CareRequest: Equatable {
    var goal: CareGoal
    var readOnly = false
    var question: CareQuestion?
    var includeUpdates = false

    static func parse(_ text:String)->Self?{parse(PetIntent(text))}
    static func parse(_ input:PetIntent)->Self?{
        guard input.text.count<=80,input.local,!input.declined else { return nil }
        let compact = input.command.lowercased()
        guard !compact.contains("自动清理"),
              compact.range(of:#"[0-9][,，][0-9]"#,options:.regularExpression) == nil else { return nil }
        var s = compact.replacingOccurrences(of:"，",with:"").replacingOccurrences(of:",",with:"")
        if s.contains("临时") && ["胃里","暂存","剩下"].contains(where:s.contains) &&
           ["哪些是真的没用","哪些没用","哪些可以清","哪些能删","哪些能清"].contains(where:s.contains) {
            return CareRequest(goal:.explore,readOnly:true)
        }
        var preview = false
        for veto in ["先别删东西","先别删除","不要删除","先不要删","先别清理","不要清理","先别删","不要删","别删","先看看","只检查","只看看","只看"] {
            if s.hasSuffix(veto) { s.removeLast(veto.count); preview = true }
            if s.hasPrefix(veto) { s.removeFirst(veto.count); preview = true }
        }
        while let c = s.last, "啊呀吧啦呢".contains(c) { s.removeLast() }
        // A planned render must specify the amount and explicitly ask to free it.
        if let lead = s.range(of: #"^(?:我)?(?:下次|这次|等下|一会儿?|接下来)?(?:要|准备|想)?(?:用(?:comfyui|blender))?(?:生成|渲染|导出)(?:一个|一段)?(?:ai)?视频(?:还|大概|至少)?需要"#, options:.regularExpression),
              let tail = s.range(of: #"(?:的?空间)?(?:请|麻烦)?(?:先)?(?:帮我|给我|替我)(?:先)?(?:腾出来|腾出这些空间|腾出这么多空间|腾出?空间|空出来|留出来)(?:吧|可以吗)?$"#, options:.regularExpression),
              lead.upperBound < tail.lowerBound,
              let bytes = CareRequest.quantity(String(s[lead.upperBound..<tail.lowerBound])) {
            return CareRequest(goal:.gain(bytes),readOnly:true)
        }
        let pressure = ["我现在空间不足了","现在空间不足了","我空间不够了","空间不足了","空间不足","空间不够了","磁盘快满了",
                        "我的电脑空间不足了","电脑空间不足了","磁盘空间不足","硬盘快满了","我的空间不够了","磁盘空间不够了"]
        if let start = pressure.first(where: s.hasPrefix) {
            s.removeFirst(start.count)
            if s.isEmpty || ["帮我处理一波","处理一波","帮我处理一下","怎么办","帮我看看","帮我清理一下","帮我腾点空间","帮我清一波","帮我看下哪些能清","看看哪些能清","帮我清理一波"].contains(s) {
                return CareRequest(goal:.explore,readOnly:preview)
            }
        }
        for prefix in ["我现在","现在","我想要","我要","我希望","我想","帮我","请","给我","想","需要","帮忙","再"] where s.hasPrefix(prefix) {
            s.removeFirst(prefix.count)
        }
        switch s {
        case "空间管家","打开空间管家","空间体检","检查一下磁盘空间","腾点空间","腾出点空间","腾一下空间","清理一波","处理一波垃圾","做个清理方案","哪些风险最低","看看能腾多少","看看能腾多少空间","怎么腾出空间":
            return CareRequest(goal:.explore,readOnly:preview)
        default: break
        }
        let gain = ["能不能腾出","能腾出","腾出来","腾出","释放出","释放","腾","清理出","清出","多腾出","多腾","增加可用空间"]
        let floor = ["让磁盘至少留","让硬盘至少留","磁盘至少留","可用空间达到","至少留出","至少留","保留可用空间","剩余空间达到","留足","腾到","留出","空闲达到","留"]
        guard let prefix = (floor+gain).first(where:s.hasPrefix) else { return nil }
        s.removeFirst(prefix.count)
        for suffix in ["可以吗","行吗","吗","可用空间","空间","的空间","左右"] where s.hasSuffix(suffix) { s.removeLast(suffix.count) }
        if s.hasSuffix("的") { s.removeLast() }
        guard let amount = CareRequest.quantity(s) else { return nil }
        return CareRequest(goal:floor.contains(prefix) ? .floor(amount) : .gain(amount),readOnly:preview)
    }

    static func quantity(_ s: String) -> Int64? {
        let units: [(String,Int64)] = [("gib",1<<30),("mib",1<<20),("gb",1_000_000_000),("mb",1_000_000),
                                      ("个g",1_000_000_000),("g",1_000_000_000),("m",1_000_000),("吉",1_000_000_000),("兆",1_000_000)]
        guard let (unit,factor) = units.first(where:{s.hasSuffix($0.0)}) else { return nil }
        let digits = String(s.dropLast(unit.count)).replacingOccurrences(of:"两",with:"二")
        var n: Double
        if digits.range(of:#"^[0-9]{1,7}([.][0-9]{1,3})?$"#,options:.regularExpression) != nil,
           let value = Double(digits) {
            n = value
        } else {
            let f = NumberFormatter()
            f.locale = Locale(identifier:"zh_CN")
            f.numberStyle = .spellOut
            guard digits.allSatisfy({ "零一二三四五六七八九十百千".contains($0) }),
                  let number = f.number(from:digits), f.string(from:number) == digits else { return nil }
            n = number.doubleValue
        }
        let bytes = n * Double(factor)
        guard bytes >= 1_000_000, bytes <= Double(1<<50) else { return nil }
        return Int64(bytes.rounded())
    }
}

enum CareQuestion: Equatable {
    case outcome, gap, held, cause, recommendations, refresh, showSelection, shared, retained, renewable, archives
    case archiveKind(String)
    case web, webBusy, webPolicy, storedVerdict, oldUpdates, lostKeeper, updateProgress, deeperStored
    static func parse(_ s: String) -> Self? {
        if s.count < 60 && s.lowercased().range(of:#"^(那|这|胃里的)?(\d{1,6}([.]\d{1,3})?[mg](i?b)?的?)?(旧更新包?|更新包)(观察期|观察进度|观察得怎么样|观察多久了|观察得怎样|还要多久|需要保留吗|还有没有保留的必要|还需要保留吗|什么时候到期|会自动删吗|什么时候删)$"#,options:.regularExpression) != nil { return .updateProgress }
        if s.count < 68, s.hasPrefix("剩下") || s.hasPrefix("胃里剩下"), s.contains("组"),
           s.contains("暂存") || s.lowercased().contains("g"),
           s.hasSuffix("哪些是真的没用了") || s.hasSuffix("哪些没用了") {
            if s.contains("深入") || s.contains("，") || s.contains(",") {return .deeperStored}
        }
        if s.count < 64 && s.lowercased().range(of:#"^(剩下(的|那|这)?|其余|其他|胃里剩下(那|这))(\d{1,5}组(\d{1,6}([.]\d{1,3})?[mg](i?b)?)?(的)?(暂存|文件)?|暂存)(里|中)?(哪些是真的没用了|哪些没用了|还有哪些没用|还能再判断一下吗|怎么判断|怎么样了|还有哪些能清|能清多少|哪些是重复的|哪些能清|都是什么|还能再判断吗|复核结果)$"#,options:.regularExpression) != nil {return .deeperStored}
        if ["深入判断剩余暂存","剩余暂存复核","深入复核剩余暂存","哪些暂存内容重复","再核对剩余暂存"].contains(s){return .deeperStored}
        if s.count < 56 && s.range(of:#"^(胃里|胃里的|胃里剩下的|剩下的)?(\d{1,5}组)?暂存(里|中|的)?(哪些是真的没用了|哪些没用了|哪些没用|还能再判断吗|哪些能清|复核结果|逐组判断|哪些是重复的)$"#,options:.regularExpression) != nil { return .storedVerdict }
        if ["胃里还有哪些是真的没用了","再看看胃里的暂存","逐组复核暂存","胃里哪些是真的没用了","胃里哪些是重复的"].contains(s) {return .storedVerdict}
        if ["哪些更新包过期了","哪些旧更新没用了","旧更新还要留吗","更新包还有用吗"].contains(s){return .oldUpdates}
        if ["哪些保留件不见了","有保留件丢了吗","哪些暂存要优先保护","保留件还在吗"].contains(s){return .lostKeeper}
        if s.count < 64 && s.lowercased().range(of:#"^(那|这|胃里的)?((\d{1,6}(\.\d{1,3})?[gm](i?b)?的?)|(旧暂存缓存|旧缓存|暂存缓存|blender(编译)?缓存|go编译缓存|gradle缓存|浏览器旧缓存)){1,2}(还要几天|还要多久|观察得怎么样|观察多久了|观察进度|什么时候自动清|什么时候清理|什么时候清)$"#,options:.regularExpression) != nil {
            let query = s.lowercased()
            if query.contains("blender") { return .archiveKind("metal") }
            if query.contains("go编译") { return .archiveKind("go") }
            if query.contains("gradle") { return .archiveKind("gradle") }
            if query.contains("浏览器") { return .archiveKind("browser") }
            return .archives
        }
        if ["哪些旧缓存可以自动清","观察了哪些缓存","旧缓存怎么样了"].contains(s) { return .archives }
        if s.count < 64 && s.lowercased().range(of:#"^(这|那|剩下的)?\d{1,6}(\.\d{1,3})?[gm](i?b)?(需要人工判断的|建议保留的|里)?(都)?(是什么|到底是什么|为什么保留|哪些能清|有哪些能清|哪些没用了|还能再判断一下吗)$"#,options:.regularExpression) != nil { return .refresh }
        switch s {
        case "哪些应用缓存可以清","应用缓存有多少","哪些软件缓存可以清","哪些应用缓存最多","哪些应用占缓存","网页缓存有多少","哪些应用缓存能清": return .web
        case "哪些应用还在用","哪些应用正在用","哪些软件要先退出","要先关闭哪些应用","哪些应用要先退出","哪些应用被跳过了": return .webBusy
        case "应用缓存观察进度","应用缓存还要多久","应用缓存观察得怎样","应用缓存什么时候清","应用缓存会自动清吗","应用缓存什么时候自动清","网页缓存会自动清理吗","应用缓存观察得怎么样","应用缓存自动清理开了吗": return .webPolicy
        case "哪些是共享的","共享了多少空间","这些副本占空间吗","重复文件能省多少空间": return .shared
        case "建议保留的有哪些","哪些暂存建议保留": return .retained
        case "哪些需要人工判断","哪些还要我确认": return .held
        case "哪些可以自动清","你会自动清什么","缓存什么时候会自己清","哪些能自动清理","什么时候自动清理","缓存什么时候清","哪些缓存会自动清理": return .renewable
        case "再深入判断一下","再仔细看看哪些没用","重新判断一下哪些能清": return .refresh
        case "按你的建议清","按你说的清","就按方案清理","按方案处理","按方案清理","就按你说的办","打开清理方案","就清这些","清理选中的缓存","确认清理这些缓存": return .showSelection
        case "刚才清了多少","刚才腾了多少","上次清了多少","清理结果怎么样","清理完了吗","实际腾了多少","刚才释放了多少","清了多少","清完还剩多少": return .outcome
        case "还差多少","还差多少空间","够了吗","够不够","空间够了吗","目标达到了吗": return .gap
        case "为什么没选","为什么不选这些","哪些没选","为什么没清掉","哪些不能动","为什么不删","为什么不能全删","为什么只清这些": return .held
        case "空间怎么又少了","空间去哪了","空间去哪儿了","磁盘怎么又满了","为什么空间变少了","为什么清了空间还少了": return .cause
        case "你建议清哪些","你建议删哪些","你建议怎么清","推荐清哪些","先清哪些","你打算清哪些","最安全的是哪些","你会清什么": return .recommendations
        case "再查一次空间","重新检查空间","再检查一下磁盘","重新算一下空间","再算一次空间": return .refresh
        default: return nil
        }
    }
}

struct RenewalForecast: Decodable, Hashable {
    let days: Int
    let watching: Bool
    let earliest: Date

    func message(enabled: Bool, now: Date) -> String {
        let age = "已 \(days) 天未发现变化"
        guard enabled else { return age + " · 可选闲置自动清理" }
        guard watching else { return age + " · 等待首次自动检查" }
        if earliest <= now { return age + " · 下次检查将再次核实" }
        return age + " · 最早 " + earliest.formatted(date:.abbreviated,time:.shortened) + " 复核"
    }
}

struct CareChoice: Decodable, Identifiable, Hashable {
    var impact: String?
    var forecast: RenewalForecast?
    let id, title, path, kind, reason: String
    let bytes: Int64
    var revision:String?=nil
    struct Mature:Decodable, Hashable{
        let id,revision:String
        let idle_days,files:Int
        let bytes:Int64
    }
    var mature:Mature?=nil
    var idle_days:Int?=nil
    var files:Int?=nil
    var matureChoice:CareChoice? {
        guard isWeb else{return nil}
        if (idle_days ?? 0)>=30{return self}
        guard let part=mature,let files,part.idle_days>=30,part.files>0,part.files<files,
              part.bytes>0,part.bytes<bytes,!part.revision.isEmpty,part.id != id else{return nil}
        let main=id.split(separator:"."),sub=part.id.split(separator:".")
        guard main.count==4,sub.count==4,main.prefix(3).elementsEqual(sub.prefix(3)) else{return nil}
        let narrowed=CareChoice(impact:impact,id:part.id,title:title,path:path,kind:kind,
            reason:"只选已闲置 \(part.idle_days) 天以上的 \(part.files) 个缓存文件，另 \(files-part.files) 个较新的文件留在原位。",
            bytes:part.bytes,revision:part.revision,idle_days:part.idle_days,files:part.files)
        return narrowed.recognized ? narrowed:nil
    }
    func sameSnapshot(as old:CareChoice)->Bool {
        guard let revision,!revision.isEmpty,revision==old.revision else{return false}
        return path==old.path && kind==old.kind && bytes==old.bytes && impact==old.impact &&
            files==old.files && (idle_days ?? 0)>=(old.idle_days ?? 0)
    }
    var isCompiler: Bool { ["swift_modules","go_build","clang_modules"].contains(kind) }
    var cost: Int {
        switch impact {
        case "local": return 0
        case "network": return 1
        case "compile": return 2
        case nil where isCompiler: return 2
        default: return 3
        }
    }
    var effect: String {
        switch impact {
        case "local": return "可在本机重建"
        case "network": return "下次可能要联网加载"
        case "compile": return "下次编译可能变慢"
        case "offline": return "可能是仅存的离线安装资源，默认保留"
        case "rebuilt": return "已有重建记录，原暂存仍可恢复，默认保留"
        default: return "需要单独确认，默认保留"
        }
    }
    var recognized: Bool {
        let family = isWeb ? "w." : isCompiler ? "c." : kind == "home_cache" ? "h." : kind == "rebuilt_cache" ? "g." : ""
        return bytes > 0 && !family.isEmpty && id.hasPrefix(family) && !id.contains(",") && path.hasPrefix("/")
    }
}

struct CareHold: Decodable {
    var rule:String?=nil
    var retry_after:Int64?=nil
    var cold_bytes: Int64?
    var cold_files: Int?
    let title, reason: String
    let bytes: Int64
}

struct CarePlan: Decodable {
    var web: WebSurvey?
    var report: LocalSpaceReview
    let choices: [CareChoice]
    let deferred: [CareHold]
    let free_bytes: Int64
    let expires_at: Date

    var eligible: [CareChoice] {
        guard choices.count <= 256, choices.allSatisfy(\.recognized),
              Set(choices.map(\.id)).count == choices.count, Set(choices.map(\.path)).count == choices.count else { return [] }
        // An ambiguous or nested target is never additive. Do not estimate
        // savings or build a confirmation from such a plan.
        var seen = Set<String>()
        var total: Int64 = 0
        for item in choices.sorted(by: { $0.path.count < $1.path.count }) {
            let path = item.path.precomposedStringWithCanonicalMapping.lowercased()
            let parts = path.dropFirst().split(separator:"/", omittingEmptySubsequences:false)
            guard !parts.isEmpty, !parts.contains(where: { $0 == "" || $0 == "." || $0 == ".." }),
                  !total.addingReportingOverflow(item.bytes).overflow else {return []}
            var prefix = ""
            for part in parts {
                prefix += "/" + part
                if seen.contains(prefix) {return []}
            }
            total += item.bytes
            seen.insert(prefix)
        }
        return choices
    }
    var suggested: [CareChoice] {
        eligible.filter { $0.cost < 3 }.sorted {
            if $0.cost != $1.cost {return $0.cost < $1.cost}
            let a = $0.forecast?.days ?? 0, b = $1.forecast?.days ?? 0
            if a != b {return a > b}
            if $0.bytes != $1.bytes {return $0.bytes > $1.bytes}
            return $0.id < $1.id
        }
    }
    var suggestedBytes: Int64 {suggested.reduce(0) {$0+$1.bytes}}
    var capacity: Int64 { eligible.reduce(0) { $0 + $1.bytes } }
    func resetObservations() -> CarePlan {
        let reset = choices.map { choice -> CareChoice in
            var c = choice
            if let f = choice.forecast {
                c.forecast = RenewalForecast(days:f.days,watching:false,earliest:f.earliest)
            }
            return c
        }
        return CarePlan(web:web,report:report,choices:reset,deferred:deferred,free_bytes:free_bytes,expires_at:expires_at)
    }
    var renewable: [CareChoice] { eligible.filter { $0.forecast != nil } }
    var stableCopies: [StoredAssessment] {
        report.stored.filter { $0.kind == "verified_copy" && $0.judgment?.kind == "copy_stable" }
    }
    var waiting: Int64 { max(0, reviewTotal - report.sharedBytes) }
    var reviewTotal: Int64 {
        let pending = report.stored.filter { ["verified_copy","installed_version"].contains($0.kind) }
        return pending.reduce(0) { $0 + $1.bytes } +
            report.temporary.filter { ["apk_copy","gradle_copy"].contains($0.kind) }.reduce(0) { $0 + $1.bytes }
    }
    func valid(at now: Date) -> Bool { now < expires_at && now >= report.scanned_at.addingTimeInterval(-1) }
    func options(target: Int64) -> [CareChoice] {
        let items = suggested
        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
        let need = target > 0 ? max(0,target-free_bytes) : total
        return Self.covering(items,need:need)
    }
    static func covering(_ items:[CareChoice],need:Int64)->[CareChoice] {
        guard need>0,!items.isEmpty else{return []}
        let total=items.reduce(Int64(0)){GoalMath.add($0,$1.bytes)}
        if need >= total { return items }
        let closest = Self.cover(need,using:items)
        let best = closest.reduce(Int64(0)) { $0 + $1.bytes }
        // A small bounded excess is worth avoiding a recompile or download.
        // Never trade a large extra removal for an easier rebuild.
        for tier in 0..<2 where closest.contains(where: { $0.cost > tier }) {
            let lower = items.filter { $0.cost <= tier }
            guard lower.reduce(Int64(0),{ $0 + $1.bytes }) >= need else { continue }
            let option = Self.cover(need,using:lower)
            if option.reduce(Int64(0),{ $0 + $1.bytes }) - best <= min(need/10,128_000_000) {return option}
        }
        return closest
    }
    private static func cover(_ need: Int64, using items:[CareChoice]) -> [CareChoice] {
        // Keep many possible totals instead of taking the largest cache by
        // default. Bound work on machines with hundreds of browser profiles.
        var partial: [Int64:[Int]] = [0:[]]
        var best: (Int64,[Int])?
        for (i,item) in items.enumerated() {
            for (sum,indices) in partial.sorted(by: { $0.key < $1.key }) {
                let n = sum + item.bytes
                let next = indices + [i]
                if n >= need {
                    if best == nil || n < best!.0 || n == best!.0 && next.count < best!.1.count { best = (n,next) }
                } else if partial[n] == nil || next.count < partial[n]!.count {
                    partial[n] = next
                }
            }
            if partial.count > 512 {
                let totals = partial.keys.sorted()
                partial = Dictionary(uniqueKeysWithValues: (0..<512).map { k in
                    let n = totals[k*(totals.count-1)/511]
                    return (n,partial[n]!)
                })
            }
        }
        return best?.1.map { items[$0] } ?? items
    }
    func headline(target: Int64) -> String {
        let need = max(0,target-free_bytes)
        if target > 0 && need == 0 { return "已达到目标，建议全部保留。" }
        if eligible.isEmpty && !choices.isEmpty { return "发现重复、重叠或异常项目，已停止勾选。请重新检查。" }
        if capacity == 0 { return "这次没有通过全部检查的缓存。" }
        if suggestedBytes == 0 {return "这些缓存需要逐项确认，建议先保留。"}
        let gap = max(0,need-suggestedBytes)
        if gap > 0 { return "建议范围共 \(Fmt.bytes(suggestedBytes))，按占用估算还差 \(Fmt.bytes(gap))。" }
        let proposed = options(target:target)
        return "建议核对 \(proposed.count) 项缓存，合计 \(Fmt.bytes(proposed.reduce(0){$0+$1.bytes}))。"
    }
    var quickAdvice: String {
        let checked = suggested
        let scope = coverageHint.map { $0 + "。" } ?? ""
        guard let first = checked.first else {
            return scope + (eligible.isEmpty ? "目前没有通过全部检查的缓存。" : "这几项需要单独判断，建议先保留。") + "暂存和观察项目不计入可释放空间。"
        }
        return scope + "建议先看\(first.title)（\(Fmt.bytes(first.bytes))），\(first.effect)。共 \(checked.count) 项，占 \(Fmt.bytes(suggestedBytes))，实际可释放量可能更少。"
    }
    var sharing: String {
        if report.sharedBytes == 0 { return "这轮没查到可确认的共享块，实际能省多少还要看磁盘分配。" }
        return "需判断的 \(Fmt.bytes(reviewTotal)) 中有 \(Fmt.bytes(report.sharedBytes)) 与保留件共享数据块，单删一份预计省不下来。"
    }
    var explanation: String {
        if report.sharedBytes > 0 {
            return sharing + (waiting > 0 ? "其余 \(Fmt.bytes(waiting)) 含作品或安装文件，继续保留。" : "")
        }
        if waiting > 0 {
            return "另有 \(Fmt.bytes(waiting)) 找到了副本或已装版本。路径依赖和离线重装需求要由你判断，我先保留。"
        }
        if let item = deferred.first { return "\(item.title) 占 \(Fmt.bytes(item.bytes))。\(item.reason)" }
        if let item = report.stored.first(where:{$0.kind=="keep"}) { return item.reason }
        return "只考虑能核实来源、内容和占用的可再生缓存，整份工作目录都会保留。"
    }
}

extension CareChoice {
    var wholeGroup:Bool { id.hasPrefix("h.") || id.hasPrefix("g.") }
}

struct CareResult: Decodable {
    struct Part:Decodable {
        let id,why:String
        let files,remaining:Int
        let bytes:Int64
    }
    let deleted_bytes, before_bytes, target_bytes: Int64
    let after_bytes: Int64?
    let deleted_count, stopped: Int
    let skipped: [ReleaseResult.Skipped]
    var partial:[Part]?=nil
    var files:Int?=nil
    var reason:String?=nil
    var staged:Int?=nil
    var operation_id:String?=nil

    var summary: String {
        var s = deleted_bytes == 0 ? "这轮没有删除文件。" : "处理了 \(Fmt.bytes(deleted_bytes)) 缓存" + Fmt.diskChange(after_bytes.map { $0-before_bytes }) + "。"
        if let after = after_bytes {
            s += "当前可用 \(Fmt.bytes(after))。"
            if target_bytes > 0 { s += after >= target_bytes ? "已达标。" : "还差 \(Fmt.bytes(target_bytes-after))。" }
        } else { s += "暂时读不到处理后的可用空间。" }
        if let partial,!partial.isEmpty {
            let did=partial.reduce(0){$0+$1.files},left=partial.reduce(0){$0+$1.remaining}
            s += "\(partial.count) 组部分完成，处理 \(did) 个文件，还剩 \(left) 个。"
        }
        if let reason,!reason.isEmpty,!reason.contains("已达到") { s+=reason+"。" }
        if let staged,staged>0{s+="\(staged) 组已暂停在胃里，可恢复。"}
        if stopped > 0 { s += "\(stopped) 组未开始。" }
        if !skipped.isEmpty { s += "\(skipped.count) 项未完成。" }
        return s
    }
}

/// Passive sampling is cheap. A full local inspection requires a separate
/// opt-in, sustained pressure and a quiet interval between runs.
struct CareSchedule {
    private var first: DiskReading?
    private var last: DiskReading?
    mutating func due(_ s: DiskReading, enabled: Bool, idle: Bool) -> Bool {
        guard enabled, s.free >= 0, s.total > 0, s.free < 10 * (1<<30) || s.free < s.total/20 else {
            first = nil
            return false
        }
        if let old = first, old.total == s.total, (0...120).contains(s.date.timeIntervalSince(old.date)) {
            guard s.date.timeIntervalSince(old.date) >= 25, idle else { return false }
        } else { first = s; return false }
        if let last, last.total == s.total {
            let worsened = s.free < 2 * (1<<30) && last.free >= 2 * (1<<30) || last.free - s.free >= 5 * (1<<30)
            let cooldown: TimeInterval = worsened ? 1800 : 21600
            if s.date.timeIntervalSince(last.date) < cooldown { return false }
        }
        last = s
        first = nil
        return true
    }
}
