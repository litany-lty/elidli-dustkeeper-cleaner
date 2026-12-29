import SwiftUI
import AppKit

/// All archive views share this session. The model can ask to open it, but
/// only this local adapter knows which files, repository and choices a ticket binds.
final class ArchiveDesk:ObservableObject {
    enum Step:String {
        case pick="项目存到 Git", browse="找占空间的项目", review="挑选要存的核心", confirm="核对上传内容"
        case stored="归档结果", erase="移除本地项目", records="归档记录", restored="项目已恢复"
    }
    let bridge:ArchiveBridge
    @Published private(set) var step=Step.pick
    @Published private(set) var history=[ArchiveReceipt]()
    private var catalog:(snapshot:ArchiveSnapshot,order:[Int],sources:[Int])?
    var plan:ArchiveSnapshot?{catalog?.snapshot}
    @Published private(set) var selection=Set<String>()
    @Published private(set) var proof:ArchiveProof?
    @Published private(set) var receipt:ArchiveReceipt?
    @Published private(set) var restored:URL?
    @Published private(set) var address=""
    @Published private(set) var hub:HubDestination?
    @Published var hints:[ArchiveHint]
    @Published var picked=Set<String>()
    @Published var rows=[ArchiveReview]()
    @Published var issues=[String]()
    @Published var actions=[String:ArchiveLocalAction]()
    @Published var outcomes=[ArchiveOutcome]()
    @Published var diskChange:Int64?
    @Published var repo=""
    @Published var search=""
    @Published var tab=0
    @Published var accepted=false
    @Published var approved=Set<String>()
    @Published var message=""
    @Published var progress=""
    @Published private(set) var busy=false
    @Published private(set) var stoppable=false
    var task:InspectionTask?
    private var cancel:ArchiveStop?
    // Bind the operation before displaying its scope. A sheet event or
    // observer cannot substitute a different source, action or repository.
    private struct Request {
        let ticket:AgentWork
        let roots:[String]
        let submit:(ArchiveDesk,AgentWork,Bool)->Void
    }
    private var discovery:AgentWork?
    private var request:Request?
    private var jobs=[ArchiveDecision]()
    private(set) var group=[[ArchiveEntry]](repeating:[],count:3)
    private(set) var sums=[ArchiveAmount](repeating:.init(count:0,bytes:0),count:3)
    private(set) var omissions=[ArchiveEntry]()
    var localPaths:[ArchiveEntry]{group[0].filter(\.hasHomePath)}
    var batch:Bool{plan==nil && [.browse,.review,.confirm,.stored].contains(step)}
    var stopped:Bool{guard let cancel else{return false};return (try? cancel.check())==nil}
    init(bridge:ArchiveBridge){
        self.bridge=bridge
        hints=ArchiveHint.merge(bridge.projects,home:bridge.scope.home)
    }

    func scanHistory(){
        do{history=try ArchiveLedger(path:bridge.scope.ledger).history()}
        catch{message="未能读取本机归档记录，请检查目录权限。"}
    }
    func back(_ next:Step = .pick){
        guard !busy else{return}
        if let ticket=request?.ticket ?? discovery{bridge.agent.discard(ticket)}
        request=nil
        discovery=nil
        accepted=false
        approved=[]
        message=""
        jobs=[]
        if next == .pick || next == .records || next == .browse{
            catalog=nil
            proof=nil
            receipt=nil
            restored=nil
            selection=[]
            hub=nil
            address=""
            picked=[]
            actions=[:]
            rows=[]
            outcomes=[]
            issues=[]
            search=""
            tab=0
            group=Array(repeating:[],count:3)
            omissions=[]
            scanHistory()
            if next == .browse{repo=last?.target.name ?? ""}
        }
        if next == .review{reviewed()}else{step=next}
    }
    func reviewed(){
        discovery=bridge.agent.discover(AgentSubject(.archive,.archive,UUID()))
        step = .review
    }
    func stop(){
        guard stoppable else{return}
        cancel?.stop()
        task?.stop()
        progress="正在停止，已开始的安全核对会先收尾…"
        stoppable=false
    }
    func begin(_ title:String,mayStop:Bool=true)->Bool{
        guard !busy,bridge.begin() else{message="还有其他任务正在进行，请稍后重试。";return false}
        busy=true
        cancel=ArchiveStop()
        stoppable=mayStop
        message=""
        progress=title
        return true
    }
    func finish(_ changed:Bool=false){
        busy=false
        cancel=nil
        task=nil
        stoppable=false
        progress=""
        bridge.end(changed)
    }

