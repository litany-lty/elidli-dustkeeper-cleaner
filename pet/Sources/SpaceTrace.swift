import Foundation

/// Keep local numeric checkpoints, never file names, service names or IDs.
struct SpaceTrace:Codable,Identifiable {
    enum Source:String,Codable {
        case user="手动处理",policy="自动策略",sharing="副本共享"
    }
    struct Point:Codable {
        let elapsed:Int
        let free:Int64
        let swap:Int64?
        let allocated:Int64?
    }
    let id:UUID
    let date:Date
    let source:Source
    let files:Int64
    let before:Int64
    let total:Int64
    private let initialAllocation:Int64?
    private(set) var points:[Point]
    static let key="resourceCheckpoints.v1"

    init?(source:Source,amount:Int64,before:Int64,after:Int64,sample:DiskReading,start:DiskReading?=nil) {
        guard amount>0,before>=0,after>=0,max(before,after)<=sample.total else{return nil}
        id=UUID()
        self.source=source
        files=amount
        date=sample.date
        self.before=before
        total=sample.total
        // No machine identifier is kept. Only compare samples from the
        // same mount within a single bounded, confirmed operation.
        if let start,let volume=start.volume,!volume.isEmpty,volume==sample.volume,
           start.total==sample.total,(0...650).contains(sample.date.timeIntervalSince(start.date)),
           let allocated=start.swapAllocated,allocated>=0 {
            initialAllocation=allocated
        }else{initialAllocation=nil}
        points=[Point(elapsed:0,free:after,swap:sample.swap,allocated:sample.swapAllocated)]
    }
    var net:Int64? {points.first.map{$0.free-before}}
    var allocationDelta:Int64? {
        guard let a=initialAllocation,a>=0,let b=points.first?.allocated,b>=0 else{return nil}
        return b-a
    }
    var allocationNote:String? {
        guard let change=allocationDelta,abs(change)>=64*1024*1024 else{return nil}
        let direction=change>0 ? "增加":"减少"
        return "同期，系统分配的交换空间"+direction+Fmt.bytes(abs(change))+"。全盘变化还包含其他读写。"
    }
    var lastDelta:Int64? {
        guard points.count>1,let first=points.first,let last=points.last else{return nil}
        return last.free-first.free
    }
    mutating func measure(_ r:DiskReading)->Bool {
        let t=r.date.timeIntervalSince(date)
        guard r.total==total,r.free>=0,r.free<=total,t>=29,t<=320,
              let window=[29...45,59...80,299...320].first(where:{$0.contains(Int(t))}),
              !points.contains(where:{window.contains($0.elapsed)}),
              (points.last?.elapsed ?? 0)<Int(t) else{return false}
        points.append(Point(elapsed:Int(t.rounded()),free:r.free,swap:r.swap,allocated:r.swapAllocated))
        return true
    }
    static func load(at now:Date=Date())->[SpaceTrace]{
        guard let data=UserDefaults.standard.data(forKey:key),data.count<65536,
              let saved=try? JSONDecoder().decode([SpaceTrace].self,from:data) else{return []}
        var ids=Set<UUID>()
        return Array(saved.filter{r in
            (0..<7*86400).contains(now.timeIntervalSince(r.date)) && r.files>0 && r.before>=0 && r.before<=r.total &&
            (1...4).contains(r.points.count) && r.points.allSatisfy{$0.free>=0 && $0.free<=r.total && $0.elapsed>=0 && $0.elapsed<=320} && ids.insert(r.id).inserted
        }.prefix(12))
    }
}
extension ResourceMonitor {
    func trace(_ source:SpaceTrace.Source,amount:Int64,before:Int64?,after:Int64?,start:DiskReading?=nil){
        guard amount>0,let before,let after,let disk=DiskReading.current(),
              let row=SpaceTrace(source:source,amount:amount,before:before,after:after,sample:disk,start:start) else{return}
        traces=Array(([row]+SpaceTrace.load()).prefix(12))
        saveTraces()
        week=nil
        for seconds in [30,60,300] {
            DispatchQueue.main.asyncAfter(deadline:.now()+Double(seconds)){ [weak self] in
                guard let self,self.traces.contains(where:{$0.id==row.id}),let current=DiskReading.current() else{return}
                self.check(current)
            }
        }
    }
    func check(_ disk:DiskReading){
        var update=false
        var fresh=traces.filter{(0..<7*86400).contains(disk.date.timeIntervalSince($0.date))}
        for i in fresh.indices{if fresh[i].measure(disk){update=true}}
        if update || fresh.count != traces.count {traces=fresh;saveTraces()}
    }
    private func saveTraces(){
        if let data=try? JSONEncoder().encode(traces){UserDefaults.standard.set(data,forKey:SpaceTrace.key)}
    }
}

