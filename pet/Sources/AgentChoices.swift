import SwiftUI

/// A live candidate in a single conversation. Only the summary and the
/// random turn-local reference cross the model boundary. The review closure
/// is accessible from a native button only, never via the tool dispatcher.
struct AgentSuggestion:Equatable {
    static func ==(a:Self,b:Self)->Bool {a.work===b.work}
    let work:AgentWork
    let label:String
    let summary:String
    let focus:String?
    let available:(AppModel)->Bool
    fileprivate let review:(AppModel,AgentWork)->Void

    init(_ model:AppModel,_ subject:AgentSubject,local:String,summary:String,focus:String?=nil,
         eligible:@escaping(AppModel)->Bool,review:@escaping(AppModel,AgentWork)->Void) {
        work=model.agent.discover(subject)
        label=local
        self.summary=summary
        self.focus=focus
        self.review=review
        let revision=model.objectives.revision
        available={m in m.objectives.revision==revision && m.canAct && eligible(m)}
    }
    func live(_ model:AppModel)->Bool {model.agent.current(work) && available(model)}
}

/// A recommendation never carries permission. The local action below
/// opens the existing confirmation for one freshly checked subject.
struct AgentRecommendation:View {
    @ObservedObject var model:AppModel
    let topic:WorkTopic
    var body:some View{
        if let next=model.recommendation,next.work.target.topic==topic {
            TimelineView(.periodic(from:.now,by:1)){ _ in
                let ready=next.work.phase == .preview && next.live(model)
                let subtitle=ready ? (next.label==next.summary ? "":next.summary):
                    next.work.phase == .preview ? "状态已变化，请重新检查。":next.work.phase.rawValue
                AgentResult(title:next.label,detail:subtitle,icon:"sparkles",size:22,ink:.teal,compact:true){
                    HStack(spacing:14){
                        if ready {
                            Button("核对建议…"){
                                guard model.recommendation==next,next.work.phase == .preview,next.live(model) else{return}
                                next.review(model,next.work)
                                if next.work.phase == .preview {model.agent.discard(next.work)}
                            }.buttonStyle(.borderedProminent).tint(Color(red:0.02,green:0.37,blue:0.39))
                        }
                        Button{model.recommendation=nil}label:{Image(systemName:"xmark")}
                            .buttonStyle(.plain).accessibilityLabel("收起建议")
                    }
                }.padding(.horizontal,20).padding(.vertical,11).background(Color.teal.opacity(0.08))
            }.onDisappear{if model.recommendation==next {model.recommendation=nil}}
        }
    }
}

extension AgentSubject {
    private struct CacheScope:Hashable {
        let rows:[CareChoice]
        let requested,limit:Int64
    }
    static func caches(_ rows:[CareChoice],requested:Int64=0,limit:Int64=0)->Self{
        Self(.cleanup,.clear,CacheScope(rows:rows.sorted{$0.id<$1.id},requested:requested,limit:limit))
    }
    static func cacheOutcome(_ answer:Result<CareResult,Error>,items:[String],limit:Int64)->AgentWork.Phase{
        guard !items.isEmpty,Set(items).count==items.count,case .success(let r)=answer,r.target_bytes==limit,
              r.deleted_bytes>=0,r.before_bytes>=0,(r.after_bytes ?? 0)>=0,(r.files ?? 0)>=0,
              (0...items.count).contains(r.deleted_count),(0...items.count).contains(r.stopped),
              (0...items.count).contains(r.staged ?? 0),r.deleted_count+r.stopped<=items.count else{return .unknown}
        let ids=r.skipped.map(\.id)+(r.partial ?? []).map(\.id)
        guard Set(ids).count==ids.count,Set(ids).isSubset(of:Set(items)),
              r.deleted_count+r.stopped+ids.count<=items.count else{return .unknown}
        var files=0,remaining=0
        for part in r.partial ?? [] {
            guard part.bytes>=0,part.files>=0,part.remaining>=0,
                  !files.addingReportingOverflow(part.files).overflow,
                  !remaining.addingReportingOverflow(part.remaining).overflow else{return .unknown}
            files+=part.files
            remaining+=part.remaining
        }
        if r.deleted_count==items.count {
            return ids.isEmpty && (r.staged ?? 0)==0 && r.deleted_bytes>0 ? .reported:.unknown
        }
        return r.deleted_bytes>0 || (r.staged ?? 0)>0 || !(r.partial ?? []).isEmpty ? .partial:.preserved
    }
}

