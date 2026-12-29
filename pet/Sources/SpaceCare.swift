import AppKit
import SwiftUI

struct CareState {
    var request = CareRequest(goal:.explore)
    var plan: CarePlan?
    var target: Int64 = 0
    var picks = Set<String>()
    var changes:String?
    var webOnly30=false
    func allowed(_ item:CareChoice)->Bool { !webOnly30 || item.isWeb && (item.idle_days ?? 0)>=30 }
    var olderWeb:[CareChoice]{(plan?.eligible ?? []).compactMap(\.matureChoice)}
    var listed:[CareChoice]{
        let rows=plan?.eligible ?? []
        if !webOnly30{return rows}
        return rows.map{$0.matureChoice ?? $0}
    }
    mutating func chooseOlderWeb(){
        guard let plan,phase == .idle,!request.readOnly,plan.valid(at:Date()),
            target==0 || target>plan.free_bytes else{return}
        webOnly30=true
        picks=Set(olderWeb.map(\.id))
        changes=picks.isEmpty ? "没有闲置满 30 天且能独立核验的网页缓存。" : "只勾选闲置满 30 天的网页缓存，其他项目保留。"
    }
    // Pass only opaque web selectors to the read-only inspector. A later
    // expiration, activity change or mismatch still revokes a draft.
    static func recheckOptions(_ choices:[CareChoice])->[String] {
        let web=choices.filter(\.isWeb)
        guard !web.isEmpty,web.count<=96 else{return []}
        let pattern=#"\Aw\.[0-9a-z]{1,13}\.[0-9a-f]{20}\.[0-9a-f]{32}(?:~[0-9a-z]{1,13}~[0-9a-f]{32})?\z"#
        var roots=Set<Substring>()
        for item in web {
            guard item.recognized,item.id.utf8.count<=120,
                  item.id.range(of:pattern,options:.regularExpression) != nil,
                  roots.insert(item.id.split(separator:".")[2]).inserted else{return []}
        }
        return ["--recheck-web",web.map(\.id).sorted().joined(separator:",")]
    }
    // A refreshed ticket is a draft only. Require matching file evidence,
    // not a path or an equal byte count, and never fill a shortfall silently.
    mutating func restoreDraft(_ old:[CareChoice],target original:Int64,days30:Bool,at now:Date) {
        picks=[]
        guard !request.readOnly,let plan,plan.valid(at:now) else{return}
        target=original
        webOnly30=days30
        if target>0 {request.goal = .floor(original)}
        guard original==0 || plan.free_bytes<original else{
            changes="复查时已达到目标，清空了原勾选。"
            return
        }
        let valid=Dictionary(uniqueKeysWithValues:listed.map{($0.path,$0)})
        var missing=0,changed=0
        for row in old {
            guard let item=valid[row.path] else{missing+=1;continue}
            guard allowed(item),item.sameSnapshot(as:row) else{changed+=1;continue}
            picks.insert(item.id)
        }
        if !old.isEmpty{
            changes="复查后保留 \(picks.count) 组勾选。"+(changed>0 ? "\(changed) 组状态变化，":"")+(missing>0 ? "\(missing) 组不再符合，":"")+"没有补选新项目。"
        }
    }
    var last: String?
    var lastDetails = [String]()
    var failure: String?
    var phase: Phase = .idle
    enum Phase { case idle, checking, confirming, applying, checkingAgain }

    // A foreground inquiry can need more time on a busy Mac. Background
    // checks and the actual cleanup path retain their existing limits.
    func inspectionBudget(passive: Bool, afterAction: Bool) -> String {
        guard !passive, !afterAction else {return "65s"}
        switch request.question {
        case .deeperStored, .storedVerdict, .oldUpdates, .lostKeeper: return "180s"
        default: return request.readOnly ? "180s" : "65s"
        }
    }

    mutating func previewOnly() {
        request.readOnly = true
        webOnly30=false
        changes=nil
        picks = []
    }

    @discardableResult mutating func prepareForReview(at now:Date) -> Bool {
        guard request.readOnly,phase == .idle,let plan,plan.valid(at:now),
              !plan.eligible.isEmpty else {return false}
        request.readOnly = false
        request.question = nil
        picks = []
        if request.goal != .explore { select(request.goal) }
        return true
    }

    mutating func select(_ goal: CareGoal) {
        guard let plan, phase == .idle else { return }
        changes=nil
        request.goal = goal
        target = goal.target(free:plan.free_bytes)
        picks=[]
        guard !request.readOnly else{return}
        if webOnly30 {
            let filtered=CarePlan(report:plan.report,choices:olderWeb,deferred:[],free_bytes:plan.free_bytes,expires_at:plan.expires_at)
            picks=Set(filtered.options(target:target).map(\.id))
            changes="只在闲置满 30 天的网页缓存中选择。"
        }else{picks=Set(plan.options(target:target).map(\.id))}
    }

