import AppKit
import SwiftUI

struct WorkspaceReview:Decodable {
    let usage:GoalUsageReport
    let renders:RenderReview
    let recent:[RecentWork]
    var captures:CaptureDetails?=nil
    var work_audit:WorkProof?=nil
}

struct RecentWork:Decodable,Equatable {
    let area,kind:String
    let files:Int
    let private_bytes:Int64
    var label:String?{
        guard (1...1_800_000).contains(files),private_bytes>=16<<20 else{return nil}
        let origin:String
        switch area{
        case "work":origin="创作工作区"
        case "scratch":origin="临时工作区"
        default:return nil
        }
        let category:String
        switch kind {
        case "android":category="安卓安装包"
        case "installer":category="安装包"
        case "media":category="影音文件"
        case "build":category="编译文件"
        case "archives":category="压缩包"
        case "model":category="模型与数组"
        case "images":category="图片"
        case "source":category="工程与素材"
        default:return nil
        }
        return origin+" · "+String(files)+" 份"+category
    }
    static func prominent(_ rows:[RecentWork],total:Int64)->[RecentWork] {
        guard rows.count<=16,total>0 else{return []}
        var remaining=total,seen=Set<String>()
        for row in rows{
            guard row.label != nil,row.private_bytes<=remaining,seen.insert(row.area+"."+row.kind).inserted else{return []}
            remaining-=row.private_bytes
        }
        return rows.filter{$0.private_bytes>=64<<20}.sorted{$0.private_bytes>$1.private_bytes}
    }
}

struct RenderShot:Decodable,Identifiable,Equatable {
    let folder,cut:String
    let width,height,capture_width,capture_height,days,count,total:Int
    let bytes:Int64
    let outside:Int
    let outside_bytes:Int64
    let all_id,outside_id:String
    var id:String{folder}
    var title:String{(folder as NSString).lastPathComponent}
    var url:URL{FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents").appendingPathComponent(folder)}
    var rescaled:Bool{width != capture_width || height != capture_height}
    func ticket(_ includeUsed:Bool)->String{includeUsed ? all_id:outside_id}
    func bytes(_ includeUsed:Bool)->Int64{includeUsed ? bytes:outside_bytes}
    func count(_ includeUsed:Bool)->Int{includeUsed ? count:outside}
    func valid(_ parent:GoalUsageReport.Area)->Bool{
        guard parent.wellFormed,parent.renderLayout,!parent.open,folder.hasPrefix(cut+"/"),
              cut==parent.folder || cut.hasPrefix(parent.folder+"/"),
              folder.utf8.count<=900,!folder.contains("\\"),!folder.contains(":"),
              !folder.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}),
              folder.split(separator:"/",omittingEmptySubsequences:false).allSatisfy({!$0.isEmpty && !$0.hasPrefix(".")}) else{return false}
        return (320...1920).contains(width) && (180...1080).contains(height) &&
            (width...2304).contains(capture_width) && (height...1296).contains(capture_height) &&
            abs(width*capture_height-height*capture_width)<=max(width,height) &&
            (3...100000).contains(days) && (12...10000).contains(total) && (1...total).contains(count) &&
            (0...count).contains(outside) && bytes>0 && bytes<=parent.exclusive &&
            (0...bytes).contains(outside_bytes) && (outside>0) == (outside_bytes>0) &&
            (outside==count) == (outside_bytes==bytes) && (outside==0) == outside_id.isEmpty
    }
}

