import AppKit
import SwiftUI

// This list lives only for a local foreground decision. It is never part
// of the assistant request, unattended care or "try the recommendation".
enum WorkKind:String,Codable,CaseIterable {
    case rust,clang,packed,rustobj,updater,rollback,stream
    var name:String { labels.name }
    var tab:String { labels.tab }
    private var labels:(name:String, tab:String){
        switch self {
        case .rust: return ("编译索引", "编译索引")
        case .packed: return ("编译库里的重复文件", "发布副本")
        case .clang: return ("可重建的代码索引", "代码索引")
        case .rustobj: return ("编译库里已有的副本", "编译副本")
        case .updater: return ("重复更新包", "更新包")
        case .rollback: return ("旧回退包", "回退包")
        case .stream: return ("可还原的视频裸流", "视频裸流")
        }
    }
    var dish:WhaleDish{
        switch self{case .rust,.clang:return .pancakes;case .rustobj,.packed:return .bento;case .updater:return .taiyaki;case .rollback:return .croissant;case .stream:return .popcorn}
    }
    var consent:String { authorization.consent }
    var effect:String { authorization.effect }
    private var authorization:(consent:String, effect:String){
        switch self {
        case .packed: return ("keep-library-and-restore-copy", "先试着从库里还原，再移除多余的编译文件。源码和库都保留。")
        case .clang: return ("rebuild-clangd-index", "只清理 clangd 生成的代码索引。保留源码和编译产物，重新打开工程时搜索可能暂时变慢。")
        case .rust: return ("rebuild-index", "只清理 Rust 增量索引，保留源码、依赖和程序。下次编译可能变慢。")
        case .rustobj: return ("retain-compiled-archive", "移除库内已有的 .rcgu.o 副本。保留源代码、程序与编译库。直接使用散文件的自定义脚本可能需要重编。")
        case .updater: return ("remove-redundant-copy", "删除外层副本。当前应用、待安装包和更新记录都保留。")
        case .rollback: return ("lose-portable-rollback", "每个版本仍有对应的备份应用，但会少一份可以带走的回退 ZIP。")
        case .stream: return ("depend-on-retained-mp4", "移除 .h264 文件。保留的 MP4 和本机记录都还在且未变动时，可以还原文件内容。")
        }
    }
}
struct WorkOption:Decodable,Equatable,Identifiable {
    let id,folder,evidence,retain:String
    let kind:WorkKind
    let days,files:Int
    let private_bytes:Int64
    struct Member:Decodable,Equatable,Identifiable{
        let name:String
        let private_bytes:Int64
        var id:String{name}
    }
    var members:[Member]?=nil
    var manifest:String?=nil
    var path:String{VolumeInventory.location(folder,area:"home").path}
    var title:String{
        let parts=folder.split(separator:"/")
        if kind == .packed,parts.count>=3{return String(parts[parts.count-3])+" · 发布编译副本"}
        if kind == .clang,parts.count>=4{return String(parts[parts.count-4])+" · clangd"}
        if kind == .rust || kind == .rustobj,parts.count>=4{return String(parts[parts.count-4])+" · "+String(parts[parts.count-2])}
        return String(parts.last ?? "")
    }
    private var validFolder:Bool {
        let parts=folder.split(separator:"/")
        if kind != .clang{return !parts.contains(where:{$0.hasPrefix(".")})}
        guard parts.count>=4,folder.hasSuffix("/.cache/clangd/index"),
              ["Documents","Developer","Projects","IdeaProjects","WorkBuddy","workspace","code","src","repos"].contains(String(parts[0])) else{return false}
        return !parts.dropLast(3).contains(where:{$0.hasPrefix(".")})
    }
    func valid(stamp:Int64)->String? {
        guard VolumeInventory.safe(folder,area:"home",file:true),!folder.contains("\\"),
              validFolder,
              (1...2048).contains(files),(1...100000).contains(days),
              (1...(Int64(1)<<46)).contains(private_bytes),!evidence.isEmpty,!retain.isEmpty else{return nil}
        if kind != .packed && manifest != nil{return nil}
        if kind == .rust || kind == .rustobj || kind == .clang || kind == .packed{
            guard let rows=members,rows.count==files,Set(rows.map(\.name)).count==rows.count,
                  rows.allSatisfy({m in
                      guard (1...Int64(2<<30)).contains(m.private_bytes),m.name.utf8.count<=384,
                            VolumeInventory.safe(m.name,area:"home",file:true),!m.name.contains("\\"),
                            !m.name.split(separator:"/").contains(where:{$0.hasPrefix(".")}) else{return false}
                      if kind == .packed{return ObjectBackup.validName(m.name) && m.private_bytes<=192<<20}
                      if kind == .clang{
                          return m.private_bytes<=32<<20 && m.name.range(of:#"^[a-zA-Z0-9_+.-]{1,180}\.(?:c|cc|cpp|cxx|m|mm)\.[A-F0-9]{16}\.idx$"#,options:.regularExpression) != nil
                      }
                      if kind == .rustobj{return !m.name.contains("/") && m.name.hasSuffix(".rcgu.o")}
                      return m.name.split(separator:"/").count==3 && ["dep-graph.bin","query-cache.bin","work-products.bin"].contains(String(m.name.split(separator:"/").last ?? ""))
                  }),
                  rows.reduce(Int64(0),{$0+$1.private_bytes})==private_bytes else{return nil}
        }else if members != nil{return nil}
        switch kind{
        case .packed:
            guard days>=7,files<=512,ObjectBackup.validFolder(folder),let manifest,manifest.utf8.count==64,
                  manifest.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}) else{return nil}
        case .clang:guard days>=7,files<=512 else{return nil}
        case .rust:
            guard days>=7,files%3==0,folder.hasSuffix("/target/debug/incremental") || folder.hasSuffix("/target/release/incremental") else{return nil}
        case .rustobj:guard days>=7,files<=1024,folder.hasSuffix("/target/debug/deps") else{return nil}
        case .updater:
            guard files==1,folder.hasPrefix("Library/Caches/"),folder.hasSuffix("-updater"),folder.split(separator:"/").count==3 else{return nil}
        case .rollback:guard days>=7,files==1,folder.lowercased().hasSuffix(".zip") else{return nil}
        case .stream:guard days>=7,files==1,TrackEntry.raw(folder) else{return nil}
        }
        let parts=id.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count==5,parts[0]=="W1",parts[1]==String(stamp),parts[2]==kind.rawValue,
              parts[3].utf8.count==16,parts[4].utf8.count==43,parts[3...].allSatisfy({s in
                s.utf8.allSatisfy{(65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0==45 || $0==95}
              }) else{return nil}
        return String(parts[3])
    }
}
struct WorkProof:Decodable {
    struct Hold:Decodable {let kind,reason:String;let count:Int}
    let started_at,expires_at:Date
    let free_bytes:Int64
    let choices:[WorkOption]
    let holds:[Hold]
    let visited:Int
    let limited:Bool
    let blocked:String?
    var observations:[WorkObservation]?=nil
    func valid(at now:Date)->Bool {
        guard now>=started_at,now<expires_at,expires_at.timeIntervalSince(started_at)==900,
              (observations?.count ?? 0)<=96,observations?.allSatisfy(\.valid) != false,
              choices.count<=1024,holds.count<=128,free_bytes>=0,visited>=0,blocked==nil || choices.isEmpty,
              holds.allSatisfy({$0.count>0 && !$0.reason.isEmpty}) else{return false}
        var nonce:String?,seen=Set<String>(),keys=Set<String>()
        for row in choices {
            guard let n=row.valid(stamp:Int64(started_at.timeIntervalSince1970)),nonce==nil || nonce==n,
                  seen.insert(row.id).inserted, keys.insert(ReserveItem.fileKey(row.path)).inserted else{return false}
            nonce=n
        }
        return true
    }
}
struct WorkDecision {
    let rows:[WorkOption]
    let kind:WorkKind
    let session:SpaceGoal
    let ceiling:Int64
    let generation,round:Int
    init?(_ rows:[WorkOption],session:SpaceGoal,ceiling:Int64,generation:Int,round:Int){
        guard let first=rows.first,rows.count<=128,Set(rows.map(\.id)).count==rows.count,
              rows.allSatisfy({$0.kind==first.kind}),ceiling>0,ceiling<=session.target else{return nil}
        self.rows=rows;self.session=session;self.kind=first.kind;self.ceiling=ceiling
        self.generation=generation;self.round=round
    }
    var bytes:Int64{rows.reduce(0){GoalMath.add($0,$1.private_bytes)}}
    var files:Int{rows.reduce(0){$0+$1.files}}
    var ids:[String]{rows.map(\.id)}
}
struct WorkResult:Decodable {
    let kind:WorkKind
    let before_bytes,deleted_bytes,target_bytes:Int64
    let after_bytes:Int64?
    let files,remaining:Int
    let completed:[String]
    let reason:String
    func valid(_ decision:WorkDecision)->Bool{
        guard before_bytes>=0,(after_bytes ?? 0)>=0,!reason.isEmpty,
              kind==decision.kind,target_bytes==decision.ceiling,remaining>=0,
              (0...decision.files).contains(files),(0...decision.bytes).contains(deleted_bytes),
              (files==0)==(deleted_bytes==0),completed.count<=decision.rows.count,
              remaining==decision.rows.count-completed.count,
              completed==Array(decision.ids.prefix(completed.count)) else{return false}
        let done=decision.rows.prefix(completed.count)
        let minFiles=done.reduce(0){$0+$1.files}
        let minBytes=done.reduce(Int64(0)){GoalMath.add($0,$1.private_bytes)}
        if remaining==0{return files==minFiles && deleted_bytes==minBytes}
        let next=decision.rows[completed.count]
        return (minFiles...minFiles+next.files).contains(files) &&
               (minBytes...GoalMath.add(minBytes,next.private_bytes)).contains(deleted_bytes)
    }
    var summary:String{
        let work=files==0 ? "没有删除文件。":"已清理 \(files) 个文件，原独占 "+GoalMath.space(deleted_bytes)+"。"
        guard let end=after_bytes else{return work+reason}
        let difference=end-before_bytes
        let change=difference==0 ? "全盘可用空间未变。":"全盘可用空间"+(difference>0 ? "净增 ":"净减 ")+GoalMath.space(abs(difference))+"。"
        return work+change+reason
    }
}

