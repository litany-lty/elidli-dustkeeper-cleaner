import AppKit
import Foundation

/// A local observation only. It is deliberately separate from care plans,
/// cleanup tickets, AI context and the goal's actionable byte count.
struct VolumeInventory: Decodable {
    let read_only, activity_known, limited, compared, compare_limited: Bool
    let scanned_at, finished_at: Date
    let capacity, free, start_free, new_hour, new_day, allocated, private_bytes, week, month, quarter, omitted, overlap: Int64
    let visited, files, excluded, unreadable, uncertain, match_groups: Int
    let location_limit:Bool?
    let rows: [Row]
    let matches: [Match]

    enum Scope: String, CaseIterable {
        case first="先核对", all="全部占用", recent="最近生成", creation="创作与工程", tools="软件与记录", copies="相同内容"
    }
    static let categories = [
        "work":"制作工作区", "frames":"渲染帧", "delivery":"交付与发布", "deliveries":"生成的作品",
        "project":"工程资料", "personal":"个人资料", "downloads":"下载", "parts":"下载分片",
        "deps":"项目依赖", "derived":"索引与编译缓存", "cache":"缓存与索引", "build":"构建产物", "software":"软件与组件",
        "tool":"工具资料", "data":"应用资料", "system":"共享软件与资料", "plugins":"插件与设置",
        "scratch":"AI 工作区", "update":"应用更新", "history":"历史与恢复点"
    ]
    static let formats = [
        "media":"影音", "image":"图片", "source":"源资产", "installer":"安装包", "model":"模型",
        "archive":"压缩包", "database":"数据库", "disk":"磁盘映像", "compiled":"编译文件",
        "pack":"版本包", "other":"其他"
    ]

    static func safe(_ relative:String, area:String, file:Bool=false) -> Bool {
        guard area=="home" || area=="shared", relative.utf8.count<=4096 else{return false}
        if relative.isEmpty {return area=="home" && !file}
        guard !relative.contains(":"), !relative.unicodeScalars.contains(where:{
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }) else{return false}
        let pieces=relative.split(separator:"/",omittingEmptySubsequences:false)
        guard pieces.count<=66,pieces.allSatisfy({!$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count<=768}) else{return false}
        if area=="shared"{return !file && ["Applications","Library","opt"].contains(String(pieces[0]))}
        return true
    }
    static func location(_ relative:String,area:String)->URL {
        URL(fileURLWithPath:area=="shared" ? "/":NSHomeDirectory(),isDirectory:true).appendingPathComponent(relative)
    }
    // Locate in Finder only. Never open an app/file, resolve an alias to a
    // different place or pass the path to a shell or cleanup command.
    static func reveal(_ relative:String,area:String,file:Bool) -> Bool {
        guard !relative.isEmpty,safe(relative,area:area,file:file) else{return false}
        let target=location(relative,area:area)
        let root=area=="shared" ? "/":NSHomeDirectory()
        var cursor=URL(fileURLWithPath:root,isDirectory:true)
        let parts=relative.split(separator:"/")
        var initial=stat()
        guard lstat(root,&initial)==0 else{return false}
        for (i,part) in parts.enumerated(){
            cursor.appendPathComponent(String(part))
            var info=stat()
            guard lstat(cursor.path,&info)==0,info.st_dev==initial.st_dev,info.st_flags & 0x40000000 == 0,
                  (info.st_mode & S_IFMT) == (i==parts.count-1 && file ? S_IFREG:S_IFDIR) else{return false}
        }
        NSWorkspace.shared.activateFileViewerSelecting([target])
        return true
    }