struct RenderReview:Decodable {
    let groups:[RenderShot]
    let expires_at:Date
    let logged:Int
    let held_bytes:Int64
    let breakdown:[String:Int64]
    let limited:Bool
    func valid(_ usage:GoalUsageReport,at now:Date)->Bool{
        guard !limited,!usage.limited,usage.activity_known,usage.valid(at:now),
              now<expires_at,(899...901).contains(expires_at.timeIntervalSince(usage.scanned_at)),
              groups.count<=128,(groups.count...4096).contains(logged),(0...usage.exclusive).contains(held_bytes) else{return false}
        var remaining=usage.exclusive
        for (kind,n) in breakdown {
            guard ["other","images","frames","media","archives","source","model"].contains(kind),(0...remaining).contains(n) else{return false}
            remaining-=n
        }
        guard remaining==0 else{return false}
        var names=Set<String>(),ticketSet=Set<String>(),perTask=[String:Int64]()
        let stamp=Int64(usage.scanned_at.timeIntervalSince1970)
        for g in groups{
            guard let parent=usage.rows.first(where:{g.folder.hasPrefix($0.folder+"/")}),g.valid(parent),
                  names.insert(g.folder.precomposedStringWithCanonicalMapping.lowercased()).inserted else{return false}
            let prefix="R1.\(stamp)."
            for id in [g.all_id,g.outside_id] where !id.isEmpty{
                guard id.hasPrefix(prefix),id.utf8.count==prefix.utf8.count+43,
                      id.dropFirst(prefix.count).utf8.allSatisfy({(65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0==45 || $0==95}),
                      ticketSet.insert(id).inserted else{return false}
            }
            guard !g.all_id.isEmpty else{return false}
            let sum=perTask[parent.folder] ?? 0
            guard g.bytes<=parent.exclusive-sum else{return false}
            perTask[parent.folder]=sum+g.bytes
        }
        return perTask.values.reduce(held_bytes,GoalMath.add)==(breakdown["frames"] ?? 0)
    }
}

struct RenderResult:Decodable {
    let before_bytes:Int64
    let after_bytes:Int64?
    let target_bytes,deleted_bytes:Int64
    let files,completed,remaining:Int
    let reason:String
    var summary:String{
        var words=[files==0 ? "本次未清理渲染帧":"已清理 \(files.formatted()) 张渲染帧 · "+GoalMath.space(deleted_bytes)]
        if let after=after_bytes,before_bytes>=0,after>=0{
            let delta=after-before_bytes
            words.append(delta==0 ? "全盘可用空间没有净变化":"全盘净"+(delta>0 ? "增":"减")+GoalMath.space(abs(delta)))
            words.append("当前可用 "+GoalMath.gib(after))
        }else{words.append("全盘变化待复测")}
        if remaining>0{words.append("还有 \(remaining) 组未完成")}
        return words.joined(separator:"，")+"。"+reason
    }
}

extension GoalWorkspace {
    func renderChoices(_ model:AppModel,at now:Date=Date())->[RenderShot]{
        guard let review=renderReview,let report=inventory(model,at:now),
              review.valid(report,at:now) else{return []}
        return review.groups.filter{!denyFiles([$0.url.path])}
    }
}

struct RenderSelection {
    let shots:[RenderShot]
    let includeUsed:Bool
    init?(shots:[RenderShot],includeUsed:Bool){
        guard !shots.isEmpty,shots.count<=128,shots.allSatisfy({$0.count(includeUsed)>0 && !$0.ticket(includeUsed).isEmpty}),
              Set(shots.map(\.folder)).count==shots.count else{return nil}
        self.shots=shots;self.includeUsed=includeUsed
    }
    var frames:Int{shots.reduce(0){$0+$1.count(includeUsed)}}
    var bytes:Int64{shots.reduce(Int64(0)){GoalMath.add($0,$1.bytes(includeUsed))}}
    var tickets:[String]{shots.map{$0.ticket(includeUsed)}}
    func matches(_ options:[RenderShot])->Bool{
        shots.allSatisfy{options.contains($0)}
    }
}

extension AppModel {
    func applyRenderSelection(_ selected:RenderSelection,session:SpaceGoal,ceiling:Int64,generation:Int,round:Int,proposal:AgentWork){
        let ids=selected.tickets
        let accepted=agent.commit(proposal,for:AgentSubject(.works,.clear,ids),valid:{
            self.canAct && self.goalMode.session==session && generation==self.safetyGeneration &&
            self.objectives.revision==round && selected.matches(self.objectives.renderChoices(self)) &&
            self.objectives.limit(session.target,session:session,reading:DiskReading.current())==ceiling
        }){ work in
            objectives.renderReceipt=nil
            applyGoalBatch(work,command:.frames,options:["--confirm-frame-loss"],ceiling:ceiling,ids:ids,
                           failure:"没有收到完整回执，部分帧可能已经清理。请重新核实工作区。"){(r:RenderResult,_,_) in
                guard r.target_bytes==ceiling,r.before_bytes>=0,(r.after_bytes ?? 0)>=0,
                      (0...selected.bytes).contains(r.deleted_bytes),(0...selected.frames).contains(r.files),
                      (0...ids.count).contains(r.completed),r.remaining==ids.count-r.completed else{return nil}
                self.objectives.renderReceipt=r
                return AgentFileResult(r.summary,r.files==0 ? .preserved:r.remaining>0 ? .partial:.reported,
                                       r.deleted_bytes,r.before_bytes,r.after_bytes,r.files>0 ? [.popcorn]:[])
            }
        }
        if !accepted {objectives.notice="目标、可用空间或保护条件已变，取消了这次清理。"}
    }
}
