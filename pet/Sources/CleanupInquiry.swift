import Combine
import AppKit
import Foundation
import SwiftUI

/// The card carries no selected IDs. Tapping a recommendation always opens
/// the appropriate local review. Its rank never changes someone's choices.
struct CleanupLead:Identifiable {
    enum Destination {
        case caches([CareChoice]), later, watch([CareHold]), twins, group(WorkEvidence.Row), source(CoachSource)
    }
    let id,title,note:String
    let bytes:Int64
    let dish:WhaleDish
    let fact:CleanupQuestion.Fact
    let destination:Destination

    static func build(caches:[CareChoice],deferred:[CareHold],twins:[TwinPreview.Group],
                      work:[WorkEvidence.Row],other:[CoachSource])->[Self] {
        var result=[Self]()
        for (kind,impact,title,note) in [
            (CleanupQuestion.Kind.cache,"local","本地可重建的缓存","下次打开可能稍慢。"),
            (.compile,"compile","编译与渲染缓存","重建要花时间，保留原工程和画面。"),
            (.network,"network","需重新联网加载的缓存","正在出差或准备离线使用时，先保留。")
        ] {
            let group=caches.filter{$0.impact==impact}
            guard let first=group.first else{continue}
            let bytes=group.reduce(Int64(0)){$0+$1.bytes}
            result.append(Self(id:"cache:"+impact,title:title,note:"\(group.count) 处 · "+note,
                bytes:bytes,dish:first.dish,fact:.init(kind,bytes:bytes,files:group.count),destination:.caches(group)))
        }
        let wait=deferred.filter{$0.rule=="renewable" && $0.retry_after != nil && $0.bytes>0 && $0.bytes<=1<<50}
        if !wait.isEmpty && wait.count<=32 {
            let bytes=wait.reduce(Int64(0)){$0+$1.bytes}
            result.append(Self(id:"watch",title:"近期还在变化的缓存",note:"这 \(wait.count) 处先保留。等工作停下来，再按闲置规则复核。",
                bytes:bytes,dish:.brownie,fact:.init(.renewable,bytes:bytes,files:wait.count,recent:true),destination:.watch(wait)))
        }
        if !twins.isEmpty {
            let bytes=twins.reduce(Int64(0)){$0+$1.bytes},count=twins.reduce(0){$0+$1.originals.count}
            result.append(Self(id:"twins",title:"\(count) 份重复下载已暂存",note:"原位置有相同内容。核对保留件后，可以一次处理选中的暂存副本。",
                bytes:bytes,dish:.twins,fact:.init(.staged,bytes:bytes,files:count,unchanged:twins.map(\.days).min()),destination:.twins))
        }
        var used=Set(work.map{ReserveItem.root($0.path)})
        for row in work {
            result.append(Self(id:row.id,title:row.title,note:row.label,bytes:row.private_bytes,dish:row.dish,
                fact:row.fact,destination:.group(row)))
        }
        for row in other where !row.changing && row.priority>0 && row.bytes>=16<<20 {
            let kind:CleanupQuestion.Kind
            switch row.kind {
            case "build":kind = .build
            case "workspace":kind = .workspace
            case "deps":kind = .dependencies
            default:continue
            }
            let directory=ReserveItem.root(row.path)
            guard !used.contains(where:{$0==directory || directory.hasPrefix($0+"/") || $0.hasPrefix(directory+"/")}) else{continue}
            used.insert(directory)
            result.append(Self(id:"source:"+row.id,title:row.label,note:row.reason,bytes:row.bytes,dish:row.dish,
                fact:.init(kind,bytes:row.bytes,files:row.files,recent:row.recent>0),destination:.source(row)))
        }
        if let largest=deferred.filter({$0.rule != "renewable"}).max(by:{$0.bytes<$1.bytes}) {
            result.append(Self(id:"later",title:largest.title,note:largest.reason,bytes:largest.bytes,dish:.latte,
                fact:.init(.deferred,bytes:largest.bytes,files:1),destination:.later))
        }
        // The first page samples different evidence types; the remaining
        // groups stay available. Never add up overlapping inventories.
        var kinds=Set<CleanupQuestion.Kind>(),first=[Self](),more=[Self]()
        for row in result {
            if kinds.insert(row.fact.kind).inserted {first.append(row)}
            else {more.append(row)}
        }
        return first+more
    }
    // Rank evidence within the user's current scope only. An opportunity
    // with a file review always precedes a large but unverified inventory.
    static func local(_ rows:[Self],preference:CleanupQuestion.Preference)->[Self] {
        func priority(_ item:Self)->Int {
            switch item.destination {
            case .caches:
                if preference == .space {return 0}
                switch item.fact.kind {case .cache:return 0;case .network:return 4;default:return 2}
            case .twins:return preference == .space ? 0:1
            case .watch:return preference == .effort ? 1:3
            case .later:return 9
            case .source:return item.fact.recent ? 8:6
            case .group(let g):
                if g.recent>0 || g.days==0 {return 8}
                if g.numbered>0 || g.kind == .series {return 7}
                if g.kind == .copies {return 5}
                return 6
            }
        }
        let sorted=rows.enumerated().sorted{lhs,rhs in
            let a=lhs.element,b=rhs.element
            let pa=priority(a),pb=priority(b)
            if pa != pb {return pa<pb}
            if preference == .space && a.bytes != b.bytes{return a.bytes>b.bytes}
            return lhs.offset<rhs.offset
        }.map(\.element)
        var seen=Set<CleanupQuestion.Kind>(),early=[Self](),tail=[Self]()
        for row in sorted {
            if seen.insert(row.fact.kind).inserted{early.append(row)}else{tail.append(row)}
        }
        return early+tail
    }

