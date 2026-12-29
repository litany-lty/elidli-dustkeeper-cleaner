import AppKit
import Foundation

enum WorkChoice:String,Decodable,CaseIterable,Identifiable {
    case final, edit, retire
    var id:String{rawValue}
    var name:String{
        switch self{case .edit:return "保留工程";case .final:return "只留成果";case .retire:return "整项可清"}
    }
    var consent:String{
        switch self{case .edit:return "pause-trials";case .final:return "pause-working-files";case .retire:return "pause-entire-work"}
    }
    var icon:String{
        switch self{case .edit:return "folder";case .final:return "checkmark.seal";case .retire:return "archivebox"}
    }
}
struct WorkStudy:Decodable{
    static func space(_ bytes:Int64)->String {
        guard bytes>0 else{return "0 B"}
        if bytes<1024{return "\(bytes) B"}
        if bytes<1048576{return String(format:"%.1f KiB",Double(bytes)/1024)}
        if bytes<1073741824{return String(format:"%.2f MiB",Double(bytes)/1048576)}
        return GoalMath.gib(bytes)
    }
    struct Media:Decodable {
        let total,full,fragments:Int
        let full_bytes,fragment_bytes:Int64
        let limited:Bool
        var text:String{
            var parts=[String]()
            if full>0{parts.append("整轨匹配 \(full) 份 · "+WorkStudy.space(full_bytes))}
            if fragments>0{parts.append("仅匹配片段 \(fragments) 份 · "+WorkStudy.space(fragment_bytes))}
            if full+fragments<total{parts.append("\(total-full-fragments) 份未核实")}
            return parts.joined(separator:"　")+(limited ? "（部分跳过）":"")
        }
    }
    let same_picture:[[String]]?
    let media_proof:Media?
    let finished:Int?
    let handled_bytes,stills,footage,anchors:Int64?
    let movie_bytes:Int64?
    let related_movies:Int?
    struct Coverage:Decodable {
        let compared,matched:Int
        let complete,skipped:Bool
        let bytes:Int64
        var text:String{
            if complete{return "\(matched.formatted()) 份文件都与交付包或独立成果逐字节一致"}
            if compared==0{return "交付包无法完整核实，保留原位"}
            return "\(matched) / \(compared) 份内容相同"+(skipped ? "，部分文件未核实":"，其余尚未证实")
        }
    }
    let policy:WorkChoice
    let reason:String
    let guardText,ref,output_evidence:String?
    let project_output,capture_review,linked_output:Bool?
    let all_examples:[String]?
    let modes:[WorkChoice]?
    let package:Coverage?
    let checks,trials,sequences,tracks,masters,editable,builds,other:Int64
    let groups:Int
    enum CodingKeys:String,CodingKey{
        case same_picture,finished,handled_bytes,stills,footage,anchors,media_proof,movie_bytes,related_movies,policy,reason,ref,output_evidence,project_output,capture_review,linked_output,all_examples,modes,package,checks,trials,sequences,tracks,masters,editable,builds,other,groups
        case guardText="guard"
    }
    var split:[(String,Int64)]{
        [("工程素材",editable),("疑似母版",masters),("测试截图",checks),("试片",trials),("帧序列",sequences),("编码流",tracks),("图片",stills ?? 0),("其他影音",footage ?? 0),("恢复用成片",anchors ?? 0),("编译与日志",builds),("其他",other)].filter{$0.1>0}
    }
    static func labelOK(_ name:String)->Bool{
        !name.isEmpty && name.utf8.count<=768 && !name.unicodeScalars.contains{[.control,.format].contains($0.properties.generalCategory)}
    }
    static func key(_ s:Substring,_ n:Int)->Bool{s.utf8.count==n && s.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)}}
    static func path(_ s:String)->Bool{
        VolumeInventory.safe("Documents/"+s,area:"home",file:true) && !s.contains("\\") && !s.hasPrefix("~") && !s.split(separator:"/").contains{$0.hasPrefix(".")}
    }
    func valid(_ row:TaskInventory.Row)->Bool{
        var remaining=row.exclusive
        for n in [checks,trials,sequences,tracks,masters,editable,builds,other,stills ?? 0,footage ?? 0,anchors ?? 0]{
            guard n>=0,n<=remaining else{return false}
            remaining-=n
        }
        let results=all_examples ?? []
        guard remaining==0,groups>=0,groups<=row.files,Self.labelOK(reason),row.origin.map(Self.labelOK) != false,
            [guardText,output_evidence].compactMap({$0}).allSatisfy(Self.labelOK),
            results.count<=min(8,row.results),Set(results).count==results.count,
            results.allSatisfy({Self.path($0) && $0.hasPrefix(row.project+"/outputs/")}) else{return false}
        if let finished{guard (1...768).contains(finished),let handled_bytes,handled_bytes>0,handled_bytes<=1<<60,ref==nil else{return false}}
        if let sets=same_picture {
            let names=sets.flatMap{$0}
            guard sets.count<=8,sets.allSatisfy({(2...12).contains($0.count)}),Set(names).count==names.count,
                  names.count<=row.files,names.allSatisfy({Self.path($0) && !$0.hasPrefix("/") && $0.lowercased().hasSuffix(".mp4")}) else{return false}
        }
        if let m=media_proof {
            guard m.total>0,m.total<=row.files,m.full>=0,m.full<=m.total,m.fragments>=0,m.fragments<=m.total-m.full,
                  m.full_bytes>=0,m.full_bytes<=row.exclusive,m.fragment_bytes>=0,m.fragment_bytes<=row.exclusive-m.full_bytes else{return false}
        }
        if let n=related_movies {guard n>0,n<=row.files,let movie_bytes,movie_bytes>0,movie_bytes<=row.exclusive else{return false}}
        if let z=package {
            guard z.matched>=0,z.matched<=z.compared,z.compared<=row.files,z.bytes>=0,z.bytes<=row.exclusive,
                !z.complete || (!z.skipped && z.matched==row.files && z.bytes==row.exclusive) else{return false}
        }
        guard let ref else{return modes==nil || modes?.isEmpty==true}
        let fields=ref.split(separator:".",omittingEmptySubsequences:false)
        guard fields.count==2,Self.key(fields[0],24),Self.key(fields[1],64),
              let modes,!modes.isEmpty,modes.first==policy,Set(modes).count==modes.count,
              modes.count==1 || modes==[.retire,.final],
              guardText==nil,row.delivery>0,row.layout==nil,!row.open,!row.paused,!row.updated,!row.sibling_active,linked_output != true else{return false}
        if capture_review==true{
            return policy == .edit && row.web && !row.ambiguous && row.results==1 && row.output.lowercased().hasSuffix(".html")
        }
        guard row.review_first,!row.cited,!row.incomplete else{return false}
        if package?.complete==true && policy == .final {return results.count==row.results}
        return !row.web && !row.ambiguous && (policy == .edit || row.results==1)
    }
}

