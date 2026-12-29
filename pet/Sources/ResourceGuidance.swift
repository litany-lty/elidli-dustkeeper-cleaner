import Foundation

/// Local descriptions only. A trend never grants eligibility or estimates
/// recoverable bytes. Keep no arguments, working directories or full paths.
struct ResourceGuidance {
    private enum Signal:Hashable {
        case emulator,gradle,kotlin,buildWork,modelClient,modelListener,large,dominant
    }
    private struct Key:Hashable {
        let pid:Int32,start:UInt64,generation:UInt32
        let name:String,signal:Signal,measured:Bool
    }
    private struct Run {
        let began:TimeInterval
        var credited:TimeInterval,count:Int,bytes:Int64
        var repeated:Bool{count>=3 && credited-began>=15}
    }
    private var previous:MemoryReading?
    private var runs=[Key:Run]()
    private var deferEmulatorAdvice=false

    private static func signal(_ s:ServiceEvidence,memory:Int64)->Signal? {
        guard s.id.pid>1,s.id.start>0,!s.exited,s.rss>0,s.rank>0,s.role != .system else{return nil}
        // A positive connection is a reason to wait, even when the rest of
        // the scan cannot establish ownership. Its absence proves no finish.
        switch s.role {
        case .gradle,.kotlin:
            if (s.consumers ?? 0)>0{return s.role == .gradle ? .gradle:.kotlin}
            return s.busy || s.childCount>0 ? .buildWork:nil
        case .model:
            if (s.consumers ?? 0)>0{return .modelClient}
            guard s.observed,s.consumers==0,s.listeners>0,!s.busy,s.childCount==0 else{return nil}
            return .modelListener
        default:
            guard s.footprintKnown,s.observed,!s.id.name.isEmpty else{return nil}
            let name=s.id.name.lowercased()
            if ["qemu-system-aarch64-headless","qemu-system-aarch64",
                "qemu-system-x86_64-headless","qemu-system-x86_64"].contains(name),
               s.rank>=max(1<<30,min(3<<30,memory/16)){return .emulator}
            if s.rank>memory/5{return .dominant}
            return s.rank>=max(512<<20,min(2<<30,memory/32)) ? .large:nil
        }
    }

    private static func continuous(_ a:MemoryReading,_ b:MemoryReading,within limit:TimeInterval)->Bool {
        let dt=b.uptime-a.uptime
        return (0...limit).contains(dt) && abs(b.date.timeIntervalSince(a.date)-dt)<2 &&
            b.memory>0 && a.memory==b.memory && a.pageSize==b.pageSize
    }

    // Detailed scans run independently of the faster, anonymous goal meter.
    // Missing rows, changed evidence, a new launch or sleep break the streak.
    mutating func observe(_ tasks:[ServiceEvidence],at m:MemoryReading,partial:Bool) {
        guard !partial,m.memory>0 else{self=Self();return}
        // New activity or uncertainty vetoes a suggestion immediately.
        // Describing a specific sustained workload takes several samples.
        deferEmulatorAdvice=tasks.contains{s in
            !s.exited && s.rss>0 && (s.busy || s.childCount>0 || s.role == .model ||
                (s.role.service && (!s.observed || s.consumers != 0)))
        }
        var next=[Key:Run]()
        let consecutive=previous.map{Self.continuous($0,m,within:25)} ?? false
        for s in tasks {
            let lag=s.uptime-m.uptime
            guard (0...6).contains(lag),abs(s.date.timeIntervalSince(m.date)-lag)<2,
                  let signal=Self.signal(s,memory:m.memory) else{continue}
            // Only services carry an audit-token generation. Ordinary processes
            // are observed by PID, launch time and name and cannot be stopped.
            let measured=s.observed && s.footprintKnown && s.footprint>0 &&
                (!s.role.service || (s.id.generation != 0 && !s.id.name.isEmpty && !s.id.cwd.isEmpty))
            if signal == .modelListener && !measured {continue}
            let key=Key(pid:s.id.pid,start:s.id.start,generation:s.id.generation,
                        name:s.id.name,signal:signal,measured:measured)
            var run=Run(began:m.uptime,credited:m.uptime,count:1,bytes:s.rank)
            if consecutive,let prior=runs[key] {
                run=prior
                run.bytes=s.rank
                if m.uptime-run.credited>=3 {run.credited=m.uptime;run.count+=1}
            }
            next[key]=run
        }
        runs=next
        previous=m
    }

