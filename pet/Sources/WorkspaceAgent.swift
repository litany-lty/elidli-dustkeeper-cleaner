import Foundation

// A human message is the only source of authority for a workspace turn.
// An extension can name a view, never submit a path, process, selection or command.
struct WorkspaceRequest:Equatable {
    let topic:WorkTopic
    enum Action:String {case read,open,preview,receipt}
    let action:Action
    var open:Bool {action == .open || action == .preview}
    private(set) var reference:String?
    fileprivate(set) var suggestion:AgentSuggestion?
    var scope:DiskFilter?
    var draft=GoalQuestion()
    var seconds=900.0

    init?(_ json:String) {
        guard let p=GoalAdvisor.fields(json,limit:256),
              p.keys.allSatisfy({["topic","action","scope","period","diskPercent","memoryPercent","option"].contains($0)}),
              let t=WorkTopic(rawValue:p["topic"] ?? ""),let action=Action(rawValue:p["action"] ?? "") else{return nil}
        topic=t
        self.action=action
        if action == .preview {
            guard [.tasks,.memory,.cleanup,.archive,.restore].contains(t),p.count==3,let key=p["option"],
                  key.utf8.count==12,key.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}) else{return nil}
            reference=key
            return
        }
        guard p["option"]==nil else{return nil}
        if action == .receipt {
            guard p.count==2 else{return nil}
            return
        }
        for (key,field) in [("diskPercent",\GoalQuestion.disk),("memoryPercent",\GoalQuestion.memory)]{
            if let value=p[key]{
                guard t == .goal,open,let n=Int(value),(1...100).contains(n),String(n)==value else{return nil}
                draft[keyPath:field]=n
            }
        }
        if t == .inventory {
            guard let value=PetIntent.aiScope(p["scope"] ?? "all") else{return nil}
            scope=value
        } else if p["scope"] != nil{return nil}
        if let p=p["period"] {
            guard t == .growth,let span=["15m":900.0,"1h":3600,"24h":86400][p] else{return nil}
            seconds=span
        }
    }
    func allowed(_ m:AppModel)->Bool {
        guard m.canAct,m.personal.canEdit else{return false}
        switch topic {
        case .memory,.tasks: return !m.objectives.protectServices && m.resources.review == nil
        case .policies,.growth,.restore: return true
        case .goal: return !m.manualReviewOutsideCare && !m.objectives.stage && m.care.picks.isEmpty
        default:return !m.holdBackgroundFiles && !m.objectives.protectFiles && m.coachResume==nil
        }
    }
}