    struct Backup:Decodable {
        let archive,bundle:String
        let files:Int
        let private_bytes:Int64
    }
    struct BackupLocation:Identifiable {
        let folder:String
        let pair:Backup
        var id:String{folder+"/"+pair.archive}
        var bundle:String{folder+"/"+pair.bundle}
        func matches(_ term:String)->Bool{
            term.isEmpty || id.localizedCaseInsensitiveContains(term) || bundle.localizedCaseInsensitiveContains(term)
        }
    }
    var backups:[BackupLocation]{
        var found=[BackupLocation]()
        for row in rows {
            for item in row.backup_pairs ?? [] {found.append(BackupLocation(folder:row.folder,pair:item))}
        }
        found.sort { a,b in
            if a.pair.private_bytes==b.pair.private_bytes{return a.id<b.id}
            return a.pair.private_bytes>b.pair.private_bytes
        }
        return found
    }
    struct Match:Decodable,Identifiable{
        let paths:[String]
        let more:[String]?
        let reason:String?
        let count:Int
        let bytes,overlap:Int64
        var id:String { paths.first ?? "" }
    }
    struct Row:Decodable,Identifiable {
        let area,folder,kind,detail,format,evidence:String
        let mix:[String:Int64]
        let hour_mix,day_mix:[String:Int64]?
        let recently_read:Int64?
        let idle:[String:Span]?
        let repeated:Span?
        let backup_pairs:[Backup]?
        let files:Int
        let private_bytes,new_hour,new_day,week,month,quarter,largest,overlap,last_write,quiet_days:Int64
        let active,partial:Bool
        let open_images, changed_large:Int
        let allocated_growth:Int64
        var observed:Bool{open_images>0 || changed_large>0}
        var id:String{area+"/"+folder}
        var category:String{categories[kind] ?? "其他"}
        var path:String{(area=="home" ? "~/":"/")+folder}
        var name:String{
            guard !folder.isEmpty else{return "个人目录的其余文件"}
            let parts=folder.split(separator:"/")
            let title=String(parts.last ?? "")
            if kind=="parts" || folder.hasPrefix(".nvm/versions/node/"){return parts.suffix(2).joined(separator:"/")}
            if kind=="derived" || kind=="deps" || kind=="build" || kind=="update" && !title.hasSuffix("-updater"){
                return parts.suffix(2).joined(separator:"/")
            }
            return title
        }
        var creation:Bool{["project","delivery","deliveries","work","frames","scratch","downloads","personal"].contains(kind)}
        var symbol:String{
            switch kind{
            case "history","plugins":return "clock.arrow.circlepath"
            case "update","parts","downloads":return "arrow.down.circle"
            case "derived","cache","deps","build":return "shippingbox"
            case "frames","work","delivery","deliveries":return "film"
            case "data","system","software","tool":return "lock"
            default:return "folder"
            }
        }
        func size(in scope:Scope,days:Int,recentHours:Int)->Int64{
            guard scope == .recent else{return size(days:days)}
            switch recentHours{case 0:return allocated_growth;case 1:return new_hour;case 24:return new_day;default:return 0}
        }
        func size(days:Int)->Int64{
            switch days{case 0:return private_bytes;case 7:return week;case 30:return month;case 90:return quarter;default:return 0}
        }
        var reviewRank:Int{
            guard !active,area=="home",!folder.isEmpty, localReview?.needsProtection != true else{return 99}
            switch evidence{
            case "matchesInstallation","indexedParts","swiftModules":return 0
            case "lockMismatch","packages","checkUpdate":return 1
            default:break
            }
            if kind=="derived"{return 2}
            if ["deps","parts","build","cache","update"].contains(kind) {return 3}
            if (["history","plugins","scratch"].contains(kind) || folder.hasPrefix(".nvm/versions/node/")),month>=64<<20{return 4}
            if creation && week>=256<<20{return 5}
            return 99
        }
        var activityNote:String{
            var notes=[String]()
            if open_images>0{notes.append("盘点时有 \(open_images) 个磁盘映像被打开。模拟器或虚拟机可能仍在使用，保留原文件。")}
            if changed_large>0{notes.append("\(changed_large) 个已打开的大文件有变化，新增分配 "+GoalMath.space(allocated_growth)+"。")}
            return notes.joined()
        }
        var reason:String{
            if let local=localReview {
                return local.text+(detail.isEmpty || detail==local.text ? "":" "+detail)
            }
            if !detail.isEmpty{return detail}
            switch kind{
            case "history":return "历史包可能含未提交的编辑或唯一恢复点。先在原应用检查备份。"
            case "frames":return "成片无法还原原帧。先在目标模式核对镜头，保留高分辨率母版。"
            case "delivery","deliveries":return "交付件可能是唯一成片、发版包或源图。异盘备份通过校验后再考虑迁出。"
            case "work","project":return "等项目收工后连同源文件、依赖和交付件一起归档，避免工程丢失引用。"
            case "scratch":return "多个任务可能共用这里。只核对已结束的任务，保留仍在生成或需要回放的文件。"
            case "cache":return "可能混有恢复记录和离线内容。先从原应用检查缓存用途。"
            case "build":return "编译中间文件通常能重建。先确认依赖可用并保留发版包、数据库和本地改动。"
            case "downloads":return "下载包和解压结果可能用途不同。先核对下载来源、备份与安装状态。"
            case "personal":return "可能是独有资料。先核实副本与用途，保留原件。"
            default:return "由原应用管理。核对依赖和迁移方法，保留设置、授权与用户数据。"
            }
        }
        var validGrowth:Bool {
            // Legacy reports omit both fields. A present breakdown must match
            // each window exactly and be contained in the wider window.
            if hour_mix==nil && day_mix==nil{return true}
            func covers(_ part:[String:Int64]?, _ whole:[String:Int64],_ count:Int64)->Bool{
                var remaining=count
                for (key,n) in part ?? [:] {
                    guard n>0,n<=remaining,n<=(whole[key] ?? 0) else{return false}
                    remaining-=n
                }
                return remaining==0
            }
            return covers(day_mix,mix,new_day) && covers(hour_mix,day_mix ?? [:],new_hour)
        }
        func growthBreakdown(_ hours:Int)->String{
            guard validGrowth,let parts=(hours==1 ? hour_mix:(hours==24 ? day_mix:nil)) else{return ""}
            return parts.sorted{a,b in a.value==b.value ? a.key<b.key:a.value>b.value}
                .prefix(3).map{(VolumeInventory.formats[$0.key] ?? "其他")+" "+GoalMath.space($0.value)}.joined(separator:"  ·  ")
        }
        var breakdown:String {
            mix.sorted{$0.value == $1.value ? $0.key<$1.key:$0.value>$1.value}
                .map{(formats[$0.key] ?? "其他")+" "+GoalMath.space($0.value)}.joined(separator:"   ·   ")
        }
        func whole(days:Int)->Bool{
            canEstimate && [7,30,90].contains(days) && quiet_days>=Int64(days) && size(days:days)==private_bytes
        }
        var canEstimate:Bool{
            area=="home" && !active && !partial && !folder.isEmpty &&
            ["work","frames","delivery","deliveries","downloads","project"].contains(kind) &&
            !folder.split(separator:"/").contains(where:{$0.hasPrefix(".")})
        }
    }

