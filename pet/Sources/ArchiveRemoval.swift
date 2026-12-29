import Foundation
import Darwin

extension ArchiveService{
    func idle(_ root:String)throws{
        let git=try ArchiveGit(stop)
        let error=ArchiveIssue("项目正在使用，或无法核实占用。请关闭编辑器、终端和正在写入项目的任务后再检查。")
        let result=try git.run(["-nP","-Fn","+D",root],ok:[1],error:error,timeout:60,program:"/usr/sbin/lsof")
        guard try result.seekToEnd()==0 else{throw error}
    }

    // Only an in-memory proof from a successful upload is eligible. A stored
    // receipt may restore a snapshot but is never permission to remove a tree.
    func remove(_ proof:ArchiveProof,typedName:String,acceptLoss:Bool,
                allowed:()->Bool,progress:(String)->Void)throws->ArchiveReceipt{
        let original=proof.snapshot
        guard acceptLoss,typedName.utf8.elementsEqual(original.name.utf8) else{throw ArchiveIssue.changed}
        var r=try revisit(original,receipt:proof.receipt,beforeRemoval:true,progress:progress,allowed:allowed).receipt
        let parent=(original.root as NSString).deletingLastPathComponent
        let dir=try ArchiveFS.fd(parent);defer{close(dir)}
        guard try ArchiveID.descriptor(dir).sameNode(original.parent),
              try ArchiveID.at(dir,r.name)==original.nodes[""] else{throw ArchiveIssue.changed}
        let stage=".whale-removing-"+r.id
        guard mkdirat(dir,stage,0o700)==0 else{throw ArchiveIssue("未能准备独立移除目录。请检查目标是否有尚未处理的回执。")}
        let box=openat(dir,stage,ArchiveFS.folder)
        guard box>=0 else{throw ArchiveIssue.changed}
        defer{close(box)}
        let boxID=try ArchiveID.descriptor(box)
        let isolated=parent+"/"+stage+"/project"
        let originalName=r.name
        var moved=false,deleted=0
        defer{
            if let current=try? ArchiveID.at(dir,stage),boxID.sameNode(current){
                _=unlinkat(dir,stage,AT_REMOVEDIR)
            }
        }
        r.state = .removing;r.remainder=parent+"/"+stage;r.before=ArchiveFS.volume(parent)
        try ledger.write(r)
        do{
            guard allowed(),try ArchiveID.at(dir,originalName)==original.nodes[""],
                  renameatx_np(dir,originalName,box,"project",UInt32(RENAME_EXCL))==0 else{throw ArchiveIssue.changed}
            moved=true
            let detached=try scanner.list(isolated,renamed:true)
            guard let first=original.nodes[""],let now=detached.nodes[""],first.moved(now),
                  detached.nodes.count==original.nodes.count,
                  original.nodes.allSatisfy({$0.key.isEmpty || detached.nodes[$0.key]==$0.value}),
                  try ArchiveID.at(box,"project")==now,try ArchiveID.read(parent).sameNode(original.parent),
                  try ArchiveID.at(dir,stage).sameNode(boxID),allowed() else{throw ArchiveIssue.changed}
            try stop.check()
            let rootFD=openat(box,"project",ArchiveFS.folder)
            guard rootFD>=0 else{throw ArchiveIssue.changed}
            defer{close(rootFD)}
            guard try ArchiveID.descriptor(rootFD)==now else{throw ArchiveIssue.changed}
            progress("仅移除刚才核对的项目…")
            // No recursive removeItem on a selected directory. Take just the
            // inventoried entries into an empty private slot, verify again,
            // and use rmdir for directories so new descendants always survive.
            var children=[String:[String]]()
            for path in original.nodes.keys where !path.isEmpty{
                let parent=(path as NSString).deletingLastPathComponent
                children[parent,default:[]].append((path as NSString).lastPathComponent)
            }
            for k in Array(children.keys){children[k]?.sort{$0.utf8.lexicographicallyPrecedes($1.utf8)}}
            func drain(_ fd:Int32,_ prefix:String)throws{
                let names=try ArchiveFS.children(fd)
                let expected=children[prefix] ?? []
                guard names==expected else{throw ArchiveIssue.changed}
                for name in names{
                    try stop.check()
                    let path=prefix.isEmpty ? name:prefix+"/"+name
                    guard let f=original.nodes[path],try ArchiveID.at(fd,name)==f else{throw ArchiveIssue.changed}
                    if deleted%64==0{
                        guard allowed(),try ArchiveID.at(dir,stage).sameNode(boxID),try ArchiveID.at(box,"project").sameNode(now),
                              try ArchiveID.read(parent).sameNode(original.parent),
                              !ArchiveFS.exists(original.root) else{throw ArchiveIssue.changed}
                    }
                    if f.dir{
                        let child=openat(fd,name,ArchiveFS.folder)
                        guard child>=0 else{throw ArchiveIssue.changed}
                        defer{close(child)}
                        guard try ArchiveID.descriptor(child)==f else{throw ArchiveIssue.changed}
                        try drain(child,path)
                        guard try ArchiveID.at(fd,name).sameNode(f),unlinkat(fd,name,AT_REMOVEDIR)==0 else{throw ArchiveIssue.changed}
                    }else{
                        guard f.regular || f.link,renameatx_np(fd,name,box,"entry",UInt32(RENAME_EXCL))==0 else{throw ArchiveIssue.changed}
                        do{
                            try stop.check()
                            let item=try ArchiveID.at(box,"entry")
                            guard f.moved(item),unlinkat(box,"entry",0)==0 else{throw ArchiveIssue.changed}
                        }catch{
                            _=renameatx_np(box,"entry",fd,name,UInt32(RENAME_EXCL))
                            throw error
                        }
                    }
                    deleted+=1
                }
            }
            try drain(rootFD,"")
            try stop.check()
            guard deleted==original.nodes.count-1,try ArchiveID.at(box,"project").sameNode(now),
                  unlinkat(box,"project",AT_REMOVEDIR)==0 else{throw ArchiveIssue.changed}
            moved=false
            r.state = .removed;r.remainder=nil
        }catch{
            if moved,let node=try? ArchiveID.at(box,"project"),let src=original.nodes[""],src.sameNode(node),
               renameatx_np(box,"project",dir,originalName,UInt32(RENAME_EXCL))==0{moved=false}
            let remains=moved || (try? ArchiveID.at(box,"entry")) != nil
            r.remainder=remains ? parent+"/"+stage:nil
            r.state=(deleted>0 || remains) ? .interrupted:.verified
            r.after=ArchiveFS.volume(parent)
            try? ledger.write(r)
            if r.state == .interrupted{return r}
            throw error
        }
        Thread.sleep(forTimeInterval:0.5)
        if ArchiveFS.exists(original.root){r.state = .interrupted}
        r.after=ArchiveFS.volume(parent)
        do{try ledger.write(r)}
        catch{throw ArchiveIssue("已移除本地项目，归档仍可恢复。未能更新最后的空间读数，请查看归档记录。")}
        return r
    }
}