struct WorkPreview:Decodable {
    struct Part:Decodable,Identifiable {
        let path:String
        let files:Int
        let bytes:Int64
        var id:String{path}
    }
    let policy:WorkChoice
    let ref,folder,keep,ticket,effect:String
    let issued,bytes,`private`:Int64
    let files:Int
    let portions:[Part]
    func fresh(at now:Date=Date())->Bool{
        let age=now.timeIntervalSince1970-Double(issued)
        return age>=0 && age<600
    }
    func matches(_ row:TaskInventory.Row, choice:WorkChoice, at now:Date=Date())->Bool{
        guard policy==choice,issued>0,fresh(at:now),let study=row.study,study.modes?.contains(choice)==true,study.ref==ref,
              folder==row.folder,ticket.hasPrefix("P1.\(issued).\(policy.rawValue).\(ref)."),
              WorkStudy.key(ticket.split(separator:".",omittingEmptySubsequences:false).last ?? "",64),
              ticket.split(separator:".",omittingEmptySubsequences:false).count==6,
              WorkStudy.labelOK(effect),files>0,files<=2049,bytes>0,bytes<=1<<60,self.private>0,self.private<=bytes,
              !portions.isEmpty,portions.count<=768,Set(portions.map(\.path)).count==portions.count else{return false}
        let archived=study.package?.complete==true && choice == .final
        if policy == .retire {
            guard keep.isEmpty,portions.count==2,Set(portions.map(\.path))==[folder,row.example] else{return false}
        }else{
            guard !keep.isEmpty,WorkStudy.path(keep),self.private<=row.exclusive else{return false}
            if archived {
                guard study.all_examples?.contains(keep)==true,keep.lowercased().hasSuffix(".zip") else{return false}
            }else if keep != row.example{return false}
        }
        var left=bytes,count=files
        for p in portions{
            guard p.bytes>0,p.bytes<=left,p.files>0,p.files<=count,WorkStudy.path(p.path) else{return false}
            if policy == .edit || archived {
                guard p.path.hasPrefix(folder+"/"),p.files==1 else{return false}
                if study.capture_review==true && !p.path.hasSuffix(".png"){return false}
            }else if policy == .final && (portions.count != 1 || p.path != folder){return false}
            left-=p.bytes;count-=p.files
        }
        return left==0 && count==0
    }
}