extension PetIntent {
    static func mayRelay(_ text:String,request:CompanionRequest?)->Bool {
        PetIntent(text).relays(request)
    }
    func relays(_ request:CompanionRequest?)->Bool{
        guard !Self.localOnly(text),!declined,
              text.range(of:#"(?i)(?:~|file:|^|\s)/|/(?:Users|Volumes|private|home|var|tmp)/|sk-[a-z0-9_-]{8,}|(?:password|token|密钥|密码)\s*[=:：]"#,options:.regularExpression)==nil else{return false}
        switch request {
        case .findFiles(_,let words):return words.isEmpty
        case .joint(let q):return !(q.stopGuard || q.resetService || q.holdWork || q.protectUnknown || q.archiveOnly)
        case nil,.resources,.creatorGoal,.care,.careQuestion,.spaceReview,.freeSpace,.scanSummary,.cleanupSafety,
             .packageSafety,.cleanupSettings,.stomach,.reviewAndUpdates,.lastInspection,.missingCopies:return true
        default:return false
        }
    }
}

final class WorkspaceTurn {
    let key:String
    private let generation,revision:Int
    private let started=LeaseClock.now
    private var queries=0
    private var pending:WorkspaceRequest?
    private var options=[String:AgentSuggestion]()
    private var stopInspection:(()->Void)?
    private var queried=Set<WorkTopic>()
    private var top:String?
    private var observations=[LegacyItem]()
    private var cancelled=false
    // Keep only the preview amounts for this turn. Never carry over a prior
    // chat request or pass a model proposal ahead of an explicit user goal.
    private var goal=GoalQuestion()
    init(_ model:AppModel,key:String,request:CompanionRequest?=nil){
        self.key=key;generation=model.safetyGeneration;revision=model.objectives.revision
        switch request{
        case .joint(let q):goal=GoalQuestion(disk:q.disk,memory:q.memory,absolute:q.absolute,wait:q.wait)
        case .care(let c):goal.absolute=c.goal
        case .creatorGoal(let g):goal.absolute=g
        default:break
        }
        if goal.absolute == .explore{goal.absolute=nil}
    }
    func cancel(){
        cancelled=true
        pending=nil
        options.removeAll()
        stopInspection?()
        stopInspection=nil
    }
    func valid(_ m:AppModel,now:Double=ProcessInfo.processInfo.systemUptime)->Bool{
        let age=LeaseClock(wall:Date().timeIntervalSince1970,up:now).elapsed(started.wall,started.up)
        return !cancelled && (age ?? .infinity)<=120 && generation==m.safetyGeneration && revision==m.objectives.revision
    }
    func finish(_ m:AppModel)->WorkspaceRequest?{
        defer{cancel()}
        guard valid(m),var pending,pending.allowed(m) else{return nil}
        if let option=pending.suggestion {
            guard option.live(m),m.agent.present(option.work) else{return nil}
        }
        if pending.topic == .goal,goal.hasAmounts {pending.draft=goal}
        return pending
    }
    static func processes(_ scan:ServiceScan)->String{
        let top=scan.tasks.filter{!$0.exited}.sorted{$0.rank>$1.rank}.prefix(5).map{ row in
            let occupied=row.busy || row.childCount>0 || (row.consumers ?? 0)>0
            return row.role.rawValue+" "+(row.footprintKnown ? "占用 ":"驻留 ")+Fmt.bytes(row.rank)+(occupied ? " 有活动或依赖":" 未证实闲置")
        }
        return "进程样本"+(scan.partial ? "不完整":"")+"，只列前五项。"+top.joined(separator:"、")
    }
    static func survey(_ s:LegacySurvey.Report)->String{
        let active=s.processes.filter{$0.connections>0 || $0.children>0}.count
        let ai=s.processes.filter{!$0.aiAncestor.isEmpty}.count
        let complete=s.processesComplete && s.filesComplete && s.listenersComplete
        return "本次只读采样\(complete ? "":"范围不完整")。进程线索 \(s.processes.count)，有连接或子任务 \(active)，AI 父进程线索 \(ai)，仍打开的已删文件 \(s.files.count)。未查容器。来源线索不能证明归属或闲置。"
    }
    static func growth(_ d:GrowthDigest)->String{
        guard let net=d.net,let last=d.periods.last,let first=d.periods.first else{return "连续采样不足，无法归因。"}
        let changes=d.rows.prefix(5).map{$0.zone.kind.rawValue+" \($0.delta) B"}.joined(separator:"、")
        return "最近记录跨度 \(Int(last.level.at-first.level.at)) 秒，末次采样距今 \(Int(Date().timeIntervalSince1970-last.level.at)) 秒。占用净增 \(net) B，交换容量变化 \(d.swapChange.map(String.init) ?? "未知") B。中断 \(d.breaks) 段，有写入线索 \(d.writerIntervals) 段。分项仅为线索，勿叠加或跨中断归因。"+changes
    }
    // Never export snapshot ids, resource names, paths or native controls.
    // A second discovery replaces the options for this topic, never the target
    // already captured by a pending proposal.
    private func findings(_ topic:WorkTopic,_ choices:[AgentSuggestion])->String {
        options=options.filter{$0.value.work.target.topic != topic}
        var rows=[String]()
        for choice in choices.prefix(6) where choice.work.target.topic==topic {
            let key=String(UUID().uuidString.suffix(12)).lowercased()
            guard options[key]==nil else{continue}
            options[key]=choice
            rows.append(key+" "+choice.summary)
        }
        return rows.isEmpty ? "":" 可提议预览的选项："+rows.joined(separator:"；")+"。"
    }
    func query(_ json:String,model m:AppModel,reply:@escaping(String?)->Void){
        guard valid(m),queries<6,let r=WorkspaceRequest(json),!r.open || pending==nil else{reply(nil);return}
        queries+=1
        if r.action == .receipt {
            let current=m.agent.summary(r.topic)
            reply(r.topic == .tasks ? current+m.closeout.receiptSummary:current)
            return
        }
        if r.open {
            guard r.allowed(m) else{reply("当前有任务、保护或待核对的选择，本轮不打开新窗口。");return}
            var plan=r
            if let key=r.reference {
                guard let option=options.removeValue(forKey:key),option.work.target.topic==r.topic,
                      option.live(m),m.agent.analyze(option.work) else{reply(nil);return}
                plan.suggestion=option
                pending=plan
                reply("已提议在本机预览。尚未授权或执行，须由用户核对。")
                return
            }
            pending=plan
        }
        let report:(String)->Void={ [weak self] line in
            guard let self,self.valid(m) else{reply(nil);return}
            let choices:[AgentSuggestion]
            switch r.topic {
            case .tasks where !r.open && r.allowed(m):
                let current=self.observations.isEmpty ? m.closeout.rows:self.observations
                choices=m.returnOffers()+m.observations(current)
            case .restore where !r.open && r.allowed(m):choices=m.restoreOffers()
            case .archive where !r.open && r.allowed(m):choices=ArchiveBridge.offers(m)
            case .cleanup where !r.open && r.allowed(m) && m.cleanupCoach.recentPlan(m):
                choices=m.cacheOffers(m.cleanupCoach.available(m,at:Date()))
            case .memory where !r.open && r.allowed(m):choices=m.serviceOffers()
            default:choices=[]
            }
            reply(line+(r.open ? " 已提议在回复完成后显示本机预览，尚未执行操作。":self.findings(r.topic,choices)))
        }
        switch r.topic {
        case .overview,.goal,.memory:
            let disk=DiskReading.current()
            let mem=MemoryReading.current(disk:disk)
            let memory="内存压力\(mem.pressureText)，物理内存 \(Fmt.bytes(mem.memory))，压缩 \(mem.compressed<0 ? "未知":Fmt.bytes(mem.compressed))，交换已用 \(mem.swapUsed.map(Fmt.bytes) ?? "未知")。"
            if r.topic == .memory {
                if let top,r.allowed(m){report(memory+top);return}
                guard r.allowed(m),queried.insert(.memory).inserted else{report(memory);return}
                DispatchQueue.global(qos:.utility).async {
                    let sample=ResourceProbe.scan()
                    DispatchQueue.main.async{ report(memory+(r.allowed(m) ? Self.processes(sample):"跳过进程明细。")) }
                }
                return
            }
            var lines=memory
            if let disk {
                lines+="磁盘可用 \(Fmt.bytes(disk.free)) / \(Fmt.bytes(disk.total))。"
                if let t=m.objectives.target(m){lines+="本轮目标 \(Fmt.bytes(t))。"}
            } else{lines+="磁盘读数未知。"}
            report(lines+"任务待核对 \(m.closeout.pending) 项。")
        case .growth:report(Self.growth(GrowthDigest(m.growth.history,seconds:r.seconds)))
        case .tasks:
            let desk=m.closeout
            let age=desk.latest.map{"距今 \(Int(Date().timeIntervalSince($0))) 秒，\(desk.rows.count) 项"+(desk.partial ? "，范围不完整":"")} ?? "尚未检查"
            let summary="上次遗留资源检查\(age)。"+desk.receiptSummary
            guard r.allowed(m),!desk.paused,!desk.scanning,queried.insert(.tasks).inserted,
                  (desk.latest.map{Date().timeIntervalSince($0)>20} ?? true) else{report(summary);return}
            DispatchQueue.global(qos:.utility).async{
                let (scan,sample)=CloseoutDesk.snapshot()
                let counters=Self.survey(sample)
                var inventory=LegacyInventory()
                let rows=inventory.merge(scan,sample,now:.now)
                DispatchQueue.main.async{ [weak self] in
                    guard r.allowed(m),!desk.paused else{report(summary);return}
                    self?.top=Self.processes(scan)
                    self?.observations=rows
                    report(summary+counters)
                }
            }
        case .cleanup:
            guard r.allowed(m) else{report("本轮跳过缓存检查。");return}
            stopInspection=m.cleanupCoach.preview(m){ rows in
                guard let rows else{report("缓存未核实。");return}
                let total=rows.reduce(Int64(0)){GoalMath.add($0,$1.bytes)}
                report("最近两分钟内本机只读核对，缓存候选 \(rows.count) 组，估计 \(Fmt.bytes(total))。未释放。")
            }
        case .restore:
            guard let s=m.status?.stomach,m.stomachReady else{report("暂存未核实。");return}
            report("暂存 \(s.count) 项，仍占 \(Fmt.bytes(s.bytes))。恢复前需核对原位。")
        case .policies:report("自动守护\(m.keeper.enabled ? "已开启":"未开启")。"+(m.status?.permissionSummary ?? "其他规则未核实。"))
        case .archive:report(r.allowed(m) ? ArchiveBridge.summary(m.personal):"本轮跳过归档检查。")
        case .works:
            guard r.allowed(m),let plan=m.goalMode.plan,plan.valid(at:Date()),plan.sound else{
                report("没有可用的副本核验结果。作品只在本机核对，不自动上传或移除原件。");return
            }
            report("最近本机核验 \(plan.choices.count) 份工作副本，最多可共享 \(Fmt.bytes(plan.saving_bytes))，需逐份复核，未处理。")
        case .inventory:
            report(r.allowed(m) ? m.disk.report?.facts(r.scope ?? .all,at:Date()) ?? "尚无本机清单，打开后可只读核对。":"本轮跳过文件清单。")
        }
    }
}
