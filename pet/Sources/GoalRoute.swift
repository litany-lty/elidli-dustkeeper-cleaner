import Foundation

// These amounts describe the home volume at one point in time. They never
// enter a ticket, the auto-cleaner, or the network advisor.
struct GoalOutlook: Equatable {
    let free, capacity, target, ceiling: Int64
    var gap: Int64 { max(0,target-free) }
    var possible: Int64 { min(capacity,GoalMath.add(free,ceiling)) }
    var uncovered: Int64 { max(0,target-possible) }
    var share: String { GoalMath.share(possible,capacity) }
    var coverage: String {
        if gap == 0 { return "已达到" }
        if ceiling == 0 { return "0%" }
        if ceiling >= gap { return "100%" }
        if ceiling <= (gap-1)/1000 { return "不足 0.1%" }
        return GoalMath.share(ceiling,gap)
    }
    // An arbitrary 70 MB milestone does not meaningfully close a 260 GiB gap.
    // Keep the comparison available on request, with the original endpoint.
    var minor: Bool { uncovered>0 && ceiling>0 && ceiling<1<<30 && ceiling<=(gap-1)/100 }
    var needsInventory: Bool { gap >= 1<<30 }
    init?(_ reading:DiskReading?, _ goal:SpaceGoal?, ceiling:Int64) {
        guard let r=reading,let g=goal,g.matches(r,at:r.date),r.total>0,
              r.free>=0,r.free<=r.total,ceiling>=0 else{return nil}
        free=r.free;capacity=r.total;target=g.target;self.ceiling=ceiling
    }
    var conclusion:String {
        if gap==0{return "磁盘已达到目标，停止追加处理。"}
        if ceiling==0{return "本轮可选项无法补上 "+GoalMath.short(gap)+" 的缺口。"}
        let attainable="按上限可到 "+GoalMath.gib(possible)+"（"+share+"）"
        if uncovered==0{return attainable+"，处理后需按实测确认。"}
        return attainable+"，仍差 "+GoalMath.short(uncovered)+"。"
    }
}

extension ReserveDraft {
    mutating func both(_ pct:Int) {
        guard (1...100).contains(pct) else{return}
        kind = .percent
        diskPercent=pct
        memoryPercent=pct
        useMemory=true
    }
}