    private func recent(_ current:MemoryReading,at now:Date,uptime:TimeInterval)->[Key:Run] {
        guard let scan=previous,scan.memory==current.memory,scan.pageSize==current.pageSize,
              (0...18).contains(uptime-scan.uptime),
              abs(now.timeIntervalSince(scan.date)-(uptime-scan.uptime))<2 else{return [:]}
        return runs.filter{$0.value.repeated}
    }

    // An orientation for the first screen, with no reference to an executable
    // decision. In particular, being the largest process never grants permission.
    struct GoalHint:Equatable {
        let title,detail:String
    }

    func goalHint(_ m:MemoryReading,at now:Date,uptime:TimeInterval)->GoalHint? {
        let live=recent(m,at:now,uptime:uptime)
        let measured=live.filter{key,_ in key.measured &&
            (key.signal == .emulator || key.signal == .modelClient ||
             key.signal == .modelListener || key.signal == .dominant)}
        guard let (key,run)=measured.max(by:{a,b in
            a.value.bytes==b.value.bytes ? a.key.pid>b.key.pid:a.value.bytes<b.value.bytes
        }) else{return nil}
        let size=GoalMath.space(run.bytes)
        switch key.signal{
        case .modelListener:
            return GoalHint(title:"先核对占用 "+size+" 的本地模型",
                detail:"暂未看到连接，无法确认任务已结束。若已收工，可在原应用中释放已加载的模型，再复测余量。")
        case .modelClient:
            return GoalHint(title:"本地模型仍有连接，先保留",
                detail:"单个模型进程占 "+size+"。等推理任务结束后再复测，实际增加的余量以整机读数为准。")
        case .emulator:
            return GoalHint(title:"QEMU 模拟器占 "+size,
                detail:deferEmulatorAdvice ? "其他任务也在运行。先保存工作，等测试和编译结束后再复测。" :
                    "先核对测试是否结束。确认用完后，在设备管理器中正常关闭模拟器，再复测一次。")
        case .dominant:
            return GoalHint(title:"有一个任务持续占用 "+size,
                detail:"在进程排行中核对任务。先保存工作，让大任务逐个完成，再复测余量。")
        default:return nil
        }
    }

    // These non-service rows are explanatory only. Never pass them to the
    // service picker or use an old measurement to describe a replacement.
    static func protectedLoad(_ s:ServiceEvidence,memory:Int64,at now:Date,uptime:TimeInterval)->String?{
        guard memory>0,!s.role.service,s.isFresh(at:now,uptime:uptime),s.footprint>0 else{return nil}
        switch signal(s,memory:memory){
        case .emulator:return "QEMU 模拟器"
        case .dominant:return "高占用任务"
        default:return nil
        }
    }