    /// One executor handles local inspections and approved work. Completion
    /// always returns to the main queue, including cancellation and failures.
    func run<T>(_ title:String,ticket:AgentWork?=nil,
                operation:@escaping(ArchiveQueue,@escaping(String)->Bool,@escaping(String)->Void)throws->T,
                done:@escaping(T)->(changed:Bool,phase:AgentWork.Phase)){
        let c=bridge
        guard begin(title,mayStop:step != .erase),let token=cancel else{
            if let ticket{c.agent.record(ticket,.preserved)}
            if step == .erase || step == .confirm{back(step == .erase ? .stored:.review)}
            message="还有其他任务正在进行，请稍后重试。"
            return
        }
        DispatchQueue.global(qos:.userInitiated).async{[self] in
            let queue=ArchiveQueue(service:.init(scope:c.scope,stop:token))
            let allowed:(String)->Bool={path in DispatchQueue.main.sync{c.allowed(path)}}
            let status:(String)->Void={text in DispatchQueue.main.async{if !self.stopped{self.progress=text}}}
            let outcome=Result{try operation(queue,allowed,status)}
            DispatchQueue.main.async{[self] in
                var result=(changed:false,phase:AgentWork.Phase.unknown)
                switch outcome{
                case .success(let value):result=done(value)
                case .failure(let error):
                    if step == .erase{
                        proof=nil
                        step = .stored
                        if let id=receipt?.id,let saved=try? queue.service.ledger.read(id){receipt=saved}
                        result.changed=receipt?.state != .verified
                    }else if step == .confirm{reviewed()}
                    message=(error as? ArchiveIssue)?.note ?? "无法核实文件或归档记录，请检查权限和空间。"
                }
                if let ticket{
                    c.agent.record(ticket,result.phase)
                    scanHistory()
                }
                finish(result.changed)
            }
        }
    }

    var endpoint:ArchiveEndpoint?{try? ArchiveEndpoint.parse(address)}
    var choice:[ArchiveDecision]{
        if step == .confirm || step == .stored{return jobs}
        return rows.compactMap{row in actions[row.id].map{ArchiveDecision(review:row,local:$0)}}
    }
    var destructive:Bool{choice.contains{$0.local != .keep}}
    var valid:Bool{
        guard !busy else{return false}
        if plan != nil{return !selection.isEmpty && selection.count<=80000 && endpoint != nil}
        return !choice.isEmpty && choice.allSatisfy(\.valid) && !repo.isEmpty
    }
    var canCommit:Bool{
        guard !busy,request?.ticket.phase == .preview else{return false}
        if step == .erase{return accepted && proof != nil && receipt?.state == .verified && plan?.blockers.isEmpty==true}
        guard step == .confirm,valid else{return false}
        if plan != nil{return localPaths.isEmpty || accepted}
        return approved==Set(jobs.map(\.id)) && (!destructive || accepted) && hub?.target.access == .restricted
    }

