import AppKit
import CryptoKit
import Darwin

// This is an inventory, not an execution ticket. No row can be used as an
// automatic rule. A fresh, focused inventory precedes every confirmed move.
struct PersonalFile:Decodable,Equatable,Identifiable {
    let path:String
    let device:Int32
    let inode,parent:UInt64
    let size,exclusive,changed,modified,born:Int64
    let days,quiet:Int
    let block:String
    var id:String{path}
    var name:String{(path as NSString).lastPathComponent}
    var directory:String{(path as NSString).deletingLastPathComponent}
    var available:Bool{block.isEmpty}
    var why:String{
        switch block{
        case "open":return "正在使用，等任务结束再查。"
        case "access":return "当前无权移动，请在 Finder 查看。"
        case "unknown":return "没能核实占用，请稍后重查。"
        default:return ""
        }
    }
    var stamp:String{
        let data=Data("\(inode):\(modified):\(changed):\(size)".utf8)
        return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    }
    static let roots:Set<String>=["Downloads","Desktop","Documents","Movies","Pictures","Developer","Projects","WorkBuddy","IdeaProjects","workspace","code","src","repos","Studio","Work","AndroidStudioProjects","Videos","Downloads.old"]
    static func allowed(_ path:String)->Bool{
        let parts=path.split(separator:"/").map(String.init)
        guard VolumeInventory.safe(path,area:"home",file:true),path.utf8.count<=900,
              (2...17).contains(parts.count),let first=parts.first,roots.contains(first) else{return false}
        for (index,p) in parts.enumerated(){
            let lower=p.lowercased()
            if lower.hasPrefix(".") {
                guard p==".local",index>=2,index<parts.count-1,
                      ["dmg","pkg","apk","ipa","exe","msi"].contains((path as NSString).pathExtension.lowercased()) else{return false}
            }
            if ["node_modules","library","applications","object-recovery","trash","backups.backupdb"].contains(lower) ||
                [".app",".photoslibrary",".bundle",".framework",".appex",".utm",".vmwarevm"].contains(where:{lower.hasSuffix($0)}){return false}
        }
        return true
    }
    var valid:Bool{
        Self.allowed(path) && inode>0 && parent>0 && size>0 && size<1<<47 && exclusive>=0 && exclusive<1<<47 &&
        changed>0 && modified>0 && born>0 && days>=0 && quiet>=0 && ["","open","access","unknown"].contains(block)
    }
    func matches(_ other:PersonalFile)->Bool{
        path.utf8.elementsEqual(other.path.utf8) && inode==other.inode && parent==other.parent && device==other.device &&
        size==other.size && exclusive==other.exclusive && changed==other.changed && modified==other.modified && born==other.born
    }
}

