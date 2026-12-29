import AppKit
import SwiftUI

/// Only an explicit foreground confirmation can cross into move(). The scan
/// and the second pass are both read-only. No AI tool or timer enters here.
final class VersionDesk:ObservableObject{
    typealias Pick=VersionHistory.Pick
    @Published private(set) var report:VersionHistory?
    @Published private(set) var picks=[Pick]()
    @Published private(set) var selection=Set<String>()
    @Published private var preview:AgentWork?
    private weak var owner:AppModel?
    var reviewing:Bool {preview != nil}
    @Published private(set) var progress=""
    @Published private(set) var message=""
    @Published private(set) var returns=[PersonalMove.Return]()
    @Published private(set) var moving=false
    @Published private(set) var scope:String?
    private let cli=ForageCLI()
    private let driver=PersonalMove()
    private var job:InspectionTask?
    private var cancel:AgentTransfer?
    private var generation=0
    private var protection=Set<String>()
    private var started=Date.distantPast
    var running:Bool{moving || job != nil}
    var canStop:Bool{job != nil || cancel != nil}
    var chosen:[Pick]{picks.filter{selection.contains($0.id)}}
    private func holds(_ model:AppModel)->Set<String>{Set(model.objectives.held.keys.filter{$0.hasPrefix("file:")})}
    private func permitted(_ p:Pick,_ model:AppModel)->Bool{
        !model.objectives.protectFiles && model.personal.allowsHistory(p.files) &&
            !model.objectives.denyFiles(p.files.map{driver.home.appendingPathComponent($0.path).path})
    }
    func browse(_ model:AppModel,root:String?=nil,long:Bool=false){
        guard !running,model.personal.canEdit,model.personal.selected.isEmpty,model.canAct,!model.objectives.protectFiles else{
            message="请先完成当前操作，或检查本轮保留设置。";return
        }
        owner=model
        reset();scope=root;message="";generation=model.safetyGeneration;protection=holds(model)
        let scan=InspectionTask()
        job=scan;progress="正在按项目整理版本…"
        scan.report={ [weak self,weak scan] stage in
            guard let self,let scan,self.job===scan else{return}
            self.progress=stage.count.map{"正在核对版本 · "+$0} ?? stage.label
        }
        cli.history(root.map{[$0]},long:long,task:scan){[weak self,weak model] outcome in
            guard let self,self.job===scan else{return}
            self.job=nil;self.progress=""
            guard let model,self.generation==model.safetyGeneration,self.protection==self.holds(model),case .success(let r)=outcome,r.valid else{
                self.message="未取得完整可信的版本信息。请缩小范围，或检查保护设置后重试。";return
            }
            self.report=r;self.started=Date()
            self.picks=r.picks.filter{self.permitted($0,model)}.sorted{$0.row.bytes>$1.row.bytes}
            if !r.activity{self.message="未能核实文件是否在用，这次只展示版本。"}
            else if r.picks.count>self.picks.count{self.message="已排除你略过或保留的轮次。"}
        }
    }
    func folder(_ model:AppModel){
        guard !running else{return}
        let p=NSOpenPanel()
        p.title="选择项目文件夹";p.prompt="只读检查";p.canChooseFiles=false;p.canChooseDirectories=true
        p.resolvesAliases=false;p.allowsMultipleSelection=false
        guard p.runModal() == .OK,let url=p.url else{return}
        let prefix=driver.home.path+"/"
        guard url.path.hasPrefix(prefix) else{message="请选择当前用户主目录里的项目文件夹。";return}
        let rel=String(url.path.dropFirst(prefix.count))
        guard rel.contains("/"),PersonalFile.allowed(rel+"/sample.png") else{
            message="请选择文稿、桌面、下载、影片或开发目录中的具体项目。";return
        }
        browse(model,root:rel,long:true)
    }
    func choose(_ proposals:[Pick],on:Bool,individually:Bool=false){
        guard !running,!reviewing,!proposals.isEmpty else{return}
        let ids=Set(proposals.filter{!$0.manualOnly || individually && proposals.count==1}.map(\.id))
        guard !ids.isEmpty else{return}
        if !on{selection.subtract(ids);message="";return}
        let merged=selection.union(ids), batch=picks.filter{merged.contains($0.id)}
        guard merged.count==batch.count,VersionHistory.allowed(batch) else{
            message="这次选得较多。请分批核对，每次最多 4,096 份、96 个目录。没有追加选择。";return
        }
        selection=merged;message=""
    }
    func clear(){guard !running else{return};selection=[];preview=nil;message=""}
    func back(){if !running{preview=nil}}
    func review(){
        guard !running,VersionHistory.allowed(chosen) else{return}
        message=""
        preview=owner?.agent.preview(AgentSubject(.inventory,.store,chosen.map(\.id)))
    }
    private func reset(){selection=[];preview=nil;report=nil;picks=[]}
    func stop(){
        if moving{cancel?.cancel();job?.stop();progress="正在停止并核实结果…";return}
        job?.stop();job=nil;progress="";message="检查已停止，没有移动文件。"
    }
    func safetyChanged(){
        if moving{stop();return}
        if job != nil{stop()}
        if report != nil{reset();message="保护设置已变，先重新检查。"}
    }
    func commit(_ model:AppModel){
        let accepted=chosen
        let subject=AgentSubject(.inventory,.store,accepted.map(\.id))
        func unchanged()->Bool{
            let age=Date().timeIntervalSince(started)
            return (0..<1800).contains(age) && generation==model.safetyGeneration &&
                protection==holds(model) && accepted.allSatisfy{permitted($0,model)}
        }
        guard let preview,!running,VersionHistory.allowed(accepted) else{return}
        let ok=model.agent.commit(preview,for:subject,valid:{unchanged() && model.canAct}){work in
            guard model.personal.beginHistory(model) else{
                self.preview=nil
                message="另一个任务正在核对文件，已保留所选版本。请稍后重新确认。"
                return model.agent.record(work,.preserved)
            }
            let process=AgentTransfer(),transport=driver
            cancel=process;moving=true;progress="正在复核新旧版本、引用和占用…"
            let total=accepted.reduce(0){$0+$1.row.count}
            let scopes=Array(Set(accepted.map{$0.family.root})).sorted()
            process.run(model,work,load:{task,done in
                cli.history(scopes,long:true,task:task,done:done)
            },validate:{unchanged() && $0.recheck(accepted) != nil},move:{fresh,allowed,update in
                VersionHistory.move(accepted,fresh:fresh,driver:transport,running:allowed,progress:update)
            },progress:{[self] i in progress="正在暂存 · \(i) / \(total)"}){[self] receipt,cancelled in
                guard let receipt else{
                    message=cancelled ? "已停止，没有移动文件。":"版本、引用或使用情况已变化，或复核范围不完整。这一批全部留在原处。"
                    return finish(model,changed:false)
                }
                returns+=receipt.backups
                message=receipt.message
                finish(model,changed:!receipt.moved.isEmpty)
            }
        }
        if !ok {reset();message="清单过期、保护已变化或有其他任务。请重新检查。"}
    }
    func undo(_ model:AppModel){
        guard !running,!returns.isEmpty else{return}
        let items=returns
        model.recover(items,paths:items.map{driver.home.path+"/"+$0.source.path},start:{
            guard model.personal.beginHistory(model) else{return false}
            moving=true;progress="正在放回原来的位置…"
            return true
        },restore:driver.putBack){[self] remaining,restored in
            returns=remaining
            message="已放回 \(restored.count) 份。"+(remaining.isEmpty ? "":"另有 \(remaining.count) 份未能还原，没有覆盖原位置的新文件。")
            if !restored.isEmpty && !model.personal.protectRestoredVersions(restored){message+=" 未能记录长期保留。"}
            finish(model,changed:!restored.isEmpty)
        }
    }
    private func finish(_ model:AppModel,changed:Bool){
        job=nil;cancel=nil;progress="";moving=false;reset()
        model.personal.endHistory(model,changed:changed)
    }
}

