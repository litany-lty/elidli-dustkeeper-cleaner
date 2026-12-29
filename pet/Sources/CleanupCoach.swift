import Combine
import AppKit
import Foundation
import SwiftUI

// Local explanations have no action ID. Never use a folder, its age or its
// size as a cleanup selector, and never send these details to the chat model.
struct CoachSource: Decodable, Identifiable, Equatable {
    let kind, label, folder, reason, cost: String
    let bytes, recent, cold: Int64
    let files: Int
    let limited,changing: Bool
    let formats:[String:Int64]
    let identity:String
    var mainFormats:String? {
        let visible=formats.filter{$0.key != "other" && $0.value>0}
            .sorted{a,b in a.value != b.value ? a.value>b.value:a.key<b.key}
        let pieces=visible.prefix(2).compactMap{key,n in VolumeInventory.formats[key].map{$0+" "+Fmt.bytes(n)} }
        return pieces.isEmpty ? nil:pieces.joined(separator:"　")
    }
    var sensitiveContents:Bool{
        ["source","model","database","disk","pack"].contains{(formats[$0] ?? 0)>0}
    }
    var priority:Int {
        guard !changing,kind != "runtime",!sensitiveContents else{return 0}
        if cold>0 && recent==0 {return kind=="cache" || kind=="build" || kind=="deps" ? 4:3}
        if cold>0{return 2}
        return 1
    }
    // A scope narrows an existing menu. It never supplies a path to the engine.
    func includes(_ item:Candidate)->Bool{
        let base=path.precomposedStringWithCanonicalMapping
        guard !item.paths.isEmpty,item.kind != "duplicate",item.keep_path==nil else{return false}
        return item.paths.allSatisfy{entry in
            let p=entry.precomposedStringWithCanonicalMapping
            guard p==base || p.hasPrefix(base+"/") else{return false}
            let parts=p.dropFirst().split(separator:"/",omittingEmptySubsequences:false)
            return !parts.contains(where:{$0=="." || $0==".." || $0.isEmpty})
        }
    }
    var workQuery:String?{
        let parts=folder.split(separator:"/")
        guard !folder.hasPrefix("."),let i=parts.lastIndex(of:"work"),i>0,i+1<parts.count else{return nil}
        let work=parts.prefix(i+2).joined(separator:"/")
        return work.hasPrefix("Documents/") ? String(work.dropFirst("Documents/".count)):"~/"+work
    }
    var guidance:String{
        if changing{return "检查时这里仍在写入，先让应用用完。"}
        if kind=="runtime" {return "应用可能依赖这里的模型或离线数据，建议先保留。"}
        if sensitiveContents{return "里面有源资产、数据文件或模型，建议保留原件。"}
        switch kind{
        case "workspace":return workQuery==nil ? "先留好最终成果，临时目录里也可能有唯一的工作底稿。":"先找已交付的作品，把试作和后续还要编辑的工程分开看。"
        case "frames":return "成片不一定能还原原帧。重剪前先保留这些画面。"
        case "deps":return "先核对能重新安装的依赖。未提交的本地改动要保留。"
        case "build":return "先核对旧的编译文件，保留发布包和调试记录。"
        default:return "先找能重新生成的部分，保留离线内容和应用设置。"
        }
    }
    var id: String { folder }
    var path: String { VolumeInventory.location(folder, area:"home").path }
    var valid: Bool {
        guard ["cache","build","deps","workspace","frames","runtime"].contains(kind),
              !folder.isEmpty,VolumeInventory.safe(folder,area:"home"),!label.isEmpty,
              [label,reason,cost].allSatisfy({ value in
                value.utf8.count <= 1024 && !value.unicodeScalars.contains{[.control,.format].contains($0.properties.generalCategory)}
              }) else {return false}
        guard identity.utf8.count==32,identity.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !changing || (limited && cold==0),bytes>0 && bytes<=(1<<60) else{return false}
        var rest=bytes
        for (format,n) in formats{
            guard VolumeInventory.formats[format] != nil,n>=0,n<=rest else{return false}
            rest -= n
        }
        return rest==0 && bytes > 0 && bytes <= (1<<60) && files > 0 && files<=2_000_000 &&
            recent >= 0 && recent <= bytes && cold >= 0 && cold <= bytes-recent
    }
    var category: String {
        switch kind {
        case "build":return "构建产物"
        case "deps":return "项目依赖"
        case "workspace":return "工作目录"
        case "frames":return "渲染过程"
        case "runtime":return "运行数据"
        default:return "缓存目录"
        }
    }
    var dish: WhaleDish {
        switch kind {
        case "build":return .brownie
        case "deps":return .croissant
        case "workspace":return .bento
        case "frames":return .pancakes
        case "runtime":return .onigiri
        default:return .cookie
        }
    }
}