// The scanner only reports *relative directories* in recognized work layouts.
// Do not accept paths to an ancestor, a file, another volume, or a nested row.
struct GoalUsageReport:Decodable {
    struct Area:Decodable,Identifiable {
        let folder,kind:String
        let bytes,exclusive:Int64
        let days:Int
        let partial,open,quiet:Bool
        var id:String{folder.precomposedStringWithCanonicalMapping.lowercased()}
        var title:String{(folder as NSString).lastPathComponent}
        var source:String{String(folder.prefix(while:{$0 != "/"}))}
        var url:URL{
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Documents",isDirectory:true)
                .appendingPathComponent(folder,isDirectory:true)
        }
        // Only reveal an existing folder, never open a file or follow
        // aliases into an unrelated location selected by a stale report.
        var revealable:Bool{
            guard wellFormed else{return false}
            let home=FileManager.default.homeDirectoryForCurrentUser
            guard let host=try? FileManager.default.attributesOfItem(atPath:home.path)[.systemNumber] as? NSNumber else{return false}
            var path=home
            for part in ["Documents"]+folder.split(separator:"/").map(String.init){
                path.appendPathComponent(part,isDirectory:false)
                guard let meta=try? FileManager.default.attributesOfItem(atPath:path.path),
                      meta[.type] as? FileAttributeType == .typeDirectory,
                      meta[.systemNumber] as? NSNumber == host else{return false}
            }
            return true
        }
        var label:String{
            switch kind{
            case "media":return "音视频"
            case "frames":return "图片与帧"
            case "project":return "工程与模型"
            case "archive":return "压缩包"
            case "model":return "模型数据"
            default:return "综合文件"
            }
        }
        var reason:String{
            if open{return "检查时有占用"}
            if partial{return days<1 ? "近期变动，部分未核实":"部分未核实"}
            if days<1{return "近 24 小时有活动或时间不明"}
            return "\(days) 天未见读写"
        }
        var renderLayout:Bool{
            let parts=folder.split(separator:"/",omittingEmptySubsequences:false)
            return (parts.count==4 && parts[0]=="ChatGPT" || parts.count==5 && parts[0]=="Codex") && parts[parts.count-2]=="work"
        }
        static func supported(_ path:String,child:Bool)->Bool{
            guard VolumeInventory.safe(path,area:"home",file:true), !path.contains("\\") else{return false}
            let parts=path.split(separator:"/",omittingEmptySubsequences:false)
            guard !parts.isEmpty,parts.allSatisfy({!$0.hasPrefix(".")}) else{return false}
            let i:Int
            switch parts[0]{
            case "Codex":i=3
            case "ChatGPT":i=2
            default:
                guard !["chatgpt","codex","antigravity","outputs","work","mobile-updates","private","secrets"].contains(parts[0].lowercased()) else{return false}
                i=1
            }
            return (child ? parts.count>=i+3 : parts.count==i+2) && parts[i]=="work"
        }
        var wellFormed:Bool{
            let parts=folder.split(separator:"/",omittingEmptySubsequences:false)
            guard Self.supported(folder,child:false),
                  folder.utf8.count<=1024, !folder.contains("\\"),
                  !folder.contains(":"),
                  !folder.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)}),
                  parts.allSatisfy({!$0.isEmpty && !$0.hasPrefix(".")}) else{return false}
            return (0...100_000).contains(days) && bytes>0 && (0...bytes).contains(exclusive) &&
                (!quiet || !open && !partial && days>=7 && exclusive>0)
        }
    }
    let read_only:Bool
    let scanned_at:Date
    let visited,skipped:Int
    let limited,activity_known:Bool
    let work,outputs,exclusive:Int64
    let rows:[Area]
    func valid(at now:Date)->Bool{
        guard read_only,(0...900).contains(now.timeIntervalSince(scanned_at)),
              (0...1_800_000).contains(visited),skipped>=0,rows.count<=512,
              work>=0,outputs>=0,(0...work).contains(exclusive) else{return false}
        var seen=Set<String>(),size:Int64=0,known:Int64=0
        for area in rows{
            guard area.wellFormed,seen.insert(area.id).inserted,area.bytes<=work-size,
                  area.exclusive<=exclusive-known,activity_known || !area.quiet else{return false}
            size+=area.bytes;known+=area.exclusive
        }
        return true
    }
    // The trial concerns moving old, quiet areas off this volume after
    // verifying a backup. Never add it to cleanup: a copy could overlap.
    func archiveSummary(excluding veto:(Area)->Bool = {_ in false})->(label:String,bytes:Int64) {
        guard activity_known else{return ("未能核实活动，暂停迁移试算",0)}
        let choices=trial(minDays:7,excluding:veto)
        guard !choices.isEmpty else{return ("没有符合 7 天未见读写等条件的工作目录",0)}
        let sum=choices.reduce(Int64(0)){GoalMath.add($0,$1.exclusive)}
        return ("\(choices.count) 个目录至少 7 天未见读写，核实独占 "+GoalMath.space(sum),sum)
    }
    func trial(minDays:Int,excluding veto:(Area)->Bool = {_ in false})->[Area] {
        guard activity_known, minDays>=7 else{return []}
        return rows.filter{$0.quiet && !$0.open && !$0.partial && $0.days>=minDays && $0.exclusive>0 && !veto($0)}
            .sorted{$0.exclusive==$1.exclusive ? $0.id<$1.id:$0.exclusive>$1.exclusive}
    }
}

struct GoalRecheck {
    let firstDisk:DiskReading
    let firstRAM:MemoryReading
    static let interval=30
    enum Result:Equatable {
        case interrupted
        case sampling(Int)
        case done(disk:Int64,room:Int64,swap:Int64?)
        static func signed(_ n:Int64)->String{
            if n==0{return "基本持平"}
            return (n>0 ? "增加 ":"减少 ")+GoalMath.short(abs(n))
        }
        var label:String{
            switch self{
            case .interrupted:return "读数中断，请重新复测。"
            case .sampling(let n):return "正在复测两项余量，还需 \(n) 秒"
            case .done(let d,let m,let swap):
                let change=swap.map{"，交换已用"+Self.signed($0)} ?? ""
                return "约 30 秒内全盘可用空间"+Self.signed(d)+"，内存估计余量"+Self.signed(m)+change+"。"
            }
        }
    }
    func compare(disk:DiskReading?,memory:MemoryReading?)->Result{
        guard let d=disk,let m=memory,firstDisk.volume != nil,d.volume==firstDisk.volume,
              d.total==firstDisk.total, d.total>0,(0...d.total).contains(d.free),(0...d.total).contains(firstDisk.free),
              m.memory==firstRAM.memory,firstRAM.pageSize==m.pageSize,let start=firstRAM.reserve,let end=m.reserve,
              abs(m.date.timeIntervalSince(d.date))<=5,abs(firstRAM.date.timeIntervalSince(firstDisk.date))<=5 else{return .interrupted}
        let dt=m.uptime-firstRAM.uptime,clock=m.date.timeIntervalSince(firstRAM.date)
        guard (0...45).contains(dt),clock>=0,abs(dt-clock)<2 else{return .interrupted}
        if min(dt,clock)<Double(Self.interval){return .sampling(Self.interval-Int(min(dt,clock)))}
        var swap:Int64?
        if let a=firstRAM.swapUsed,let b=m.swapUsed,a>=0,b>=0{swap=b-a}
        return .done(disk:d.free-firstDisk.free,room:end.upper-start.upper,swap:swap)
    }
}