    private func workload(_ current:MemoryReading,at now:Date,uptime:TimeInterval,pressureRepeated:Bool)->String? {
        let live=recent(current,at:now,uptime:uptime)
        let signals=Set(live.keys.map(\.signal))
        let tools:[(Signal,String)]=[(.gradle,"Gradle"),(.kotlin,"Kotlin")]
        let connected=tools.compactMap{signals.contains($0.0) ? $0.1:nil}
        let build:String?=connected.isEmpty ? (signals.contains(.buildWork) ? "编译服务仍有活动":nil)
            : connected.joined(separator:"、")+" 仍有连接"
        // Keep the footprint and connection evidence on the same launch.
        // A smaller client must never hide a larger listening model.
        let ranked=live.filter{key,_ in
            key.measured && (key.signal == .emulator || key.signal == .modelClient || key.signal == .modelListener)
        }.sorted{a,b in
            a.value.bytes==b.value.bytes ? a.key.pid<b.key.pid:a.value.bytes>b.value.bytes
        }
        var parts=[String]()
        var hasVM=false,hasModel=false
        for (key,run) in ranked {
            let size=Fmt.bytes(run.bytes)
            if key.signal == .emulator {
                parts.append("QEMU 模拟器单进程占 \(size)")
                hasVM=true
            }else{
                let title=hasModel ? "另一个本地模型":"本地模型"
                parts.append(title+(key.signal == .modelClient
                    ? "仍有连接，单进程占 \(size)"
                    : "单进程占 \(size)，暂未看到连接，无法确认任务已结束"))
                hasModel=true
            }
        }
        if live.keys.contains(where:{$0.signal == .modelClient && !$0.measured}) {
            parts.append((hasModel ? "另有":"")+"本地模型仍有连接，占用待核实")
        }
        // Surface a large working process even while other, recognizable
        // services are running. Don't print arbitrary executable names.
        let other=live.filter{$0.key.signal == .dominant && $0.key.measured}
            .max{$0.value.bytes<$1.value.bytes}
        if let other,other.value.bytes>(ranked.first?.value.bytes ?? 0) {
            let label:String
            switch other.key.name.lowercased(){
            case "python","python3":label="Python 任务"
            case "blender":label="Blender 任务"
            default:label="一个应用或任务"
            }
            parts.insert(label+"单进程占 "+Fmt.bytes(other.value.bytes),at:0)
        }
        if let build{parts.append(build)}
        if !parts.isEmpty{
            let details=parts.joined(separator:"。")+"。"
            if hasVM && parts.count==1 && pressureRepeated && !deferEmulatorAdvice {
                return details+"用完后在管理器中正常关闭模拟器，再复测。"
            }
            return details+"先保留，等任务结束后复测。"
        }
        let heavy=live.filter{$0.key.signal == .large || $0.key.signal == .dominant}
        if let largest=heavy.values.map(\.bytes).max(){
            if heavy.count>=2{
                return "\(heavy.count) 个进程多次占用较高，单项最高 \(Fmt.bytes(largest))。逐项收工再测，占用不能相加。"
            }
            if signals.contains(.dominant){return "单个进程占 \(Fmt.bytes(largest))，单凭大小不能判断它闲置。等任务结束后复测。"}
        }
        return nil
    }

    func message(_ readings:[MemoryReading],at now:Date,uptime:TimeInterval)->String {
        guard let m=readings.last,(0...45).contains(uptime-m.uptime),
              abs(now.timeIntervalSince(m.date)-(uptime-m.uptime))<2 else{return "等待新的内存读数，先保留当前工作。"}
        var status="内存压力"+m.pressureText
        var detail:String?
        var pressureRepeated=false
        if readings.count>=3 {
            let prior=readings.suffix(3)
            let a=prior[prior.startIndex],b=prior[prior.startIndex+1]
            if Self.continuous(a,b,within:45),Self.continuous(b,m,within:45),
               b.uptime-a.uptime>=3,m.uptime-b.uptime>=3,m.uptime-a.uptime>=9 {
                if m.elevated && a.elevated && (b.elevated || b.pressure==1) {
                    pressureRepeated=true
                    status=b.elevated ? "内存压力连续偏高":"内存压力再次升高"
                }
                // Match the goal meter's quiet-paging boundary. A single
                // burst, a counter reset or allocated swap alone is not I/O.
                if let x=b.paging(since:a),let y=m.paging(since:b),let total=m.paging(since:a),
                   x.written>Int64(x.seconds)*1048576,y.written>Int64(y.seconds)*1048576 {
                    detail="近 \(total.seconds) 秒换出 \(Fmt.bytes(total.written))"
                }else if let first=a.swapCapacity,let mid=b.swapCapacity,let last=m.swapCapacity,
                         first>=0,mid>first,last>=mid,last-first>=1<<30 {
                    detail="交换区已分配量增加 \(Fmt.bytes(last-first))，由系统管理"
                }else if prior.allSatisfy({($0.memory/4...$0.memory).contains($0.compressed)}) {
                    detail="压缩占用 \(Fmt.bytes(m.compressed))"
                }
            }
        }
        if let detail{status+="，"+detail}
        status+=m.elevated ? "，先保存工作。":"。"
        if let work=workload(m,at:now,uptime:uptime,pressureRepeated:pressureRepeated){return status+work}
        if m.elevated || detail != nil{return status+"先保留正在运行的任务，收工后复测。"}
        return status+"交换空间由系统管理，不作为垃圾清理。"
    }
}
