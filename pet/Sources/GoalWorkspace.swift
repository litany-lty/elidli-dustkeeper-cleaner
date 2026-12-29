import AppKit
import SwiftUI

/// A cancelled draft has no effects to undo. A follow-up check, in contrast,
/// follows a real action and must never say that nothing has changed.
enum GoalInterruption {
    case selection, analysis, inspection, followUp, execution, confirmation
    static func resolve(_ care:CareState.Phase,_ work:GoalState.Phase,
                        joint:Bool,thinking:Bool,reviewing:Bool)->Self {
        if care == .applying || work == .sharing || work == .stopping {return .execution}
        if care == .checkingAgain {return .followUp}
        if joint || care == .checking || work == .checking {return .inspection}
        if reviewing || care == .confirming || work == .reviewing {return .confirmation}
        return thinking ? .analysis:.selection
    }
    var title:String { wording.title }
    var message:String { wording.message }
    private var wording:(title:String, message:String){
        switch self {
        case .selection: return ("取消勾选", "已取消本轮勾选，没有处理文件或退出进程。目标和保留项不变。")
        case .analysis: return ("停止分析", "已停止分析，勾选和保留项不变。")
        case .inspection: return ("停止检查", "已停止这次检查，未更改文件。")
        case .followUp: return ("停止复查", "已停止复查。已完成的操作不会撤销，请核对本轮结果。")
        case .execution: return ("停止处理", "已请求停止处理。已完成的部分请查看回执。")
        case .confirmation: return ("撤回确认", "已撤回本轮确认请求，请重新核对。")
        }
    }
}

/// A comparison is read-only. Keep the two displayed endpoints and the
/// evidence for the disk rows in memory until the user makes a choice.
struct ReserveComparison:Identifiable {
    let id=UUID()
    let goal:SpaceGoal
    let reading:DiskReading
    let stop:Int64
    let full,short:ReserveOffer
    let version:Int,revision:Int
    let tickets:[String:[String]]
    let preference:GoalPreference
    var stageGap:Int64 {stop-reading.free}
    var fullGap:Int64 {goal.gap(reading.free)}
}

