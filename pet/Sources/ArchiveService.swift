import Foundation
import Darwin
import CryptoKit

struct ArchivePart:Codable,Equatable,Identifiable{
    let path:String
    let size:Int64
    let sha256:String
    let executable:Bool
    var id:String{path}
    init(_ item:ArchiveEntry){
        path=item.path;size=item.file.size;sha256=item.hash;executable=item.file.executable
    }
}
struct ArchiveReceipt:Codable,Identifiable,Equatable{
    enum State:String,Codable{case pending,verified,removing,removed,interrupted}
    let id:String
    let date:Date
    let name:String
    let destination:String
    let commit:String
    let parts:[ArchivePart]
    let disk:Int64
    let omitted:Int
    var state:State
    var before:Int64?
    var after:Int64?
    var remainder:String?
    var trimmed:[String]?
    var sourceSeal:String?
    var hub:HubDestination?
    var branch:String{"whale-archive/"+id}
    var ref:String{"refs/heads/"+branch}
    var bytes:Int64{parts.reduce(0){$0+$1.size}}
    var valid:Bool{
        if let hub, !hub.valid || hub.target.url != destination{return false}
        guard UUID(uuidString:id)?.uuidString.lowercased()==id,ArchiveFS.safeComponent(name),!name.hasPrefix("."),
              (try? ArchiveEndpoint.parse(destination))?.value==destination,
              commit.count==40,commit.allSatisfy(\.isHexDigit),disk>=0,omitted>=0,
              !parts.isEmpty,parts.count<=80000 else{return false}
        var paths=Set<String>(),bytes:Int64=0
        for p in parts{
            guard ArchiveFS.safePath(p.path),!ArchivePolicy.privatePath(p.path),
                  (0...104857600).contains(p.size),p.sha256.count==64,p.sha256.allSatisfy(\.isHexDigit),
                  paths.insert(ArchiveFS.key(p.path)).inserted else{return false}
            bytes+=p.size
        }
        return bytes<=4*1024*1024*1024
    }
}
struct ArchiveLedger{
    let path:String
    private func openLedger()throws->Int32{
        let url=URL(fileURLWithPath:path,isDirectory:true)
        let parent=url.deletingLastPathComponent()
        if !ArchiveFS.exists(parent.path){
            guard mkdir(parent.path,0o700)==0 else{throw ArchiveIssue.unsafe}
        }
        let fd=try ArchiveFS.fd(parent.path);defer{close(fd)}
        let id=try ArchiveID.descriptor(fd)
        guard id.owner==getuid(),id.mode & 0o022==0 else{throw ArchiveIssue.unsafe}
        if mkdirat(fd,url.lastPathComponent,0o700) != 0 && errno != EEXIST{throw ArchiveIssue.unsafe}
        let d=openat(fd,url.lastPathComponent,ArchiveFS.folder)
        guard d>=0 else{throw ArchiveIssue.unsafe}
        guard let meta=try? ArchiveID.descriptor(d),meta.owner==getuid(),meta.mode&0o077==0 else{close(d);throw ArchiveIssue.unsafe}
        return d
    }
    func write(_ r:ArchiveReceipt)throws{
        guard r.valid else{throw ArchiveIssue.verify}
        let fd=try openLedger();defer{close(fd)}
        let dest=r.id+".json",tmp=".write-"+UUID().uuidString
        let data=try JSONEncoder().encode(r)
        guard data.count<48*1024*1024 else{throw ArchiveIssue("清单过大，请减少选中的文件。")}
        let h=openat(fd,tmp,O_CREAT|O_EXCL|O_WRONLY|O_CLOEXEC|O_NOFOLLOW,0o600)
        guard h>=0 else{throw ArchiveIssue("无法保存归档记录。请检查用户目录权限和可用空间。")}
        defer{unlinkat(fd,tmp,0)}
        let file=FileHandle(fileDescriptor:h,closeOnDealloc:true)
        try file.write(contentsOf:data);try file.synchronize();try file.close()
        if r.state == .pending{
            guard renameatx_np(fd,tmp,fd,dest,UInt32(RENAME_EXCL))==0 else{throw ArchiveIssue.changed}
        }else{
            guard let id=try? ArchiveID.at(fd,dest),id.regular,id.owner==getuid(),id.links==1,renameat(fd,tmp,fd,dest)==0 else{throw ArchiveIssue.changed}
        }
        _=fsync(fd)
        guard try read(r.id)==r else{throw ArchiveIssue("记录回读失败，请先保留本地项目。")}
    }
    func read(_ key:String)throws->ArchiveReceipt{
        guard UUID(uuidString:key)?.uuidString.lowercased()==key else{throw ArchiveIssue.verify}
        let d=try openLedger();defer{close(d)}
        let file=key+".json"
        let id=try ArchiveID.at(d,file)
        guard id.mode&0o077==0 else{throw ArchiveIssue.verify}
        let data=try ArchiveFS.data(root:path,path:file,id:id,limit:48<<20)
        let r=try JSONDecoder().decode(ArchiveReceipt.self,from:data)
        guard r.valid,r.id==key else{throw ArchiveIssue.verify}
        return r
    }
    func history()throws->[ArchiveReceipt]{
        guard ArchiveFS.exists(path) else{return []}
        let d=try openLedger();defer{close(d)}
        return try ArchiveFS.children(d).filter{$0.hasSuffix(".json")}.compactMap{try? read(String($0.dropLast(5)))}.sorted{$0.date>$1.date}
    }
}
extension ArchiveEndpoint{
    var address:String{local ? URL(fileURLWithPath:value,isDirectory:true).absoluteString:value}
}
extension ArchiveGit{
    static var accessError:ArchiveIssue{
        ArchiveIssue("仓库连接或授权未通过。请确认已有仓库地址、权限和本机 Git 登录，可换 SSH 或 HTTPS。不会自动重试。")
    }
    func makeCommit(_ plan:ArchiveSnapshot,items:[ArchiveEntry],branch:String)throws->String{
        try create()
        let stream=try buffer()
        func line(_ value:String)throws{try stream.write(contentsOf:Data((value+"\n").utf8))}
        try line("commit refs/heads/"+branch)
        try line("committer Whale Archive <archive@localhost.invalid> \(Int(Date().timeIntervalSince1970)) +0000")
        try line("data 13");try line("Whale archive")
        for item in items{
            try stop.check()
            let p=item.path
            guard item.selectable,ArchiveFS.safePath(p),!ArchivePolicy.privatePath(p),!ArchivePolicy.automation(p) else{throw ArchiveIssue.protected}
            let data=try ArchiveFS.data(root:plan.root,path:p,id:item.file)
            guard ArchiveFS.digest(data)==item.hash,ArchivePolicy.inspect(data)==nil else{throw ArchiveIssue.changed}
            try line("M "+(item.file.executable ? "100755":"100644")+" inline \""+p.replacingOccurrences(of:"\"",with:"\\\"")+"\"")
            try line("data \(data.count)")
            try stream.write(contentsOf:data);try line("")
        }
        try line("");try line("done")
        try run(["fast-import","--quiet","--done"],input:stream,error:ArchiveIssue("无法创建独立的 Git 快照。请核对可用空间和文件名。"))
        return try text(["rev-parse","--verify","refs/heads/"+branch])
    }
    func send(_ receipt:ArchiveReceipt,to remote:ArchiveEndpoint)throws{
        try run(["push","--no-follow-tags","--porcelain",remote.address,receipt.commit+":"+receipt.ref],
                endpoint:remote,error:Self.accessError,timeout:600)
    }
    func requireTip(_ r:ArchiveReceipt,_ remote:ArchiveEndpoint)throws{
        let bytes=try self.bytes(["ls-remote","--exit-code","--refs",remote.address,r.ref],endpoint:remote,error:Self.accessError)
        guard String(decoding:bytes,as:UTF8.self)==r.commit+"\t"+r.ref+"\n" else{throw ArchiveIssue.verify}
    }
    /// Each pass starts with no refs and no object store. file:// forces the
    /// normal upload-pack protocol even when the destination is a local bare repo.
    func receive(_ r:ArchiveReceipt,remote:ArchiveEndpoint,restore:URL?=nil)throws{
        guard r.valid else{throw ArchiveIssue.verify}
        let dir=restore ?? scratch
        if let restore{
            try run(["init","--quiet","--template=","--initial-branch="+r.branch,"--object-format=sha1",restore.path])
        }else{try create()}
        try requireTip(r,remote)
        try run(["fetch","--quiet","--no-tags","--no-recurse-submodules","--no-write-commit-graph",remote.address,r.ref],endpoint:remote,at:dir,error:Self.accessError,timeout:600)
        let gitdir=restore==nil ? dir:dir.appendingPathComponent(".git")
        guard !ArchiveFS.exists(gitdir.path+"/objects/info/alternates"),
              try text(["rev-parse","--verify","FETCH_HEAD^{commit}"],at:dir)==r.commit,
              try text(["rev-list","--parents","-n","1",r.commit],at:dir)==r.commit else{throw ArchiveIssue.verify}
        let tree=try bytes(["ls-tree","-rz","--full-tree",r.commit],at:dir)
        var objects=[String:(String,Bool)]()
        for record in tree.split(separator:0){
            guard let raw=String(data:record,encoding:.utf8),let pos=raw.firstIndex(of:"\t") else{throw ArchiveIssue.verify}
            let columns=raw[..<pos].split(separator:" ")
            let path=String(raw[raw.index(after:pos)...])
            guard columns.count==3,columns[1]=="blob",columns[2].count==40,columns[2].allSatisfy(\.isHexDigit),
                  columns[0]=="100644" || columns[0]=="100755",ArchiveFS.safePath(path),objects[path]==nil else{throw ArchiveIssue.verify}
            objects[path]=(String(columns[2]),columns[0]=="100755")
        }
        guard objects.count==r.parts.count else{throw ArchiveIssue.verify}
        let input=try buffer()
        for p in r.parts{
            guard let object=objects[p.path],object.1==p.executable else{throw ArchiveIssue.verify}
            try input.write(contentsOf:Data((object.0+"\n").utf8))
        }
        let output=try run(["cat-file","--batch"],input:input,at:dir,timeout:600)
        func read(_ size:Int)throws->Data{
            if size==0{return Data()}
            guard let data=try output.read(upToCount:size),data.count==size else{throw ArchiveIssue.verify}
            return data
        }
        for p in r.parts{
            try stop.check()
            guard let obj=objects[p.path] else{throw ArchiveIssue.verify}
            let header=Data("\(obj.0) blob \(p.size)\n".utf8)
            guard try read(header.count)==header else{throw ArchiveIssue.verify}
            let data=try read(Int(p.size))
            guard ArchiveFS.digest(data)==p.sha256,try read(1)==Data([10]) else{throw ArchiveIssue.verify}
            if let restore{try put(data,part:p,into:restore)}
        }
        guard (try output.read(upToCount:1) ?? Data()).isEmpty else{throw ArchiveIssue.verify}
        try requireTip(r,remote)
        if restore != nil{
            try run(["update-ref",r.ref,r.commit],at:dir)
            try run(["read-tree",r.commit],at:dir)
            try run(["remote","add","origin",remote.value],at:dir)
            try run(["update-ref","refs/remotes/origin/"+r.branch,r.commit],at:dir)
            try run(["branch","--set-upstream-to=origin/"+r.branch,r.branch],at:dir)
        }
    }
    private func put(_ data:Data,part:ArchivePart,into dir:URL)throws{
        var fd=try ArchiveFS.fd(dir.path);defer{close(fd)}
        let parts=part.path.components(separatedBy:"/")
        for name in parts.dropLast(){
            guard mkdirat(fd,name,0o700)==0 || errno==EEXIST else{throw ArchiveIssue.verify}
            let h=openat(fd,name,ArchiveFS.folder)
            guard h>=0 else{throw ArchiveIssue.verify}
            close(fd);fd=h
        }
        guard let name=parts.last else{throw ArchiveIssue.verify}
        let h=openat(fd,name,O_EXCL|O_CREAT|O_WRONLY|O_CLOEXEC|O_NOFOLLOW,part.executable ? 0o700:0o600)
        guard h>=0 else{throw ArchiveIssue.verify}
        let handle=FileHandle(fileDescriptor:h,closeOnDealloc:true)
        try handle.write(contentsOf:data);try handle.synchronize();try handle.close()
        let info=try ArchiveID.at(fd,name)
        let stored=try ArchiveFS.data(root:dir.path,path:part.path,id:info)
        guard info.executable==part.executable,ArchiveFS.digest(stored)==part.sha256 else{throw ArchiveIssue.verify}
    }
}
struct ArchiveProof{
    let receipt:ArchiveReceipt
    let snapshot:ArchiveSnapshot
}
struct ArchiveService{
    let scope:ArchiveScope
    let stop:ArchiveStop
    var ledger:ArchiveLedger{ArchiveLedger(path:scope.ledger)}
    var scanner:ArchiveScanner{ArchiveScanner(scope:scope,stop:stop)}
    func fresh(_ original:ArchiveSnapshot)throws->ArchiveSnapshot{
        let now=try scanner.list(original.root)
        guard original.matches(now) else{throw ArchiveIssue.changed}
        return now
    }
    static func sourceSeal(_ p:ArchiveSnapshot)throws->String{
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        var data=Data(p.root.utf8);data.append(0)
        data.append(try encoder.encode(p.nodes))
        return ArchiveFS.digest(data)
    }
    // Reopen, trim and whole-project removal share a single proof check.
    // A saved receipt or a matching display name cannot confer authority.
    func revisit(_ plan:ArchiveSnapshot,receipt r:ArchiveReceipt,beforeRemoval:Bool=false,
                 progress:(String)->Void={_ in},allowed:()->Bool)throws->ArchiveProof{
        try stop.check()
        guard allowed(),r.valid,r.state == .verified,try ledger.read(r.id)==r,
              r.name.utf8.elementsEqual(plan.name.utf8),plan.blockers.isEmpty,
              r.omitted==plan.entries.count-r.parts.count else{throw ArchiveIssue.changed}
        if let seal=r.sourceSeal{
            guard try Self.sourceSeal(plan)==seal else{throw ArchiveIssue.changed}
        }else{
            // Early receipts did not store an identity digest. Never accept
            // post-archive additions or writes, even in excluded content.
            let cutoff=Int64(r.date.timeIntervalSince1970*1_000_000_000)
            guard plan.disk==r.disk,plan.nodes.values.allSatisfy({$0.birth<=cutoff && $0.modified<=cutoff && $0.changed<=cutoff}) else{throw ArchiveIssue.changed}
        }
        let chosen=try plan.selected(Set(r.parts.map(\.path)))
        guard chosen.map(ArchivePart.init)==r.parts,
              zip(chosen,r.parts).allSatisfy({$0.path.utf8.elementsEqual($1.path.utf8)}) else{throw ArchiveIssue.changed}
        _=try fresh(plan)
        progress("再次从仓库取回指定版本…")
        try validate(r,excluding:plan.root)
        if beforeRemoval{
            progress("检查新增文件、目录身份和使用状态…")
            try idle(plan.root)
        }
        _=try fresh(plan)
        if beforeRemoval{
            let remote=try ArchiveEndpoint.parse(r.destination)
            try remote.check(excluding:plan.root)
            let reader=try ArchiveGit(stop)
            reader.hub=r.hub
            try reader.requireTip(r,remote)
        }
        try stop.check()
        guard try ledger.read(r.id)==r,allowed() else{throw ArchiveIssue.changed}
        return ArchiveProof(receipt:r,snapshot:plan)
    }
    func validate(_ receipt:ArchiveReceipt,excluding root:String,restore:URL?=nil)throws{
        let remote=try ArchiveEndpoint.parse(receipt.destination)
        let reader=try ArchiveGit(stop)
        if let target=receipt.hub{
            guard target.target.url==remote.value else{throw HubCLI.changed}
            try HubClient().recheck(target)
            reader.hub=target
        }
        try reader.validate(remote,root:root)
        try reader.receive(receipt,remote:remote,restore:restore)
    }
    func archive(_ plan:ArchiveSnapshot,selected:Set<String>,address:String,hub:HubDestination?=nil,
                 allowed:()->Bool,progress:(String)->Void)throws->ArchiveProof{
        let endpoint=try ArchiveEndpoint.parse(address)
        guard (1...80000).contains(selected.count),allowed() else{throw ArchiveIssue.changed}
        let chosen=try plan.selected(selected)
        progress("核对选中的文件和目标仓库…")
        _=try fresh(plan)
        let id=UUID().uuidString.lowercased()
        var r:ArchiveReceipt
        do{
            let git=try ArchiveGit(stop)
            if let hub{
                guard hub.valid,endpoint.value==hub.target.url else{throw HubCLI.changed}
                git.hub=hub
                try HubClient().recheck(hub)
                try stop.check()
                // Read-only preflight; no receipt or commit on failed login.
                try git.run(["ls-remote","--refs",endpoint.address,"refs/heads/whale-archive/"+id],
                            endpoint:endpoint,error:ArchiveGit.accessError,timeout:45)
            }
            try git.validate(endpoint,root:plan.root)
            let size=chosen.reduce(Int64(0)){$0+$1.file.size}
            guard (ArchiveFS.volume(git.scratch.path) ?? 0)>size*2+(32<<20) else{throw ArchiveIssue("临时空间不足，请缩小上传范围。")}
            let commit=try git.makeCommit(plan,items:chosen,branch:"whale-archive/"+id)
            r=ArchiveReceipt(id:id,date:Date(),name:plan.name,destination:endpoint.value,commit:commit,
                             parts:chosen.map(ArchivePart.init),disk:plan.disk,omitted:plan.entries.count-chosen.count,state:.pending)
            _=try fresh(plan)
            try stop.check()
            guard allowed() else{throw ArchiveIssue.changed}
            r.hub=hub;r.sourceSeal=try Self.sourceSeal(plan)
            if let hub{try HubClient().recheck(hub)}
            try stop.check()
            guard allowed() else{throw ArchiveIssue.changed}
            try ledger.write(r)
            progress("正在推送独立归档分支…")
            try git.send(r,to:endpoint)
        }
        progress("从空仓库回读，逐份核对 \(chosen.count) 个文件…")
        try validate(r,excluding:plan.root)
        r.state = .verified;try ledger.write(r)
        _=try fresh(plan)
        guard allowed() else{throw ArchiveIssue.changed}
        return ArchiveProof(receipt:r,snapshot:plan)
    }
    func restore(_ r:ArchiveReceipt,into parent:URL,allowed:()->Bool)throws->URL{
        let saved=try ledger.read(r.id)
        guard !scope.denyAll,r==saved,r.valid,allowed(),parent.isFileURL else{throw ArchiveIssue.verify}
        let target=parent.appendingPathComponent(r.name,isDirectory:true)
        guard !ArchiveFS.exists(target.path) else{throw ArchiveIssue("这里已有同名文件夹。请选择其他位置，不会覆盖。")}
        let remote=try ArchiveEndpoint.parse(r.destination)
        guard parent.path.hasPrefix(scope.home+"/"),ArchiveFS.absolute(parent.path),
              !parent.path.dropFirst(scope.home.count+1).split(separator:"/").contains(where:{$0.hasPrefix(".") || ["library","applications","node_modules"].contains($0.lowercased())}),
              !ArchiveFS.intersects(target.path,scope.ledger),
              !scope.forbidden.contains(where:{ArchiveFS.intersects(target.path,$0)}),
              !remote.local || !ArchiveFS.intersects(target.path,remote.value) else{throw ArchiveIssue.unsafe}
        let p=try ArchiveFS.fd(parent.path);defer{close(p)}
        let id=try ArchiveID.descriptor(p)
        guard id.owner==getuid(),(ArchiveFS.volume(parent.path) ?? 0)>r.bytes*2+(16<<20) else{throw ArchiveIssue("没有写入权限或恢复空间不足，请更换位置。")}
        let tag=".whale-restore-"+UUID().uuidString
        let dir=parent.appendingPathComponent(tag,isDirectory:true)
        guard mkdirat(p,tag,0o700)==0 else{throw ArchiveIssue.unsafe}
        let temp=try ArchiveID.at(p,tag)
        var installed=false
        defer{if !installed,let v=try? ArchiveID.read(dir.path),v.sameNode(temp){try? FileManager.default.removeItem(at:dir)}}
        try validate(r,excluding:target.path,restore:dir)
        try stop.check()
        guard allowed(),try ledger.read(r.id)==r,try ArchiveID.read(parent.path).sameNode(id),try ArchiveID.at(p,tag).sameNode(temp),
              renameatx_np(p,tag,p,r.name,UInt32(RENAME_EXCL))==0 else{throw ArchiveIssue.changed}
        installed=true
        guard try ArchiveID.read(target.path).sameNode(temp) else{throw ArchiveIssue.changed}
        if r.state == .pending{var next=r;next.state = .verified;try ledger.write(next)}
        return target
    }
}