extension AppModel {
    func restoreOffers()->[AgentSuggestion] {
        guard let last=newestEntry else{return []}
        let group=SpaceSteps.restoreGroup(last,entries:stomach)
        let paths=group.flatMap(\.pendingBites).map(\.orig)
        guard !paths.isEmpty,!objectives.denyFiles(paths) else{return []}
        let note="最近一次暂存 · \(paths.count) 项 · 不覆盖现有文件"
        return [AgentSuggestion(self,AgentSubject(.restore,.restore,group),local:"恢复上次暂存",summary:note,eligible:{m in
            m.stomachReady && m.newestEntry==last && SpaceSteps.restoreGroup(last,entries:m.stomach)==group &&
                !m.objectives.denyFiles(paths)
        }){m,work in m.spit(last,batch:true,proposal:work)}]
    }

    func cacheOffers(_ rows:[CareChoice])->[AgentSuggestion] {
        let selected=rows.filter{cleanupCoach.draft.includes($0)}
        return Dictionary(grouping:selected,by:\.cost).sorted{$0.key<$1.key}.compactMap{cost,items in
            guard cost<3,let first=items.first else{return nil}
            let summary="\(items.count) 组缓存 · \(Fmt.bytes(items.reduce(0){GoalMath.add($0,$1.bytes)})) · \(first.effect)"
            let ids=Set(items.map(\.id))
            return AgentSuggestion(self,.caches(items),local:summary,summary:summary,eligible:{m in
                let coach=m.cleanupCoach
                return !coach.folded && !coach.running && !coach.originPage && m.coachResume==nil &&
                    coach.recentPlan(m) && coach.available(m,at:Date()).filter{ids.contains($0.id)}==items
            }){m,work in m.cleanupCoach.confirm(m,shown:ids,proposal:work)}
        }
    }
}

extension HostedResource {
    var subject:AgentSubject {AgentSubject(.tasks,.returnItem,[id,String(started),String(version)])}
    var unused:Bool {
        evidencedState=="idle" && !auto && !held && reason.isEmpty
    }
    var outcome:AgentWork.Phase {
        switch evidencedState {
        case "closed":return .verified
        case "verifying","draining":return .verifying
        case "conflict":return .conflict
        default:return !isLive ? .unknown : held || !auto ? .preserved:.waiting
        }
    }
}

extension LeaseEntry {
    func subject(_ action:Action)->AgentSubject {
        AgentSubject(.tasks,action == .arm ? .arm:.returnItem,[id.uuidString,instance,String(epoch)])
    }
    var outcome:AgentWork.Phase {
        switch evidencedPhase {
        case .closed:return .verified
        case .reported:return .reported
        case .returned:return .conflict
        case .verifying,.sent,.requested:return .verifying
        case .pending:return .unknown
        case .watching:return automatic && !held ? .waiting:.preserved
        }
    }
}

extension ServiceDecision {
    private struct Instance:Hashable {
        let id:ServiceIdentity
        let since:TimeInterval
        let completion:UInt64
    }
    var subject:AgentSubject {
        AgentSubject(.memory,.exit,Instance(id:id,since:since,completion:sample.completion))
    }
}

extension AppModel {
    func serviceOffers()->[AgentSuggestion] {
        guard !resources.partial,!closeout.paused else{return []}
        return resources.candidates.prefix(4).map{item in
            let key=item.subject
            return AgentSuggestion(self,key,local:item.sample.scope,summary:item.sample.role.rawValue+" · 已连续复核，仍需本机确认和二次采样",eligible:{m in
                !m.closeout.paused && !m.objectives.protectServices &&
                    m.resources.candidates.contains{$0.subject==key}
            }){m,work in m.resources.confirm(item,proposal:work)}
        }
    }