    mutating func accept(_ fresh: CarePlan, afterAction: Bool) {
        phase = .idle
        changes=nil
        webOnly30=false
        plan = fresh
        if afterAction {
            // A second scan cannot silently start another incremental goal.
            request.goal = target == 0 ? .explore : .floor(target)
            picks = []
        } else {
            select(request.goal)
            if request.goal == .explore { picks = [] }
        }
    }

    var selected: [CareChoice] {
        listed.filter {allowed($0) && picks.contains($0.id)}.sorted {
            if $0.cost != $1.cost {return $0.cost < $1.cost}
            if $0.bytes != $1.bytes {return $0.bytes > $1.bytes}
            return $0.id < $1.id
        }
    }

    func pending(at now: Date) -> [CareChoice] {
        guard phase == .idle, !request.readOnly, let plan, plan.valid(at:now),
              target == 0 || target > plan.free_bytes, selected.count == picks.count else { return [] }
        return selected
    }

    mutating func record(_ result: CareResult, items: [CareChoice], at now: Date) {
        last = now.formatted(date:.omitted,time:.shortened) + " · " + result.summary
        lastDetails = (result.partial ?? []).map { part in
            let title=items.first{$0.id==part.id}?.title ?? "缓存"
            return "\(title) · 已处理 \(part.files) 个文件，还剩 \(part.remaining) 个。\(part.why)"
        }
        lastDetails += result.skipped.map { skip in
            let choice = items.first { $0.id == skip.id }
            return (choice?.path.compactPath ?? "缓存") + "\n" + skip.why
        }
        picks = []
        plan = nil
    }

    func resultLine(_ plan:CarePlan, pulse:DiskPulse, at now:Date)->String {
        if let q = request.question, let text = reply(q,pulse:pulse,at:now) {return text}
        if target == 0 && request.readOnly {return plan.quickAdvice}
        return plan.headline(target:target) + (request.readOnly ? "只检查了文件。" : "清理前需要你确认。")
    }

    func reply(_ question: CareQuestion, pulse: DiskPulse, at now: Date) -> String? {
        if question == .outcome { return last ?? failure ?? "这次启动后，空间管家还没有完成过清理。" }
        if question == .cause {
            if let change = pulse.trendText, let swap = pulse.swapTrend ?? pulse.swapUsageTrend {
                return change + "。\(swap)。同期变化不能证明原因。交换空间由系统管理，可打开「资源体检」查占用。"
            }
            return (pulse.trendText.map { $0 + "。" } ?? "还没有观察到明显变化。") +
                "暂时无法认定原因。可以在「智能扫描」查看最近变动的目录。"
        }
        if question == .refresh { return nil }
        guard let plan, plan.valid(at:now) else { return nil }
        switch question {
        case .gap:
            let free = pulse.current.flatMap { (0...90).contains(now.timeIntervalSince($0.date)) ? $0.free : nil } ?? plan.free_bytes
            if target == 0 { return "可用 \(Fmt.bytes(free))。你可以告诉我「腾出 5 GB」或「留足 20 GB」。" }
            return free >= target ? "可用 \(Fmt.bytes(free))，已经达标，先不用清了。" :
                "离可用 \(Fmt.bytes(target)) 还差 \(Fmt.bytes(target-free))。上次核实的缓存合计 \(Fmt.bytes(plan.capacity))。"
        case .deeperStored:
            if plan.report.limited && request.question != .deeperStored {return nil}
            let text = plan.report.depthAnswer
            return plan.report.depthItems.isEmpty ? text : text + "\n" + plan.report.depthAutomation
        case .storedVerdict,.lostKeeper,.oldUpdates: return plan.report.verdictAnswer(question)
        case .web: return plan.webAnswer
        case .webBusy: return plan.web?.busyLine
        case .shared: return plan.sharing
        case .retained: return plan.report.summary(focus:.keep,reading:nil)
        case .held: return plan.explanation
        case .recommendations: return plan.quickAdvice
        default: return nil
        }
    }
}

extension AppModel {
    var careWatching: Bool {
        get { UserDefaults.standard.bool(forKey:"readOnlySpaceWatch") }
        set { UserDefaults.standard.set(newValue,forKey:"readOnlySpaceWatch") }
    }

    func checkCarePressure(_ reading: DiskReading, visible: Bool) {
        let available = canAct && !holdBackgroundFiles && !visible && status != nil && !reviewPending &&
            care.plan?.valid(at:reading.date) != true
        if careSchedule.due(reading,enabled:careWatching,idle:available) {
            startCare(CareRequest(goal:.explore,readOnly:true), passive:true)
        }
    }