/// Only numeric objectives persist. Exclusions, drafts and every ticket are
/// local to this run. No automatic selection as a side effect of a refresh.
final class GoalWorkspace:ObservableObject {
    @Published var terms=GoalTerms.restore()
    @Published var page=0
    @Published var simple=true
    @Published var showInventory=false
    @Published var editing=false
    @Published var draft=ReserveDraft(){didSet{if draft != oldValue{invalidate()}}}
    @Published var protectServices=false
    @Published var protectFiles=false
    @Published var older=false
    @Published private(set) var scope:ReserveItem.Family?
    @Published private(set) var query=""
    func includes(_ row:ReserveItem)->Bool{
        guard let scope else{return true}
        return row.family==scope && row.matches(query)
    }
    func narrow(_ family:ReserveItem.Family?,to text:String){
        let typed=text.trimmingCharacters(in:.whitespacesAndNewlines)
        let next=typed.isEmpty ? nil:family
        guard next != scope || typed != query else{return}
        scope=next
        query=typed
        invalidate()
        guard let next else{return}
        let removed=intent.filter{$0.family==next && !includes($0)}
        if !removed.isEmpty{
            for row in removed{selected[row.id]=nil}
            changes=Array((removed.map{$0.title+" · 筛选后不可见"}+changes).prefix(768))
            notice="筛选已撤下 \(removed.count) 项，清除筛选不会补回。"
        }
    }
    // Undo on the quick page must never lift a hold removed and
    // deliberately re-applied in another view.
    var quickHoldKeys=Set<String>()
    @Published var held=[String:String](){
        didSet{quickHoldKeys.formIntersection(held.keys)}
    }
    @Published var selected=[String:ReserveItem]()
    @Published var changes=[String]()
    @Published var notice:String?
    @Published var diskRows=[ReserveItem]()
    @Published var services=[ReserveItem]()
    @Published var status=ReserveProgress.unavailable
    @Published var advice:String?
    @Published var thinking=false
    @Published var scanningBoth=false
    @Published private(set) var sizing=false
    @Published private(set) var usage:GoalUsageReport?
    @Published private(set) var renderReview:RenderReview?
    @Published private(set) var recentWork=[RecentWork]()
    @Published var renderReceipt:RenderResult?
    @Published var fileTool:FileTool?
    @Published var workProof:WorkProof?
    @Published var workResult:WorkResult?
    @Published var workGeneration:Int?
    @Published private(set) var captures:CaptureDetails?
    @Published private(set) var usageNote:String?
    private var usageRevision:Int?
    private var scanVersion:Int?
    private var scanGoal:SpaceGoal?
    private var lastGoalScan:Date?
    func clearUsage(){
        usage=nil;usageNote=nil;usageRevision=nil;renderReview=nil;recentWork=[]
        workProof=nil;workGeneration=nil;captures=nil
    }
    func inventory(_ model:AppModel,at now:Date=Date())->GoalUsageReport?{
        guard !protectFiles,usageRevision==model.safetyGeneration,
              let reading=model.diskPulse.current, let disk=model.goalMode.session,
              disk.matches(reading,at:now),let usage,
              (0...900).contains(now.timeIntervalSince(usage.scanned_at)) else{return nil}
        return usage
    }
    func currentCache(_ model:AppModel,at now:Date=Date())->Bool{
        guard let plan=model.care.plan,plan.valid(at:now) else{return false}
        return true
    }
    func currentCopies(_ model:AppModel,at now:Date=Date())->Bool{
        guard let plan=model.goalMode.plan,plan.valid(at:now),plan.sound else{return false}
        return true
    }
    func scanLabel(_ model:AppModel)->String{
        if lastGoalScan != nil || currentCache(model) || currentCopies(model){return "重新核实"}
        return "检查可行方案"
    }
    @Published var explanation:String?
    @Published var review=false
    @Published var stage=false
    @Published var allowAdvice=UserDefaults.standard.bool(forKey:"flashGoalAdvice.v1"){
        didSet{UserDefaults.standard.set(allowAdvice,forKey:"flashGoalAdvice.v1");invalidate()}
    }
    private var diskExpiry:Date?
    private var cacheExpiry:Date?
    private var token=UUID()
    private var task:GoalAdvisor.Handle?
    private let send:(GoalAdviceFacts,Bool,@escaping (String?)->Void)->GoalAdvisor.Handle
    init(sender:@escaping (GoalAdviceFacts,Bool,@escaping (String?)->Void)->GoalAdvisor.Handle = {
        GoalAdvisor.request($0,allowed:$1,completion:$2)
    }){send=sender}
    private var facts:GoalAdviceFacts?
    private(set) var revision=0
    // Only an earlier scope, never an approval. Sharing invalidates disk
    // plans, but the next explicit check should not widen a web batch.
    private var priorWeb=[CareChoice]()
    func rememberWebScope(){
        priorWeb=intent.compactMap(\.cache).filter(\.isWeb)
    }
    var webScope:[CareChoice] {
        guard !protectFiles else{return []}
        let current=intent.compactMap(\.cache).filter(\.isWeb)
        let prior=current.isEmpty ? priorWeb:current
        return prior.filter{!denyFiles([$0.path])}
    }
    func checkedWebScope(){priorWeb=[]}
    private var scanToken:UUID?
    private var lastMemory:ReserveProgress?
    private(set) var memoryRebounded=false
    var goal:MemoryGoal?{terms.memory}
    var intent:[ReserveItem] {selected.values.sorted{a,b in
        if a.family != b.family{return a.family.rawValue<b.family.rawValue}
        return a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes
    }}
    var summary:ReserveOffer{selected.values.reduce(into:ReserveOffer()){$0.include($1)}}
    var memoryPick:ReserveItem? {selected.values.first{$0.family == .service}}
    func selectionDetail(diskGap:Int64?,bytes:Int64)->String? {
        if memoryPick != nil {
            return bytes>0 ? "只估算磁盘，内存余量需复测":"内存余量需复测"
        }
        guard bytes>0,let gap=diskGap,gap>bytes else{return nil}
        return "完整目标仍差 "+GoalMath.short(gap-bytes)
    }
    var exclusions:Set<String>{Set(held.keys)}
    func invalidate(){
        revision &+= 1
        token=UUID()
        task?.cancel();task=nil;facts=nil
        if advice != nil {advice=nil}
        if thinking{thinking=false}
    }
    func stop(){
        cancelScan()
        invalidate()
        selected.removeAll()
        checkedWebScope()
        review=false
    }
    func end(){
        stop();clearUsage();lastGoalScan=nil;workResult=nil
        stage=false;stageTarget=nil;terms=GoalTerms();terms.save()
        held=[:];changes=[];notice=nil;explanation=nil
        editing=false;draft=ReserveDraft();memoryRebounded=false
        older=false;services=[];diskRows=[];query="";scope=nil
        protectServices=false;protectFiles=false
        lastMemory=nil;diskExpiry=nil;cacheExpiry=nil
    }
    func diskChanged(_ goal:SpaceGoal?){
        clearUsage()
        checkedWebScope()
        invalidate()
        terms.diskBegan=goal?.began
        terms.save()
        if goal==nil{selected=selected.filter{$0.value.family == .service}}
        stage=false
        diskExpiry=nil;cacheExpiry=nil
    }
    func edit(model:AppModel){
        draft=ReserveDraft.current(model.goalMode.session,goal)
        notice=nil
        editing=true
        invalidate()
        model.resources.cancel()
    }
    func commit(_ model:AppModel,check:Bool=false){
        guard model.canAct,let r=DiskReading.current(),r.volume != nil else{notice="暂时无法核对本机数据卷。";return}
        let m=MemoryReading.current(disk:r)
        let next=draft.diskGoal(r)
        guard (draft.kind == .off || next != nil),next != nil || draft.useMemory,
              !draft.useMemory || GoalMath.required(m.memory,draft.memoryPercent) != nil else{
            notice="请选择至少一项目标。数值需要在容量范围内。";return
        }
        invalidate()
        model.resources.cancel()
        model.safetyGeneration += 1
        model.care.previewOnly()
        let prior=model.goalMode.selected
        if next != model.goalMode.session {
            checkedWebScope()
            model.goalMode.resetTarget(next)
            if next != nil {model.goalMode.recheck(prior,at:r.date,reading:r,samePlan:true)}
            model.goalMode.receipt=nil;model.goalMode.processed=[]
        }
        terms.memory=draft.useMemory ? MemoryGoal(began:r.date,capacity:m.memory,pct:draft.memoryPercent,duration:draft.duration,waitForWork:draft.wait):nil
        terms.diskBegan=next?.began
        terms.save()
        stage=false
        memoryRebounded=false;lastMemory=nil
        model.diskPulse.record(r)
        model.resources.record(m,force:true)
        editing=false
        explanation=nil
        selected.removeAll()
        model.goalMode.selection=[]
        notice="目标已保存。检查和试选都不会清理文件或退出进程。"
        sample(r,model:model,force:true)
        model.resources.refresh()
        if check {examine(model)}
    }
    func beginObservation(_ model:AppModel){
        guard let goal,goal.waitForWork,model.canAct else{return}
        terms.memory=MemoryGoal(began:Date(),capacity:goal.capacity,pct:goal.pct,duration:goal.duration,waitForWork:false,afterWork:true)
        terms.save()
        invalidate();memoryRebounded=false;lastMemory=nil
        model.resources.refresh()
        notice="从现在起复测。若任务恢复，会重新计时。"
    }
    func allowsExit(_ row:ServiceDecision,sample:MemoryReading)->Bool{
        guard !protectServices,held[ReserveItem.serviceKey(row)]==nil,!editing else{return false}
        if let goal{return goal.progress([sample],at:sample.date).mayReview}
        return true
    }
    var endProtectionNotice:String? {
        guard protectFiles || protectServices || !held.isEmpty else{return nil}
        var text="结束后会清除本轮的勾选和保留。长期保护不变。"
        if pausesUnattended {
            text+="\n\n如果之前开启过自动清理，后台可能按原授权继续处理文件。想一直保留，请先添加长期保护。"
        }
        return text
    }
    var pausesUnattended:Bool{protectFiles || held.keys.contains{$0.hasPrefix("file:")}}
    func denyFiles(_ paths:[String])->Bool{
        if protectFiles{return true}
        guard pausesUnattended else{return false}
        let roots=held.keys.filter{$0.hasPrefix("file:")}.sorted()
        for path in paths{
            let value=ReserveItem.fileKey(path)
            if held[value] != nil{return true}
            var parent=(ReserveItem.root(path) as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "/"{
                if held["file:"+parent] != nil{return true}
                parent=(parent as NSString).deletingLastPathComponent
            }
            let prefix=value.hasSuffix("/") ? value:value+"/"
            var low=0,high=roots.count
            while low<high{let mid=(low+high)/2;if roots[mid]<prefix{low=mid+1}else{high=mid}}
            if low<roots.count && roots[low].hasPrefix(prefix){return true}
        }
        return false
    }
    // A ceiling on removals follows this goal through inventory, old
    // single-purpose windows and the cross-category review. nil means stop.
    func limit(_ requested:Int64,session:SpaceGoal?,reading:DiskReading?)->Int64? {
        guard let r=reading,!protectFiles,requested>=0,!editing else{return nil}
        var end=requested
        if let session{
            guard session.matches(r,at:r.date) else{return nil}
            let cap=stage ? min(stageTarget ?? 0,session.target):session.target
            guard cap>0 else{return nil}
            end=requested==0 ? cap:min(cap,requested)
        }
        return end==0 || end>r.free ? end:nil
    }

    func sample(_ r:DiskReading?,model:AppModel,force:Bool=false){
        let now=r?.date ?? Date()
        let disk=model.goalMode.session
        if let g=goal,g.afterWork==true,!g.waitForWork {
            let monitor=model.resources
            let resumed=monitor.serviceRows.contains{let x=$0.sample
                return x.busy || x.childCount>0 || (x.consumers ?? 0)>0
            }
            let unknown=monitor.partial || monitor.latest.map{now.timeIntervalSince($0)>30} != false
            let updated=g.resumed(resumed || unknown)
            if updated != g{
                terms.memory=updated
                terms.save()
                monitor.cancel()
                notice=resumed ? "工作恢复，已撤回退出建议。等收工后重新计时。":"未连续看到工作状态，请等收工后重新复测。"
                invalidate()
            }
        }
        let memory=goal?.progress(model.resources.readings,at:now) ?? .unavailable
        if status != memory {status=memory}
        if let old=lastMemory,case .short=memory,(old == .stable || {if case .observing=old{return true};return false}()){
            memoryRebounded=true
        }
        lastMemory=memory
        var gap=remaining(r,disk)
        if stage,let stageTarget,let r,r.free>=stageTarget {
            gap=0
            if !selected.isEmpty{notice="阶段目标已达，完整目标保留。"}
        }
        if let disk,let r,!disk.matches(r,at:now) {
            notice="数据卷、容量或期限变化，暂停本轮。请重新设置磁盘目标。"
        }
        let work=model.goalMode.plan,cache=model.care.plan
        let currentWork=work.flatMap{$0.valid(at:now) ? $0.expires_at:nil}
        let currentCache=cache.flatMap{$0.valid(at:now) ? $0.expires_at:nil}
        let updating=model.goalMode.phase == .checking || model.care.phase == .checking || model.care.phase == .checkingAgain
        if !updating && (force || diskExpiry != currentWork || cacheExpiry != currentCache){
            diskRows=ReserveItem.catalog(work:work,care:cache,older:older,at:now)
            diskExpiry=currentWork;cacheExpiry=currentCache
            invalidate()
        }
        let tick=ProcessInfo.processInfo.systemUptime
        let fresh=memory.mayReview && !protectServices && !model.resources.partial
            ? ReserveItem.services(model.resources.rows.filter{$0.sample.isFresh(at:now,uptime:tick)},at:now):[]
        if fresh.map(\.ticket) != services.map(\.ticket){services=fresh;invalidate()}
        let renewed=services
        var next=selected
        var drops=[String]()
        if !selected.isEmpty{
            let lookup=Dictionary(uniqueKeysWithValues:(diskRows+renewed).map{($0.id,$0)})
            for old in selected.values{
                let isTask=old.family == .service
                if !isTask && updating && (gap ?? 0)>0 {continue}
                let permitted=isTask ? memory.mayReview && !protectServices:(gap ?? 0)>0 && !protectFiles
                if permitted,held[old.id]==nil,let row=lookup[old.id],old.evidence==row.evidence,
                   (row.copy?.requiresPick != true && old.copy?.requiresPick != true) || row.ticket==old.ticket,
                   old.cache==nil || row.cache?.sameSnapshot(as:old.cache!)==true {
                    next[old.id]=row
                }else {
                    next[old.id]=nil
                    let why=permitted ? (isTask ? "连接、身份或空闲证据变化":"文件变化、过期或未再列出"):"已够用或需要复测"
                    drops.append(old.title+" · "+why)
                    if isTask && permitted{held[old.id]=old.title}
                }
            }
            if !drops.isEmpty || next.contains(where:{$0.value.ticket != selected[$0.key]?.ticket}){
                selected=next
                if !drops.isEmpty{
                    changes=Array((drops+changes).prefix(768))
                    notice="已撤下 \(drops.count) 项，没有补选。可在核对单里查看原因。"
                    model.resources.cancel()
                }
                invalidate()
            }
        }
        if let facts,facts != localFacts(model){invalidate()}
    }
    func remaining(_ reading:DiskReading?,_ goal:SpaceGoal?)->Int64? {
        guard let r=reading,let goal,goal.matches(r,at:r.date) else{return nil}
        return goal.gap(r.free)
    }
    static func firstStage(free:Int64,total:Int64,target:Int64,offered:Int64)->Int64?{
        guard free>=0,free<target,target<=total,offered>0,offered<target-free else{return nil}
        // Prefer a familiar percentage if it fits this verified batch. For
        // larger disks use a smaller, round step. Never move either endpoint.
        let ceiling=free+offered
        for pct in [5,10,15,20,25,30,40,50,60,70,80,90]{
            if let n=GoalMath.required(total,pct),n>free,n<=ceiling{return n}
        }
        let halfway=offered/2
        for unit:Int64 in [1<<30,100_000_000,10_000_000,1_000_000] where halfway>=unit{
            return free+halfway/unit*unit
        }
        return nil
    }
    func milestone(_ model:AppModel,offered:Int64?=nil)->Int64?{
        guard !stage,!protectFiles,let d=model.goalMode.session,let r=model.diskPulse.current,
              d.matches(r,at:r.date) else{return nil}
        let bytes=offered ?? offers(model).0.bytes
        return Self.firstStage(free:r.free,total:r.total,target:d.target,offered:bytes)
    }
    func target(_ model:AppModel)->Int64?{
        if stage{return stageTarget}
        return model.goalMode.session?.target
    }
    private(set) var stageTarget:Int64?
    private var scopedRows:[ReserveItem] {scope==nil ? diskRows:diskRows.filter(includes)}
    private func comparisonTickets(_ rows:[ReserveItem],in full:ReserveOffer,_ short:ReserveOffer)->[String:[String]]{
        var result=[String:[String]]()
        for row in rows where full.keys.contains(row.id) || short.keys.contains(row.id){
            result[row.id]=[row.ticket,String(row.bytes),String(row.cost)]+row.evidence
        }
        return result
    }
    func compareStage(_ model:AppModel)->ReserveComparison?{
        guard model.canAct,!stage,!editing,!protectFiles,!scanningBoth,
              let d=model.goalMode.session,let r=model.diskPulse.current, r.volume != nil,
              d.matches(r,at:r.date) else{return nil}
        let list=scopedRows
        let full=ReserveOffer.choose(list,gap:d.gap(r.free),preference:terms.preference,held:exclusions)
        guard let n=milestone(model,offered:full.bytes) else{return nil}
        let short=ReserveOffer.choose(list,gap:n-r.free,preference:terms.preference,held:exclusions)
        guard short.bytes>=n-r.free else{return nil}
        return ReserveComparison(goal:d,reading:r,stop:n,full:full,short:short,
                                 version:model.safetyGeneration,revision:revision,
                                 tickets:comparisonTickets(list,in:full,short),preference:terms.preference)
    }
    /// Changes of stopping rule may remove old disk choices, never add any.
    private func switchStop(_ n:Int64?,_ model:AppModel){
        let hadFiles=selected.values.contains{$0.family != .service} ||
            !model.goalMode.selection.isEmpty || !model.care.picks.isEmpty
        selected=selected.filter{$0.value.family == .service}
        model.goalMode.selection=[]
        model.goalMode.selectionNote=nil
        model.care.picks=[]
        stageTarget=n
        stage=n != nil
        model.safetyGeneration += 1
        invalidate()
        notice=(stage ? "已采用本轮终点，完整目标保留。":"已切回完整目标。") +
            (hadFiles ? "已清除原文件勾选，请按新终点重新试选。":"没有自动勾选。")
    }
    func restoreFullTarget(_ model:AppModel){
        guard model.canAct,stage,!editing,!scanningBoth else{return}
        switchStop(nil,model)
    }
    @discardableResult func useStage(_ preview:ReserveComparison,_ model:AppModel,reading r:DiskReading?)->Bool {
        let failure="余量、候选或保护状态已变，保留完整目标。请重新比较。"
        guard !stage,!editing,model.canAct,!protectFiles,!scanningBoth,
              let r,r.free>=0,r.free<=r.total,r.volume != nil,
              r.volume==preview.reading.volume,r.total==preview.reading.total,
              let latest=model.diskPulse.current,latest.date<=r.date,latest.volume==r.volume,latest.total==r.total,
              (0...60).contains(r.date.timeIntervalSince(preview.reading.date)),
              model.goalMode.session==preview.goal,preview.goal.matches(r,at:r.date),
              preview.goal.target>preview.stop,preview.stop>preview.reading.free,
              model.safetyGeneration==preview.version,terms.preference==preview.preference,
              revision==preview.revision else{notice=failure;return false}
        if r.free>=preview.stop{
            notice="当前余量已到你比较的阶段终点。完整目标不变，没有执行。"
            return false
        }
        if preview.stop-r.free>preview.short.bytes{
            notice="磁盘余量刚刚下降，距该终点还差 "+GoalMath.short(preview.stop-r.free)+"，超过这份方案的上限 "+Fmt.bytes(preview.short.bytes)+"。完整目标不变，请重新比较。"
            return false
        }
        model.diskPulse.record(r)
        sample(r,model:model)
        let list=scopedRows
        let full=ReserveOffer.choose(list,gap:preview.goal.gap(r.free),preference:terms.preference,held:exclusions)
        let short=ReserveOffer.choose(list,gap:preview.stop-r.free,preference:terms.preference,held:exclusions)
        guard revision==preview.revision,full.keys==preview.full.keys,full.bytes==preview.full.bytes,
              full.bytes<preview.goal.gap(r.free),short.bytes>=preview.stop-r.free,
              short.keys==preview.short.keys,short.bytes==preview.short.bytes,
              comparisonTickets(list,in:full,short)==preview.tickets else{notice=failure;return false}
        switchStop(preview.stop,model)
        return true
    }
    func offers(_ model:AppModel)->(ReserveOffer,ReserveOffer){
        guard !protectFiles,let r=model.diskPulse.current,let need=remaining(r,model.goalMode.session),need>0,let target=target(model) else{return (ReserveOffer(),ReserveOffer())}
        let gap=max(0,target-r.free)
        let excluded=exclusions
        let list=scopedRows
        return (.choose(list,gap:gap,preference:.gentle,held:excluded),
                .choose(list,gap:gap,preference:.few,held:excluded))
    }
    func trySelection(_ model:AppModel){
        guard model.canAct,!editing,let r=DiskReading.current() else{return}
        model.diskPulse.record(r)
        sample(r,model:model)
        let (gentle,few)=offers(model)
        let chosen=terms.preference == .gentle ? gentle:few
        var rows=diskRows.filter{chosen.keys.contains($0.id) && held[$0.id]==nil}
        if scope==nil,let one=services.first(where:{held[$0.id]==nil}){rows.append(one)}
        let previous=scope==nil ? [:]:selected.filter{$0.value.family != scope}
        selected=previous.merging(Dictionary(uniqueKeysWithValues:rows.map{($0.id,$0)})){_,new in new}
        notice=rows.isEmpty ? "当前没有能安全试选的项目。":"已试选 \(rows.count) 项。核对单里可分别决定，尚未执行。"
        invalidate()
    }
    func choose(_ row:ReserveItem,_ pick:Bool){
        guard held[row.id]==nil,(row.family == .service ? !protectServices:!protectFiles) else{return}
        invalidate()
        if row.family == .cache{checkedWebScope()}
        if pick{
            guard includes(row) else{return}
            if row.family == .service,let prior=memoryPick{selected[prior.id]=nil}
            if row.family == .share && summary.shares>=GoalState.maxBatch{notice="本批最多 \(GoalState.maxBatch) 份，请分批复核。";return}
            selected[row.id]=row
        }else{selected[row.id]=nil}
        notice=nil
    }
    func keep(_ row:ReserveItem,_ model:AppModel){
        selected[row.id]=nil
        held[row.id]=row.group.isEmpty || row.group==row.title ? row.title:row.title+" · "+row.group
        if row.family == .share{model.goalMode.selection.remove(row.ticket)}
        if row.family != .service{
            model.safetyGeneration += 1
            if model.care.selected.contains(where:{denyFiles([$0.path])}){model.care.picks=[]}
            let removed=model.disk.selected.filter{denyFiles([$0.path])}.map(\.id)
            model.disk.picks.subtract(removed)
            model.reviewPicks.subtract(model.reviewItems.filter{denyFiles($0.paths)}.map(\.id))
        }
        model.resources.cancel()
        invalidate()
        notice="已保留「\(row.title)」。不会用其他项替代。"
    }
    func unkeep(_ key:String){held[key]=nil;invalidate();notice="已取消本轮保留，仍未勾选。"}
    func setOlder(_ value:Bool,_ model:AppModel){
        checkedWebScope()
        older=value
        sample(DiskReading.current(),model:model,force:true)
    }
    func localFacts(_ model:AppModel)->GoalAdviceFacts{
        var diskGap=remaining(model.diskPulse.current,model.goalMode.session) ?? 0
        var shortRAM=status.mayReview
        let preview=editing || (model.goalMode.session==nil && goal==nil)
        if preview{
            diskGap=model.diskPulse.current.flatMap{d in draft.diskGoal(d)?.gap(d.free)} ?? 0
            shortRAM=false
            if let m=model.resources.current,let room=m.reserve?.upper,let target=GoalMath.required(m.memory,draft.memoryPercent){
                shortRAM=draft.useMemory && target>room
            }
        }
        let both=offers(model)
        let busy=model.resources.serviceRows.contains{let s=$0.sample;return s.busy || s.childCount>0 || (s.consumers ?? 0)>0}
        let balance=model.waterline()
        let rebound=memoryRebounded || model.diskPulse.rapidDrop || (model.resources.traces.first?.lastDelta ?? 0)<(-64*1024*1024) ||
            balance?.lossPerMinute != nil || balance?.tooFast==true
        return GoalAdviceFacts(gap:diskGap>0 || shortRAM,busy:busy,alternatives:!preview && both.0.keys != both.1.keys,rebound:rebound)
    }

    func analyze(_ model:AppModel,reply:((String)->Void)?=nil) {
        invalidate()
        let context=localFacts(model),key=token
        facts=context
        guard allowAdvice else{advice="仅本机建议 · 未开启联网分析";return}
        thinking=true
        task=send(context,allowAdvice){[weak self,weak model] answer in
            guard let self,let model,self.token==key else{return}
            self.task=nil;self.thinking=false
            guard self.allowAdvice,context==self.localFacts(model) else{self.invalidate();return}
            let fallback=BrainSession.live.ticket==nil ? "仅本机建议 · 如需联网，请到「设置 → 大脑」连接":"仅本机建议 · 未取得有效分析"
            let msg=answer.map{"Flash 分析 · "+$0} ?? fallback
            self.advice=msg
            reply?(msg)
        }
    }
}


extension GoalWorkspace {
    func cancelScan(){
        scanToken=nil;scanVersion=nil;scanGoal=nil;scanningBoth=false;sizing=false
    }
    func closePanel(_ model:AppModel){
        if scanningBoth {model.cancelInspection()}
        cancelScan()
        clearUsage()
        invalidate()
    }
    private func mayContinue(_ model:AppModel,token:UUID)->Bool{
        guard scanToken==token,scanningBoth else{return false}
        guard let r=DiskReading.current(),model.canAct,!protectFiles,!editing,
              scanGoal==model.goalMode.session,model.safetyGeneration==scanVersion,
              let session=scanGoal,session.matches(r,at:r.date) else{
            cancelScan();clearUsage()
            notice="目标或保护条件发生变化，检查已暂停。请重新核实。"
            return false
        }
        model.diskPulse.record(r)
        sample(r,model:model,force:true)
        if r.free >= (target(model) ?? session.target){
            cancelScan()
            notice="已达到本轮停止位置，没有追加检查。"
            return false
        }
        return true
    }
    func examine(_ model:AppModel){
        guard model.canAct,let r=DiskReading.current() else{return}
        model.diskPulse.record(r)
        sample(r,model:model,force:true)
        model.resources.refresh()
        guard let gap=remaining(r,model.goalMode.session),gap>0 else{
            notice=goal == nil ? "磁盘已够用，不再寻找清理项。":"正在复测内存。"
            return
        }
        guard !protectFiles,!editing,!scanningBoth else{
            notice="本轮暂不检查文件，内存按目标继续观察。"
            return
        }
        guard let stop=target(model),stop>r.free else{notice="本轮磁盘已到停止位置。";return}
        invalidate()
        let key=UUID()
        scanningBoth=true;scanToken=key
        scanVersion=model.safetyGeneration;scanGoal=model.goalMode.session
        lastGoalScan=r.date
        notice=nil
        clearUsage()
        // For a small request the normal cache / duplicate check is enough.
        // A large gap also needs an independent explanation of occupied space.
        if stop-r.free < (1<<30) {
            model.startCare(CareRequest(goal:.explore,readOnly:true),refresh:true)
            return
        }
        sizing=true
        model.goalMode.phase = .checking
        model.goalMode.failure=nil
        model.inspect("goal-workspace",budget:"180s",as:WorkspaceReview.self){[weak self,weak model] result in
            guard let self,let model else{return}
            model.goalMode.phase = .idle
            self.sizing=false
            guard self.mayContinue(model,token:key) else{return}
            switch result {
            case .success(let checked) where checked.usage.valid(at:Date()):
                self.usage=checked.usage
                self.captures=checked.captures?.checked()
                if let proof=checked.work_audit,proof.valid(at:Date()){
                    self.workProof=proof;self.workGeneration=model.safetyGeneration
                }
                self.recentWork=RecentWork.prominent(checked.recent,total:model.diskPulse.current?.total ?? 0)
                self.usageRevision=model.safetyGeneration
                if checked.renders.valid(checked.usage,at:Date()){
                    self.renderReview=checked.renders
                }else{
                    self.usageNote="本次未能完整核对渲染记录，已保留原帧。"
                }
            default:self.usageNote="工作区占用没能核实，其他检查继续。"
            }
            model.startCare(CareRequest(goal:.explore,readOnly:true),refresh:true)
        }
    }
    func careChecked(_ model:AppModel){
        guard let pending=scanToken,scanningBoth else{return}
        DispatchQueue.main.async{[weak self,weak model] in
            guard let self,let model,self.mayContinue(model,token:pending) else{return}
            model.inspectGoal(refresh:true,joint:true)
            if model.goalMode.phase != .checking {self.cancelScan()}
        }
    }
    func deselect(_ family:ReserveItem.Family){
        if family == .cache{checkedWebScope()}
        selected=selected.filter{$0.value.family != family}
        invalidate()
        notice="已取消"+family.title+"勾选。其他类别的选择不变。"
    }
    func reviewed(_ family:ReserveItem.Family,shown:[String])->Bool{
        !shown.isEmpty && Set(shown).count==shown.count &&
            shown==intent.filter{$0.family==family}.map(\.ticket)
    }
    func perform(_ family:ReserveItem.Family,model:AppModel,shown:[String]){
        let request=intent.filter{$0.family==family},version=revision
        review=false
        guard reviewed(family,shown:shown) else{
            notice="可复核的项目已变化，请重新核对。没有执行。"
            return
        }
        // Re-read plans after the review sheet has closed. A different or
        // smaller set requires another look instead of silently proceeding.
        DispatchQueue.main.async{[weak self,weak model] in
            guard let self,let model else{return}
            guard model.canAct,self.revision==version,
                  !request.isEmpty,let disk=DiskReading.current() else{
                self.notice="读数或核对范围已变化。没有开始处理，请重新检查。";return
            }
            model.diskPulse.record(disk)
            self.sample(disk,model:model)
            let current=self.intent.filter{$0.family==family}
            guard request.map(\.ticket)==current.map(\.ticket),version==self.revision,
                  current.allSatisfy({self.held[$0.id]==nil}) else{
                self.notice="复核条件发生了变化，已退回清单。";return
            }
            if family == .service{
                guard current.count==1,let live=current.first?.service,
                      self.status.mayReview,live.eligible,!model.resources.partial else{return}
                // The resource panel owns its modal and observes key-window
                // changes. Opening it is not approval to close this service.
                model.resources.focus=live.id
                model.resources.filter=2
                model.onResources?(0)
                model.resources.notice="请核对这次启动的身份和恢复代价。仍需点「复核退出」。"
                return
            }
            guard let session=model.goalMode.session,session.matches(disk,at:disk.date),
                  let stop=self.target(model),stop<=session.target,stop>disk.free else{
                self.notice="已够用或磁盘读数发生变化。没有处理文件。";return
            }
            let tickets=Set(current.map(\.ticket))
            self.notice="核对条件已变化。没有执行，请重新检查。"
            sheaf: switch family{
            case .share:
                guard let plan=model.goalMode.plan,plan.valid(at:disk.date),plan.sound else{break sheaf}
                model.goalMode.selection=tickets
                model.confirmGoalSharing(limit:stop,round:version)
                model.goalMode.selection=[]
            case .cache:
                guard let cache=model.care.plan,cache.valid(at:disk.date) else{break sheaf}
                model.care.request=CareRequest(goal:.floor(stop))
                model.care.webOnly30=self.older
                model.care.target=stop
                model.care.picks=tickets
                guard Set(model.care.pending(at:Date()).map(\.id))==tickets else{
                    model.care.previewOnly()
                    self.notice="可复核的缓存已变化，先重新查找。";return
                }
                model.confirmCare(bound:session,round:version)
                if model.care.phase == .idle{model.care.previewOnly()}
            case .service:return
            }
            if model.goalMode.applying || model.care.phase == .applying{
                self.notice="只处理本次确认的类别，其他项目仍需单独复核。"
                if family == .share{self.rememberWebScope()}
                if family == .cache{self.checkedWebScope()}
                for row in current{self.selected[row.id]=nil}
                self.invalidate()
            }
        }
    }
    func explain(_ model:AppModel,comparing pair:(ReserveOffer,ReserveOffer)?=nil)->String{
        let d=model.goalMode.session,r=model.diskPulse.current
        let (a,b)=pair ?? offers(model)
        let pick=terms.preference == .gentle ? a:b
        var lines=[String]()
        if let n=remaining(r,d){
            if n==0{lines.append("磁盘已够用，不再追加处理。")}
            else if stage,let r,let stageTarget,r.free>=stageTarget{
                lines.append("本阶段已达标。完整目标还差 "+GoalMath.short(n)+"，本轮先停。")
            }
            else if protectFiles{lines.append("已暂停文件处理，完整目标保留。")}
            else if !currentCache(model) && !currentCopies(model){
                lines.append("还没有有效清单。先检查可用方案，才能估算能补上多少。")
            }
            else if pick.bytes==0{lines.append("本轮可选项尚不能补上 "+GoalMath.short(n)+" 的磁盘缺口。")}
            else if n>pick.bytes{lines.append("即使能省下全部预计空间，完整目标仍差 "+GoalMath.short(n-pick.bytes)+"。")}
            else{lines.append("按上限估算有机会达标。其他程序也在写入，每步后以实测为准。")}
        }
        if goal != nil{
            if status.mayReview{
                if memoryRebounded{lines.append("内存余量再次下降，请先复测当前负载。")}
                else if protectServices{lines.append("已按你的要求保留正在运行的服务。")}
                else if model.resources.partial{lines.append("仅看到部分进程，先保留运行中的任务。")}
                else if model.resources.latest.map({(0...25).contains(Date().timeIntervalSince($0))}) != true{lines.append("进程情况待核实，先保留当前工作。")}
                else if services.isEmpty{lines.append("暂无可安全建议退出的服务，收工后再测。")}
                else if services.allSatisfy({held[$0.id] != nil}){lines.append("可复核的服务已全部保留，本轮不会再选。")}
                else{lines.append("内存只复核一个空闲服务，再看实测余量。")}
            }else{lines.append("内存"+status.label+"。")}
        }
        if a.keys != b.keys{lines.append("两种选法的影响不同，切换偏好可对比。")}
        return lines.isEmpty ? "先确认目标。检查和试选都不会改动文件。":lines.joined()
    }
}


extension AppModel {
    /// Every entry point that ends a goal also clears this run's protection.
    /// An explicit stop stays immediate, even if ending the goal is declined.
    @discardableResult func finishReserveGoal()->Bool {
        stopKeeper()
        if keeper.running{
            objectives.notice="正在停止守护，收到处理回执后可结束目标。"
            return false
        }
        if let text=objectives.endProtectionNotice {
            let version=safetyGeneration,held=objectives.held
            let warning = NSAlert(review: "结束目标并解除本轮保护？",
                cancel: "继续保留", action: "解除本轮保护并结束", risk: .destructive)
            warning.informativeText=text
            guard warning.confirmed(activate:true),version==safetyGeneration,
                  held==objectives.held,objectives.endProtectionNotice==text,canAct else{return false}
        }
        clearCleanupSelections()
        goalMode.resetTarget(nil)
        objectives.end()
        safetyGeneration += 1
        return true
    }
}