    /// Only a local subscription. Discovery never grants control of
    /// an unregistered allocation, even if its launcher has disappeared.
    func observations(_ rows:[LegacyItem])->[AgentSuggestion] {
        let desk=closeout
        guard desk.permitted,desk.watches.count<128 else{return []}
        let known=Set(desk.watches.map(\.id))
        return rows.lazy.filter{!known.contains($0.id) && ($0.kind != .process || !$0.ai.isEmpty || $0.role?.service==true || !$0.ports.isEmpty)}.prefix(4).map{row in
            let key=AgentSubject(.tasks,.observe,row.id)
            let kind=row.kind == .file ? "文件句柄":row.kind == .container ? "容器":"进程"
            let hint=row.ai.isEmpty ? "":" · 有 AI 来源线索"
            let summary="只观察"+kind+" · "+row.issue.title+hint+(row.bytes>0 ? " · "+Fmt.bytes(row.bytes):"")
            return AgentSuggestion(self,key,local:"只跟进「"+row.name+"」",summary:summary,focus:row.id,eligible:{m in
                let d=m.closeout
                return d.permitted && d.watches.count<128 && !d.watches.contains{$0.id==row.id}
            }){m,work in
                let d=m.closeout
                let box=NSAlert(review:"跟进「"+row.name+"」？",action:"只观察")
                box.informativeText="本机记录这一实例的状态，发现变化后提醒你。不会停止、删除或接管它。"
                func live()->LegacyItem? {
                    guard d.permitted,d.watches.count<128,!d.watches.contains(where:{$0.id==row.id}),
                          let date=d.latest,(0...30).contains(Date().timeIntervalSince(date)) else{return nil}
                    return d.rows.first{$0.id==row.id && $0.kind==row.kind && $0.name==row.name && $0.family==row.family}
                }
                if !m.agent.execute(key,proposal:work,valid:{live() != nil},confirm:{box.confirmed()},perform:{ ticket in
                    guard let current=live() else{return m.agent.record(ticket,.preserved)}
                    d.watch(current,.observing)
                    let subscribed=d.watches.contains{$0.id==current.id && $0.state == .observing}
                    m.agent.record(ticket,subscribed ? .verified:.unknown)
                }),work.phase == .stale {d.problem="尚未复核到同一实例，未添加跟进。"}
            }
        }
    }

    func returnOffers()->[AgentSuggestion] {
        let desk=closeout
        guard desk.permitted else{return []}
        let items=desk.hosted.filter{$0.unused && desk.connected && $0.due<=Int64(desk.now.wall)}
        let hosts=items.prefix(3).map{row in
            let key=row.subject
            return AgentSuggestion(self,key,local:"归还「"+row.name+"」",summary:row.category+" · 暂无借用者或交接，仍需连续复核",focus:row.id,eligible:{m in
                let d=m.closeout
                return d.permitted && d.connected && d.hosted.contains{$0.subject==key && $0.unused && $0.due<=Int64(d.now.wall)}
            }){m,work in m.closeout.hostAction(row,"arm",proposal:work)}
        }
        let external=desk.leases.filter{!$0.automatic && $0.phase == .watching && $0.ready(.now) && $0.laterUntil<=desk.now.wall}
        return hosts+external.prefix(3).map{row in
            let key=row.subject(.once)
            return AgentSuggestion(self,key,local:"请求归还「"+row.name+"」",summary:"管理端报告任务结束、无人使用，归还前还会再核对。",focus:row.id.uuidString,eligible:{m in
                m.closeout.permitted && m.closeout.leases.contains{$0.subject(.once)==key && !$0.automatic && $0.phase == .watching && $0.ready(.now)}
            }){m,work in m.closeout.act(row,.once,proposal:work)}
        }
    }
}

extension View {
    func withAgent(_ model:AppModel,_ topic:WorkTopic)->some View {
        VStack(spacing:0){
            AgentRecommendation(model:model,topic:topic)
            self
        }
    }
}

