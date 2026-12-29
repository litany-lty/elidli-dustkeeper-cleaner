import Foundation

enum GoalMath {
    // ceil(total * percent / 100), including capacities near Int64.max.
    static func required(_ total:Int64,_ percent:Int)->Int64? {
        guard total>0,(1...100).contains(percent) else{return nil}
        let p=Int64(percent)
        return total/100*p+(total%100*p+99)/100
    }
    static func add(_ a:Int64,_ b:Int64)->Int64 {
        guard a>=0,b>=0 else{return 0}
        return a+min(b,Int64.max-a)
    }
    static func share(_ n:Int64,_ total:Int64)->String{
        guard total>0,n>=0 else{return "待复测"}
        return String(format:"%.1f%%",floor(Double(n)/Double(total)*1000)/10)
    }
    static func gib(_ n:Int64)->String {
        String(format:"%.2f GiB",Double(n)/1073741824)
    }
    static func space(_ bytes:Int64)->String {
        bytes<=0 ? "0 B":short(bytes)
    }
    static func short(_ n:Int64)->String {
        guard n>0 else{return "已足够"}
        return n<100_000_000 ? Fmt.bytes(n):gib(n)
    }
}

struct MemoryReserve:Equatable {
    // A range, not a promise. File-backed cache is reclaimable. Treat
    // purgeable anonymous pages as available only in the upper estimate.
    let lower,upper:Int64
    init?(_ m:MemoryReading) {
        guard m.memory>0,let wired=m.wired,let anon=m.anonymous,let purge=m.purgeable,
              [wired,anon,purge,m.compressed].allSatisfy({(0...m.memory).contains($0)}),
              wired<=m.memory-m.compressed else{return nil}
        let room=m.memory-wired-m.compressed
        guard anon-min(purge,anon)<=room else{return nil}
        lower=max(0,room-anon)
        upper=room-(anon-min(purge,anon))
    }
}
extension MemoryReading {
    var reserve:MemoryReserve?{MemoryReserve(self)}
    // Leave a band around the page-based estimate. Counters are not atomic,
    // and the Activity Monitor display may lag or include other accounting.
    var reserveBand:Int64{max(1,min(1<<30,memory/20))}
}

struct MemoryGoal:Codable,Equatable {
    let began:Date
    let capacity:Int64
    let pct:Int
    let duration:Int
    var waitForWork:Bool
    var afterWork:Bool?=nil
    func resumed(_ active:Bool)->Self{
        var current=self
        if afterWork==true && active{current.waitForWork=true}
        return current
    }
    var target:Int64?{GoalMath.required(capacity,pct)}
    func valid(_ sample:MemoryReading,at now:Date)->Bool{
        capacity==sample.memory && (0..<SpaceGoal.lifetime).contains(now.timeIntervalSince(began)) &&
            [30,60,300,600].contains(duration) && target != nil
    }
    // A short recent history explains the difference between a peak and
    // sustained success. It cannot be used to relax progress() or to act.
    func recentRange(_ samples:[MemoryReading],at now:Date)->String? {
        guard !waitForWork,let m=samples.last,valid(m,at:now),let target,
              (0...45).contains(now.timeIntervalSince(m.date)),m.date>=began,
              let current=m.reserve?.upper else{return nil}
        var end=m,low=current,high=current,count=1
        for s in samples.dropLast().reversed(){
            let age=end.date.timeIntervalSince(s.date)
            guard s.date>=began,s.memory==capacity,s.pageSize==m.pageSize,
                  m.date.timeIntervalSince(s.date)<=300,(0...45).contains(age),
                  end.uptime>=s.uptime,abs(end.uptime-s.uptime-age)<2,
                  let value=s.reserve?.upper else{break}
            low=min(low,value);high=max(high,value);end=s;count+=1
        }
        let span=Int(m.date.timeIntervalSince(end.date))
        guard count>=3,span>=10,low<target,high>=target,current<target else{return nil}
        let time=span>=60 ? "\(span/60) 分 \(span%60) 秒":"\(span) 秒"
        return "最近 "+time+" 余量估计 "+GoalMath.gib(low)+" – "+GoalMath.gib(high)+"。曾达到 \(pct)%，随后又回落。"
    }