    func subtitle(for call:CleanupQuestion.Call?)->String {
        guard let call else{return note}
        switch destination {
        case .group,.source: return call.title+" · "+note
        default: return call.title
        }
    }
    var amount:String {
        switch destination {
        case .caches,.twins:return "待复核 "+Fmt.bytes(bytes)
        default:return "占用 "+Fmt.bytes(bytes)
        }
    }
    var localAdvice:String {
        switch destination {
        case .group(let row):
            if row.numbered>0 {return "留好原帧"}
            if row.recent>0 || row.days==0 {return "先观察"}
            if row.kind == .copies {return "对照路径"}
            return "核对版本"
        case .source:return "看看用途"
        case .later:return "先保留"
        case .watch:return "可以交给规则"
        case .caches,.twins:return "可复核"
        }
    }
}

final class CleanupInquiry:ObservableObject {
    enum Phase {case idle, twins, locations, work, applying}
    @Published private(set) var phase=Phase.idle
    @Published private(set) var progress=InspectionStage()
    @Published private(set) var twins:TwinPreview?
    @Published private(set) var evidence:WorkEvidence?
    @Published private(set) var leads=[CleanupLead]()
    @Published private(set) var hidden=Set<String>()
    @Published private(set) var issue:String?
    @Published private(set) var receipt:String?
    @Published private(set) var limited=false
    @Published private(set) var folder:String?
    @Published private(set) var thinking=false
    @Published private(set) var analysis:String?
    @Published private(set) var calls=[String:CleanupQuestion.Call]()
    @Published private(set) var selected=Set<String>()
    @Published private(set) var stopping=false
    @Published var focus:String?
    @Published var expanded=false
    @Published private(set) var preference:CleanupQuestion.Preference = .effort
    private let environment:GoalAdvisor.Environment?
    init(environment:GoalAdvisor.Environment?=nil) {self.environment=environment}
    private var access:AnyCancellable?
    private var task:InspectionTask?
    private var advisor:PriorityAnalysis?
    private var questionID=UUID()
    private var answerContext:CleanupQuestion.Context?
    private var start=Date.distantPast
    private var safety=0,revision=0
    private var volume:String?
    private var locations:CoachReport?
    private var originalOrder=[CleanupLead]()
    private var previousReview=false
    private var entered=false
    private var bound=false
    private var previous=[String]()
    private weak var owner:AppModel?
    private weak var coach:CleanupCoach?
    var busy:Bool {phase != .idle}
    var applying:Bool {phase == .applying}
    var visible:[CleanupLead]{leads.filter{!hidden.contains($0.id)}}
    var current:CleanupLead? {visible.first{$0.id==focus} ?? visible.first}
    // The disclosure freezes the entire visible scope, already ordered by size.
    var batch:[CleanupLead] {Self.page(visible,focus:current?.id)}
    static func page(_ choices:[CleanupLead],focus:String?) -> [CleanupLead] {
        choices.filter{$0.bytes>0}.sorted{a,b in
            if a.bytes != b.bytes{return a.bytes>b.bytes}
            if a.id==focus && b.id != focus{return true}
            if b.id==focus && a.id != focus{return false}
            return a.id<b.id
        }
    }
    var hasHeld:Bool {!(twins?.held.isEmpty ?? true)}
    var subtitle:String {
        if applying{return "仅处理你确认的暂存副本"}
        if busy{return "本机核对中，文件留在原处"}
        if receipt != nil{return "处理回执"}
        let fromAI=current.flatMap{calls[$0.id]} != nil
        let source=fromAI ? "DeepSeek 判断 · "+preference.title:"本机建议"
        return source + (limited ? " · 仅部分结果":"") + (fromAI ? "":" · 占用不等于可清理量")
    }
    static func canRead(_ model:AppModel)->Bool {
        !model.objectives.pausesUnattended && !model.manualReviewOutsideCare &&
            model.care.picks.isEmpty && model.guardChannel == nil && model.canAct
    }