    func startCare(_ request: CareRequest, passive: Bool = false, refresh: Bool = false) {
        guard canAct else { return }
        care.request = request
        if !refresh, let existing = care.plan, existing.valid(at:Date()),
           Date().timeIntervalSince(existing.report.scanned_at) < 180,
           let current = DiskReading.current(), abs(current.free-existing.free_bytes) < 64*1024*1024 {
            care.failure = nil
            care.accept(existing,afterAction:false)
            if !passive { pet?.mention(care.resultLine(existing,pulse:diskPulse,at:Date())) }
            return
        }
        care.target = 0
        care.failure = nil
        scanCare(passive:passive,afterAction:false)
    }

    func refreshCareDraft(){
        guard canAct else{return}
        care.failure=nil
        scanCare(passive:false,afterAction:false,preserve:true)
    }
    private func scanCare(passive: Bool, afterAction: Bool,preserve:Bool=false) {
        let draft=preserve ? care.selected:[]
        let checkingGoal = objectives.scanningBoth && !passive && !afterAction
        let scope=checkingGoal ? objectives.webScope : draft
        let options=CareState.recheckOptions(scope)
        let original=care.target,days30=care.webOnly30,version=safetyGeneration
        care.changes=nil
        care.phase = afterAction ? .checkingAgain : .checking
        care.plan = nil
        care.picks = []
        let budget = care.inspectionBudget(passive:passive,afterAction:afterAction)
        inspect("care-plan",budget:budget,options:options,as:CarePlan.self) { result in
            self.care.phase = .idle
            defer {self.objectives.careChecked(self)}
            if passive && !self.careWatching { return }
            switch result {
            case .success(let plan):
                self.care.accept(plan,afterAction:afterAction)
                if checkingGoal && self.objectives.scanningBoth && version==self.safetyGeneration {
                    self.objectives.checkedWebScope()
                }
                if preserve {
                    if self.safetyGeneration==version {
                        self.care.restoreDraft(draft,target:original,days30:days30,at:Date())
                    }else{self.care.previewOnly()}
                }
                if let s = DiskReading.current() { self.diskPulse.record(s) }
                if !checkingGoal && !afterAction && (!passive || BrainConfig.proactive && plan.capacity > 0) {
                    var text = self.care.resultLine(plan,pulse:self.diskPulse,at:Date())
                    if passive {text += "可在「空间管家」查看。"}
                    if self.care.request.includeUpdates,let updates=self.status?.update_observation {text += "\n"+updates.line}
                    if !passive {self.pet?.chat.inspectionFinished(text,detail:.care)}
                    self.pet?.mention(text)
                }
            case .failure(let error):
                self.care.failure = error.localizedDescription
                if !passive {
                    if !afterAction {self.pet?.chat.inspectionFinished("检查没能完成。可以在空间管家重试。",detail:.care)}
                    self.pet?.mention("还有项目没能核实，先保留。")
                }
            }
            self.onChange?()
        }
    }

