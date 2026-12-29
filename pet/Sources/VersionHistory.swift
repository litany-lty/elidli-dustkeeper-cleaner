import Foundation

/// A row covers an entire generation. It is never a permanent-delete ticket.
struct VersionHistory:Decodable{
    struct Revision:Decodable{
        let label,reason,sample:String
        let count,days:Int
        let bytes:Int64
        let files:[PersonalFile]?
        var selectable:Bool{reason=="review" || reason=="oneOff" || reason=="manual"}
        var explanation:String{
            switch reason{
            case "latest":return "保留最新一轮"
            case "rollback":return "保留上一轮，方便回退"
            case "order":return "旧版本有更晚的改动"
            case "reference":return "脚本或剪辑记录提到了这一轮"
            case "master":return "可能是母版、交付物或原始素材"
            case "source":return "工程、文档或独立作品，保留原件"
            case "busy":return "项目在使用或未能确认空闲"
            case "young":return "还不够久，或近期可能用过"
            case "large","limit":return "超出本次整组核对上限，先保留"
            case "manual":return "同名旧媒体，需逐轮确认内容"
            case "oneOff":return "未找到替代版本，需单独决定"
            case "review":return "旧轮次，需你判断"
            default:return "无法核全文件或引用，先保留"
            }
        }
    }
    struct Series:Decodable,Identifiable{
        let root,title,role,stamp:String
        let dated:Bool
        let revisions:[Revision]
        var id:String{stamp}
        var summary:String{
            title.replacingOccurrences(of:"…",with:"各版").replacingOccurrences(of:"#.",with:"编号帧.")
        }
        var keepers:String{
            if revisions.count==1{return "未找到替代版本"}
            return "保留 "+revisions.prefix(2).map(\.label).joined(separator:" 和 ")
        }
        var total:Int64{revisions.reduce(0){GoalMath.add($0,$1.bytes)}}
    }
    let visited:Int
    let limited,activity:Bool
    let families:[Series]
    var valid:Bool{
        guard (0...2_405_000).contains(visited),families.count<=2400 else{return false}
        var paths=Set<String>(),ids=Set<UInt64>(),stamps=Set<String>()
        for g in families{
            guard g.root.contains("/"),PersonalFile.allowed(g.root+"/placeholder"),!g.title.isEmpty,
                  ["compare","render","other","media"].contains(g.role),
                  g.stamp.count==64,g.stamp.allSatisfy(\.isHexDigit),stamps.insert(g.stamp).inserted,
                  !g.revisions.isEmpty,g.revisions.count<=512 else{return false}
            for (rank,v) in g.revisions.enumerated(){
                guard v.count>0,v.days>=0,v.bytes>0,!v.label.isEmpty,PersonalFile.allowed(v.sample),v.sample.hasPrefix(g.root+"/") else{return false}
                guard v.selectable else{if v.files != nil{return false};continue}
                if v.reason=="oneOff"{
                    guard g.role=="compare",g.dated,g.revisions.count==1 else{return false}
                }else{
                    guard (v.reason=="manual") == (g.role=="media"),rank>=2,g.revisions[0].reason=="latest",g.revisions[1].reason=="rollback" else{return false}
                }
                guard activity,g.role != "other",let files=v.files,files.count==v.count,files.count<=4096,
                      files.first?.path==v.sample,v.bytes==files.reduce(0,{GoalMath.add($0,$1.exclusive)}) else{return false}
                for f in files{
                    guard f.valid,f.available,f.exclusive>0,f.days>=((g.dated || g.role=="media") ? 30:14),f.quiet>=((g.dated || g.role=="media") ? 14:7),
                          f.path.hasPrefix(g.root+"/"),paths.insert(ReserveItem.fileKey(f.path)).inserted,
                          ids.insert(f.inode).inserted,ids.count<=42000,
                          ["jpg","jpeg","png","webp","exr","tif","tiff","bmp","gif","mp4","mov","m4v","mkv","avi","webm","heic","avif"].contains((f.name as NSString).pathExtension.lowercased()) else{return false}
                }
            }
        }
        return true
    }
    struct Pick:Identifiable{
        let family:Series
        let rank:Int
        var id:String{family.stamp+"/"+String(rank)}
        var row:Revision{family.revisions[rank]}
        var files:[PersonalFile]{row.files ?? []}
        var manualOnly:Bool{row.reason=="oneOff" || row.reason=="manual"}
        var groups:[PersonalGroup]{
            let members=files
            return stride(from:0,to:members.count,by:2048).map{start in
                let batch=Array(members[start..<min(start+2048,members.count)])
                return PersonalGroup(kind:family.role=="compare" ? "screens":"frames",folder:family.root,
                     members:batch,rank:0,output:false,peer:"",size:batch.reduce(0){$0+$1.size},exclusive:batch.reduce(0){$0+$1.exclusive})
            }
        }
    }
    var picks:[Pick]{
        families.flatMap{family in family.revisions.indices.compactMap{i in
            family.revisions[i].selectable ? Pick(family:family,rank:i):nil
        }}
    }
    static func allowed(_ items:[Pick])->Bool{
        let files=items.flatMap(\.files)
        return !items.isEmpty && files.count<=4096 && !files.isEmpty && Set(files.map(\.inode)).count==files.count &&
            Set(items.map{$0.family.root}).count<=96 && items.allSatisfy{$0.row.selectable && !$0.files.isEmpty}
    }
    // Re-read every selected family, including both generations left in place.
    // No partial inventory or changed series may be projected to the mover.
    func recheck(_ selected:[Pick])->[Pick]?{
        guard valid,activity,!limited,Self.allowed(selected) else{return nil}
        let live=Dictionary(uniqueKeysWithValues:picks.map{($0.id,$0)})
        var fresh=[Pick]()
        for item in selected{
            guard let current=live[item.id],current.family.root==item.family.root,
                  current.family.title==item.family.title,current.row.label==item.row.label,
                  current.files.count==item.files.count,zip(item.files,current.files).allSatisfy({pair in pair.0.matches(pair.1)}) else{return nil}
            fresh.append(current)
        }
        return fresh
    }
    static func move(_ accepted:[Pick],fresh:VersionHistory,driver:PersonalMove,
                     running:()->Bool,progress:(Int)->Void)->PersonalMove.Result{
        var result=PersonalMove.Result()
        let count=accepted.reduce(0){$0+$1.row.count}
        guard let verified=fresh.recheck(accepted),running(),verified.allSatisfy({$0.files.allSatisfy(driver.verified)}) else{
            result.skipped=count;result.stopped = !running();return result
        }
        var offset=0
        for (item,validated) in zip(accepted,verified){
            guard running() else{result.stopped=true;break}
            let batch=PersonalList(rows:validated.groups,visited:fresh.visited,protected:0,skipped:0,limited:false,activity:true)
            let moved=driver.apply(item.groups,fresh:batch,allowed:running){progress(offset+$0)}
            offset+=item.row.count
            if moved.moved.count != item.row.count{
                // A player opened or rewrote a frame during the move. Restore
                // this partial sequence if its original slots are still free.
                var restored=Set<UInt64>()
                for r in moved.backups{
                    if driver.putBack(r) != nil{restored.insert(r.source.inode)}
                    else{result.backups.append(r)}
                }
                result.moved+=moved.moved.filter{!restored.contains($0.inode)}
                result.stopped=true;break
            }
            result.moved+=moved.moved;result.backups+=moved.backups
        }
        result.skipped=count-result.moved.count
        return result
    }
}