    func open(_ model:AppModel,_ guide:CleanupCoach,folder:String?=nil) {
        guard !entered else{return}
        entered=true;owner=model;coach=guide;model.cleanupInquiry=self
        previousReview=model.reviewingCoachChoices
        model.reviewingCoachChoices=true
        run(folder:folder)
    }
    func leave(){
        entered=false
        cancelAI()
        if !applying {
            if busy {stop()}
            if owner?.cleanupInquiry===self {owner?.cleanupInquiry=nil;owner?.reviewingCoachChoices=previousReview}
            clear()
        } else {stop()}
    }
    func clear(){
        cancelAI()
        twins=nil;evidence=nil;locations=nil;leads=[];originalOrder=[];hidden=[];previous=[];selected=[]
        bound=false;focus=nil;expanded=false;issue=nil;limited=false;analysis=nil
    }
    private func matches(_ model:AppModel,at now:Date)->Bool {
        guard entered,bound,model.safetyGeneration==safety,model.objectives.revision==revision,
              !model.objectives.pausesUnattended,!model.manualReviewOutsideCare,model.care.picks.isEmpty,
              let volume,DiskReading.current()?.volume==volume,
              now>=start,now.timeIntervalSince(start)<900 else{return false}
        return twins?.valid(now) ?? true
    }
    @discardableResult func refresh()->Bool {
        guard !applying,let model=owner,entered,bound else{return false}
        let now=Date()
        guard matches(model,at:now) else{
            if busy{stop()}
            clear();issue="保护、时间或磁盘状态有变化。请重新核对，未处理文件。"
            return false
        }
        if !busy && ((leads.contains{$0.id.hasPrefix("cache:") || $0.id=="later" || $0.id=="watch"}) && coach?.plan?.valid(at:now) != true) {
            cancelAI()
            originalOrder.removeAll{$0.id.hasPrefix("cache:") || $0.id=="later" || $0.id=="watch"}
            leads=CleanupLead.local(originalOrder,preference:preference)
            let surviving=Set(leads.map(\.id))
            hidden.formIntersection(surviving);previous.removeAll{!surviving.contains($0)}
            analysis="缓存清单已过期，重新检查后再核对。"
        }
        if let answerContext,answerContext != .current(model) {
            cancelAI()
            leads=CleanupLead.local(originalOrder,preference:preference)
            analysis="连接或目标有变化，现在显示本机建议。"
        }
        return true
    }
    func run(folder:String?=nil){
        guard folder?.isEmpty != true,let model=owner,entered,!busy,!thinking,Self.canRead(model),let mount=DiskReading.current()?.volume else{
            issue="另有清单或保护正在生效。先处理当前选择，文件不会变动。";return
        }
        clear();receipt=nil
        self.folder=folder
        volume=mount;safety=model.safetyGeneration;revision=model.objectives.revision;start=Date();bound=true
        guard let lease=model.reserveInspection(cancel:{[weak self] in self?.stop()}) else{return}
        access=lease
        if folder != nil {readWork();return}
        let check=begin(.twins)
        ForageCLI.shared.inspect("coach-twins",budget:"35s",task:check,as:TwinPreview.self){[weak self] result in
            guard let self,self.resume(check) else{return}
            if case .success(let preview)=result,preview.valid(Date()) {
                self.twins=preview;self.limited=preview.limited
            } else {self.failed("暂存副本")}
            self.readSources()
        }
    }
    private func begin(_ phase:Phase)->InspectionTask {
        self.phase=phase;progress=InspectionStage();stopping=false
        let check=InspectionTask();task=check
        check.report={ [weak self,weak check] stage in
            guard let self,self.task===check,check != nil else{return}
            self.progress=stage
        }
        return check
    }
    private func resume(_ check:InspectionTask)->Bool {task===check && refresh()}
    private func failed(_ part:String){
        limited=true
        issue=(issue ?? "")+part+"未核实，已保留。"
    }
    private func readSources(){
        let check=begin(.locations)
        ForageCLI.shared.inspect("coach-sources",budget:"7s",task:check,as:CoachReport.self){[weak self] result in
            guard let self,self.resume(check) else{return}
            if case .success(let v)=result,v.valid(Date()) {self.locations=v;self.limited=self.limited || v.limited}
            else{self.failed("其他工作目录")}
            self.summarize()
            self.readWork()
        }
    }
    private func readWork(){
        let check=begin(.work)
        ForageCLI.shared.inspect("coach-review",budget:"85s",pickedFolder:folder,task:check,as:WorkEvidence.self){[weak self] result in
            guard let self,self.resume(check) else{return}
            if case .success(let value)=result,value.valid(Date(),under:self.folder) {
                self.evidence=value;self.limited=self.limited || value.limited
            } else if self.folder != nil {
                self.limited=true;self.issue="无法核实这个位置。请选择个人目录下具体的本地工作文件夹，避开云盘、保护区和链接。"
            } else {self.failed("工作文件")}
            self.doneReading()
        }
    }
    private func summarize(){
        guard let model=owner,let coach else{return}
        let now=Date()
        let choices=folder==nil && !coach.folded ? coach.items(model,at:now).filter{coach.draft.includes($0)}:[]
        let delayed=folder==nil ? coach.plan?.coachDeferred(at:now) ?? []:[]
        let sources=CoachOrder.suggested.list((locations?.sources ?? []).filter{!model.objectives.denyFiles([$0.path])})
        let groups=(evidence?.groups ?? []).filter{!model.objectives.denyFiles([$0.path])}
        let verified=(twins?.choices ?? []).filter{!model.objectives.denyFiles($0.paths)}
        leads=CleanupLead.build(caches:choices,deferred:delayed,twins:verified,work:groups,other:sources)
        originalOrder=leads
        leads=CleanupLead.local(leads,preference:preference)
    }
    private func doneReading(){
        task=nil;phase = .idle;access=nil
        summarize()
    }
    func stop(){
        guard let task else{return}
        if applying {stopping=true;task.stop();return}
        task.stop();limited=true;doneReading()
        issue="已停止，文件没有变动。"
    }
    func next(){
        guard !busy,!thinking,let item=current,refresh() else{return}
        selected=[];previous.append(item.id);hidden.insert(item.id);focus=nil
        // A hidden row cannot join another batch. Undo may show the old
        // advice again only while the original context is still valid.
        questionID=UUID()
        if !calls.isEmpty {analysis=visible.contains{calls[$0.id] != nil} ? "本轮已跳过这组，其余建议保留。":nil}
    }
    func undo(){
        guard !busy,!thinking,refresh(),let last=previous.popLast() else{return}
        selected=[];questionID=UUID();hidden.remove(last);focus=last
        if !calls.isEmpty {
            analysis=calls[last] != nil ? "已撤回跳过，沿用上次判断。":"这组使用本机建议，没有再次发送。"
        }
    }
    func show(_ item:CleanupLead){
        guard !busy,!thinking,refresh(),visible.contains(where:{$0.id==item.id}) else{return}
        if focus != item.id {selected=[]}
        focus=item.id;expanded=false
    }
    func localOnly(_ requested:CleanupQuestion.Preference?=nil){
        guard !busy,selected.isEmpty else{return}
        cancelAI()
        if let requested {preference=requested}
        leads=CleanupLead.local(originalOrder,preference:preference);focus=nil
        analysis="仅用本机建议 · "+preference.title
    }
    @discardableResult func interrupt() -> String {
        if receipt != nil {return "这次处理已结束，结果请看处理回执。"}
        if applying {
            stop()
            return "已请求停止后续处理。处理过的部分会保留回执。"
        }
        if busy {stop()}
        clear()
        let message="已停止检查并撤销本轮选择，没有处理文件。"
        issue=message
        return message
    }
    func cancelAI(){
        questionID=UUID();answerContext=nil;advisor?.cancel();advisor=nil;thinking=false;calls=[:];analysis=nil
    }
    // Captured when the disclosure opens, not when a result arrives.
    // Only anonymous facts enter the request. No replacement groups.
    struct Offer:Equatable,Identifiable {
        var id:UUID {generation}
        let generation:UUID
        let credential:UUID?
        let ids:[String]
        let facts:[CleanupQuestion.Fact]
        let partial,gap:Bool
        let batches:Int
    }
    func offer()->Offer? {
        guard let model=owner,!busy,!thinking,selected.isEmpty,refresh(),Self.canRead(model),!visible.isEmpty else{return nil}
        let rows=batch
        guard !rows.isEmpty,let pages=WorkBatch.partition(rows.map(\.fact)) else{return nil}
        return Offer(generation:questionID,credential:BrainSession.live.ticket,ids:rows.map(\.id),
            facts:rows.map(\.fact),partial:limited || visible.count>rows.count,gap:Self.goalGap(model),batches:pages.count)
    }
    func judge(_ preference:CleanupQuestion.Preference,approved:Offer?){
        guard !busy,!thinking,selected.isEmpty,refresh(),let model=owner,Self.canRead(model),!visible.isEmpty else{return}
        guard let approved,approved==offer(),approved.credential != nil || environment != nil else{
            localOnly(preference)
            analysis="清单或连接已变化，未发送。请重新查看。"
            return
        }
        cancelAI();self.preference=preference
        let shown=batch
        guard let plan=PriorityPlan(shown.map({.init(key:$0.id,bytes:$0.bytes,fact:$0.fact)}),
                                   partial:approved.partial,preference:preference),
              plan.pages.count==approved.batches else{return}
        let current=questionID,context=CleanupQuestion.Context.current(model)
        let env=environment ?? GoalAdvisor.batchEnvironment(.live,live:true)
        guard BrainConfig.permits(env.budget(),spent:env.spent(),estimate:plan.maximum) else{
            analysis="剩余预算不足以覆盖全部批次，未发送。";return
        }
        thinking=true;expanded=false
        let run=PriorityAnalysis(plan:plan,gap:approved.gap,env:env){[weak self,weak model] in
            guard let self,let model,self.questionID==current,self.matches(model,at:Date()),
                  Self.canRead(model),context == .current(model),self.selected.isEmpty else{return false}
            return self.batch.map(\.id)==approved.ids
        }
        advisor=run
        run.start{[weak self,weak model] run in
            guard let self,self.questionID==current else{return}
            if run.active{self.analysis=run.progress;return}
            self.thinking=false;self.advisor=nil
            guard self.refresh(),let model,Self.canRead(model),context == .current(model),
                  self.questionID==current,self.selected.isEmpty,self.batch.map(\.id)==approved.ids else{
                if self.questionID==current{self.analysis="状态有变化，这次只保留本机建议。"}
                return
            }
            let map=Dictionary(uniqueKeysWithValues:shown.map{($0.id,$0)})
            let calls=Dictionary(uniqueKeysWithValues:run.picks.map{($0.id,$0.call)})
            let ranked=run.picks.compactMap{map[$0.id]}
            self.answerContext=context;self.calls=calls
            self.leads=ranked+self.originalOrder.filter{calls[$0.id]==nil}
            self.focus=ranked.first?.id;self.analysis=run.summary
        }
    }
    static func goalGap(_ model:AppModel)->Bool {
        guard let goal=model.goalMode.session,let read=DiskReading.current() else{return false}
        return goal.matches(read,at:read.date) && goal.gap(read.free)>0
    }
    // Only this explicit local tap may narrow the current draft. No
    // other category, new path or expired recovery ID is auto-selected.
    func narrow(_ rows:[CareChoice])->Bool {
        guard !busy,!thinking,refresh(),let model=owner,let coach,Self.canRead(model),
              model.coachResume==nil,!rows.isEmpty else{return false}
        let all=coach.items(model,at:Date())
        let wanted=Set(rows.map(\.id))
        guard wanted.count==rows.count,Set(all.filter{coach.draft.includes($0)}.map(\.id)).isSuperset(of:wanted) else{return false}
        var proposed=coach.draft
        for item in all where !wanted.contains(item.id) {proposed.set(item,on:false,in:all)}
        if let first=rows.first{proposed.set(first,on:true,in:all)}
        guard Set(all.filter{proposed.includes($0)}.map(\.id))==wanted else{return false}
        coach.draft=proposed
        return true
    }
    func mark(_ row:TwinPreview.Group,_ on:Bool) {
        guard !busy,!thinking,refresh(),let model=owner,model.coachResume==nil,Self.canRead(model),
              current?.id=="twins",twins?.choices.contains(row)==true,!model.objectives.denyFiles(row.paths) else{return}
        if on{selected.insert(row.id)}else{selected.remove(row.id)}
    }
    func toggleAll(){
        guard !busy,!thinking,refresh(),let model=owner,Self.canRead(model),model.coachResume==nil,current?.id=="twins",let twins else{return}
        let allowed=twins.choices.filter{!model.objectives.denyFiles($0.paths)}
        selected=selected.count==allowed.count ? []:Set(allowed.map(\.id))
    }
    private func activeSelection(_ model:AppModel)->[TwinPreview.Group] {
        guard Self.canRead(model),model.coachResume==nil,model.stomachReady,!model.keeper.enabled,
              !thinking,!busy,current?.id=="twins",matches(model,at:Date()) else{return []}
        return twins?.chosen(selected,now:Date()){!model.objectives.denyFiles($0)} ?? []
    }