    var growthLeader:Row?{
        guard new_hour>=256<<20 else{return nil}
        return rows.filter{$0.new_hour>0}.max{a,b in
            a.new_hour==b.new_hour ? a.id>b.id:a.new_hour<b.new_hour
        }
    }
    func listing(_ scope:Scope,days:Int,query:String,wholeOnly:Bool=false,recentHours:Int=1)->[Row]{
        if scope == .recent && (wholeOnly || days != 0) {return []}
        let term=query.trimmingCharacters(in:.whitespacesAndNewlines)
        // Lead with a small set of evidence-backed questions. A query on
        // the landing page must also find things outside the shortlist.
        let shortlist=scope == .first && term.isEmpty
        let visible=rows.filter{r in
            if wholeOnly && (!activity_known || limited || !r.whole(days:days)){return false}
            let included=scope == .recent && recentHours==0 ? (activity_known && !limited && r.active && r.observed):r.size(in:scope,days:days,recentHours:recentHours)>0
            guard included else{return false}
            if !term.isEmpty{
                let roles=r.idle?.keys.compactMap{Self.roles[$0]?.label} ?? []
                let labels=[r.path,r.category,r.reason,r.activityNote]+roles+r.mix.keys.compactMap{Self.formats[$0]}
                guard labels.contains(where:{$0.localizedCaseInsensitiveContains(term)}) else{return false}
            }
            switch scope{
            case .first:return !shortlist || r.reviewRank<99
            case .all,.recent:return true
            case .tools:return !r.creation
            case .creation:return r.creation
            case .copies:return false
            }
        }.sorted{l,r in
            if shortlist,l.reviewRank != r.reviewRank{return l.reviewRank<r.reviewRank}
            let a=l.size(in:scope,days:days,recentHours:recentHours),b=r.size(in:scope,days:days,recentHours:recentHours)
            return a==b ? l.id<r.id:a>b
        }
        guard shortlist else{return visible}
        let primary=visible.filter{$0.reviewRank==0}
        return Array((primary.isEmpty ? visible:primary).prefix(6))
    }