    func confirmCare(bound:SpaceGoal?=nil,round:Int?=nil,quick:Bool=false,proposal:AgentWork?=nil,guided:((String)->Void)?=nil) {
        let version = safetyGeneration
        let items = care.pending(at:Date())
        guard canAct, !items.isEmpty else { return }
        let requested=care.target
        guard let target=objectives.limit(requested,session:goalMode.session,reading:DiskReading.current()) else{
            care.picks=[];care.failure="目标已够用、暂停中或待核对。没有处理文件。";return
        }
        func permit()->Bool {
            if quick && (bound==nil || round==nil || manualReviewOutsideCare || guardChannel != nil || objectives.stage || objectives.older || objectives.scope != nil){return false}
            if guided != nil && (manualReviewOutsideCare || goalMode.session != nil || objectives.pausesUnattended) {return false}
            guard !objectives.denyFiles(items.map(\.path)),round==nil || round==objectives.revision,
                  let d=DiskReading.current(),objectives.limit(requested,session:goalMode.session,reading:d)==target else{return false}
            guard let bound else{return true}
            return goalMode.session==bound && bound.matches(d,at:d.date) && care.target>0 && care.target<=bound.target
        }
        guard permit() else{care.picks=[];care.failure="已够用、包含本轮保留项或清单发生变化。请重新核对。";return}
        let alert = NSAlert(review: "永久删除这 \(items.count) 项缓存，合计 \(Fmt.bytes(items.reduce(0){$0+$1.bytes}))？",
            action: "永久删除所列缓存", risk: .destructive)
        if quick{
            alert.messageText="永久删除这 \(items.count) 项缓存，合计 \(WorkStudy.space(items.reduce(0){$0+$1.bytes}))？"
        }
        let stop = target == 0 ? "" : "可用空间达到 \(bound == nil ? Fmt.bytes(target):WorkStudy.space(target)) 后停止。"
        let grouped=items.filter(\.wholeGroup)
        let boundary=grouped.isEmpty || target==0 ? "" : "其中 \(grouped.count) 组需整组处理，最大一组 \(WorkStudy.space(grouped.map(\.bytes).max() ?? 0))。开始后会做完这一组，可能超过缺口。"
        let web = items.contains(where:\.isWeb) ? "只删除已核实的应用缓存文件，保留所在目录和索引。部分页面可能需要重新联网加载。" : ""
        let paired=items.contains{$0.kind=="go_build"} ? "Go 索引与对应产物一并处理。":""
        alert.informativeText = web + stop + boundary + paired + "逐项复核，变化或占用就跳过。此操作无法撤回，之后可能需要重新编译或下载。"
        if guided != nil && target==0{
            let result=items.contains{$0.impact=="network" || $0.isWeb} ? "下次使用时，可能需要重新下载或编译。":"下次使用时，重新生成缓存可能稍慢。"
            alert.informativeText = "只清理下列缓存，有变化或正在使用就跳过。删除后无法撤回。"+result
        }
        let list = NSHostingView(rootView:CarePaths(items:items))
        list.frame.size = NSSize(width:440,height:min(266,76*items.count))
        alert.accessoryView = list
        let subject=AgentSubject.caches(items,requested:requested,limit:target)
        agent.execute(subject,proposal:proposal,valid:{
            version==self.safetyGeneration && self.canAct && requested==self.care.target &&
                items==self.care.pending(at:Date()) && permit()
        },confirm:{
            self.care.phase = .confirming
            let yes=alert.confirmed()
            self.care.phase = .idle
            if !yes,round != nil,round==self.objectives.revision {
                self.objectives.notice="已取消清除。没有删除缓存，试选清单仍保留。"
            }
            return yes
        }){ work in
            self.releaseCaches(items,limit:target,version:version,bound:bound,quick:quick,work:work,guided:guided)
        }
    }

    private func releaseCaches(_ items:[CareChoice],limit target:Int64,version:Int,bound:SpaceGoal?,
                               quick:Bool,work:AgentWork,guided:((String)->Void)?) {
        care.phase = .applying
        care.failure = nil
        care.last = nil
        care.lastDetails = []
        care.picks = []
        let start=DiskReading.current()
        applyCaches(items.map(\.id),target:target,work:work) { response in
            self.disk = DiskInspection()
            self.spaceReview = nil
            switch response {
            case .failure(let error):
                self.care.failure = "这轮未能完整确认结果。" + error.localizedDescription
                self.pet?.mention(guided == nil && !quick ? "处理没有完整结束，我在重新检查。" : "处理结果不完整，请重新检查。")
            case .success(let result):
                self.rememberSpace(result,start:start)
                self.care.record(result,items:items,at:Date())
                if quick,let bound {self.rememberQuickCache(result,bound,start,items:items)}
                // A partial receipt doesn't identify every deleted item.
                if result.deleted_count == items.count && result.skipped.isEmpty && result.stopped == 0 {
                    self.pet?.digestedDishes(items.prefix(3).map(\.dish))
                }
                self.pet?.mention(result.summary)
            }
            self.refreshAll()
            if quick {
                if case .success(let result)=response,let bound,bound==self.goalMode.session,
                   result.stopped==0,(result.staged ?? 0)==0,version==self.safetyGeneration,
                   let d=DiskReading.current(),d.volume==start?.volume,bound.matches(d,at:d.date),bound.gap(d.free)>0 {
                    self.care.plan=self.care.plan?.remaining(after:items,at:d.date,free:d.free)
                }else{self.care.plan=nil}
                self.care.previewOnly()
                self.care.phase = .idle
                self.quickSpace.note=self.care.failure
                self.onChange?()
            }else if let guided {
                let receipt=self.care.failure ?? self.care.last ?? "本次处理结果未能确认，请重新检查。"
                self.care.plan=nil
                self.care.phase = .idle
                guided(receipt)
            } else {
                self.scanCare(passive:false,afterAction:true)
            }
        }
    }
}

private struct CarePaths: View {
    let items: [CareChoice]
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                ForEach(items) { item in
                    HStack {
                        DishArt(dish:item.dish,size:26)
                        Text(item.title + " · " + WorkStudy.space(item.bytes)).fontWeight(.semibold)
                    }
                    Text(verbatim:item.path).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,4)
        }
    }
}
