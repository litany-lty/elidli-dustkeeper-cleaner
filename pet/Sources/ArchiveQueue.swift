import Foundation
import Darwin

/// A project list is an untrusted read-only suggestion. No destination, action
/// or consent is decoded. Every file, including every exclusion, is re-listed.
struct ArchiveProjectList:Codable {
    struct Entry:Codable {
        let root,seal:String
        let parts:[ArchivePart]
        let clips:[String]
        let amount,partial:Int64
    }
    let schema:String
    let projects:[Entry]
    static func independent(_ roots:[String])->Bool {
        guard !roots.isEmpty,roots.count<=256 else{return false}
        for (i,path) in roots.enumerated() {
            if !ArchiveFS.absolute(path) || roots.prefix(i).contains(where:{ArchiveFS.intersects(path,$0)}){return false}
        }
        return true
    }
    static func load(_ path:String,home:String)throws->Self {
        guard path.hasPrefix(home+"/"),path.hasSuffix(".whaleprojects.json"),ArchiveFS.absolute(path),
              !path.contains("/.local/"),!ArchivePolicy.privatePath((path as NSString).lastPathComponent)
        else{throw ArchiveIssue.unsafe}
        let file=try ArchiveID.read(path)
        guard file.mode & 0o022==0,file.size>0,file.flags & 0x40068006==0 else{throw ArchiveIssue.unsafe}
        let data=try ArchiveFS.data(root:home,path:String(path.dropFirst(home.count+1)),id:file,limit:24<<20)
        guard let list=try? JSONDecoder().decode(Self.self,from:data),list.schema=="dustkeeper.projects/1",
              independent(list.projects.map(\.root)),list.projects.allSatisfy({e in
                  e.root.hasPrefix(home+"/") && e.seal.count==64 && e.seal.allSatisfy(\.isHexDigit) &&
                    (1...80000).contains(e.parts.count) && e.clips.count<=80000 &&
                    e.amount>=0 && e.partial>=0 && e.partial<=e.amount &&
                    e.parts.allSatisfy({ArchiveFS.safePath($0.path)}) && e.clips.allSatisfy(ArchiveFS.safePath)
              })
        else{throw ArchiveIssue("项目清单不完整或有重复目录，未选中任何操作。")}
        return list
    }
}

/// Only named video variants can be reviewed separately. A numbered frame
/// never makes its parent folder eligible for removal.
struct ArchiveReview:Identifiable {
    let item:ArchiveBatchItem
    let clips:[String]
    let clipBytes:Int64
    let omittedPaths:[String]
    let substantial:Bool
    var outside=[ArchiveOutsideMovie]()
    var id:String{item.root}
    var canRemove:Bool{item.removable && substantial}
    var canTrim:Bool{item.removable && !clips.isEmpty && clipBytes>0}
    var status:String {
        if !canRemove{return "建议保留"}
        return item.complete ? "可直接归档":"部分未存"
    }
    static func video(_ e:ArchiveEntry)->Bool {
        let p=e.path.lowercased()
        return e.file.regular && e.file.links==1 && e.file.owner==getuid() && !ArchivePolicy.privatePath(p) &&
            !p.split(separator:"/").contains(where:{$0.hasPrefix(".")}) &&
            !["master","uncaptioned","original","final","publish","deliver","release","保留","原片","净版","无印","母版","成片","原始","定稿","交付"].contains(where:p.contains) &&
            ["mp4","mov","mkv","webm","m4v"].contains((p as NSString).pathExtension)
    }
    static func draft(_ e:ArchiveEntry)->Bool {
        let p=e.path.lowercased()
        guard video(e),!["source","take","raw","clean","asset","input","record","素材","录制","原"].contains(where:p.contains) else{return false}
        let name=(p as NSString).lastPathComponent
        return ["first","preview","sample","trial","draft","test","rough","temp-","proof","review","试拍","预演","试片","试录","初剪","对比","对照"].contains(where:name.hasPrefix)
    }
    init(_ p:ArchiveSnapshot,proposal:ArchiveProjectList.Entry?=nil)throws {
        let chosen=proposal.map{Set($0.parts.map(\.path))} ?? p.suggested
        let rest=p.entries.filter{!chosen.contains($0.path)}
        let core=try ArchiveBatchItem(p,items:p.selected(chosen),omittedItems:rest)
        var list=[String](),amount:Int64=0
        let suggested=proposal.map{Set($0.clips)}
        for e in rest where suggested?.contains(e.path) ?? Self.draft(e) {
            guard Self.video(e),let b=ArchiveFS.exclusive(p.root+"/"+e.path,e.file) else{throw ArchiveIssue.changed}
            if b>0 || suggested != nil{list.append(e.path);amount+=b}
        }
        if let f=proposal {
            guard f.root.utf8.elementsEqual(core.root.utf8),f.seal==core.seal,f.parts==core.parts,
                  zip(f.parts,core.parts).allSatisfy({$0.path.utf8.elementsEqual($1.path.utf8)}),
                  f.clips.count==list.count,Set(list)==Set(f.clips),
                  f.amount==core.disk,f.partial==amount else{throw ArchiveIssue.changed}
        }
        clips=list;clipBytes=amount;item=core
        omittedPaths=rest.map(\.path)
        substantial=core.parts.contains{ArchivePolicy.sourceType($0.path) != nil}
    }
    var proposal:ArchiveProjectList.Entry {
        .init(root:item.root,seal:item.seal,parts:item.parts,clips:clips,amount:item.disk,partial:clipBytes)
    }
}