extension GoalWorkspace {
    func proofRows(_ model:AppModel,at now:Date=Date())->[WorkOption]{
        guard !protectFiles,!editing,workGeneration==model.safetyGeneration,let proof=workProof,proof.valid(at:now),
              proof.blocked==nil,let disk=model.diskPulse.current,let session=model.goalMode.session,
              session.matches(disk,at:now),limit(session.target,session:session,reading:disk) != nil else{return []}
        return proof.choices.filter{!denyFiles([$0.path])}
    }
    func keepProof(_ row:WorkOption,_ model:AppModel) {
        guard model.canAct,proofRows(model).contains(row) else{return}
        held[ReserveItem.fileKey(row.path)]=row.title
        selected=selected.filter{$0.value.family == .service || !denyFiles([$0.value.location])}
        model.goalMode.selection.subtract(model.goalMode.selected.filter{denyFiles([$0.path,$0.keep])}.map(\.id))
        if model.care.selected.contains(where:{denyFiles([$0.path])}){model.care.picks=[]}
        model.disk.picks.subtract(model.disk.selected.filter{denyFiles([$0.path])}.map(\.id))
        model.reviewPicks.subtract(model.reviewItems.filter{denyFiles($0.paths)}.map(\.id))
        model.safetyGeneration += 1
        workGeneration=model.safetyGeneration
        notice="已保留「"+row.title+"」，本轮不会自动改选。"
    }
}

