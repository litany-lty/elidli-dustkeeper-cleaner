import AppKit
import SwiftUI
import LocalAuthentication
import CryptoKit

final class PersonalDesk:ObservableObject{
    @Published private(set) var rows=[PersonalGroup]()
    @Published private(set) var kept=[PersonalGroup]()
    @Published private(set) var selected=Set<UInt64>()
    @Published private(set) var reading=false
    @Published private(set) var applying=false
    @Published private(set) var progress=""
    @Published private(set) var note=""
    @Published private(set) var limited=false
    @Published private(set) var visited=0
    @Published private(set) var skipped=0
    @Published private(set) var thinking=false
    @Published private(set) var advice=[String:String]()
    @Published private(set) var undoRows=[PersonalMove.Return]()
    @Published private(set) var batchReturns=[ReviewSelection.Return]()
    private var shelfLoaded=false
    func reloadReturns(){
        guard !shelfLoaded else{return}
        shelfLoaded=true
        let home=transport.home.path
        DispatchQueue.global(qos:.utility).async{
            let saved=ReviewShelf(home:home).entries().filter{$0.file.valid || PersonalFile.allowed($0.file.path)}
            DispatchQueue.main.async{self.recordBatch(saved)}
        }
    }
    func recordBatch(_ items:[ReviewSelection.Return]){
        let incoming=Set(items.map{$0.file.inode})
        batchReturns.removeAll{incoming.contains($0.file.inode)}
        batchReturns.append(contentsOf:items)
    }
    func undoBatch(_ model:AppModel,ids:Set<UInt64>?=nil,done:@escaping(Int,Set<UInt64>)->Void={_,_ in}){
        let chosen=batchReturns.filter{ids?.contains($0.file.inode) ?? true}
        guard !chosen.isEmpty,canEdit,model.canAct else{return}
        let root=transport.home.path
        model.recover(chosen,paths:chosen.map{root+"/"+$0.file.path},start:{
            applying=true;model.working=true;progress="正在放回原位置…";return true
        },restore:{row,authorized -> UInt64? in
            row.restoredIdentity(home:root,allowed:PersonalFile.allowed,authorized:authorized)?.ino
        }){[self] remaining,success in
            let restored=Set(success),left=Set(remaining.map{$0.file.inode})
            batchReturns.removeAll{restored.contains($0.file.inode)}
            omitted.formUnion(restored)
            if !restored.isEmpty{invalidateBig();last = .distantPast}
            note="已放回 \(restored.count) 份。"+(left.isEmpty ? "":"有同名或变化，未覆盖。")
            bigNote=note
            finish(model);done(restored.count,left)
        }
    }
    @Published private var approval:AgentApproval<[PersonalGroup]>?
    var confirm:[PersonalGroup] {approval?.selection ?? []}
    @Published var presenting=false
    private var scan:InspectionTask?
    private var order:PriorityAnalysis?
    @Published private(set) var big:DeepReview?
    @Published private(set) var judgments=[String:PriorityChoice]()
    @Published private(set) var receipts=[PriorityAnalysis.Evidence]()
    @Published private(set) var analysisProgress=""
    @Published private(set) var bigNote=""
    @Published private(set) var deepScanning=false
    private var extendedReading=false
    var readingQuick:Bool{reading && !deepScanning && !extendedReading}
    var analysisShortcut:String{
        guard let report=big else{return "按项目找大文件"}
        return report.rows.isEmpty ? "查看上次检查":"继续查看 \(report.rows.count) 组"
    }
    func pauseQuickForAnalysis()->Bool{
        guard readingQuick else{return false}
        cancel()
        note="首页检查已暂停。"
        return true
    }
    func returnFromAnalysis(_ model:AppModel,interrupted:Bool){
        guard interrupted,canEdit,selected.isEmpty else{return}
        if !model.objectives.protectFiles && (big != nil || bigNote.isEmpty) {
            refresh(model,deep:false)
        }else{
            note="首页检查未完成。"
        }
    }
    private var deepVersion=UUID()
    private var deepSafety=0
    private var deepProtection=Set<String>()
    private var originalScope:Data?
    private var reviewPlan:PriorityPlan?
    private var selectionPlan:PriorityPlan?
    var deepPlan:PriorityPlan?{reviewPlan}
    // Freeze both the visible subset and the credential generation shown
    // in the dialog. A renewed key or a later scan requires a new decision.
    struct AnalysisRequest {
        fileprivate let scan,round:UUID
        fileprivate let ticket:UUID?
        let plan:PriorityPlan
    }
    private var analysisRound=UUID()
    private var personalVersion=UUID()
    private func proposal(_ deep:Bool,ids:Set<String>?=nil)->AnalysisRequest? {
        guard canEdit,!waiting,selected.isEmpty,var plan=deep ? reviewPlan:selectionPlan else{return nil}
        if let ids {
            guard let visible=plan.limited(to:ids) else{return nil}
            plan=visible
        }
        return AnalysisRequest(scan:deep ? deepVersion:personalVersion,round:analysisRound,ticket:ticket,plan:plan)
    }
    func requestForPersonal(_ ids:Set<String>)->AnalysisRequest?{proposal(false,ids:ids)}
    func requestForVisible(_ ids:Set<String>)->AnalysisRequest?{proposal(true,ids:ids)}
    var lastScope:Data?{originalScope}
    var resuming:Bool{
        guard !receipts.isEmpty,!judgments.isEmpty,let remaining=reviewPlan else{return false}
        return remaining.units.allSatisfy{judgments[$0.key]==nil}
    }
    var canAnalyzeLarge:Bool{canEdit && selected.isEmpty && reviewPlan != nil && !waiting}
    func reportProblem(_ message:String){bigNote=message}
    private var reconnect:OneBatchAccess?
    private var activeOnly=BrainSession()
    private static let rememberKey="manualEncryptedConnection.v1"
    @Published private(set) var waiting=false
    @Published private(set) var connection=""
    private var triedResume=false
    private var ticket:UUID?{activeOnly.ticket ?? (BrainConfig.enabled ? BrainSession.live.ticket:nil)}
    var connected:Bool{ticket != nil}
    var remembered:Bool{UserDefaults.standard.string(forKey:Self.rememberKey)=="encrypted-file-v1"}
    func savedForAnalysis(_ key:String){
        forgetAnalysis()
        guard BrainConfig.acceptsInput(key),activeOnly.accept(key,as:.encryptedFile) else{return}
        UserDefaults.standard.set("encrypted-file-v1",forKey:Self.rememberKey)
        triedResume=true
        connection="已加密保存 · 仅在你主动分析时使用"
    }
    var manualConnection:Bool{activeOnly.ticket != nil}
    func forgetAnalysis(){
        reconnect?.cancel()
        reconnect=nil
        if thinking {cancel()}
        UserDefaults.standard.removeObject(forKey:Self.rememberKey)
        activeOnly.clear()
        connection="主动分析已断开。"
    }
    // Only users who previously chose this encrypted file may resume it.
    // Neither opening the window nor a restored connection starts a request.
    func resumeRemembered(){
        guard remembered,!connected,!triedResume,!waiting else{return}
        triedResume=true
        connection="正在恢复主动分析连接…"
        reconnect=OneBatchAccess.open{[weak self] value in
            guard let self else{return}
            self.reconnect=nil
            guard self.remembered,!self.connected,!self.waiting else{return}
            if let problem=self.activeOnly.restore(value){
                self.connection=problem
                if value != nil {UserDefaults.standard.removeObject(forKey:Self.rememberKey)}
            }else{self.connection="已从本机加密文件连接 · 仅在你主动分析时使用"}
        }
    }
    private func current(_ request:AnalysisRequest,deep:Bool,model:AppModel)->Bool{
        guard !reading,!applying,confirm.isEmpty,selected.isEmpty,!model.objectives.protectFiles,
              request.scan==(deep ? deepVersion:personalVersion) else{return false}
        let age=deep ? Date().timeIntervalSince1970-Double(big?.at ?? 0):Date().timeIntervalSince(last)
        return age>=0 && age<1800 && (deep ? big != nil:inventory != nil) &&
            (deep ? deepSafety:epoch)==model.safetyGeneration && (deep ? deepProtection:protection)==heldPaths(model)
    }
    func authorize(_ model:AppModel,remember:Bool,deep:Bool=false,request:AnalysisRequest?=nil,
                   lookup:@escaping (LAContext)->BrainConfig.OneRead=BrainConfig.readLocalForAnalysis,
                   environment:GoalAdvisor.Environment?=nil){
        analyze(model,deep:deep,request:request,environment:environment,connect:(remember,lookup))
    }
    func ask(_ model:AppModel,deep:Bool=false,request:AnalysisRequest?=nil,environment:GoalAdvisor.Environment?=nil){
        analyze(model,deep:deep,request:request,environment:environment,connect:nil)
    }
    var fingerprint:String{Self.fingerprint(confirm)}
    private static func fingerprint(_ groups:[PersonalGroup])->String{
        let lines=groups.flatMap(\.members).sorted{$0.inode<$1.inode}.map{f in
            "\(f.device)|\(f.inode)|\(f.parent)|\(f.modified)|\(f.changed)|\(f.born)|\(f.size)|\(f.exclusive)|\(f.path)\n"
        }.joined()
        return SHA256.hash(data:Data(lines.utf8)).prefix(10).map{String(format:"%02x",$0)}.joined()
    }
    private var inventory:PersonalList?
    private var last=Date.distantPast
    private var previous=[PersonalGroup]()
    private var omitted=Set<UInt64>()
    var omittedForReview:Set<UInt64>{omitted}
    private var epoch=0
    private var protection=Set<String>()
    // Memory fluctuations do not change a file decision. Only real holds do.
    private func heldPaths(_ model:AppModel)->Set<String>{
        Set(model.objectives.held.keys.filter{$0.hasPrefix("file:")})
    }
    private var barrier:AgentTransfer?
    private var holds:Set<String>=[]
    private let reader=ForageCLI()
    let versions=VersionDesk()
    func allowsHistory(_ items:[PersonalFile])->Bool{
        !items.contains{omitted.contains($0.inode) || (!holds.isEmpty && holds.contains($0.stamp))}
    }
    func beginHistory(_ model:AppModel)->Bool{
        guard model.canAct,canEdit,selected.isEmpty,presenting else{return false}
        applying=true;model.working=true
        return true
    }
    func endHistory(_ model:AppModel,changed:Bool){
        if changed{pictureChanged("文件位置发生变化，请重新核对。")}
        finish(model)
    }
    func protectRestoredVersions(_ files:[PersonalFile])->Bool{
        guard let next=try? storage.update(files,keep:true) else{return false}
        holds=next;return true
    }
    private let transport:PersonalMove
    private let storage:PersonalHolds
    init(transport:PersonalMove=PersonalMove()){
        self.transport=transport
        storage=PersonalHolds(home:transport.home)
    }
    deinit { reconnect?.cancel(); activeOnly.clear() }
    var ready:Bool{inventory != nil}
    var canEdit:Bool{!reading && !applying && !thinking && confirm.isEmpty}
    var canStop:Bool{barrier != nil}
    var chosen:[PersonalGroup]{rows.compactMap{$0.retaining{self.selected.contains($0.inode)}}}
    var bytes:Int64{chosen.reduce(0){GoalMath.add($0,$1.exclusive)}}
    var shortlist:[PersonalGroup]{
        let available=rows.filter{$0.exclusive>0}
        if available.isEmpty{return Array(rows.prefix(3))}
        var seen=Set<String>()
        let variety=available.filter{seen.insert($0.kind).inserted}
        let first=Array(variety.prefix(3))
        return first + available.filter{g in !first.contains(where:{$0.id==g.id})}.prefix(3-first.count)
    }
    func progressLabel()->String{progress.isEmpty ? "正在找值得先看的文件…":progress}
    private func denied(_ m:AppModel,_ f:PersonalFile)->Bool{
        m.objectives.denyFiles([transport.home.appendingPathComponent(f.path).path])
    }
    private func rebuild(_ model:AppModel){
        guard let inventory else{return}
        var visible=[PersonalGroup](),hidden=[PersonalGroup]()
        for group in inventory.rows{
            var optOut=Set<UInt64>()
            for f in group.members where !holds.isEmpty && holds.contains(f.stamp){optOut.insert(f.inode)}
            if let kept=group.retaining({optOut.contains($0.inode) && !denied(model,$0)}){hidden.append(kept)}
            if let next=group.retaining({!omitted.contains($0.inode) && !optOut.contains($0.inode) && !denied(model,$0)}){visible.append(next)}
        }
        rows=visible;kept=hidden
        selected.formIntersection(rows.flatMap{$0.available.map(\.inode)})
        personalVersion=UUID()
        previous=rows;advice=[:]
        selectionPlan=PriorityPlan(rows.filter{$0.exclusive>0 && $0.available.count==$0.members.count}.map{
            .init(key:$0.id,bytes:$0.exclusive,fact:$0.fact)
        },partial:inventory.limited,merge:true)
    }
    func install(_ report:PersonalList,model:AppModel)->Bool{
        guard report.valid,let saved=try? storage.read() else{return false}
        inventory=report;holds=saved
        last=Date();epoch=model.safetyGeneration;protection=heldPaths(model)
        selected=[];approval=nil;advice=[:];limited=report.limited;visited=report.visited;skipped=report.skipped
        rebuild(model)
        if !report.activity{note="未核实文件是否在用。可以先在 Finder 查看，稍后重查。"}
        return true
    }
    func appear(_ model:AppModel){
        reloadReturns()
        guard !ProcessInfo.processInfo.arguments.contains("--demo"),canEdit,!presenting else{return}
        resumeRemembered()
        if model.safetyGeneration != epoch || heldPaths(model) != protection {
            invalidateBig();selected=[];rebuild(model);last = .distantPast
        }
        guard selected.isEmpty,Date().timeIntervalSince(last)>600,!model.objectives.protectFiles else{return}
        refresh(model,deep:false)
    }
    func refresh(_ model:AppModel,deep:Bool){
        guard canEdit,selected.isEmpty,!model.objectives.protectFiles else{return}
        let job=InspectionTask(),gen=model.safetyGeneration
        extendedReading=deep
        scan=job;reading=true;note="";progress=deep ? "正在查更多工作目录…":"正在整理下载包、试片和旧版本…"
        job.report={ [weak self,weak job] stage in
            guard let self,let job,self.scan===job,let count=stage.count else{return}
            self.progress=count
        }
        reader.inspect("goal-picks",budget:deep ? "55s":"7s",task:job,as:PersonalList.self){[weak self] result in
            guard let self,self.scan===job else{return}
            self.scan=nil;self.reading=false;self.progress=""
            guard gen==model.safetyGeneration,!model.objectives.protectFiles,
                  case .success(let report)=result,self.install(report,model:model) else{
                self.note="检查未完成，请重新检查。若系统限制了访问，请在 Finder 查看。";self.last = .distantPast
                self.selected=[];self.rows=[];self.inventory=nil;self.kept=[];self.previous=[]
                self.selectionPlan=nil;self.advice=[:];self.skipped=0;self.visited=0;self.limited=false;return
            }
        }
    }
    func cancel(){
        guard !applying else{barrier?.cancel();scan?.stop();return}
        reconnect?.cancel()
        reconnect=nil
        if !remembered {activeOnly.clear();connection=""}
        if let run=order,run.active {run.cancel();return}
        message("已停止，文件保持原样。",deep:deepScanning)
        analysisRound=UUID();scan?.stop();scan=nil;reading=false;thinking=false;deepScanning=false;order=nil
    }
    func set(_ files:[PersonalFile],on:Bool){
        guard canEdit else{return}
        let eligible=Set(rows.flatMap{$0.available.map(\.inode)})
        let ids=Set(files.filter(\.available).map(\.inode)).intersection(eligible)
        if on{
            guard selected.union(ids).count<=24000 else{note="一次最多选 24,000 份，请分批处理。";return}
            selected.formUnion(ids)
        }else{selected.subtract(ids)}
    }
    func clear(){if canEdit{selected=[]}}
    func keepNewest(_ group:PersonalGroup,model:AppModel){
        let files=group.ordered
        guard canEdit,model.canAct,group.kind=="installer",files.count>1,let latest=files.first,
              latest.modified>files[1].modified,rows.contains(where:{$0.id==group.id && $0.members==group.members}),
              files.allSatisfy({$0.name==latest.name}),latest.available,transport.verified(latest) else{
            note="没有唯一且可核实的最近版本，请手动挑选。";return
        }
        let rest=files.dropFirst().filter(\.available)
        guard !rest.isEmpty,selected.union(rest.map(\.inode)).subtracting([latest.inode]).count<=24000 else{return}
        preserve([latest],keep:true,model:model)
        guard holds.contains(latest.stamp) else{return}
        set(Array(rest),on:true)
        note="最近一份已放入「已保留」，其余可处理版本已选中。"
    }
    // Offer a single, explicit shortcut only within one filtered version
    // family. No dates are inferred from file names. Never include the peer.
    static func olderInstallers(_ groups:[PersonalGroup],query:String)->[PersonalFile]{
        guard query.trimmingCharacters(in:.whitespacesAndNewlines).count>=2,
              let first=groups.first,!first.peer.isEmpty,
              groups.allSatisfy({$0.kind=="installer" && $0.folder==first.folder &&
                  $0.peer==first.peer && $0.members.count==1 && $0.members[0].directory==first.folder}),
              (first.peer as NSString).deletingLastPathComponent==first.folder else{return []}
        let files=groups.flatMap(\.available).filter{$0.days>=7 && $0.exclusive>0 && $0.path != first.peer}
        return files.count>=2 ? files:[]
    }
    func skip(_ group:PersonalGroup,model:AppModel){
        guard canEdit else{return}
        omitted.formUnion(group.members.map(\.inode));invalidateBig();rebuild(model);note="本轮已略过。"
    }
    var canReset:Bool{!omitted.isEmpty}
    func resetSkipped(_ model:AppModel){
        guard canEdit else{return}
        omitted=[];invalidateBig();note="";rebuild(model)
    }
    func preserve(_ files:[PersonalFile],keep:Bool,model:AppModel){
        guard canEdit,model.canAct,!files.isEmpty else{return}
        do{
            holds=try storage.update(files,keep:keep);invalidateBig()
            rebuild(model)
            note=keep ? "已保留这 \(files.count) 份。版本变化后再看。":"已放回待选清单，没有勾选。"
        }catch{note="无法记录保留决定，未处理文件。"}
    }
    func reveal(_ f:PersonalFile){
        guard transport.verified(f) else{note="原位置有变化，请重新检查。";return}
        NSWorkspace.shared.activateFileViewerSelecting([transport.home.appendingPathComponent(f.path)])
    }
    func review(_ model:AppModel){
        guard canEdit,!selected.isEmpty,model.canAct,!model.objectives.protectFiles else{return}
        let items=chosen,files=items.flatMap(\.members)
        guard files.count==selected.count,files.allSatisfy({$0.available && !denied(model,$0)}),
              model.safetyGeneration==epoch,heldPaths(model)==protection else{
            selected=[];note="保护设置已变，请重新检查。";rebuild(model);last = .distantPast;return
        }
        let review=AgentApproval<[PersonalGroup]>()
        let seal=Self.fingerprint(items)
        if review.present(items,for:AgentSubject(.inventory,.store,seal),alternate:AgentSubject(.inventory,.clear,seal),in:model){
            approval=review
        }
    }
    func back(){if !applying{approval=nil}}
    private func finish(_ model:AppModel){
        scan=nil;barrier=nil;selected=[];approval=nil;applying=false;progress=""
        model.working=false
        if let d=DiskReading.current(){model.diskPulse.record(d)}
    }
    func commit(_ model:AppModel,permanent:String?=nil){
        if let permanent,permanent != fingerprint{back();note="清单已变化，未处理。";return}
        guard !confirm.isEmpty,!applying,model.canAct else{return}
        let accepted=confirm
        let all=accepted.flatMap(\.members)
        let expected=AgentSubject(.inventory,permanent == nil ? .store:.clear,fingerprint)
        let members=Set(all.map(\.inode))
        guard let ticket=approval?.take(expected,in:model) else{back();note="清单已过期，请重新核对。";return}
        func unchanged()->Bool{
            members==selected && all.count==members.count && model.safetyGeneration==epoch &&
                heldPaths(model)==protection && !model.objectives.protectFiles &&
                all.allSatisfy{$0.available && !denied(model,$0)}
        }
        let began=model.agent.commit(ticket,for:expected,valid:{model.canAct && unchanged()}){work in
            let parents=Set(all.map(\.directory)+accepted.filter{$0.kind=="duplicate"}.map{($0.peer as NSString).deletingLastPathComponent})
            let process=AgentTransfer(),driver=transport
            barrier=process;applying=true;model.working=true;progress="正在复核所选文件…"
            var start:DiskReading?
            let goal=model.goalMode.session
            process.run(model,work,load:{task,done in
                reader.checkPersonal(parents,task:task,done:done)
            },validate:{[self] _ in
                start=DiskReading.current()
                return unchanged() && (try? storage.read())==holds
            },move:{report,allowed,update in
                driver.apply(accepted,fresh:report,permanent:permanent != nil,allowed:allowed,step:update)
            },progress:{[self] n in
                progress=(permanent == nil ? "正在暂存　":"正清理所选文件　")+"\(n) / \(all.count)"
            }){[self] answer,cancelled in
                guard let result=answer else{
                    note=cancelled ? "已取消，未移动文件。":"文件或保护状态已变。没有移动，请重新检查。"
                    return finish(model)
                }
                let recheck=result.permanent && !result.moved.isEmpty && start != nil
                if recheck{
                    DispatchQueue.main.async{
                        self.barrier=nil
                        self.progress="已永久清理 \(result.moved.count) 份，正在复测整盘余量…"
                    }
                }
                let large=result.moved.reduce(Int64(0)){GoalMath.add($0,$1.exclusive)} >= (256<<20)
                DispatchQueue.main.asyncAfter(deadline:.now()+(recheck ? (large ? 8.0:3.0):0)){
                    self.undoRows.append(contentsOf:result.backups)
                    self.note=result.message
                    if recheck{
                        let current=DiskReading.current()
                        if let start,let end=current,let delta=DiskOutcome.netSample(start,end){
                            let difference=delta==0 ? "未变":(delta<0 ? "减少 ":"增加 ")+WorkStudy.space(abs(delta))
                            self.note+=" 整盘可用"+difference+"，含其他读写。"
                            if let goal,model.goalMode.session==goal,
                               let receipt=DiskOutcome.manual(result,goal:goal,start:start,end:end){
                                model.quickSpace.record(receipt)
                                model.quickSpace.detail=nil
                            }
                        }else{self.note+=" 未取得同一磁盘的复测值。"}
                    }
                    let moved=Set(result.moved.map(\.inode))
                    if let current=self.inventory{
                        let remaining=current.rows.compactMap{$0.retaining{!moved.contains($0.inode)}}
                        self.inventory=PersonalList(rows:remaining,visited:current.visited,protected:current.protected,
                            skipped:current.skipped,limited:current.limited,activity:current.activity)
                    }
                    self.rebuild(model)
                    self.last = .distantPast
                    if !result.moved.isEmpty{
                        self.invalidateBig()
                        model.care.plan=nil;model.goalMode.plan=nil;model.spaceReview=nil
                        model.disk=DiskInspection();model.menu=nil
                    }
                    self.finish(model)
                }
            }
        }
        if !began{back();note="选择已变，未移动。"}
    }
    func undo(_ model:AppModel){
        guard canEdit,model.canAct,!undoRows.isEmpty else{return}
        let driver=transport,items=undoRows
        model.recover(items,paths:items.map{driver.home.path+"/"+$0.source.path},start:{
            applying=true;model.working=true;progress="正在放回原位置…";return true
        },restore:driver.putBack){[self] remaining,returned in
            let restored=Set(returned.map(\.inode))
            undoRows=remaining
            batchReturns.removeAll{restored.contains($0.file.inode)}
            note="已放回 \(returned.count) 份。"
            if !returned.isEmpty{
                invalidateBig()
                if !protectRestoredVersions(returned){note+=" 未能记住保留选择。"}
            }
            if !remaining.isEmpty{note+=" \(remaining.count) 份无法还原，请核对原位置和暂存记录。没有覆盖新文件。"}
            last = .distantPast
            finish(model)
        }
    }