struct CoachReport: Decodable {
    let read_only:Bool
    let scanned_at:Int64
    let limited:Bool
    let sources:[CoachSource]

    func valid(_ now:Date) -> Bool {
        let age=now.timeIntervalSince1970-Double(scanned_at)
        guard read_only, age >= -1,age<900,sources.count<=32,sources.allSatisfy(\.valid) else{return false}
        let keys=sources.map{ $0.folder.precomposedStringWithCanonicalMapping.lowercased() }
        return Set(keys).count==keys.count && Set(sources.map(\.identity)).count==sources.count
    }
}

enum CoachOrder: String, CaseIterable {
    case suggested="先看这些", idle="14 天未动", recent="最近写入", size="占用最多"
    func amount(_ row:CoachSource)->Int64 {
        switch self {case .idle:return row.cold;case .recent:return row.recent;case .suggested,.size:return row.bytes}
    }
    func list(_ items:[CoachSource])->[CoachSource] {
        let visible=items.filter{amount($0)>0}
        let useful=visible.filter{$0.bytes>=16*1024*1024 && $0.priority>0}
        let pool=self == .suggested && !useful.isEmpty ? useful:visible
        return pool.sorted{
            if self == .suggested {
                if $0.priority != $1.priority{return $0.priority>$1.priority}
                if $0.cold != $1.cold{return $0.cold>$1.cold}
            }
            if amount($0) != amount($1){return amount($0)>amount($1)}
            if $0.limited != $1.limited{return !$0.limited}
            if $0.bytes != $1.bytes{return $0.bytes>$1.bytes}
            return $0.folder < $1.folder
        }
    }
}

// Bounded in-memory comparisons only. "Recently written" is not a delta.
// Repeated growth needs three comparable measurements on the same mount.
struct CoachTrend {
    private struct Sample {
        let date:Date
        let bytes:Int64
        let streak:Int
        let identity:String
    }
    private var samples:[String:Sample]=[:]
    private var mount:String?
    private(set) var rising:[String:Int64]=[:]
    mutating func note(_ rows:[CoachSource],at now:Date,volume:String){
        if volume != mount {samples.removeAll();mount=volume}
        let live=Set(rows.filter{!$0.limited}.map(\.id))
        samples=samples.filter{live.contains($0.key) && now >= $0.value.date && now.timeIntervalSince($0.value.date)<=7*86400}
        rising=rising.filter{samples[$0.key] != nil}
        for row in rows where !row.limited {
            var streak=0
            if samples[row.id]?.identity != row.identity {samples[row.id]=nil;rising[row.id]=nil}
            if let old=samples[row.id] {
                let delta=row.bytes-old.bytes
                if now.timeIntervalSince(old.date)<3600,delta>=0 { continue }
                rising[row.id]=nil
                if delta>=16*1024*1024 {
                    streak=old.streak+1
                    if streak>=2 {rising[row.id]=delta}
                }
            }
            samples[row.id]=Sample(date:now,bytes:row.bytes,streak:streak,identity:row.identity)
        }
    }
}

struct CoachTrial:Decodable {
    let folder,label,reason,cost:String
    let files:Int
    let bytes:Int64
    func matches(_ row:TaskInventory.Row) -> Bool {
        row.folder==folder && bytes>0 && bytes<=row.exclusive && files==row.files && files>0 &&
        [label,reason,cost].allSatisfy(WorkStudy.labelOK) &&
        !row.open && !row.partial && !row.incomplete && !row.paused && !row.sibling_active &&
        !row.stopped && !row.continued && !row.updated && !row.cited && !row.touched
    }
}
struct WorkFocus:Decodable {
    let folder,label,reason,cost:String
    let bytes:Int64
    let days:Int
}
extension TaskInventory {
    // A hint may describe a subset of a project, never all its contents.
    // Keep the same navigation-only presentation as previous trials.
    func trial(_ row:Row)->CoachTrial? {
        guard read_only,!limited,origin_limited != true,!stale,activity_known else{return nil}
        let trials=possible_trials ?? [],extra=focuses ?? []
        guard trials.count<=5,extra.count<=5 else{return nil}
        let related=trials.filter{$0.folder==row.folder}
        let part=extra.filter{$0.folder==row.folder}
        guard related.count+part.count==1 else{return nil}
        if let trial=related.first{return trial.matches(row) ? trial:nil}
        guard let hint=part.first,(7...100000).contains(hint.days),hint.bytes>0,hint.bytes<row.exclusive,
              [hint.label,hint.reason,hint.cost].allSatisfy(WorkStudy.labelOK),
              row.study?.policy == .edit,row.study?.ref==nil,!row.open,!row.partial,!row.incomplete,!row.web,!row.ambiguous,
              !row.paused,!row.sibling_active,!row.stopped,!row.continued,!row.updated,!row.cited,
              row.files>=2,scanned_at>0,index_at<=scanned_at,index_at>0,scanned_at-index_at<=7*86400 else{return nil}
        let latest=max(row.changed,row.written,row.access,row.delivery,row.latest_turn)
        guard latest>0,latest<=scanned_at,(scanned_at-latest)/86400==hint.days else{return nil}
        return CoachTrial(folder:hint.folder,label:hint.label,reason:hint.reason,cost:hint.cost,files:row.files,bytes:hint.bytes)
    }
}

