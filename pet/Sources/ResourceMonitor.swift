import AppKit
import Foundation

/// Baseline counters are cheap. Detailed samples and their transient identities
/// exist only while the local resource window is open.
final class ResourceMonitor:ObservableObject {
    private let agent:ResourceAgent
    private var permission:AgentWork?
    init(agent:ResourceAgent=ResourceAgent()){self.agent=agent}
    let audit=ResourceAudit()
    @Published var traces=SpaceTrace.load()
    @Published var readings=[MemoryReading]()
    @Published var rows=[ServiceDecision]()
    @Published var notice:String?
    @Published var running=false
    @Published var review:ExitReview?
    @Published var latest:Date?
    @Published var partial=false
    @Published var week:CleanupHistory.Totals?
    @Published var filter=0 {didSet{if oldValue != filter{scopeChanged()}}}
    @Published var tab=0 {didSet{if oldValue != tab{scopeChanged()}}}
    @Published var query="" {didSet{if oldValue != query{scopeChanged()}}}
    private var scopeVersion=0
    func scopeChanged(){
        scopeVersion &+= 1
        cancel(reason:"可见范围变化，已撤回退出请求。")
    }
    @Published var exitResult:[String]=[]
    private var ledger=ServiceLedger()
    private var guidance=ResourceGuidance()
    private let queue=DispatchQueue(label:"dustkeeper.resources",qos:.utility)
    private var token=UUID()
    private var timer:Timer?
    private var deadline:Timer?
    private weak var window:NSWindow?
    private weak var goalWindow:NSWindow?
    private var goalClose:NSObjectProtocol?
    private var goalTimer:Timer?
    var onExitSent:((ServiceDecision)->Void)?
    var permitsExit:((ServiceDecision,MemoryReading)->Bool)?
    @Published var focus:ServiceIdentity?{didSet{if oldValue != focus{scopeChanged()}}}
    func observeGoal(_ panel:NSWindow){
        if goalWindow===panel,goalTimer != nil {refresh();return}
        goalWindow=panel
        if let goalClose{NotificationCenter.default.removeObserver(goalClose)}
        goalClose=NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:panel,queue:.main){[weak self] _ in
            guard let self else{return}
            self.goalWindow=nil
            self.goalTimer?.invalidate()
            self.goalTimer=nil
            self.focus=nil
            self.cancel()
            if self.window==nil{self.close()}
        }
        goalTimer?.invalidate()
        goalTimer=Timer.scheduledTimer(withTimeInterval:10,repeats:true){[weak self] _ in
            guard let self,self.window?.isVisible != true else{return}
            self.refresh()
        }
        refresh()
    }
    private var onClose:NSObjectProtocol?
    private var onResign:NSObjectProtocol?
    private var follow:(id:ServiceIdentity,began:TimeInterval,step:Int,work:AgentWork)?
    var current:MemoryReading? {readings.last}
    func canReview(_ row:ServiceDecision)->Bool{
        guard !partial,row.eligible,let current,
              row.sample.isFresh(at:Date(),uptime:ProcessInfo.processInfo.systemUptime) else{return false}
        return permitsExit?(row,current)==true
    }
    var candidates:[ServiceDecision]{rows.filter(canReview)}
    var serviceRows:[ServiceDecision]{rows.filter{$0.sample.role.service}}
    var paging:String? {
        guard let last=current, let first=readings.dropLast().last,let io=last.paging(since:first) else{return nil}
        return "近 \(io.seconds) 秒换入 \(Fmt.bytes(io.read))，换出 \(Fmt.bytes(io.written))"
    }
    var goalHint:ResourceGuidance.GoalHint?{
        guard !partial,let current else{return nil}
        return guidance.goalHint(current,at:Date(),uptime:ProcessInfo.processInfo.systemUptime)
    }
    var advice:String {
        guard let now=current else{return "正在读取这台 Mac 的资源用量…"}
        let warning=now.elevated ? "内存压力升高，先保存工作。":""
        if partial{return warning+"只读到了部分进程，这次不建议退出任何服务。"}
        let message=guidance.message(readings,at:Date(),uptime:ProcessInfo.processInfo.systemUptime)
        if let best=candidates.first(where:{focus==nil || focus==$0.id}){
            return message+"另有空闲的 \(best.sample.title)，可单独复核。"
        }
        return message
    }
    func record(_ sample:MemoryReading,force:Bool=false){
        if let previous=current {
            if sample.uptime<previous.uptime || sample.date<previous.date ||
                sample.pageSize != previous.pageSize || sample.date.timeIntervalSince(previous.date)>90 {
                readings=[]
                guidance=ResourceGuidance()
            }
            else if sample.uptime-previous.uptime<3 && !force{return}
        }
        readings.append(sample)
        // The panel polls every five seconds. Keep a full ten-minute
        // interval even with extra observations from the menu and dialog.
        readings.removeAll{sample.date.timeIntervalSince($0.date)>690}
        if readings.count>256{readings.removeFirst(readings.count-256)}
    }
    func open(_ panel:NSWindow,section:Int) {
        tab=section
        if section != 0 {cancel()}
        if focus != nil{query=""}
        if window===panel,timer != nil{refresh();return}
        window=panel
        let key=token
        onClose=NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:panel,queue:.main){[weak self] _ in
            self?.close()
        }
        onResign=NotificationCenter.default.addObserver(forName:NSWindow.didResignKeyNotification,object:panel,queue:.main){ [weak self] _ in
            self?.cancel(reason:"窗口失去焦点，已撤回退出请求。")
        }
        timer=Timer.scheduledTimer(withTimeInterval:10,repeats:true){[weak self] _ in
            guard let self,self.token==key else{return}
            self.refresh()
        }
        timer?.tolerance=0.35
        refresh()
    }
    func close(){
        if let onClose{NotificationCenter.default.removeObserver(onClose)}
        onClose=nil
        if let onResign{NotificationCenter.default.removeObserver(onResign)}
        onResign=nil
        timer?.invalidate()
        timer=nil
        cancel(reason:"窗口已关闭，已取消退出请求。")
        window=nil
        focus=nil;query="";filter=0
        token=UUID()
        ledger.interrupt()
        guidance=ResourceGuidance()
        audit.close()
        rows=[]
        latest=nil
        if let follow {agent.record(follow.work,.unknown)}
        follow=nil
        exitResult=[]
        running=false
    }
    func refresh(){
        guard window?.isVisible==true || goalWindow?.isVisible==true,!running else{return}
        let key=token
        let updateHistory=week==nil || tab==1
        let inspectTasks=tab==0 || goalWindow?.isVisible==true || review != nil || follow != nil
        // Skip an overlapping timer tick so the final sample is independent.
        if let first=latest,Date().timeIntervalSince(first)<0.25 && !(tab==0 && rows.isEmpty){return}
        if let r=review, (7..<10).contains(ProcessInfo.processInfo.systemUptime-r.confirmed){return}
        running=true
        queue.async {
            let disk=DiskReading.current()
            let memory=MemoryReading.current(disk:disk)
            let scan=inspectTasks ? ResourceProbe.scan():nil
            let totals=updateHistory ? CleanupHistory.week(at:Date()):nil
            DispatchQueue.main.async { [weak self] in
                guard let self,self.token==key else{return}
                self.running=false
                self.record(memory)
                self.latest=Date()
                if updateHistory {self.week=totals}
                if let scan{self.accept(scan,memory:memory)}
            }
        }
    }
    private func accept(_ scan:ServiceScan,memory:MemoryReading) {
        partial=scan.partial || (scan.tasks.isEmpty && scan.inspected>0)
        if partial{ledger.interrupt()}
        guidance.observe(scan.tasks,at:memory,partial:partial)
        rows=ledger.update(scan.tasks)
        if let f=follow {
            let age=ProcessInfo.processInfo.systemUptime-f.began
            let points=[0,30,60,300]
            if f.step<points.count,age>=Double(points[f.step]) {
                let live=rows.first{$0.id.pid==f.id.pid}?.sample
                let outcome=ExitReview.outcome(original:f.id,live:live,known:live != nil || (!partial && !scan.seen.contains(f.id.pid)))
                let swap=memory.swapUsed.map{Fmt.bytes($0)} ?? "未知"
                exitResult.append("\(Int(age)) 秒 · \(outcome) 交换已用 \(swap)")
                if age>=30 && !partial {
                    if let live,live.id != f.id {agent.record(f.work,.conflict)}
                    else if !scan.seen.contains(f.id.pid) && live==nil {agent.record(f.work,.verified)}
                    else if f.step==points.count-1 {agent.record(f.work,.unknown)}
                }else if f.step==points.count-1 {agent.record(f.work,.unknown)}
                follow=f.step+1<points.count ? (f.id,f.began,f.step+1,f.work):nil
            }
        }
        guard let approval=review else{return}
        let now=ProcessInfo.processInfo.systemUptime
        guard !partial,window?.isVisible==true,focus==nil || focus==approval.selected.id,let item=rows.first(where:{$0.id==approval.selected.id}),
              item.eligible,item.sample.isFresh(at:Date(),uptime:now),
              item.since==approval.selected.since,now-approval.confirmed<=22,
              permitsExit?(item,memory)==true else{
            cancel(reason:"状态发生变化或复核超时，已撤销退出请求。")
            return
        }
        guard item.sample.uptime-approval.confirmed>=10 else{return}
        // Consume this exact native approval before the OS call.
        guard let work=permission else{return cancel()}
        permission=nil
        cancel(reason:"退出请求已撤销。")
        guard NSApp.isActive,window?.isKeyWindow==true,tab==0,approval.valid(item,at:now),
              permitsExit?(item,MemoryReading.current(disk:DiskReading.current()))==true,
              ResourceProbe.requestExit(approval,decision:item,approved:{
                  NSApp.isActive && self.window?.isKeyWindow==true && self.tab==0 && self.agent.permits(work,for:item.subject)
              }) else {
            notice="窗口失去焦点、身份或活动变化，或系统未放行。已保留，不重试。"
            agent.record(work,.preserved)
            ledger.keep(item.id)
            return
        }
        ledger.sent(item.id)
        onExitSent?(item)
        notice="已对 \(item.sample.title) 的这次启动请求正常退出，正在复测。不会强制关闭。"
        exitResult=[]
        if let follow {agent.record(follow.work,.unknown)}
        agent.record(work,.verifying)
        follow=(item.id,now,0,work)
        DispatchQueue.main.asyncAfter(deadline:.now()+2){[weak self] in self?.refresh()}
    }

    func suspendServiceReview(){
        cancel()
        ledger.interrupt()
        guidance=ResourceGuidance()
        rows=rows.filter{!$0.sample.role.service}
        focus=nil
        notice="构建或工作状态改变，已取消本轮退出建议。"
    }
    func keep(_ item:ServiceDecision){
        if review?.selected.id==item.id{cancel()}
        ledger.keep(item.id)
        rows=rows.map{$0.id==item.id ? ServiceDecision(sample:$0.sample,since:$0.sample.uptime,count:0,hold:"这次启动已设为保留。"):$0}
    }
    func cancel(reason:String="已撤回退出请求。"){
        if let permission {agent.record(permission,.preserved);self.permission=nil}
        if review != nil{notice=reason}
        deadline?.invalidate()
        deadline=nil
        review=nil
    }
    func confirm(_ item:ServiceDecision,proposal:AgentWork?=nil) {
        let key=token,scope=scopeVersion
        func latest()->ServiceDecision?{
            guard token==key,scopeVersion==scope,review==nil,!partial,tab==0,window?.isKeyWindow==true,
                  focus==nil || focus==item.id,canReview(item),
                  let current=rows.first(where:{$0.subject==item.subject}),canReview(current),
                  permitsExit?(current,MemoryReading.current(disk:DiskReading.current()))==true else{return nil}
            return current
        }
        let p=item.sample
        let prompt = NSAlert(review: "只请求 \(p.title) 这次启动正常退出？",
            cancel: "保留", action: "仅退出这一个", risk: .destructive)
        let when=Date(timeIntervalSince1970:Double(item.id.start)/1e6).formatted(date:.abbreviated,time:.standard)
        prompt.informativeText="""
        \(p.scope) · \(when) 启动
        由 \(p.parentName) 管理 · 占用 \(Fmt.bytes(p.rank))
        \(p.proof)。已观察 \(item.seconds/60) 分钟，未见活动连接。

        \(p.role.cost) 退出不能撤销，实际释放量由系统决定。
        确认后复核 10 秒。期间可撤回，切换窗口会取消。不会关闭其他实例或强制退出。
        """
        agent.execute(item.subject,proposal:proposal,valid:{latest() != nil},confirm:{prompt.confirmed()}){work in
            guard let current=latest(),let approval=ExitReview(current,now:ProcessInfo.processInfo.systemUptime) else{
                self.agent.record(work,.preserved)
                return
            }
            self.permission=work
            self.recheck(approval)
        }
    }
    private func recheck(_ approval:ExitReview){
        review=approval
        notice="正在复查 \(approval.selected.sample.title) 的身份、连接和任务，请保持此窗口在前台。"
        refresh()
        deadline=Timer.scheduledTimer(withTimeInterval:10.15,repeats:false){[weak self] _ in
            guard let self,self.review?.nonce==approval.nonce else{return}
            self.refresh()
        }
    }
}