    var consistent:Bool {
        guard read_only,scanned_at<=finished_at,capacity>0,free>=0,free<=capacity,
              start_free>=0,start_free<=capacity,new_hour>=0,new_hour<=new_day,new_day<=private_bytes,
              min(quarter,omitted,overlap)>=0,quarter<=month,month<=week,week<=private_bytes,
              week<=private_bytes-new_day,private_bytes<=capacity,allocated>=private_bytes,overlap<=private_bytes,omitted<=private_bytes,
              min(files,excluded,unreadable,uncertain,match_groups)>=0,visited>=files,uncertain<=files,
              rows.count<=512,Set(rows.map(\.id)).count==rows.count,
              compared || (overlap==0 && !compare_limited && matches.isEmpty),
              (match_groups==0)==(overlap==0),matches.count<=min(4096,match_groups),match_groups<=files/2,
              matches.count==match_groups || (location_limit==true && compared) else{return false}
        var left=private_bytes-omitted,rest=overlap,cnt=files,w=week,m=month,q=quarter,h=new_hour,d=new_day
        var growth:Int64=0
        var archives=Set<String>()
        for r in rows{
            guard r.open_images>=0,r.open_images<=r.files,r.changed_large>=0,r.changed_large<=r.files,
                  !r.observed || (r.area=="home" && r.active && activity_known && !limited),
                  r.allocated_growth>=0,r.allocated_growth<=capacity-growth,r.allocated_growth==0 || r.changed_large>0 else{return false}
            growth+=r.allocated_growth
            guard Self.safe(r.folder,area:r.area),Self.categories[r.kind] != nil,Self.formats[r.format] != nil,
                  r.area != "shared" || r.kind=="system",r.quiet_days>=0,r.quiet_days==0 || (!r.active && !r.partial && activity_known && !limited),r.files>0,r.files<=cnt,r.private_bytes>0,
                  r.new_hour>=0,r.new_hour<=r.new_day,r.new_hour<=h,r.new_day<=d,r.new_day<=r.private_bytes,r.week<=r.private_bytes-r.new_day,
                  r.private_bytes<=left,r.quarter>=0,r.quarter<=r.month,r.month<=r.week,r.week<=r.private_bytes,
                  r.quiet_days<7 || r.week==r.private_bytes,r.quiet_days<30 || r.month==r.private_bytes,r.quiet_days<90 || r.quarter==r.private_bytes,
                  r.quarter<=q,r.month<=m,r.week<=w,r.largest>0,r.largest<=r.private_bytes,
                  r.overlap>=0,r.overlap<=rest,r.overlap<=r.private_bytes,r.detail.utf8.count<=1200,
                  ["","packages","lockMismatch","lockPresent","checkUpdate","matchesInstallation","indexedParts","swiftModules"].contains(r.evidence),
                  (r.recently_read ?? 0)>=0,(r.recently_read ?? 0)<=r.private_bytes-r.week-r.new_day,
                  r.validGrowth,r.validAge(compared:compared,complete:activity_known && !limited) else{return false}
            if let checks=r.backup_pairs,!checks.isEmpty {
                guard compared,activity_known,!limited,r.area=="home",r.kind=="build",
                      !r.folder.isEmpty,!r.folder.split(separator:"/").contains(where:{$0.hasPrefix(".")}),
                      checks.count<=64-archives.count,checks.count<=r.files else{return false}
                var available=r.mix["archive"] ?? 0
                for pair in checks {
                    guard pair.private_bytes>0,pair.private_bytes<=available,(3...1024).contains(pair.files),
                          pair.files<r.files,pair.archive.lowercased().hasSuffix(".zip"),
                          pair.bundle.hasSuffix(".app.bak") || pair.bundle.hasSuffix(".app.previous") else{return false}
                    for part in [pair.archive,pair.bundle] {
                        guard !part.hasPrefix("."),!part.contains("/"),!part.contains("\\"),
                              Self.safe(r.folder+"/"+part,area:"home",file:true) else{return false}
                    }
                    guard archives.insert((r.folder+"/"+pair.archive).lowercased()).inserted else{return false}
                    available-=pair.private_bytes
                }
            }
            var remainder=r.private_bytes
            for (type,n) in r.mix{
                guard Self.formats[type] != nil,n>0,n<=remainder else{return false}
                remainder-=n
            }
            guard remainder==0,(r.mix[r.format] ?? 0)>=r.largest else{return false}
            left-=r.private_bytes;rest-=r.overlap;cnt-=r.files;w-=r.week;m-=r.month;q-=r.quarter;h-=r.new_hour;d-=r.new_day
        }
        var used=Set<String>(),unlisted=overlap,unmatched=files
        for pair in matches{
            guard pair.count>=2,pair.count<=unmatched,pair.paths.count==min(6,pair.count),
                  pair.reason==nil || Self.cautions[pair.reason ?? ""] != nil,
                  pair.allPaths.count==min(256,pair.count) || (pair.reason==nil && pair.more==nil),
                  pair.count<=256 || location_limit==true,
                  pair.bytes>=(pair.reason==nil ? 1<<20:256<<10),pair.bytes<=4<<30,pair.overlap>0,pair.overlap<=unlisted else{return false}
            for path in pair.allPaths{
                guard Self.safe(path,area:"home",file:true),used.insert(path).inserted else{return false}
            }
            unmatched-=pair.count
            unlisted-=pair.overlap
        }
        return left==0 && rest<=omitted && q<=m && m<=w && w<=omitted && h<=d && d<=omitted-w && (matches.count<match_groups || unlisted==0)
    }
}