enum ArchiveLocalAction:String,CaseIterable,Identifiable {
    case keep="仅存核心",trim="只清选定视频",remove="移除整个项目"
    var id:String{rawValue}
}
struct ArchiveDecision:Identifiable {
    let review:ArchiveReview
    let local:ArchiveLocalAction
    var id:String{review.id}
    var valid:Bool {
        guard review.item.allowed else{return false}
        switch local {
        case .keep:return true
        case .trim:return review.canTrim
        case .remove:return review.canRemove
        }
    }
    var expected:Int64{
        switch local{case .keep:return 0;case .trim:return review.clipBytes;case .remove:return review.item.disk}
    }
}
struct ArchiveOutcome:Identifiable {
    let id:String
    let message:String
    let receipt:ArchiveReceipt?
    let changed:Bool
    var verified=false
}

struct ArchiveQueue {
    let service:ArchiveService
    func check(_ path:String,proposal:ArchiveProjectList.Entry?=nil,movies:[String]=[],allRoots:[String]=[],allowed:()->Bool)throws->ArchiveReview {
        try service.stop.check()
        guard allowed() else{throw ArchiveIssue.protected}
        if !ArchiveFS.exists(path){throw ArchiveIssue("原目录已不在这里，已跳过。需要取回核心可查看归档记录。")}
        try service.scope.check(path)
        guard !ArchiveFS.exists(path+"/.git") else{throw ArchiveIssue("已有 Git 历史。请单独检查分支、暂存栈和未推送提交。")}
        let plan=try service.scanner.plan(path,coreOnly:true)
        try service.idle(path)
        var result=try ArchiveReview(plan,proposal:proposal)
        let excluded=allRoots+[path]
        result.outside=Set(movies).sorted().compactMap{ArchiveOutsideMovie.read($0,home:service.scope.home,excluding:excluded)}
        guard allowed() else{throw ArchiveIssue.protected}
        return result
    }
    // Tests use local bare repositories. The app sends only to an existing,
    // explicitly chosen, rechecked private repository.
    func execute(_ jobs:[ArchiveDecision],address:String,hub:HubDestination?,acceptLoss:Bool,target:Int64?=nil,
                 allowed:(String)->Bool,progress:(String)->Void)throws->[ArchiveOutcome] {
        let endpoint=try ArchiveEndpoint.parse(address)
        guard ArchiveProjectList.independent(jobs.map(\.id)),jobs.allSatisfy(\.valid),
              acceptLoss || jobs.allSatisfy({$0.local == .keep}) else{throw ArchiveIssue.changed}
        if let hub {
            guard hub.valid,hub.target.access == .restricted,hub.target.url==endpoint.value else{throw HubCLI.changed}
        }else if !endpoint.local{throw HubCLI.changed}
        let roots=jobs.map(\.id)
        var output=[ArchiveOutcome]()
        for (index,job) in jobs.enumerated() {
            if (try? service.stop.check()) == nil{break}
            let item=job.review.item,root=job.id
            func status(_ text:String){progress("\(index+1) / \(jobs.count)　\(item.name)\n"+text)}
            func gate()->Bool{
                guard allowed(root) else{return false}
                if job.local != .keep,let target{return (ArchiveFS.volume(service.scope.home) ?? Int64.max)<target}
                return true
            }
            if job.local != .keep,let target,(ArchiveFS.volume(service.scope.home) ?? Int64.max)>=target {
                output.append(.init(id:root,message:"已到目标或无法复测可用空间，后续项目保留。",receipt:nil,changed:false))
                break
            }
            var proof:ArchiveProof?
            do {
                status("复核目录、保留项和在用状态…")
                guard gate() else{throw ArchiveIssue.protected}
                guard job.review.outside.allSatisfy({$0.unchanged(service.scope.home,roots)}) else{throw ArchiveIssue.changed}
                let plan=try service.scanner.plan(root,coreOnly:true)
                let current=try ArchiveReview(plan,proposal:job.review.proposal)
                guard current.item==item,ArchiveDecision(review:current,local:job.local).valid else{throw ArchiveIssue.changed}
                try service.idle(root)
                let saved=try service.ledger.history().first{
                    $0.destination==address && $0.hub==hub && $0.name==item.name &&
                    $0.parts==item.parts && $0.sourceSeal==item.seal
                }
                let confirmed:ArchiveProof
                if let r=saved {
                    status("已有相同记录，核对远端，不重复上传…")
                    guard r.state == .verified else{throw ArchiveIssue("有未完成的归档记录，先查看记录，避免重复上传。")}
                    confirmed=try service.revisit(plan,receipt:r,allowed:gate)
                }else{
                    confirmed=try service.archive(plan,selected:Set(item.parts.map(\.path)),address:address,hub:hub,allowed:gate,progress:status)
                }
                proof=confirmed
                try service.stop.check()
                guard gate(),confirmed.receipt.parts==item.parts,confirmed.receipt.sourceSeal==item.seal else{throw ArchiveIssue.changed}
                guard job.review.outside.allSatisfy({$0.unchanged(service.scope.home,roots)}) else{throw ArchiveIssue.changed}
                var record=confirmed.receipt
                let message:String
                switch job.local {
                case .keep: message="核心已回读核对，本地原件保留。"
                case .trim:
                    status("只移除已核准的视频，保留其他文件…")
                    record=try service.trim(confirmed,review:current,accepted:acceptLoss,allowed:gate)
                    message="核心已回读。已清 \(record.trimmed?.count ?? 0) 段视频，保留其他文件。"
                case .remove:
                    record=try service.remove(confirmed,typedName:item.name,acceptLoss:acceptLoss,allowed:gate,progress:status)
                    message=record.state == .removed ? "核心已回读，原目录已移除。":"移除中断，请检查归档记录。"
                }
                output.append(.init(id:root,message:message,receipt:record,changed:job.local != .keep,verified:record.state == (job.local == .remove ? .removed:.verified)))
            }catch{
                let saved=proof.flatMap{try? service.ledger.read($0.receipt.id)}
                let changed=saved?.state == .removed || saved?.state == .interrupted || saved?.state == .removing || saved?.trimmed?.isEmpty == false
                let note=(error as? ArchiveIssue)?.note ?? "无法核对，已停止这个项目。"
                output.append(.init(id:root,message:(changed ? "需核对本地状态。":"本项未完成。")+note,receipt:saved,changed:changed))
            }
        }
        return output
    }
}