    private func preview(_ next:Step,_ roots:[String],submit:@escaping(ArchiveDesk,AgentWork,Bool)->Void){
        let agent=bridge.agent
        let ticket=next == .erase ? agent.discover(AgentSubject(.archive,.clear,UUID())):discovery
        guard let ticket,agent.analyze(ticket),agent.present(ticket) else{
            message="核对已过期，请返回重新检查项目。"
            return
        }
        request=Request(ticket:ticket,roots:roots,submit:submit)
        discovery=nil
        accepted=false
        approved=[]
        message=""
        search=""
        step=next
    }
    func commit(){
        guard let request,canCommit else{return}
        let ticket=request.ticket,loss=accepted
        // Per-project gates run again before every push and local mutation.
        let started=bridge.agent.commit(ticket,for:ticket.target,valid:{
            self.request?.ticket===ticket && self.canCommit && request.roots.contains(where:self.bridge.allowed)
        }){work in
            guard self.request?.ticket===work else{bridge.agent.record(work,.preserved);return}
            self.request=nil
            request.submit(self,work,loss)
            self.accepted=false
            self.approved=[]
        }
        if !started{
            back(step == .erase ? .stored:.review)
            message=ArchiveIssue.changed.note
        }
    }
    func confirm(){
        guard step == .review,valid,let discovery,bridge.agent.current(discovery) else{
            message="核对已过期，请返回重新检查项目。"
            return
        }
        if let plan,let endpoint{
            do{try endpoint.check(excluding:plan.root)}
            catch{message=(error as? ArchiveIssue)?.note ?? ArchiveEndpoint.invalid.note;return}
            let files=selection,destination=hub
            preview(.confirm,[plan.root]){desk,ticket,_ in
                desk.run("正在准备独立快照…",ticket:ticket,operation:{queue,allowed,status in
                    try queue.service.archive(plan,selected:files,address:endpoint.value,hub:destination,allowed:{allowed(plan.root)},progress:status)
                },done:desk.stored)
            }
            return
        }
        let name=repo.trimmingCharacters(in:.whitespacesAndNewlines),expected=last,selected=choice
        run("核对已有私有仓库…",operation:{_,_,_ in
            try HubClient().existingPrivate(name,expected:expected)
        }){[self] destination in
            guard !stopped,repo.trimmingCharacters(in:.whitespacesAndNewlines)==name else{return (false,.preserved)}
            hub=destination
            jobs=selected
            preview(.confirm,selected.map(\.id)){desk,ticket,loss in
                let c=desk.bridge,before=ArchiveFS.volume(c.scope.home)
                desk.run("准备逐项处理…",ticket:ticket,operation:{queue,allowed,status in
                    try queue.execute(selected,address:destination.target.url,hub:destination,acceptLoss:loss,
                                      target:c.diskTarget,allowed:allowed,progress:status)
                }){results in
                    desk.outcomes=results
                    desk.diskChange=before.flatMap{start in ArchiveFS.volume(c.scope.home).map{$0-start}}
                    desk.step = .stored
                    if results.count<selected.count{desk.message="已停止。后续 \(selected.count-results.count) 个项目未处理。"}
                    let resolved=results.filter(\.verified).count,changed=results.contains(where:\.changed)
                    let partial=changed || results.contains{$0.receipt != nil}
                    return (changed,resolved==selected.count ? .verified:partial ? .partial:.unknown)
                }
            }
            return (false,.preview)
        }
    }
    func previewRemoval(){
        guard !busy,step == .stored,let proof,proof.receipt==receipt,proof.snapshot.blockers.isEmpty else{return}
        let root=proof.snapshot.root
        preview(.erase,[root]){desk,ticket,loss in
            desk.run("再次核对原件与归档…",ticket:ticket,operation:{queue,allowed,status in
                try queue.service.remove(proof,typedName:proof.snapshot.name,acceptLoss:loss,allowed:{allowed(root)},progress:status)
            }){result in
                desk.proof=nil
                desk.receipt=result
                desk.step = .stored
                return (true,result.state == .removed ? .verified:.partial)
            }
        }
    }
    private func stored(_ result:ArchiveProof)->(Bool,AgentWork.Phase){
        proof=result
        receipt=result.receipt
        selection=Set(result.receipt.parts.map(\.path))
        address=result.receipt.destination
        hub=result.receipt.hub
        rebuild()
        step = .stored
        return (false,.verified)
    }
}