enum VolumeTrial {
    static func summary(_ reading:DiskReading?,_ goal:SpaceGoal?,amount:Int64)->String{
        guard let reading,reading.total>0,reading.free>=0,reading.free<=reading.total else{
            return "暂时读不到当前余量，已暂停目标试算。"
        }
        let current="当前可用 "+GoalMath.space(reading.free)
        guard let trend=GoalOutlook(reading,goal,ceiling:amount)else{
            return current+"。请核对目标和磁盘。"
        }
        if trend.gap==0{return current+"，目标已达到。"}
        return current+"，迁出后最多 "+trend.share+(trend.uncovered>0 ? "，仍差 "+GoalMath.space(trend.uncovered):"，达标需复测")+"。"
    }
}

final class VolumeInspection:AgentInventory<VolumeInventory> {
    func refresh(_ model:AppModel){
        guard let generation else{return}
        guard generation==model.safetyGeneration,!model.objectives.protectFiles,
              let v=mount,let disk=DiskReading.current(),v==disk.volume,
              report.map({$0.capacity==disk.total && Date().timeIntervalSince($0.finished_at)<900}) ?? true else{
            clear("磁盘、保护设置或结果时效发生变化，请重新盘点。");return
        }
    }
    func start(_ model:AppModel,compare:Bool){
        guard !busy,model.canAct,!model.objectives.protectFiles,
              !compare || !model.objectives.pausesUnattended,let disk=DiskReading.current(),let id=disk.volume else{
            problem="其他工作或本轮保留正在生效，暂时不能开始这项检查。";return
        }
        discover(model,"goal-volume",volume:id,budget:"570s",options:compare ? ["--compare-content"]:[],
                 cancelled:"已停止盘点，没有处理文件。",invalid:"目录明细和总数无法对上，已丢弃本次结果。请重新盘点。",
                 failed:"检查中断。目录未响应或保护设置有变化，已保留文件。请稍后重试。",
                 validate:{$0.consistent && $0.compared==compare && $0.capacity==disk.total}){[weak self,weak model] in
            if let model {self?.refresh(model)}
        }
    }
}
