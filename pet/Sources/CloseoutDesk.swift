import AppKit
import SwiftUI
import Combine

final class CloseoutDesk:ObservableObject {
    @Published var rows=[LegacyItem]()
    @Published var watches=[LegacyWatch]()
    @Published var leases=[LeaseEntry]() {didSet{reconcileClaims()}}
    @Published var hosted=[HostedResource]() {didSet{reconcileClaims()}}
    @Published var hosting=false
    @Published var autoNew=false
    @Published var connected=false
    @Published var hostProblem:String?
    private let host=TaskHostBridge()
    private var hostEpoch=0
    private var hostActive=false
    @Published var latest:Date?
    @Published var partial=false
    @Published var dockerStatus="未检查 Docker"
    @Published var scanning=false
    @Published var paused=false
    @Published var discovery=false
    @Published var problem:String?
    @Published var advice:String?
    @Published var thinking=false
    @Published var tab=0
    @Published var selection:String?
    @Published var search=""
    @Published var onlyRelated=false
    @Published var now=LeaseClock.now
    private let vault:LeaseVault
    private let defaults:UserDefaults
    private static let storeKey="closeout.observations.v1"
    private var timer:Timer?
    private var inventory=LegacyInventory()
    private var lastAlert=0.0
    private var notices=Set<String>()
    private var observer:NSObjectProtocol?
    private var protections=Set<AnyCancellable>()
    private weak var window:NSWindow?
    private weak var model:AppModel?
    private var adviceRequest:GoalAdvisor.Handle?
    private var adviceToken=UUID()
    private var signature:Context?
    private var lastSurvey=0.0
    private var needsRevocation=false
    private var dockerForSession=false
    var onNotice:((Int)->Bool)?
    var permitted:Bool {
        guard let m=model else{return false}
        return !paused && !needsRevocation && m.canAct && !m.objectives.protectServices &&
            !m.objectives.protectFiles && m.objectives.held.isEmpty && !m.personal.applying && !m.objectives.editing
    }
    var pending:Int {reminders.count}
    /// Also covers automatic returns and handoffs from earlier conversations.
    /// Never promote an absent scan result to a completed operation.
    var receiptSummary:String{
        let live=hosted.filter(\.isLive)
        let updates=hosted.map(\.outcome)+leases.map(\.outcome)
        let counts=Dictionary(grouping:updates,by:{$0}).mapValues(\.count)
        let stages:[AgentWork.Phase]=[.waiting,.verifying,.reported,.verified,.conflict,.unknown]
        let facts=stages.compactMap{step in counts[step].map{step.rawValue+" "+String($0)}}
        let source=connected ? "托管连接正常":"托管未连接，以下为最近记录"
        let protected=live.filter{!$0.owners.isEmpty || $0.pending>0 || $0.active>0}.count
        let transfers=hosted.filter{$0.transfers>0}.count
        return "\(source)。托管存续 \(live.count)，有使用者、连接或待交接 \(protected)，发生过交接 \(transfers)。外部登记 \(leases.count)。" +
            (facts.isEmpty ? "尚无归还结果。":facts.joined(separator:"、")+"。")+"待复核 \(pending)。未见使用者不等于可以停用。"
    }
    var reminders:[String] {
        var result=leases.filter{$0.needsAttention(now)}.map{$0.id.uuidString+"-"+$0.phase.rawValue+"-"+String($0.epoch)}
        result += hosted.filter{$0.attention(now)}.map{$0.id+"-"+$0.state}
        for w in watches where w.due<=now.wall && w.state != .kept {
            let row=rows.first{$0.id==w.id}
            if w.attention || w.state == .missing || (w.state == .observing &&
                (row?.issue == .repeated || row?.kind == .file || now.wall-w.began>=1800 && row?.issue != .busy)) {
                result.append(w.id+"-"+w.state.rawValue)
            }
        }
        return result
    }
    init(vault:LeaseVault=LeaseVault(),defaults:UserDefaults = .standard) {
        self.vault=vault;self.defaults=defaults
        paused=defaults.bool(forKey:"closeout.pause")
        discovery=defaults.bool(forKey:"closeout.discovery")
        hosting=defaults.bool(forKey:"closeout.hosting")
        if let data=defaults.data(forKey:Self.storeKey),data.count<1024*1024,
           let saved=try? JSONDecoder().decode([LegacyWatch].self,from:data),
           saved.count<=128,Set(saved.map(\.id)).count==saved.count {
            watches=saved.filter{Date().timeIntervalSince1970-$0.began<30*86400}
        }
    }
    private func save(){
        if let data=try? JSONEncoder().encode(watches){defaults.set(data,forKey:Self.storeKey)}
    }
    func start(_ owner:AppModel){
        model=owner
        hostActive=true
        owner.objectives.$protectServices.combineLatest(owner.objectives.$protectFiles)
            .sink{[weak self] service,file in if service || file{self?.revoke()}}.store(in:&protections)
        owner.objectives.$held.sink{[weak self] entries in if !entries.isEmpty{self?.revoke()}}.store(in:&protections)
        // A new app session cannot inherit a prior session's permission.
        revoke()
        timer?.invalidate()
        timer=Timer.scheduledTimer(withTimeInterval:5,repeats:true){[weak self] _ in self?.tick()}
        timer?.tolerance=1
    }
    func stop(){
        timer?.invalidate();timer=nil
        cancelAdvice()
        protections.removeAll()
        hostActive=false;hostEpoch+=1
        if hosting {host.detach()}
        revoke()
    }
    func revoke(){
        hostEpoch+=1
        needsRevocation=true
        autoNew=false
        sendPolicy(false)
        refreshBook()
    }
    func setDiscovery(_ value:Bool){
        discovery=value;defaults.set(value,forKey:"closeout.discovery")
        if value {scan()}
        else {watches.removeAll{$0.suggested};save();notify()}
    }
    func setPause(_ value:Bool) {
        paused=value;defaults.set(value,forKey:"closeout.pause")
        revoke()
        if value {model?.resources.cancel()}
    }
    private func refreshBook(){
        now = .now
        guard vault.exists else{leases=[];needsRevocation=false;return}
        do{
            leases=try vault.refresh(allow:permitted,stop:needsRevocation || paused ||
                model?.objectives.protectServices==true || model?.objectives.protectFiles==true,now:now)
            needsRevocation=false
            if problem==LeaseFailure.inaccessible.text{problem=nil}
        }catch{
            needsRevocation=true
            problem=LeaseFailure.inaccessible.text
        }
    }
    func tick(){
        if hosting || discovery || vault.exists || !leases.isEmpty || !watches.isEmpty || window != nil || needsRevocation {
            refreshBook()
            sendPolicy(permitted)
            let following=watches.contains{w in
                guard w.kind != .container,w.state != .kept,w.state != .similar else{return false}
                return !w.terminal || now.wall-w.absent<300
            }
            if (window != nil || following || discovery) && now.up-lastSurvey >= (window != nil ? 15:60) {
                scan()
            }
            notify()
            invalidateChangedAdvice()
        }
    }
    func open(_ panel:NSWindow){
        if let observer{NotificationCenter.default.removeObserver(observer)}
        window=panel
        observer=NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:panel,queue:.main){[weak self] _ in
            guard let self else{return}
            self.window=nil
            self.dockerForSession=false
            self.cancelAdvice()
            self.selection=nil
            self.rows.removeAll{item in !self.watches.contains{$0.id==item.id}}
            if !self.discovery && self.watches.isEmpty {self.inventory=LegacyInventory()}
            self.latest=nil
        }
        refreshBook()
        if let urgent=hosted.first(where:{$0.attention(now)}){tab=1;selection=urgent.id}
        else if let urgent=leases.first(where:{$0.needsAttention(now)}){tab=1;selection=urgent.id.uuidString}
        else if let first=watches.first(where:{$0.attention}){tab=2;selection=first.id}
        scan()
    }
    private func notify(){
        let ids=Set(reminders)
        notices.formIntersection(ids)
        guard !ids.isEmpty, !ids.isSubset(of:notices) else{return}
        if window?.isKeyWindow==true {notices=ids;return}
        guard now.wall-lastAlert>=120,onNotice?(ids.count)==true else{return}
        lastAlert=now.wall;notices=ids
    }
    static func snapshot(docker:Bool=false)->(ServiceScan,LegacySurvey.Report){
        let scan=ResourceProbe.scan()
        let interests=Set(scan.tasks.filter{$0.role != .system}.map{$0.id.pid})
        return (scan,LegacySurvey.collect(includeDocker:docker,interested:interests))
    }
    func scan(docker:Bool=false){
        guard !scanning else{return}
        scanning=true
        if docker {dockerForSession=true}
        let engine=docker && window != nil
        lastSurvey=ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos:.utility).async{[weak self] in
            let (scan,survey)=CloseoutDesk.snapshot(docker:engine)
            let seen=Set(scan.seen.map(LegacyWatch.pidKey))
            DispatchQueue.main.async{
                guard let self else{return}
                self.scanning=false
                self.apply(scan,survey,seen:seen,engine:engine,now:.now)
            }
        }
    }
    func apply(_ scan:ServiceScan,_ survey:LegacySurvey.Report,seen:Set<String>,engine:Bool,now:LeaseClock){
        self.now=now
        var list=inventory.merge(scan,survey,now:now)
        if engine && dockerForSession {dockerStatus=survey.dockerStatus}
        if !engine && dockerForSession {list.insert(contentsOf:rows.filter{$0.kind == .container},at:0)}
        if !dockerForSession {list.removeAll{$0.kind == .container};dockerStatus="未检查 Docker"}
        partial=scan.partial || !survey.filesComplete || !survey.listenersComplete || !survey.processesComplete
        // Only retain a past ancestry hint for a previously seen exact generation.
        for i in list.indices where list[i].ai.isEmpty{
            if let ai=watches.first(where:{$0.id==list[i].id})?.originalAI,
               ["Codex","Claude","Cursor","Gemini"].contains(ai){list[i].ai=ai;list[i].pastSource=true}
        }
        let old=watches
        for i in watches.indices where watches[i].kind != .container || engine && dockerForSession {
            watches[i].reconcile(list,seen:seen,partial:scan.partial,survey:survey,now:now)
        }
        if discovery {
            // Unregistered work may outlive the launching assistant. A suggestion
            // only subscribes to observations. Never create a lease from a scan.
            watches.removeAll{$0.suggested && ($0.state == .ended || now.wall-$0.began>86400)}
            var room=min(128-watches.count,8-watches.filter(\.suggested).count)
            for item in list where item.candidate && room>0 && !watches.contains(where:{$0.id==item.id}) {
                var candidate=LegacyWatch.make(item,all:list,state:.observing,now:now)
                candidate.suggested=true
                watches.append(candidate);room-=1
            }
        }
        if watches != old {save()}
        if window != nil {
            rows=list;latest=Date()
            if selection==nil && tab==0 && engine {selection=list.first{$0.kind == .container}?.id}
        }
        else {rows=list.filter{item in watches.contains{$0.id==item.id}}}
        notify()
        invalidateChangedAdvice()
    }
    func keeps(_ id:ServiceIdentity)->Bool{
        let key=LegacyItem.key(id.pid,id.start)
        return watches.contains{$0.id==key && $0.state == .kept}
    }
    func watch(_ item:LegacyItem,_ state:LegacyWatch.State){
        guard rows.contains(where:{$0.id==item.id}) || state == .awaiting else{return}
        guard watches.count<128 || watches.contains(where:{$0.id==item.id}) else{problem="观察清单已满，请先移除无需跟进的记录。";return}
        if state == .kept,let id=item.identity,model?.resources.review?.selected.id==id {model?.resources.cancel()}
        let entry=LegacyWatch.make(item,all:rows,state:state,now:.now)
        watches.removeAll{$0.id==item.id}
        watches.insert(entry,at:0)
        save();problem=nil
    }
    func afterExit(_ decision:ServiceDecision){
        let identity=decision.id
        var item=LegacyItem(id:LegacyItem.key(identity.pid,identity.start),family:LegacyItem.family(identity),
            kind:.process,name:decision.sample.title,detail:"复核退出",bytes:decision.sample.rank)
        item.pid=identity.pid
        watch(item,.awaiting)
        scan()
    }
    func deferWatch(_ id:String){
        if let index=watches.firstIndex(where:{$0.id==id}){
            watches[index].due=Date().timeIntervalSince1970+1800;save();notify()
        }
    }
    func forget(_ id:String){watches.removeAll{$0.id==id};save()}
    // Track only accepted requests. A late observation of a different
    // allocation must not settle an earlier receipt.
    private var claims=[String:(generation:String,work:AgentWork)]()
    private func reconcileClaims(){
        guard let model,!claims.isEmpty else{return}
        for (id,claim) in claims {
            let result:AgentWork.Phase
            if let lease=leases.first(where:{$0.id.uuidString==id}),lease.instance==claim.generation {
                result=lease.outcome
            }else if let row=hosted.first(where:{$0.id==id}),String(row.started)==claim.generation {
                result=row.outcome
            }else{result = .unknown}
            model.agent.record(claim.work,result)
            if result == .preserved || result == .conflict || !model.agent.tracks(claim.work) {
                claims[id]=nil
            }
        }
    }

    func act(_ row:LeaseEntry,_ action:LeaseEntry.Action,proposal:AgentWork?=nil){
        problem=nil
        func update(_ work:AgentWork?=nil){
            do{
                let rows=try vault.desktop(row.id,epoch:row.epoch,action:action)
                if let work {claims[row.id.uuidString]=(row.instance,work)}
                leases=rows
                now = .now
            }catch{
                if let work {model?.agent.record(work,.unknown)}
                problem=(error as? LeaseFailure)?.text ?? LeaseFailure.inaccessible.text
            }
            invalidateChangedAdvice()
            notify()
        }
        guard action == .arm || action == .once else{return update()}
        guard let model,permitted,window?.isKeyWindow==true,NSApp.isActive else{problem=LeaseFailure.blocked.text;return}
        let key=row.subject(action)
        model.agent.execute(key,proposal:proposal,valid:{
            self.permitted && self.window?.isKeyWindow==true && NSApp.isActive &&
            self.leases.contains{$0.subject(action)==key && (action != .once || $0.ready(.now))}
        },confirm:{
            let q = NSAlert(review: action == .arm ? "只授权这一次自动归还？":"请求原管理端归还这一项？",
                cancel: "保留", action: action == .arm ? "仅授权本次":"请求归还")
            q.informativeText="登记方自报「\(row.task)」的「\(row.name)」\n实例 "+String(row.instance.prefix(10)) +
                "\n请确认信任此管理端，且成果已经保存。管理端将复核使用者与写入情况，再归还该临时实例。归还后可能需重新启动或加载。"
            return q.confirmed()
        }){update($0)}
    }

    private func dispatchHost(_ command:TaskHostBridge.Command,claim:(HostedResource,AgentWork)?=nil,policy:AgentWork?=nil){
        guard hosting && hostActive else{return}
        let epoch=hostEpoch
        host.send(command){[weak self] result in
            guard let self,self.hostActive,self.hostEpoch==epoch else{
                if let work=claim?.1 ?? policy {self?.model?.agent.record(work,.unknown)}
                return
            }
            switch result{
            case .success(let list):
                if let policy {self.model?.agent.record(policy,self.autoNew && self.permitted ? .reported:.preserved)}
                if let (row,work)=claim {self.claims[row.id]=(String(row.started),work)}
                self.connected=true;self.hostProblem=nil
                self.hosted=list;self.notify();self.invalidateChangedAdvice()
            case .failure(let error):
                if let work=claim?.1 ?? policy {self.model?.agent.record(work,.unknown)}
                self.autoNew=false
                if case .stale=error {self.hostProblem="任务或借用状态已变化，请重新核对。"}
                else {self.connected=false;self.hostProblem="托管连接中断，保留上次读数。正在重新连接。"}
                self.cancelAdvice()
            }
        }
    }
    private func sendPolicy(_ ready:Bool){
        guard hostActive && hosting else{return}
        if !ready {autoNew=false}
        dispatchHost(.init(op:autoNew ? "pulse":"policy",ready:ready,auto:autoNew))
    }
    func setHosting(_ enabled:Bool){
        guard enabled != hosting else{return}
        if !enabled && hosted.contains(where:{$0.isLive || $0.state=="draining" || $0.state=="verifying"}) {
            problem="还有任务待跟进。可以暂停归还，保留现有借用。";return
        }
        hostEpoch+=1;hosting=enabled;autoNew=false;hostProblem=nil;connected=false
        defaults.set(enabled,forKey:"closeout.hosting")
        if enabled {sendPolicy(permitted)}
        else{host.detach();hosted=[]}
    }
    func setAutomatic(_ enabled:Bool){
        guard enabled else{host.withdrawPending();autoNew=false;sendPolicy(permitted);return}
        guard let model else{return}
        let epoch=hostEpoch
        model.agent.execute(AgentSubject(.policies,.arm,epoch),valid:{
            self.hosting && self.hostActive && self.hostEpoch==epoch && self.permitted &&
                self.window?.isKeyWindow==true && self.connected && NSApp.isActive && !self.autoNew
        },confirm:{
            let q=NSAlert(review:"本次运行期间，自动归还新建的临时资源？",cancel:"只观察",action:"允许本次运行")
            q.informativeText="仅限经鲸鱼娘托管入口新建的实例。最后一名借用者离开且交接结束后，连续复核 30 秒。临时内容会丢弃，协作工具将收到结束通知。已有资源仍需逐项授权。"
            return q.confirmed()
        }){ work in
            autoNew=true
            dispatchHost(.init(op:"policy",ready:true,auto:true),policy:work)
        }
    }
    func hostAction(_ row:HostedResource,_ action:String,proposal:AgentWork?=nil){
        guard hostActive,connected,hosting else{return}
        let key=row.subject
        guard hosted.contains(where:{$0.subject==key}) else{problem=LeaseFailure.stale.text;return}
        let command=TaskHostBridge.Command(op:action,id:row.id,version:row.version)
        guard action=="arm" else{
            if ["keep","later","forget"].contains(action){dispatchHost(command)}
            return
        }
        guard let model else{return}
        let epoch=hostEpoch
        model.agent.execute(key,proposal:proposal,valid:{
            self.hostActive && self.hostEpoch==epoch && self.connected && self.hosting && self.permitted &&
            self.window?.isKeyWindow==true && NSApp.isActive &&
            self.hosted.contains{$0.subject==key && $0.isLive && $0.isKnown && (proposal==nil || $0.unused)}
        },confirm:{
            let a = NSAlert(review: "授权归还「"+row.name+"」这次分配？",
                cancel: "保留", action: "允许归还")
            a.informativeText="确认成果已另存。仅在全部借用与交接结束、再次复查无活动后，丢弃本次临时内容或请求协作工具退出。"
            return a.confirmed()
        }){self.dispatchHost(command,claim:(row,$0))}
    }

    struct Context:Equatable {
        let id:String
        let epoch:Int
        let facts:ResourceAdvice.Facts
    }
    func context(_ id:String)->Context? {
        let pressure=model?.resources.current?.elevated==true
        if let row=hosted.first(where:{$0.id==id}),!row.checked{
            return Context(id:id,epoch:Int(clamping:row.version),facts:row.advice(pressure))
        }
        if let row=leases.first(where:{$0.id.uuidString==id}){
            let active=row.facts.map{$0.users>0 || $0.busy || $0.queued || $0.writing || !$0.finished} ?? false
            let issue:ResourceAdvice.Issue
            switch row.evidencedPhase {
            case .closed:return nil
            case .sent,.requested,.pending,.verifying,.reported:issue = .pending
            case .returned:issue = .rebound
            case .watching:
                if !row.fresh(now){issue = .unverified}
                else if active{issue = .busy}
                else if row.facts?.exclusive != true {issue = .shared}
                else {issue=row.ready(now) ? .idle:.uncertain}
            }
            var d=ResourceAdvice.Detail()
            d.adopted=row.adopted;d.shared=(row.facts?.users ?? 0)>1 || row.facts?.exclusive==false
            d.stale=row.phase == .watching && !row.fresh(now)
            d.differentGeneration=row.phase == .returned
            d.conflict=row.observation == .present && row.proof?.released==true
            d.independent=row.observation == .absent || row.observation == .present
            d.restarting=row.facts?.restarting==true || row.proof?.restarted==true
            d.queued=row.facts?.queued==true;d.writing=row.facts?.writing==true
            d.protected=row.held || row.facts?.protected==true
            d.billingPending=row.proof?.billingClear==false
            if row.facts?.canReturn==false {d.recovery = .unavailable}
            return Context(id:id,epoch:row.epoch,facts:.init(issue:issue,multiple:leases.count>1,costly:false,pressure:pressure,hasActivity:active,detail:d))
        }
        guard let item=rows.first(where:{$0.id==id}) else{return nil}
        let watch=watches.first{$0.id==id}
        var d=ResourceAdvice.Detail()
        d.adopted=watch?.state == .observing && watch?.suggested==false
        d.protected=watch?.state == .kept
        // Low activity is a continuous series, not evidence of a relaunch.
        // Require either a disappearance/reappearance of this object, or an
        // observed replacement in a previously followed family.
        d.differentGeneration = !item.family.isEmpty && watches.contains{
            $0.state == .similar && $0.family==item.family && $0.id != item.id && !$0.siblings.contains(item.id)
        }
        d.shared=item.peers>0 || item.connected>1
        d.recurring=watch?.state == .similar && item.kind != .process
        d.reuseLikely=item.connected>0 || item.children>0
        d.stale=item.kind == .container || !item.complete
        d.recovery=item.role == .model ? .costly:.unknown
        return Context(id:id,epoch:0,facts:.init(issue:item.issue,multiple:item.peers>0,costly:item.bytes>=536870912,
            pressure:pressure,hasActivity:item.issue == .busy,detail:d))
    }
    func cancelAdvice(){
        adviceToken=UUID();adviceRequest?.cancel();adviceRequest=nil
        advice=nil;thinking=false;signature=nil
    }
    private func invalidateChangedAdvice(){
        if let old=signature,context(old.id) != old {cancelAdvice()}
    }
    func ask(_ query:Context){
        guard !thinking,window?.isKeyWindow==true,context(query.id)==query else{return}
        cancelAdvice()
        guard BrainConfig.enabled,BrainSession.live.ticket != nil else {
            signature=query;advice="本次尚未启用 DeepSeek。可在「大脑」设置中开启，当前仅使用本机判断。";return
        }
        let f=query.facts
        let cost=String(format:"%.6f",ResourceAdvice.reserveUSD)
        let alert = NSAlert(review: "让 DeepSeek 复核风险和下一步？",
            cancel: "仅用本机", action: "发送这些分类")
        alert.informativeText="只发送以下分类，不含名称、路径、端口、任务内容或标识。\n\(ResourceAdvice.preview(f))\n预计最多 $\(cost)，沿用大脑预算。结果只能用来显示建议。"
        guard alert.confirmed(),window?.isKeyWindow==true,context(query.id)==query else{return}
        signature=query;thinking=true
        let key=adviceToken
        adviceRequest=ResourceAdvice.request(f,allowed:true){[weak self] hint in
            guard let self,self.adviceToken==key else{return}
            self.thinking=false;self.adviceRequest=nil
            guard self.context(query.id)==query,self.window?.isVisible==true else{self.cancelAdvice();return}
            self.advice=hint.map{"DeepSeek 建议 · "+$0} ?? "未收到可核实的建议，沿用本机判断。"
        }
    }
}