    // Even a borderline reading stops further recommendations immediately.
    // Sustained success requires the conservative estimate and quiet paging.
    func progress(_ samples:[MemoryReading],at now:Date)->ReserveProgress {
        guard let sample=samples.last,valid(sample,at:now),let target,
              sample.date>=began,(0...45).contains(now.timeIntervalSince(sample.date)),
              let r=sample.reserve,let pressure=sample.pressure,[1,2,4].contains(pressure),
              sample.swapIns != nil,sample.swapOuts != nil else{return .unavailable}
        if waitForWork{return .waiting}
        let margin=sample.reserveBand
        if target-r.upper>margin{return .short(target-r.upper)}
        guard r.lower-target>=margin,pressure==1 else{return .border}
        var end=sample
        for prior in samples.dropLast().reversed(){
            guard prior.date>=began,prior.memory==capacity,prior.pressure==1,
                  let earlier=prior.reserve,earlier.lower-target>=margin else{break}
            // A manual read can arrive in the same second as a periodic one.
            // Keep the streak only if both good samples have identical counters.
            let dt=end.date.timeIntervalSince(prior.date)
            if (0..<1).contains(dt),end.uptime>=prior.uptime,
               abs(end.uptime-prior.uptime-dt)<0.1,prior.pageSize==end.pageSize,prior.pageSize>0,
               prior.swapIns==end.swapIns,prior.swapOuts==end.swapOuts {
                end=prior
                continue
            }
            guard let delta=end.paging(since:prior),delta.seconds<=45,
                  delta.written <= Int64(delta.seconds)*1048576 else{break}
            end=prior
        }
        let seconds=Int(max(0,min(sample.uptime-end.uptime,sample.date.timeIntervalSince(end.date))))
        return seconds>=duration ? .stable:.observing(seconds)
    }
}
enum ReserveProgress:Equatable {
    case unavailable,waiting,short(Int64),border,observing(Int),stable
    var mayReview:Bool{if case .short=self{return true};return false}
    var label:String {
        switch self{
        case .unavailable:return "待读数"
        case .waiting:return "等工作结束"
        case .short(let amount):return "估计还差 "+GoalMath.short(amount)
        case .border:return "接近目标，先保留并复测"
        case .observing(let seconds):return "达到读数，已观察 \(seconds) 秒"
        case .stable:return "持续达标"
        }
    }
}

enum GoalPreference:String,Codable,CaseIterable {
    case gentle="少打扰",few="少操作"
}

struct GoalTerms:Codable,Equatable {
    var memory:MemoryGoal?
    var diskBegan:Date?
    var preference:GoalPreference = .gentle
    static let key="reserveTerms.v1"
    static func restore(_ defaults:UserDefaults = .standard,now:Date=Date())->Self{
        guard let d=defaults.data(forKey:key),d.count<4096,
              var terms=try? JSONDecoder().decode(Self.self,from:d) else{return Self()}
        if let m=terms.memory,!(0..<SpaceGoal.lifetime).contains(now.timeIntervalSince(m.began)){terms.memory=nil}
        return terms
    }
    func save(_ defaults:UserDefaults = .standard){
        if memory==nil && diskBegan==nil {defaults.removeObject(forKey:Self.key)}
        else if let data=try? JSONEncoder().encode(self){defaults.set(data,forKey:Self.key)}
    }
}

struct ReserveDraft:Equatable {
    enum DiskKind:String,CaseIterable{case percent="留比例",floor="留足 GB",gain="再腾 GB",off="不设"}
    var kind:DiskKind = .percent
    var diskPercent=10
    var diskGB="50"
    var memoryPercent=25
    var useMemory=true
    var wait=false
    var duration=600
    var preserved:SpaceGoal?
    func request(_ r:DiskReading)->CareGoal?{
        switch kind{
        case .off:return nil
        case .percent:return GoalMath.required(r.total,diskPercent).map(CareGoal.floor)
        case .gain,.floor:
            // Converting an exact GiB input to decimal GB can require nine
            // digits after the point. Reopening the editor must not round it.
            guard diskGB.range(of:#"^[0-9]{1,7}(?:\.[0-9]{1,9})?$"#,options:.regularExpression) != nil,
                  let size=Decimal(string:diskGB,locale:Locale(identifier:"en_US_POSIX")) else{return nil}
            let n=NSDecimalNumber(decimal:size*1_000_000_000).int64Value
            guard n>=1_000_000,n<=1<<50 else{return nil}
            return kind == .gain ? .gain(n):.floor(n)
        }
    }
    func diskGoal(_ r:DiskReading)->SpaceGoal?{
        guard let ask=request(r) else{return nil}
        if let prior=preserved,prior.request==ask,prior.matches(r,at:r.date),
           prior.percent==(kind == .percent ? diskPercent:nil){return prior}
        guard var g=SpaceGoal(ask,free:r.free,total:r.total,at:r.date) else{return nil}
        g.volume=r.volume
        if kind == .percent{g.percent=diskPercent}
        return g
    }
    static func current(_ disk:SpaceGoal?,_ memory:MemoryGoal?)->Self{
        var d=Self()
        if let disk {
            d.preserved=disk
            if let pct=disk.percent{d.diskPercent=pct}
            else{
                d.kind=disk.incremental ? .gain:.floor
                d.diskGB=NSDecimalNumber(decimal:Decimal(disk.incremental ? disk.target-disk.baseline:disk.target)/1_000_000_000).stringValue
            }
        }else if memory != nil {d.kind = .off}
        if let memory{d.memoryPercent=memory.pct;d.wait=memory.waitForWork;d.duration=memory.duration}
        else if disk != nil {d.useMemory=false}
        return d
    }
}