    private func message(_ value:String,deep:Bool){
        if deep{bigNote=value}else{note=value}
    }
    func pictureChanged(_ message:String){
        invalidateBig();bigNote=message;last = .distantPast
        selected=[];previous=[];selectionPlan=nil;advice=[:];rows=[];kept=[];inventory=nil
    }
    private func invalidateBig(){
        deepVersion=UUID();big=nil;judgments=[:];receipts=[];reviewPlan=nil;bigNote=""
    }
    func checkLarge(_ model:AppModel,scope:Data?=nil){
        guard canEdit,selected.isEmpty,!model.objectives.protectFiles,!ProcessInfo.processInfo.arguments.contains("--demo") else{return}
        guard (scope?.count ?? 0) <= 24<<20 else{bigNote="清单过大，请缩小核对范围。";return}
        let job=InspectionTask(deepReview:true),generation=model.safetyGeneration,protected=heldPaths(model)
        invalidateBig();originalScope=scope
        scan=job;reading=true;deepScanning=true;progress=scope==nil ? "正在查找大项目…":"正在重新核对文件版本…"
        job.report={ [weak self,weak job] stage in
            guard let self,let job,self.scan===job else{return}
            self.progress=stage.count.map{stage.label+" · "+$0} ?? stage.label
        }
        reader.deepReview(scope:scope,task:job){[weak self,weak model] result in
            guard let self,self.scan===job else{return}
            self.scan=nil;self.reading=false;self.deepScanning=false;self.progress=""
            guard let model,generation==model.safetyGeneration,protected==self.heldPaths(model),!model.objectives.protectFiles,
                  case .success(let value)=result,value.valid else{
                self.bigNote="未取得有效结果。请核对范围、文件版本和保留设置后重试。没有发送请求。";return
            }
            self.installLarge(value,model:model)
        }
    }
    func installLarge(_ result:DeepReview,model:AppModel){
        guard result.valid,!model.objectives.protectFiles,canEdit else{return}
        let all=result.rows.filter{group in
            if !omitted.isEmpty,group.members.contains(where:{m in
                self.omitted.contains(m.id) || (m.peer.map{self.omitted.contains($0.inode)} ?? false)
            }){return false}
            if !model.objectives.pausesUnattended{return true}
            let paths=group.members.flatMap{[$0.file.path,$0.peer?.path].compactMap{$0}.map{self.transport.home.appendingPathComponent($0).path}}
            return !model.objectives.denyFiles(paths)
        }
        let held=result.count-all.reduce(0){$0+$1.members.count}
        invalidateBig();deepSafety=model.safetyGeneration;deepProtection=heldPaths(model)
        big=DeepReview(schema:result.schema,at:result.at,requested:result.requested,visited:result.visited,skipped:result.skipped,
                       changed:result.changed,protected:result.protected+held,shared:result.shared,limited:result.limited,
                       activity:result.activity,rows:all)
        let ready=all.filter{!$0.busy}
        reviewPlan=PriorityPlan(ready.map{.init(key:$0.id,bytes:$0.bytes,fact:$0.fact,project:$0.folder)},
                                  partial:result.limited || result.skipped+result.changed+result.protected+held>0 || ready.count != all.count)
        if !result.activity{bigNote="未能核实占用状态，全部暂留。"}
        else if ready.isEmpty {bigNote="没有可在线复核的空闲组。"}
    }
    private func analyze(_ model:AppModel,deep:Bool,request:AnalysisRequest?,environment:GoalAdvisor.Environment?,
                         connect:(remember:Bool,lookup:OneBatchAccess.Lookup)?){
        guard let full=proposal(deep) else{return}
        let scope=request ?? full
        guard scope.round==full.round,scope.ticket==full.ticket,current(scope,deep:deep,model:model) else{
            message("清单、保护设置、连接或分析进度已变化，请重新确认。未发送请求。",deep:deep)
            return
        }
        let open=connected ? nil:connect
        guard connected || environment != nil || open != nil else{
            message("当前只用本机建议，请先连接 DeepSeek。",deep:deep);return
        }
        let plan=scope.plan,ctx=CleanupQuestion.Context.current(model)
        var credential:BatchAccess?
        var env=environment
        if let open {
            reconnect?.cancel()
            reconnect=nil
            connection=""
            let remember=open.remember && environment==nil
            credential=BatchAccess(lookup:open.lookup){[weak self] session in
                guard let self else{return false}
                if remember {UserDefaults.standard.set("encrypted-file-v1",forKey:Self.rememberKey)}
                self.activeOnly=session
                self.triedResume=true
                self.connection=remember ? "已从本机加密文件连接 · 仅在你主动分析时使用":"仅分析本批"
                return remember
            }
        }else if env==nil {
            env=manualConnection ? GoalAdvisor.batchEnvironment(activeOnly,live:false):GoalAdvisor.batchEnvironment(.live,live:true)
        }
        let token=UUID(),offset=deep ? receipts.count:0
        analysisRound=token
        thinking=true
        analysisProgress=""
        message("",deep:deep)
        let earlier=deep ? judgments:[:]
        let run=PriorityAnalysis(plan,environment:env,gap:ctx.gap){[weak model,weak self] in
            guard let model,let self,self.analysisRound==token,self.current(scope,deep:deep,model:model) else{return false}
            return ctx.ticket==(BrainConfig.enabled ? BrainSession.live.ticket:nil)
        }
        order=run
        var applied=0
        run.start(after:offset,opening:credential){[weak self] run in
            guard let self,self.order===run,self.analysisRound==token else{return}
            let opening=self.waiting
            if opening != run.waiting {self.waiting=run.waiting}
            if run.waiting{return}
            if !run.active {
                self.order=nil
                self.thinking=false
                if !self.manualConnection {self.connection=""}
                if !run.attempted {self.analysisRound=scope.round}
                if opening || !run.attempted {self.message(run.note ?? "未发送请求。",deep:deep);return}
            }
            guard scope.scan==(deep ? self.deepVersion:self.personalVersion) else{return}
            if !deep && run.receipts.isEmpty {self.advice=[:];self.rows=self.previous}
            self.analysisProgress=run.progress
            let fresh=run.picks.dropFirst(applied)
            if deep{
                if run.invalid {self.judgments=earlier}
                else{self.judgments.merge(fresh.map{($0.id,$0)}){_,new in new}}
                let recorded=self.receipts.count-offset
                self.receipts.append(contentsOf:run.receipts.dropFirst(recorded))
            }else if run.invalid {self.advice=[:]}
            else {self.advice.merge(fresh.map{($0.id,$0.call.title)}){_,new in new}}
            applied=run.picks.count
            guard !run.active else{return}
            if deep{
                let narrowed=plan.units.count != self.reviewPlan?.units.count
                let small=plan.smaller || run.receipts.contains{$0.outcome=="unreliable"}
                let left=self.reviewPlan?.remaining(after:Set(self.judgments.keys),smaller:small)
                self.reviewPlan=left
                let summary=(offset>0 || narrowed) ? PriorityAnalysis.resumed(choices:self.judgments.count,left:left?.units.count ?? 0,
                    history:self.receipts,problem:run.stopped ? "已停止。":(run.failure?.explanation ?? "")):run.summary
                self.message(summary,deep:true)
            }else{
                self.message(run.summary,deep:false)
                let map=Dictionary(uniqueKeysWithValues:self.previous.map{($0.id,$0)})
                self.rows=run.picks.compactMap{map[$0.id]}+self.previous.filter{self.advice[$0.id]==nil}
            }
        }
    }
    func local(){guard canEdit else{return};rows=previous;advice=[:];note=""}
}