struct PersonalGroup:Decodable,Identifiable {
    let kind,folder:String
    let members:[PersonalFile]
    let rank:Int
    let output:Bool
    let peer:String
    let size,exclusive:Int64
    var id:String{kind+"/"+(members.first?.path ?? "")}
    var available:[PersonalFile]{members.filter(\.available)}
    var days:Int{members.map(\.days).min() ?? 0}
    var sample:String{members.first?.name ?? ""}
    var title:String{
        switch kind{
        case "duplicate":return "相同的下载副本"
        case "update":return "系统更新包"
        case "installer":return members.count>1 ? "同名安装包":peer.isEmpty ? "安装包":"较早的安装包"
        case "archive":return "压缩存档"
        case "build":return "打包后的构建文件"
        case "frames":return "成组渲染帧"
        case "screens":return "截图与试作图"
        case "trial":return "试片与对照视频"
        case "export":return "视频导出文件"
        case "video":return "大视频"
        case "image":return ["bin","raw"].contains((sample as NSString).pathExtension.lowercased()) ? "大型数据文件":"磁盘映像"
        case "download":return "下载的压缩包"
        default:return "大型工作文件"
        }
    }
    var ordered:[PersonalFile]{
        members.sorted{a,b in a.modified==b.modified ? a.path<b.path:a.modified>b.modified}
    }
    var locationLabel:String{
        let parts=folder.split(separator:"/").map(String.init)
        let endings:Set<String>=["frames","frame","renders","render","outputs","output","build","dist","out","release","screens","tests","test","previews","exports","upstream","artifacts",".local","new-chat","screenshots"]
        let names=parts.dropFirst().filter{
            !endings.contains($0.lowercased()) && UUID(uuidString:$0)==nil &&
              $0.range(of:#"^\d{4}-\d\d-\d\d$"#,options:.regularExpression)==nil
        }
        if let place=names.last{
            if kind=="frames" && names.count>1{return names.suffix(2).joined(separator:" / ")}
            return place
        }
        if let folder=parts.first,folder=="Desktop"{return "桌面"}
        if parts.first=="Downloads"{return "下载"}
        return ""
    }
    var label:String{
        let base=(sample as NSString).deletingPathExtension
        let place=locationLabel
        let n=members.count
        switch kind {
        case "update":
            let model=base.split(whereSeparator:{"_- .".contains($0)}).first.map(String.init) ?? ""
            let device=model.range(of:#"(?i)^(?=.{3,24}$)(?=.*[a-z])(?=.*[0-9])[a-z0-9]+$"#,options:.regularExpression) != nil
            let full=base.range(of:#"(?i)full[_-]?ota"#,options:.regularExpression) != nil
            let title=full ? "完整系统更新包":"系统更新包"
            return (device ? model+" · ":"")+title
        case "installer":
            let app=base.replacingOccurrences(of:#"[-_ ]v?[0-9]+(?:\.[0-9]+)+(?:[-_ .].*)?$"#,with:"",options:[.regularExpression,.caseInsensitive])
            if n>1{return app+" · \(n) 份安装包"}
            return base+" · 安装包"
        case "frames":return (place.isEmpty ? "图像序列":place)+" · \(n) 张渲染帧"
        case "image":
            let name=place.isEmpty || place=="下载" || place=="桌面" ? base:place
            return name+" · "+(folder.lowercased().hasSuffix("/upstream") ? "上游":"")+title
        case "screens","trial","build":
            if n>1{
                let number=kind=="screens" ? "\(n) 张":"\(n) 份"
                let subject=place.isEmpty || ["Codex","ChatGPT"].contains(place) ? String(base.prefix(14))+" 等":place
                return subject+" · "+number+title
            }
        default:break
        }
        return sample
    }
    var dish:WhaleDish{
        switch kind{
        case "update","installer":return .taiyaki
        case "frames","screens":return .pancakes
        case "trial","video","export":return .popcorn
        case "duplicate":return .twins
        case "archive","build","download":return .croissant
        default:return .bento
        }
    }
    var risk:String{
        switch kind {
        case "update":return "若设备已升级且不用离线重装，可考虑移走。以后可能要重新下载。"
        case "installer":
            if members.count>1{return "同名不一定同内容。只留还要安装或回退的版本，旧验收记录可能失去对应包。"}
            return peer.isEmpty ? "已装好且不再需要离线安装时再选。移走后可能无法回退。":"同目录有修改更晚的版本。若不再回退，可考虑移走这一份。"
        case "image":return "可能是唯一的系统原件。确定不再需要时再选，否则构建或恢复可能中断。"
        case "duplicate":return "另一份内容相同。移走这里的副本后，旧链接可能失效。"
        case "frames":return "不再重剪才考虑移走。删帧会让序列不完整，成片不能还原原帧。"
        case "trial":return "定稿后可考虑移走旧试片，以后不能直接对照这些版本。"
        case "screens":return "不再需要对照时可移走，截图中的内容可能只有一份。"
        case "archive":return "若已解压且不需留档，可考虑移走。包里可能有唯一的工程或素材。"
        case "build":return "发布后不用再分发或回退时再选。重新打包可能需要原环境。"
        case "download":return "已解压且不用再安装时可考虑移走。先看看包里是否有唯一资料。"
        case "video","export":return "可能是最终成片。只选确定用不到的版本，工程不一定能原样导出。"
        default:return "可能是工程依赖或唯一原件。先确认用途，移走后程序可能找不到它。"
        }
    }
    var shelfHint:String{
        if available.isEmpty{return "暂不可移动，查看原因"}
        let age=days==0 ? "最近一天有更新":"\(days) 天未修改"
        switch kind{
        case "update":return age+" · 已升级且不用离线重装时可选"
        case "image":return "可能是唯一原件，先看用途"
        case "installer":return age+(members.count>1 ? " · 可留最近一份":" · 确认不用回退再选")
        case "trial":return age+" · 确认不再对照时可选"
        case "frames":return age+" · 重剪可能需要补渲"
        case "duplicate":return "已找到内容相同的另一份"
        default:return age
        }
    }
    var evidence:String{
        var info=[String]()
        if label==sample {info.append(title)}
        info.append(days==0 ? "最近一天有更新":"\(days) 天未修改")
        if output && ["trial","frames","screens"].contains(kind){info.append("附近有视频输出")}
        if !available.isEmpty && available.count<members.count{info.append("\(members.count-available.count) 份先跳过")}
        return info.joined(separator:" · ")
    }
    var fact:CleanupQuestion.Fact{
        let k:CleanupQuestion.Kind
        switch kind{
        case "duplicate":k = .copies
        case "frames","screens":k = .series
        case "installer","update","download":k = .package
        case "build":k = .build
        case "trial":k = .workTrial
        case "archive":k = .workArchive
        default:k = .workspace
        }
        return .init(k,bytes:exclusive,files:members.count,unchanged:days,quiet:members.map(\.quiet).min(),
                     numbered:kind=="frames",recent:days==0 || available.count != members.count)
    }
    var valid:Bool{
        let allowed=["download","archive","installer","image","duplicate","trial","screens","frames","export","video","update","build","large"]
        guard allowed.contains(kind),VolumeInventory.safe(folder,area:"home",file:true),
              (1...2048).contains(members.count),members.allSatisfy({$0.valid && $0.path.hasPrefix(folder+"/")}),
              (peer.isEmpty || PersonalFile.allowed(peer)), (kind != "duplicate" || !peer.isEmpty),
              !members.contains(where:{$0.path==peer}) else{return false}
        return size==members.reduce(Int64(0)){$0+$1.size} && exclusive==available.reduce(Int64(0)){$0+$1.exclusive}
    }
    func retaining(_ keep:(PersonalFile)->Bool)->Self? {
        let a=members.filter(keep)
        guard !a.isEmpty else{return nil}
        return Self(kind:kind,folder:folder,members:a,rank:rank,output:output,peer:peer,
                    size:a.reduce(0){$0+$1.size},exclusive:a.reduce(0){$0+($1.available ? $1.exclusive:0)})
    }
}
struct PersonalList:Decodable{
    let rows:[PersonalGroup]
    let visited,protected,skipped:Int
    let limited,activity:Bool
    var valid:Bool{
        guard rows.count<=340,visited>=0,protected>=0,skipped>=0 else{return false}
        var paths=Set<String>(),ids=Set<UInt64>()
        for row in rows{
            guard row.valid else{return false}
            for item in row.members{
                guard paths.insert(ReserveItem.fileKey(item.path)).inserted,ids.insert(item.inode).inserted,
                      activity || !item.available,paths.count<=24000 else{return false}
            }
        }
        return rows.allSatisfy{$0.kind != "duplicate" || !paths.contains(ReserveItem.fileKey($0.peer))}
    }
}

// Version-specific opt outs shared with the existing installer observation
// policy. Do not persist paths, selections, or permissions to move anything.
struct PersonalHolds {
    let home:URL
    var store:URL{home.appendingPathComponent(".dustkeeper-pet/personal-holds-v1.json")}
    func read()throws->Set<String>{try decode(AgentDocumentStore(store,limit:16<<20).bytes)}
    private func decode(_ data:Data?)throws->Set<String>{
        guard let data else{return []}
        let v=try JSONDecoder().decode([String].self,from:data)
        guard v.allSatisfy({$0.utf8.count==64 && $0.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)}}) else{throw CocoaError(.fileReadCorruptFile)}
        return Set(v)
    }
    func update(_ items:[PersonalFile],keep:Bool) throws ->Set<String>{
        guard !items.isEmpty else{throw CocoaError(.fileWriteUnknown)}
        let document=try AgentDocumentStore(store,limit:16<<20)
        var ids=try decode(document.bytes)
        if keep {ids.formUnion(items.map(\.stamp))}else{ids.subtract(items.map(\.stamp))}
        guard ids.count<240000 else{throw CocoaError(.fileWriteUnknown)}
        try document.save(JSONEncoder().encode(ids.sorted()),to:store)
        return ids
    }
}