extension ArchiveDesk {
    func input(_ value:String,verified:HubDestination?=nil){
        guard !busy,step == .review,plan != nil else{return}
        let unsafe=ArchiveEndpoint.credentialLike(value)
        message=unsafe ? "已清除带登录信息的地址，请使用不含密码或令牌的仓库地址。":""
        address=unsafe ? "":value
        hub=verified?.valid==true && verified?.target.url==address ? verified:nil
    }
    func browse(_ path:String){
        guard !busy,step == .pick,bridge.allowed(path),!hints.contains(where:{$0.hold && ArchiveFS.intersects(path,$0.path)})
        else{message=ArchiveIssue.protected.note;return}
        run("正在核对文件、实际占用和 Git 状态…",operation:{queue,allowed,_ in
            let result=try queue.service.scanner.plan(path)
            // Stable display and source indices belong to the scanned generation.
            // Toggling an item only partitions these indices; receipt order stays canonical.
            let entries=result.entries,editable=entries.map(\.selectable)
            let order=entries.indices.sorted{a,b in
                if editable[a] != editable[b]{return editable[a]}
                if entries[a].file.size != entries[b].file.size{return entries[a].file.size>entries[b].file.size}
                return entries[a].path<entries[b].path
            }
            let sources=entries.indices.filter{ArchivePolicy.isSource(entries[$0])}
            guard allowed(path) else{throw ArchiveIssue.changed}
            return (snapshot:result,order:order,sources:sources)
        }){[self] result in
            guard !stopped else{return (false,.preserved)}
            catalog=result
            reviewed()
            address=result.snapshot.repo.remote
            message=result.snapshot.repo.note
            suggest()
            return (false,.analyzed)
        }
    }
    private func rebuild(){
        guard let catalog else{return}
        let files=catalog.snapshot.entries,chosen=selection
        var next=[[ArchiveEntry]](repeating:[],count:3)
        for i in catalog.order{
            let file=files[i]
            let index=chosen.contains(file.path) ? 0:file.role == .generated ? 2:1
            next[index].append(file)
        }
        group=next
        omissions=catalog.sources.compactMap{chosen.contains(files[$0].path) ? nil:files[$0]}
        sums=next.map{rows in ArchiveAmount(count:rows.count,bytes:rows.reduce(0){$0+max(0,$1.file.size)})}
    }
    func change(_ items:[ArchiveEntry],include:Bool){
        guard !busy,step == .review else{return}
        let paths=Set(items.filter(\.selectable).map(\.path))
        if include{selection.formUnion(paths)}else{selection.subtract(paths)}
        rebuild()
    }
    func suggest(){
        guard step == .review,let plan else{return}
        selection=plan.suggested
        tab=0
        search=""
        rebuild()
    }
    var earlier:ArchiveReceipt?{
        guard let plan else{return nil}
        return history.first{r in r.state == .verified && r.name==plan.name && r.parts.count+r.omitted==plan.entries.count}
    }
    func revisit(_ record:ArchiveReceipt){
        guard !busy,step == .review,let plan,earlier==record else{return}
        let started=bridge.agent.execute(AgentSubject(.archive,.archive,UUID()),valid:{self.bridge.allowed(plan.root)},confirm:{self.earlier==record}){ticket in
            run("从原仓库重新取回，核对文件与归档记录…",ticket:ticket,operation:{queue,allowed,_ in
                try queue.service.revisit(plan,receipt:record,allowed:{allowed(plan.root)})
            },done:stored)
        }
        if !started{message=ArchiveIssue.changed.note}
    }
    func restore(_ record:ArchiveReceipt,parent:URL){
        guard !busy,[.records,.stored,.pick].contains(step) else{return}
        let path=parent.appendingPathComponent(record.name).path
        let started=bridge.agent.execute(AgentSubject(.archive,.restore,UUID()),valid:{self.bridge.allowed(path)},confirm:{
            self.receipt==record || self.history.contains(record)
        }){ticket in
            run("正在从归档分支取回文件并核对…",ticket:ticket,operation:{queue,allowed,_ in
                try queue.service.restore(record,into:parent,allowed:{allowed(path)})
            }){[self] url in
                restored=url
                receipt=record
                proof=nil
                step = .restored
                return (true,.verified)
            }
        }
        if !started{message=ArchiveIssue.changed.note}
    }
    func panel(_ title:String,_ prompt:String,multiple:Bool=false,file:Bool=false,selected:([URL])->Void){
        guard !busy else{return}
        let panel=NSOpenPanel()
        panel.title=title
        panel.prompt=prompt
        panel.canChooseFiles=file
        panel.canChooseDirectories = !file
        panel.allowsMultipleSelection=multiple
        panel.resolvesAliases=false
        panel.canCreateDirectories=false
        panel.directoryURL=URL(fileURLWithPath:bridge.scope.home+"/Documents",isDirectory:true)
        if panel.runModal() == .OK,!panel.urls.isEmpty{selected(panel.urls)}
    }
    func chooseProject(){panel("选择项目根目录","检查项目"){browse($0[0].path)}}
    func chooseDestination(){panel("选择项目以外的本机 Git 裸仓库","选用仓库"){input($0[0].path)}}
    func chooseParent(_ item:ArchiveReceipt){panel("选择恢复位置，将新建「\(item.name)」","恢复到这里"){restore(item,parent:$0[0])}}
}