private extension ArchiveService {
    // Keep the original folder and every non-selected file in place. Move
    // each chosen inode to an exclusive slot and check it again before unlink.
    func trim(_ proof:ArchiveProof,review:ArchiveReview,accepted:Bool,allowed:()->Bool)throws->ArchiveReceipt {
        let p=proof.snapshot
        guard accepted,review.canTrim,review.id==p.root,
              proof.receipt.parts==review.item.parts,proof.receipt.sourceSeal==review.item.seal else{throw ArchiveIssue.changed}
        let selected=Set(review.clips)
        let files=p.entries.filter{selected.contains($0.path)}
        guard files.count==review.clips.count,files.allSatisfy(ArchiveReview.video) else{throw ArchiveIssue.changed}
        var r=try revisit(p,receipt:proof.receipt,beforeRemoval:true,allowed:allowed).receipt
        r.before=ArchiveFS.volume(p.root);r.state = .removing;r.trimmed=[]
        try ledger.write(r)
        do{
            for e in files{
                try stop.check()
                guard allowed(),let first=p.nodes[""],try ArchiveID.read(p.root).sameNode(first) else{throw ArchiveIssue.changed}
                let rel=(e.path as NSString).deletingLastPathComponent
                let dir=rel.isEmpty ? p.root:p.root+"/"+rel
                let fd=try ArchiveFS.fd(dir);defer{close(fd)}
                let name=(e.path as NSString).lastPathComponent
                let stage=".whale-"+UUID().uuidString
                guard let folder=p.nodes[rel],try ArchiveID.descriptor(fd).sameNode(folder),
                      try ArchiveID.at(fd,name)==e.file,
                      renameatx_np(fd,name,fd,stage,UInt32(RENAME_EXCL))==0 else{throw ArchiveIssue.changed}
                do{
                    try stop.check()
                    guard allowed(),e.file.moved(try ArchiveID.at(fd,stage)),unlinkat(fd,stage,0)==0 else{throw ArchiveIssue.changed}
                }catch{
                    if renameatx_np(fd,stage,fd,name,UInt32(RENAME_EXCL)) != 0{r.remainder=dir+"/"+stage}
                    throw error
                }
                r.trimmed?.append(e.path)
            }
            guard files.allSatisfy({!ArchiveFS.exists(p.root+"/"+$0.path)}),
                  let root=p.nodes[""],try ArchiveID.read(p.root).sameNode(root) else{throw ArchiveIssue.changed}
            r.state = .verified;r.after=ArchiveFS.volume(p.root)
            try ledger.write(r)
            return r
        }catch{
            r.after=ArchiveFS.volume(p.root)
            r.state=(r.trimmed?.isEmpty==true && r.remainder==nil) ? .verified:.interrupted
            try? ledger.write(r)
            throw error
        }
    }
}