extension AppModel {
    func verifyWork(){
        guard canAct,!objectives.protectFiles,!objectives.editing,
              let session=goalMode.session,objectives.limit(session.target,session:session,reading:DiskReading.current()) != nil else{return}
        let generation=safetyGeneration
        goalMode.phase = .checking
        objectives.workProof=nil;objectives.notice=nil;goalMode.failure=nil
        inspect("goal-audit",budget:"160s",as:WorkProof.self){[weak self] result in
            guard let self else{return}
            self.goalMode.phase = .idle
            guard self.safetyGeneration==generation,self.goalMode.session==session,!self.objectives.protectFiles else{return}
            switch result {
            case .success(let proof) where proof.valid(at:Date()):
                self.objectives.workGeneration=generation;self.objectives.workProof=proof
            case .failure(let e) where e is CancellationError:self.objectives.notice="已停止核实，文件都还在。"
            default:self.objectives.notice="工作文件未能核实，全部保留。"
            }
            if let disk=DiskReading.current(){self.diskPulse.record(disk)}
            self.onChange?()
        }
    }
    func applyProof(_ d:WorkDecision,proposal:AgentWork){
        let accepted=agent.commit(proposal,for:AgentSubject(.works,.clear,d.ids),valid:{
            let current=self.objectives.proofRows(self)
            return self.canAct && d.session==self.goalMode.session && d.generation==self.safetyGeneration &&
                d.round==self.objectives.revision && d.rows.allSatisfy{current.contains($0)} &&
                self.objectives.limit(d.session.target,session:d.session,reading:DiskReading.current())==d.ceiling
        }){work in
            objectives.workResult=nil
            let options=["--kind",d.kind.rawValue,"--accept",d.kind.consent]
            applyGoalBatch(work,command:.products,options:options,ceiling:d.ceiling,ids:d.ids,
                           failure:"未取得完整回执，部分文件可能已处理。请先重新核实。"){(r:WorkResult,_,reading) in
                guard r.valid(d) else{return nil}
                self.objectives.workResult=r
                if d.session==self.goalMode.session,let now=reading,
                   let item=DiskOutcome.workReceipt(r,goal:d.session,reading:now){
                    self.quickSpace.record(item)
                    self.quickSpace.detail=r.reason
                }else{self.quickSpace.dismissReceipt=true}
                return AgentFileResult(r.summary,r.files==0 ? .preserved:r.remaining>0 ? .partial:.reported,
                                       r.deleted_bytes,r.before_bytes,r.after_bytes,r.files>0 ? [d.kind.dish]:[])
            }
        }
        if !accepted {objectives.notice="保护设置、目标或清单已变，未执行。请重新核实。"}
    }
}