extension CarePlan {
    // Display-only explanations. Never fold a delayed item into the
    // selection or promise future work on a schedule the user hasn't set.
    func coachDeferred(at now:Date)->[CareHold] {
        guard valid(at:now) else{return []}
        return deferred.filter{ $0.bytes>0 && WorkStudy.labelOK($0.title) && WorkStudy.labelOK($0.reason) }
    }
    // Manual suggestions exclude downloads that may be the only offline
    // copy, stored originals, unidentified trees and ambiguous overlaps.
    func coachChoices(at now:Date,allowed:([String])->Bool)->[CareChoice] {
        guard valid(at:now),free_bytes>=0,expires_at>report.scanned_at else{return []}
        return suggested.filter{choice in
            guard allowed([choice.path]) else{return false}
            switch choice.kind {
            case "home_cache":return ["local","network","compile"].contains(choice.impact ?? "")
            case "web_cache":return choice.isWeb
            default:return choice.isCompiler && choice.impact=="compile"
            }
        }
    }
}

struct CoachHold:Identifiable,Equatable{
    let id,title:String
    let revision,generation:Int
    var location:String{String(id.dropFirst(5)).compactPath}
}

enum CoachRoute:Equatable {
    case overview, files, goal, resources, policies, review, care, protection, stomach, brain
    case source(CoachSource)
}
extension AppModel {
    var coachAutoLine:String{
        guard let status else{return "自动清理与观察"}
        let active=CleanupCoverage(status).authorized.count
        if active==0{return "自动清理与观察"}
        if holdBackgroundFiles{return "自动清理与观察 · 已暂停"}
        return "自动清理与观察 · 已开 \(active) 项"
    }
    // Use the exact recorded exclusion key. Never combine by project title:
    // equal display names can belong to different projects or deliveries.
    var coachHolds:[CoachHold] {
        objectives.held.compactMap{key,name in
            guard key.hasPrefix("file:/") else{return nil}
            return CoachHold(id:key,title:name,revision:objectives.revision,generation:safetyGeneration)
        }.sorted{$0.id<$1.id}
    }
    @discardableResult
    func cancelCoachHold(_ item:CoachHold,ask:()->Bool)->Bool {
        func current()->Bool{
            canAct && !objectives.review && !objectives.protectFiles &&
            item.generation==safetyGeneration && item.revision==objectives.revision &&
            item.id.hasPrefix("file:/") && objectives.held[item.id]==item.title
        }
        guard current(),ask(),current() else{return false}
        objectives.unkeep(item.id)
        return true
    }
    var coachResume:CoachRoute? {
        if !disk.picks.isEmpty{return .overview}
        if !reviewPicks.isEmpty{return .review}
        if !selected.isEmpty{return .files}
        if !care.picks.isEmpty{return .care}
        if manualReviewOutsideCare || goalMode.session != nil || objectives.pausesUnattended || objectives.protectFiles{return .goal}
        return nil
    }
}

// Never expand a user's edited selection when time-limited plan IDs rotate.
// Only a fresh, explicit choice may add a path after a deselection.
struct CoachDraft{
    private var allowed:Set<String>?
    func includes(_ item:CareChoice)->Bool{allowed?.contains(item.path) ?? true}
    mutating func set(_ item:CareChoice,on:Bool,in rows:[CareChoice]){
        guard rows.contains(where:{$0.id==item.id && $0.path==item.path}) else{return}
        if allowed==nil {allowed=Set(rows.map(\.path))}
        if on {allowed?.insert(item.path)}else{allowed?.remove(item.path)}
    }
}