struct WorkStageReceipt:Decodable{
    let stored:Int,bytes:Int64,paused:Bool,note:String
}

extension TaskInventory {
    enum Viewpoint:String,CaseIterable,Identifiable{
        case delivered="有交付",local="其他项目",ready="可复核",trials="可再核对",all="全部"
        var id:String{rawValue}
        func includes(_ row:Row)->Bool{
            switch self {
            case .delivered:return row.delivery>0
            case .local:return row.delivery==0
            case .trials:return false // requires the whole report to validate the hint
            case .ready:return row.study?.ref != nil
            case .all:return true
            }
        }
    }
    // This is navigation only. Never offer unmatched projects to fill a
    // short list. A hint cannot give a row a preview, ref or decision.
    func firstWorks(allow:(Row)->Bool)->[Group] {
        guard read_only,!limited,!stale,activity_known else{return []}
        let eligible=portfolio(.all,term:""){ row in
            allow(row) && !row.open && !row.paused && !row.sibling_active &&
            !row.stopped && !row.continued && !row.updated
        }
        return Array(eligible.lazy.filter{ group in
            group.canPreview || (group.members.count==1 && trial(group.first) != nil)
        }.prefix(3))
    }

    // Explain why a deeper comparison didn't turn matches into a task.
    // Use the same whole-group protection as the list and never add byte
    // counts across package and track evidence.
    func retainedMatches(allow:(Row)->Bool)->String? {
        guard read_only,packages==true || tracks_checked==true else{return nil}
        let checked=portfolio(.all,term:"",allow:allow).filter{!$0.canPreview}
        var clips=0,copies=0
        for group in checked {
            for item in group.members {
                if tracks_checked==true,let media=item.study?.media_proof{
                    clips+=media.full
                }
                if packages==true,let zip=item.study?.package,!zip.complete{
                    copies+=zip.matched
                }
            }
        }
        var reasons=[String]()
        if clips>0{reasons.append("\(clips) 份视频数据整轨相同，仍需核对引用和恢复条件。")}
        if copies>0{reasons.append("\(copies) 份文件与交付物内容相同，所在工作区还没核对完整。")}
        return reasons.isEmpty ? nil:reasons.joined(separator:"\n")
    }

    // Group BEFORE filtering. One protected member or sibling is enough to
    // suppress the group, and searching can never manufacture a new group.
    func portfolio(_ view:Viewpoint,term:String,allow:(Row)->Bool)->[Group]{
        let query=term.trimmingCharacters(in:.whitespacesAndNewlines)
        return Dictionary(grouping:rows,by:\.groupKey).compactMap{key,items -> Group? in
            guard items.allSatisfy(allow),items.contains(where:{view == .trials ? trial($0) != nil : view.includes($0)}),query.isEmpty ||
                items.contains(where:{ [$0.name,$0.output,$0.folder,$0.origin ?? ""] .joined(separator:"\n").localizedCaseInsensitiveContains(query) ||
                    $0.study?.all_examples?.contains(where:{$0.localizedCaseInsensitiveContains(query)})==true }) else{return nil}
            return Group(id:key,members:items,bytes:Self.total(items))
        }.sorted{a,b in
            if a.canPreview != b.canPreview{return a.canPreview}
            if a.choice != b.choice{return a.choice != .edit && (b.choice == .edit || a.choice == .final)}
            return a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes
        }
    }
}
// Only keep transient navigation. References, consent and previews are never
// carried across inspections. A numeric batch can change on re-indexing.
struct WorkBrowseState {
    var view=TaskInventory.Viewpoint.delivered
    var focus:WorkChoice?
    var term=""
    var expanded:[String]?
    func restored(in groups:[TaskInventory.Group])->TaskInventory.Group?{
        guard let expanded else{return nil}
        return groups.first{$0.folderKeys==expanded}
    }
    mutating func reconcile(_ groups:[TaskInventory.Group]){
        guard expanded != nil else{return}
        guard let group=restored(in:groups) else{expanded=nil;return}
        if let focus,group.choice != focus{self.focus=nil}
    }
}
extension TaskInventory.Group {
    var folderKeys:[String]{members.map(\.folder).sorted()}
    var choice:WorkChoice{
        guard let first=members.first?.study?.policy,members.allSatisfy({$0.study?.policy==first}) else{return .edit}
        return first
    }
    var canPreview:Bool{members.contains{$0.study?.ref != nil}}
}