    // Never route destructive work through a model or a Finder selection.
    func confirm(){
        guard let model=owner,refresh() else{return}
        let rows=activeSelection(model)
        guard !rows.isEmpty else {issue="当前有其他选择或状态已变。请先重新核对。";return}
        let count=rows.reduce(0){$0+$1.originals.count},bytes=rows.reduce(Int64(0)){$0+$1.bytes}
        let kept=Set(rows.map{ReserveItem.fileKey($0.keep)}).count
        let alert = NSAlert(review: "永久删除这 \(count) 份暂存副本？",
            action: "永久删除所选副本", risk: .destructive)
        alert.informativeText="将删除所选 \(rows.count) 组的暂存副本（\(Fmt.bytes(bytes))）。原位置的 \(kept) 份保留件不动。删除后不能从鲸鱼娘恢复。复核时发现变化会停下，不会增选其他文件。"
        let ids=rows.map(\.id)
        model.agent.execute(AgentSubject(.cleanup,.clear,ids),valid:{
            guard self.activeSelection(model)==rows else{
                self.clear();self.issue="状态变化，未处理。请重新核对。"
                return false
            }
            return true
        },confirm:{alert.confirmed()}){work in
            guard let lease=model.reserveInspection(cancel:{[weak self] in self?.stop()}) else{return model.agent.record(work,.preserved)}
            access=lease
            model.working=true
            model.safetyGeneration+=1
            let op=begin(.applying)
            let command=["--ids",ids.joined(separator:","),"--accept",TwinPreview.consent]
            ForageCLI.shared.inspect("coach-clear-twins",budget:"120s",options:command,task:op,as:TwinOutcome.self){[self,model] result in
                task=nil;phase = .idle;access=nil;model.working=false;model.safetyGeneration+=1
                var message="未取得完整回执，可能只处理了一部分。请到胃里核对，不要重复操作。"
                if case .success(let r)=result,let text=r.summary(for:rows){
                    model.agent.record(work,r.files==0 ? .preserved:r.skipped>0 ? .partial:.reported)
                    message=text
                }else{model.agent.record(work,.unknown)}
                clear();self.receipt=message
                model.objectives.notice=message
                if !entered && model.cleanupInquiry===self {model.cleanupInquiry=nil;model.reviewingCoachChoices=previousReview}
                model.refreshAll()
            }
        }
    }
}