final class CleanupCoach:ObservableObject {
    enum Job {case caches, sources}
    @Published private(set) var checking:Job?
    @Published private(set) var plan:CarePlan?
    @Published private(set) var sources:CoachReport?
    @Published private(set) var progress=InspectionStage()
    @Published private(set) var failure:String?
    @Published private(set) var receipt:String?
    @Published private(set) var running=false
    @Published private(set) var order=CoachOrder.suggested
    @Published private(set) var trend=CoachTrend()
    @Published var draft=CoachDraft()
    @Published private(set) var deeper=false
    @Published private(set) var thorough=false
    @Published var folded=false
    @Published var originPage=false
    @Published var sourceID:String?
    private var access:AnyCancellable?
    private var current:InspectionTask?
    private var version:Int?
    private var revision:Int?
    private var volume:String?
    private var seenAt:Date?
    private var hidden=[String:Date]()
    private var queued=false

    func choose(_ mode:CoachOrder){order=mode;sourceID=nil}
    func rows(in model:AppModel,at now:Date)->[CoachSource] {
        guard matches(model),let sources,sources.valid(now) else{return []}
        return order.list(sources.sources.filter{!model.objectives.denyFiles([$0.path]) && (hidden[$0.id] ?? .distantPast)<=now})
    }
    func later(_ item:CoachSource){
        hidden[item.id]=Date().addingTimeInterval(24*3600)
        sourceID=nil
    }
    func undoLater(){hidden.removeAll();sourceID=nil}
    var hasHidden:Bool{!hidden.isEmpty}
    func items(_ model:AppModel,at now:Date)->[CareChoice] {
        guard matches(model),let plan else{return []}
        return plan.coachChoices(at:now){ !model.objectives.denyFiles($0) }
    }
    private func matches(_ model:AppModel)->Bool {
        volume != nil && volume==DiskReading.current()?.volume && version==model.safetyGeneration &&
        revision==model.objectives.revision && !model.objectives.protectFiles
    }
    func recentPlan(_ model:AppModel)->Bool {
        guard matches(model),let plan,plan.valid(at:Date()),let seenAt else{return false}
        return (0..<120).contains(Date().timeIntervalSince(seenAt))
    }
    func enter(_ model:AppModel){
        guard checking==nil,!running else{return}
        guard model.coachResume==nil else{queued=false;originPage=false;return}
        if recentPlan(model){return}
        if model.canAct && !model.objectives.protectFiles { check(.caches,model) }
        else {queued=true}
    }
    func refreshIfNeeded(_ model:AppModel){
        guard checking==nil,!running else{return}
        if (plan != nil || sources != nil) && !matches(model){
            plan=nil;sources=nil;hidden=[:];trend=CoachTrend()
            failure="保护或磁盘状态有变化，请重新检查。"
        }
        if queued && model.canAct && model.coachResume==nil && !model.objectives.protectFiles {check(.caches,model)}
    }
    func leave(_ model:AppModel){
        model.reviewingCoachChoices=false
        queued=false
        if checking != nil{cancel(model)}
    }
    func cancel(_ model:AppModel){
        guard let task=current else{return}
        task.stop()
        current=nil
        checking=nil
        access=nil
        failure="已停止检查，文件没有变动。"
    }
    func back(_ model:AppModel) {
        if checking == .sources {cancel(model)}
        originPage=false;sourceID=nil;failure=nil
    }
    // Share the visible review's exact plan, but only cancel a scan this request owns.
    func preview(_ model:AppModel,_ done:@escaping([CareChoice]?)->Void)->(()->Void)?{
        let answer={ [weak self] in
            guard let self,self.recentPlan(model),!model.holdBackgroundFiles else{done(nil);return}
            done(self.items(model,at:Date()))
        }
        guard !recentPlan(model),current==nil,!running,model.canAct else{answer();return nil}
        check(.caches,model,completed:answer)
        guard let task=current else{answer();return nil}
        return { [weak self,weak model,weak task] in
            if let self,let model,let task,self.current===task{self.cancel(model)}
        }
    }
    func check(_ job:Job,_ model:AppModel,deep:Bool=false,completed:(()->Void)?=nil){
        guard current==nil,!running,model.canAct,!model.objectives.protectFiles else{return}
        guard let id=DiskReading.current()?.volume else{failure="暂时读不到磁盘状态，请稍后再试。";return}
        if !matches(model){plan=nil;sources=nil;trend=CoachTrend();thorough=false}
        deeper=job == .sources && deep
        volume=id;version=model.safetyGeneration;revision=model.objectives.revision
        hidden=hidden.filter{$0.value>Date()}
        queued=false;failure=nil;progress=InspectionStage()
        let task=InspectionTask()
        guard let lease=model.reserveInspection(cancel:{[weak self,weak model] in if let model {self?.cancel(model)}}) else{return}
        access=lease
        checking=job;current=task
        task.report={ [weak self,weak task] stage in
            guard let self,let task,self.current===task else{return}
            self.progress=stage
        }
        func finish()->Bool{
            guard self.current===task else{return false}
            self.current=nil;self.checking=nil;self.access=nil
            guard self.matches(model) else{
                self.failure="保护设置或磁盘有变化，先不处理。"
                return false
            }
            return true
        }
        switch job {
        case .caches:
            originPage=false;plan=nil;receipt=nil
            ForageCLI.shared.inspect("coach-plan",budget:"8s",task:task,as:CarePlan.self){result in
                defer{completed?()}
                guard finish() else{return}
                guard case .success(let value)=result,value.valid(at:Date()),value.eligible.count==value.choices.count else{
                    self.failure="没能核实这批缓存，先留在原位。"
                    return
                }
                self.plan=value;self.seenAt=Date()
            }
        case .sources:
            originPage=true
            ForageCLI.shared.inspect("coach-sources",budget:deep ? "30s":"8s",task:task,as:CoachReport.self){ result in
                guard finish() else{return}
                guard case .success(let value)=result,value.valid(Date()) else{
                    self.failure="部分位置无法核实，请稍后重试。"
                    return
                }
                self.sources=value;self.thorough=deep
                self.trend.note(value.sources,at:Date(timeIntervalSince1970:Double(value.scanned_at)),volume:id)
                if !value.sources.contains(where:{self.order.amount($0)>0}){self.order = .size}
            }
        }
    }
    func showSources(_ model:AppModel) {
        if matches(model),let sources,sources.valid(Date()){
            originPage=true;sourceID=nil;failure=nil
        }else{check(.sources,model)}
    }

