import AppKit
import Foundation

struct ArchiveHint:Identifiable{
    let path:String
    let bytes:Int64
    var note="已有线索，待核对"
    var hold=false
    var movies=[String]()
    var id:String{path}
    var name:String{(path as NSString).lastPathComponent}
    static func task(_ r:TaskInventory.Row,home:String)->Self{
        let held=r.open || r.paused || r.sibling_active
        let note=held ? "使用中或已保留":r.cited ? "工作文件曾直接交付":r.masters>0 ? "发现母版，建议保留":r.continued || r.updated ? "交付后还改过":r.delivery>0 ? "查到同轮成果，待核对":"还没找到独立成果"
        return Self(path:home+"/"+r.homeFolder,bytes:r.exclusive,note:note,hold:held,movies:Array(r.locations.dropFirst()))
    }
    static func merge(_ sources:[Self],home:String,independent:Bool=true)->[Self]{
        var byKey=[String:Self]()
        for var h in sources {
            guard h.path.hasPrefix(home+"/"),ArchiveFS.absolute(h.path),h.hold || h.bytes>0 else{continue}
            let relative=String(h.path.dropFirst(home.count+1))
            guard relative.contains("/"),ArchiveFS.safePath(relative),!ArchivePolicy.privatePath(relative),
                  !relative.split(separator:"/").contains(where:{$0.hasPrefix(".")}) else{continue}
            let key=ArchiveFS.key(h.path)
            if var previous=byKey[key],previous.hold || (!h.hold && previous.bytes>h.bytes){
                if previous.movies.isEmpty{previous.movies=h.movies;byKey[key]=previous}
                continue
            }
            if h.movies.isEmpty{h.movies=byKey[key]?.movies ?? []}
            byKey[key]=h
        }
        // A held ancestor always wins, even with zero exclusive bytes.
        var hidden=Set<String>()
        for key in byKey.keys{
            var root=(key as NSString).deletingLastPathComponent
            while root.count>home.count{
                if byKey[root]?.hold==true{hidden.insert(key)}
                else if independent{hidden.insert(root)}
                root=(root as NSString).deletingLastPathComponent
            }
        }
        return byKey.filter{!hidden.contains($0.key)}.values.sorted{
            $0.bytes==$1.bytes ? $0.path<$1.path : $0.bytes>$1.bytes
        }
    }
}

extension ArchiveDesk {
    func display(_ path:String)->String{
        if let row=rows.first(where:{$0.id==path}),row.outside.count==1,let movie=row.outside.first{
            let title=((movie.path as NSString).lastPathComponent as NSString).deletingPathExtension
            if !title.isEmpty && !["master","movie","preview","untitled","final","export"].contains(title.lowercased()){return title}
        }
        return (path as NSString).lastPathComponent
    }
    var last:HubDestination?{
        history.first{$0.hub?.target.access == .restricted && [.verified,.removed].contains($0.state)}?.hub
    }
    var visible:[ArchiveHint]{search.isEmpty ? hints:hints.filter{$0.path.localizedCaseInsensitiveContains(search)}}
    func use(_ mode:ArchiveLocalAction){
        guard !busy,step == .review else{return}
        for row in rows where actions[row.id] != nil{
            actions[row.id]=ArchiveDecision(review:row,local:mode).valid ? mode:.keep
        }
    }
    private func merge(_ values:[ArchiveHint],limited:Bool) {
        hints=ArchiveHint.merge(hints+values,home:bridge.scope.home)
        picked.formIntersection(hints.filter{!$0.hold}.map(\.path))
        search=""
        message=limited ? "有位置尚未核实，先显示已经找到的独立目录。":(hints.isEmpty ? "没有发现合适的项目。可以手动选择独立文件夹。":"")
    }
    func find(disk:Bool=false){
        guard begin(disk ? "按磁盘占用补查项目…":"查找不同工具留下的工作目录…") else{return}
        let t=InspectionTask();task=t
        t.report={ [weak self,weak t] stage in
            guard let self,let t,self.task===t,!self.stopped else{return}
            self.progress=[stage.label,stage.count].compactMap{$0}.joined(separator:"  ·  ")
        }
        if disk{
            ForageCLI.shared.inspect("goal-volume",budget:"570s",task:t,as:VolumeInventory.self){[self] result in
                defer{finish()}
                if stopped{message="已停止，保留已有清单。";return}
                guard case .success(let v)=result,v.consistent,!v.compared else{message="未能完整核对磁盘，已保留原清单。";return}
                let extra=v.rows.compactMap{r->ArchiveHint? in
                    guard r.area=="home",["work","project"].contains(r.kind),r.files>1 else{return nil}
                    return ArchiveHint(path:bridge.scope.home+"/"+r.folder,bytes:r.private_bytes,
                        note:r.active ? "正在使用，保留":r.partial ? "仅测到部分，需核对":"工作目录，待核对",hold:r.active)
                }
                merge(extra,limited:v.limited || !v.activity_known)
            }
        }else{
            ForageCLI.shared.inspect("goal-tasks",budget:"180s",task:t,as:TaskInventory.self){[self] result in
                defer{finish()}
                if stopped{message="已停止，保留已有清单。";return}
                guard case .success(let v)=result,v.consistent else{message="没能核实任务目录，可手动添加项目或重试。";return}
                let extra=v.rows.map{ArchiveHint.task($0,home:bridge.scope.home)}
                merge(extra,limited:v.stale || v.limited || !v.activity_known)
            }
        }
    }
    func inspect(_ paths:[String],file:String?=nil){
        guard step == .browse,file != nil || ArchiveProjectList.independent(paths) else{
            message="请选独立的项目目录，不能同时选父目录和子目录。"
            return
        }
        let evidence=Dictionary(uniqueKeysWithValues:hints.map{($0.path,$0.movies)})
        let held=hints.filter(\.hold).map(\.path)
        run("只在本机核对项目…",operation:{queue,allowed,status in
            let manifest=try file.map{try ArchiveProjectList.load($0,home:queue.service.scope.home)}
            let names=manifest?.projects.map(\.root) ?? paths
            var checked=[ArchiveReview](),failures=[String]()
            for (index,path) in names.enumerated(){
                try queue.service.stop.check()
                let name=(path as NSString).lastPathComponent
                status("\(index+1) / \(names.count)　核对 \(name)…")
                do{
                    guard !held.contains(where:{ArchiveFS.intersects(path,$0)}) else{throw ArchiveIssue.protected}
                    checked.append(try queue.check(path,proposal:manifest?.projects[index],movies:evidence[path] ?? [],
                        allRoots:names,allowed:{allowed(path)}))
                }catch{failures.append(name+" · "+((error as? ArchiveIssue)?.note ?? "检查未完成，保留原项目。"))}
            }
            return (checked.sorted{$0.item.disk==$1.item.disk ? $0.id<$1.id:$0.item.disk>$1.item.disk},failures)
        }){[self] result in
            guard !stopped else{message="已取消检查，没有上传或移除文件。";return (false,.preserved)}
            rows=result.0
            issues=result.1
            reviewed()
            return (false,.analyzed)
        }
    }
    func inspectPicked(){inspect(hints.filter{picked.contains($0.id) && !$0.hold}.map(\.path))}
    func panel(projects:Bool){
        if projects{
            panel("可选多个互不包含的独立项目","检查项目",multiple:true){inspect($0.map(\.path))}
        }else{
            panel("只读 .whaleprojects.json 项目清单。不会沿用任何选择。","核对清单",file:true){inspect([],file:$0[0].path)}
        }
    }
}