/// One local execution boundary for ID-based disk tools. No engine name,
/// consent flag, file ticket or path is read from an AI response.
enum FileTool:String {
    case sharing="goal-share",frames="goal-trim",products="goal-clear"
    case video="goal-restore-track",object="goal-restore-object"
    var restoring:Bool{self == .video || self == .object}
    var progress:String{
        switch self{
        case .sharing:return "核对并共享副本"
        case .frames:return "复核渲染帧与成片"
        case .products:return "逐项复核已确认的工作文件"
        case .video:return "从 MP4 恢复视频裸流"
        case .object:return "还原编译副本"
        }
    }
}

struct AgentFileResult {
    let message:String
    let phase:AgentWork.Phase
    let bytes,before:Int64
    let after:Int64?
    let dishes:[WhaleDish]
    init(_ message:String,_ phase:AgentWork.Phase,_ bytes:Int64,_ before:Int64,_ after:Int64?,_ dishes:[WhaleDish]){
        self.message=message
        self.phase=phase
        self.bytes=bytes
        self.before=before
        self.after=after
        self.dishes=dishes
    }
}

extension AppModel {
    func applyGoalBatch<R:Decodable>(_ work:AgentWork,command tool:FileTool,options:[String],ceiling:Int64,ids:[String],
                                     failure:String,keepPlan:Int?=nil,finish:@escaping()->Void={},
                                     receive:@escaping(R,DiskReading?,DiskReading?)->AgentFileResult?){
        let task=InspectionTask()
        let start=DiskReading.current()
        sharingTask=task
        goalMode.phase = .sharing
        goalMode.failure=nil
        objectives.fileTool=tool
        if !tool.restoring {goalMode.receipt=nil;goalMode.processed=[]}
        goalMode.selection=[]
        goalMode.plan=nil
        if tool != .sharing {
            objectives.stop()
            objectives.clearUsage()
            objectives.notice=tool.restoring ? "正在"+tool.progress+"…":nil
            care.previewOnly()
            care.plan=nil
        }
        inspection=InspectionStage()
        task.report={ [weak self,weak task] progress in
            guard let self,let task,self.sharingTask===task else{return}
            self.inspection=progress
        }
        let flags=tool.restoring ? options:options+["--target-bytes",String(ceiling),"--ids",ids.joined(separator:",")]
        let budget=tool == .video ? "300s":tool == .object ? "120s":"570s"
        ForageCLI.shared.inspect(tool.rawValue,budget:budget,options:flags,task:task,as:R.self){[self] outcome in
            guard sharingTask===task else{return agent.record(work,.unknown)}
            objectives.fileTool=nil
            sharingTask=nil
            goalMode.phase = .idle
            goalMode.latest=Date()
            if tool == .sharing {
                care.previewOnly()
                if keepPlan != safetyGeneration {care.plan=nil}
            }
            spaceReview=nil
            disk=DiskInspection()
            let now=DiskReading.current()
            let message:String
            if case .success(let raw)=outcome,let receipt=receive(raw,start,now) {
                agent.record(work,receipt.phase)
                if tool.restoring {objectives.notice=receipt.message}
                else{resources.trace(tool == .sharing ? .sharing:.user,amount:receipt.bytes,before:receipt.before,after:receipt.after,start:start)}
                if !receipt.dishes.isEmpty {pet?.digestedDishes(receipt.dishes)}
                message=receipt.message
            }else{
                let cancelled:Bool
                if case .failure(let e)=outcome {cancelled=e is CancellationError}else{cancelled=false}
                agent.record(work,cancelled ? .preserved:.unknown)
                message=cancelled ? (tool == .sharing ? "已取消未开始的操作。":"已取消，未开始处理。"):failure
                if tool == .sharing {goalMode.failure=message}else{objectives.notice=message}
            }
            if let now {diskPulse.record(now)}
            pet?.chat.inspectionFinished(message,detail:.goal)
            pet?.mention(message)
            refreshAll()
            onChange?()
            finish()
        }
    }
}