    func protect(_ item:CoachSource,_ model:AppModel){
        func eligible()->Bool{
            model.canAct && model.coachResume==nil && rows(in:model,at:Date()).contains(item)
        }
        guard eligible() else{failure="当前清单有变化，请先重新检查。";return}
        let alert=NSAlert()
        alert.messageText="始终保护这个文件夹？"
        alert.informativeText=item.path.compactPath+"\n\n之后扫描和自动清理都会跳过这里。可在「更多」里的保护清单中解除。"
        alert.addButton(withTitle:"始终保护")
        alert.addButton(withTitle:"取消")
        guard alert.runModal() == .alertFirstButtonReturn,eligible() else{return}
        model.protectLocation(item.path){[weak self] in
            guard let self else{return}
            self.plan=nil;self.sources=nil;self.originPage=false;self.failure=nil
            self.receipt="已保护「"+item.label+"」，之后会跳过这个文件夹。"
        }
    }

    // The confirmation dialog and the execution pipeline are shared with
    // Space Care. Cancel restores the previous draft. Never top up a refusal.
    func available(_ model:AppModel,at now:Date)->[CareChoice] {
        items(model,at:now).filter{draft.includes($0)}
    }
    func confirm(_ model:AppModel,shown:Set<String>,proposal:AgentWork?=nil){
        let now=Date()
        let selected=available(model,at:now).filter{proposal==nil || shown.contains($0.id)}
        guard let plan,!folded,!running,model.canAct,!selected.isEmpty,Set(selected.map(\.id))==shown,
              model.coachResume==nil else{
            failure="这份建议已变化或另有清单待核对。没有处理文件。";return
        }
        let saved=model.care
        var next=CareState()
        next.accept(plan,afterAction:false)
        next.picks=shown
        guard Set(next.pending(at:now).map(\.id))==shown else{failure="建议已过期，请重新检查。";return}
        model.care=next
        let generation=model.safetyGeneration
        model.confirmCare(proposal:proposal,guided:{ [weak self] text in
            self?.running=false;self?.receipt=text
            self?.plan=nil;self?.sources=nil;self?.seenAt=nil
        })
        if model.care.phase == .applying {
            running=true;failure=nil
        }else if generation==model.safetyGeneration {
            failure=model.care.failure
            model.care=saved
        }
    }
}
