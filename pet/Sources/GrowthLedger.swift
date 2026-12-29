import Foundation
import Darwin

struct GrowthLevel:Codable,Equatable {
    let at:Double
    let mount:String
    let capacity,free:Int64
    let swap:Int64?
    static func read(home:String)->Self?{
        var values=[Int64](),id:String?,cap:Int64=0
        for _ in 0..<5{
            var st=statfs()
            guard statfs(home,&st)==0,st.f_blocks>0,st.f_bsize>0,st.f_bavail<=st.f_blocks,
                  st.f_blocks<UInt64(Int64.max)/UInt64(st.f_bsize) else{return nil}
            let pair=st.f_fsid.val,mount=String(pair.0)+"."+String(pair.1)
            let total=Int64(st.f_blocks)*Int64(st.f_bsize)
            guard id==nil || (id==mount && cap==total) else{return nil}
            id=mount;cap=total;values.append(Int64(st.f_bavail)*Int64(st.f_bsize))
        }
        var vm=xsw_usage(),size=MemoryLayout<xsw_usage>.stride
        let swap=sysctlbyname("vm.swapusage",&vm,&size,nil,0)==0 ? Int64(exactly:vm.xsu_total):nil
        return Self(at:Date().timeIntervalSince1970,mount:id ?? "",capacity:cap,free:values.sorted()[2],swap:swap)
    }
    func follows(_ prior:Self)->Bool{
        mount==prior.mount && capacity==prior.capacity && at>prior.at && at-prior.at<=90
    }
}
struct GrowthLine:Codable,Identifiable,Equatable{
    let zone:GrowthZone
    var added:Int64=0,down:Int64=0,created:Int64=0
    var count=0
    var app:String?
    var strength:Int=0
    var writable=false
    var id:GrowthZone{zone}
    var delta:Int64{added-down}
    var effect:String{
        if zone.kind == .swap{return "来自系统交换容量变化。无法分摊到单个应用。"}
        if let app,strength==2{return "\(app) 同一写入句柄的位置增加，文件也在增长。"}
        if let app,strength==1{return "\(app) 当时以可写方式打开了文件，不一定是写入方。"}
        return writable ? "有多个写入线索，不能确定来源。":"按目录和文件变化归类，未确认写入者。"
    }
    mutating func combine(_ value:Self){
        if value.added>0 {
            if added==0{strength=value.strength;app=value.app}
            else if app==value.app{strength=min(strength,value.strength)}
            else{strength=0;app=nil}
        }
        added+=value.added;down+=value.down;created+=value.created;count+=value.count
        writable=writable || value.writable
    }
}
struct GrowthPeriod:Codable,Identifiable{
    let id:UUID
    let start:Double
    let level:GrowthLevel
    let used:Int64?
    let rows:[GrowthLine]
    let unlinked:Int64?
    let incomplete:Bool
    let firstSeen:Int
    let missed:Int
    let gap:Bool
    var writes:[GrowthWrite]?=nil
    var net:Int64{rows.reduce(0){$0+$1.delta}}
    var residual:Int64?{used.map{$0-net}}
}
struct GrowthHistory:Codable {
    var schema=1
    var paused=false
    var targetPercent=30
    var periods=[GrowthPeriod]()
    var latest:GrowthLevel?{periods.last?.level}
    var valid:Bool{
        guard schema==1,(1...95).contains(targetPercent),periods.count<=1440,Set(periods.map(\.id)).count==periods.count else{return false}
        return periods.allSatisfy{p in
            let l=p.level
            if let entries=p.writes,entries.count>6 || Set(entries.map(\.name)).count != entries.count || entries.contains(where:{$0.bytes<=0 || $0.bytes>=1<<53 || $0.name.utf8.count>192 || $0.name.contains("/")}){return false}
            return p.start.isFinite && l.at.isFinite && l.at>=p.start && (0...4_102_444_800).contains(l.at) && p.start>=0 && (0...1_000_000).contains(p.missed) && (0...1_000_000).contains(p.firstSeen) && (0...Int64(1<<56)).contains(p.unlinked ?? 0) && (1...Int64(1<<57)).contains(l.capacity) &&
            (0...l.capacity).contains(l.free) && (0...Int64(1<<57)).contains(l.swap ?? 0) && (p.gap == (p.used==nil)) &&
            (-Int64(1<<50)...Int64(1<<50)).contains(p.used ?? 0) && p.rows.count<=16 && Set(p.rows.map(\.zone)).count==p.rows.count &&
            p.rows.allSatisfy{r in
                (0...Int64(1<<47)).contains(r.added) && (0...Int64(1<<47)).contains(r.down)
                && r.created>=0 && r.created<=r.added && r.zone.label.utf8.count<=192 &&
                r.count>=0 && r.count<=100000 && (0...2).contains(r.strength) && (r.app?.utf8.count ?? 0)<=192 && !r.zone.label.contains("/") && !(r.app?.contains("/") ?? false)
            }
        }
    }
    mutating func append(_ period:GrowthPeriod){
        if let end=latest,period.level.at<=end.at{periods.removeAll()}
        periods.append(period)
        let cutoff=period.level.at-86400
        periods.removeAll{$0.level.at<cutoff}
        if periods.count>1440{periods.removeFirst(periods.count-1440)}
    }
    func selected(seconds:Double)->[GrowthPeriod]{
        guard let latest else{return []}
        return periods.filter{$0.level.at>=latest.at-seconds && $0.level.mount==latest.mount && $0.level.capacity==latest.capacity}
    }
    static func compact(_ rows:[GrowthLine])->[GrowthLine]{
        var groups=[GrowthZone:GrowthLine]()
        for line in rows{groups[line.zone,default:GrowthLine(zone:line.zone)].combine(line)}
        return groups.values.sorted{
            if $0.delta != $1.delta{return $0.delta>$1.delta}
            if $0.added != $1.added{return $0.added>$1.added}
            return $0.zone.name<$1.zone.name
        }
    }
}

/// Only live identities are linked to a path. The persisted journal contains
/// per-interval aggregates. Restart, sleep and event loss break continuity.
final class GrowthCounter {
    private struct State{
        var file:GrowthFile
        var path:String
        var writer:GrowthWriter?
        var seen:Double
    }
    private var measured=[GrowthKey:State]()
    private var paths=[String:GrowthKey]()
    private var lines=[GrowthZone:GrowthLine]()
    private(set) var last:GrowthLevel?
    private var first=0,skips=0
    private var uncertain=false
    private var handles=GrowthHandles()
    let limit:Int
    init(limit:Int=16000){self.limit=limit}
    func reset(){
        lines=[:];paths=[:];measured=[:];last=nil;first=0;skips=0;uncertain=false
        handles=GrowthHandles()
    }
    func noteLoss(){reset();uncertain=true}
    func miss(_ n:Int=1){skips=min(1000000,skips+n)}
    var count:Int{measured.count}
    var stillOpen:[String]{
        measured.values.filter{handles.writers[$0.file.key.inode] != nil || $0.writer != nil}.prefix(800).map(\.path)
    }
    func setHandles(_ value:GrowthHandles){handles=value}
    private func add(_ zone:GrowthZone,_ amount:Int64,new:Bool=false,writer:GrowthWriter?=nil,prior:GrowthWriter?=nil,shared:Bool=false){
        guard amount != 0 else{return}
        let old=lines[zone] ?? GrowthLine(zone:zone)
        guard old.added+max(amount,0)<1<<47,old.down+max(-amount,0)<1<<47,old.count<90000 else{miss();return}
        let verified=writer.map{w in prior.map{w.matches($0) && w.offset>$0.offset} ?? false} ?? false
        let e=GrowthLine(zone:zone,added:max(amount,0),down:max(-amount,0),created:new ? max(amount,0):0,count:1,
            app:writer?.name,strength:writer==nil ? 0:(verified ? 2:1),writable:writer != nil || shared)
        lines[zone,default:GrowthLine(zone:zone)].combine(e)
    }
    private func discard(_ path:String){
        guard let key=paths.removeValue(forKey:path),let tracked=measured[key],tracked.path==path else{return}
        measured[key]=nil
        if handles.busy.contains(key.inode) || handles.heldUnlinked.contains(key.inode){miss();return}
        add(tracked.file.zone,-tracked.file.amount)
    }
    func accept(_ path:String,_ file:GrowthFile?,removed:Bool=false,renamed:Bool=false,created:Bool=false,at:Double){
        guard let file else{
            if removed && !renamed{discard(path)}
            else if !renamed{miss()}
            return
        }
        let key=file.key
        if let prior=paths[path],prior != key {
            if renamed{measured[prior]=nil;paths[path]=nil;miss()}
            else{discard(path)}
        }
        let now=handles.writers[key.inode]
        var zone=file.zone
        if let old=measured[key]{
            // Keep a continuous download under one source when .part becomes a final name.
            if old.path != path{
                paths[old.path]=nil
                zone=old.file.zone
            }
            if old.file.zone.kind == .downloads{zone=old.file.zone}
            let change=file.amount-old.file.amount
            if change != 0 {
                if file.logical != old.file.logical || file.changed != old.file.changed{
                    add(zone,change,writer:now,prior:old.writer,shared:handles.shared.contains(key.inode))
                }else{miss()}
            }
        } else if let last,created && !renamed && Double(key.born)/1e9>=last.at && Double(key.born)/1e9<=at+0.25{
            add(zone,file.amount,new:true,writer:now,shared:handles.shared.contains(key.inode))
        }else{first+=1}
        if measured.count>=limit && measured[key]==nil{
            for k in Array(measured.keys.prefix(max(1,limit/10))){
                if let removed=measured.removeValue(forKey:k){paths[removed.path]=nil}
            }
            miss()
        }
        let saved=GrowthFile(key:key,amount:file.amount,logical:file.logical,changed:file.changed,zone:zone)
        measured[key]=State(file:saved,path:path,writer:now,seen:at);paths[path]=key
    }
    func finish(_ level:GrowthLevel,feed:Bool=true,descriptorSample:Bool=true)->GrowthPeriod{
        let consistent=last.map{level.follows($0)} ?? false
        let before=last
        let gap = !consistent || uncertain
        if !gap,let a=before?.swap,let b=level.swap{add(.swap,b-a)}
        let values=gap ? []:Array(lines.values.sorted{max($0.added,$0.down)>max($1.added,$1.down)}.prefix(16))
        let count=skips+max(0,lines.count-16)
        let p=GrowthPeriod(id:UUID(),start:consistent ? before!.at:level.at,level:level,
            used:gap ? nil:before!.free-level.free,rows:values,unlinked:descriptorSample ? handles.unlinked:nil,
            incomplete:!feed || uncertain || count>0 || (descriptorSample && handles.incomplete),firstSeen:first,missed:count,gap:gap)
        if gap && before != nil{reset()}
        last=level;lines=[:];first=0;skips=0;uncertain=false
        return p
    }
}

/// Buckets are alloc/free deltas. Do not add them to the volume change.
/// A change of volume, sleep, a restart or event overflow starts a new segment.
struct GrowthDigest {
    let periods:[GrowthPeriod]
    let rows:[GrowthLine]
    let breaks:Int
    let peak:Int64
    let peakAt:Double?
    let rebound:Int64
    let ascent:Int64
    let fall:Int64
    let discrepancies:Int
    let writerIntervals:Int
    let writers:[GrowthWrite]
    let worst:GrowthPeriod?
    let best:GrowthPeriod?
    let held:Int64?
    let heldAt:Double?
    private let interrupted:Bool
    var net:Int64?{
        guard !interrupted,let a=periods.first?.level,let b=periods.last?.level,periods.count>1 else{return nil}
        return a.free-b.free
    }
    var remaining:Int64?{net.map{$0-rows.reduce(0){$0+$1.delta}}}
    var swapChange:Int64?{
        guard !interrupted,periods.count>1,let a=periods.first?.level.swap,let b=periods.last?.level.swap else{return nil}
        return b-a
    }
    var changes:[(used:Int64,swap:Int64?)]{
        guard let first=periods.first?.level else{return []}
        return periods.map{p in (first.free-p.level.free,first.swap.flatMap{base in p.level.swap.map{$0-base}})}
    }
    // Buckets end at the sample timestamp. A tap in a hole must select that
    // hole, never the nearest attributed bucket on the other side.
    func interval(at fraction:Double)->GrowthPeriod?{
        guard fraction.isFinite,let first=periods.first,let last=periods.last else{return nil}
        let time=first.level.at+(last.level.at-first.level.at)*min(1,max(0,fraction))
        return periods.dropFirst().first{$0.level.at>=time}
    }
    func focused(on id:UUID?)->Self?{
        guard let id,let i=periods.firstIndex(where:{$0.id==id}),i>0 else{return nil}
        return Self(periods:[periods[i-1],periods[i]],focused:true)
    }
    init(_ history:GrowthHistory,seconds:Double){
        self.init(periods:history.selected(seconds:seconds))
    }
    private init(periods list:[GrowthPeriod],focused:Bool=false){
        periods=list
        // The overview can compare endpoints across a break. A selected
        // interruption has no interval measurement or attributable traffic.
        interrupted=focused && list.last?.gap==true
        let heldSample=list.dropFirst(focused ? 1:0).last{$0.unlinked != nil}
        held=heldSample?.unlinked
        heldAt=heldSample?.level.at
        let usable=list.dropFirst().filter{!$0.gap && $0.used != nil}
        // An empty ranking does not mean that all processes were idle.
        let ranked=usable.compactMap(\.writes).filter{!$0.isEmpty}
        writerIntervals=ranked.count
        writers=GrowthWrite.top(Array(ranked.joined()))
        worst=usable.filter{($0.used ?? 0)>0}.max{($0.used ?? 0)<($1.used ?? 0)}
        best=usable.filter{($0.used ?? 0)<0}.min{($0.used ?? 0)<($1.used ?? 0)}
        rows=GrowthHistory.compact(usable.flatMap(\.rows))
        breaks=max(0,list.count-1-usable.count)
        discrepancies=usable.filter{$0.incomplete || $0.firstSeen>0}.count
        var high:Int64=0,rise:Int64=0,when:Double?,recovered:Int64=0,low:Int64=0
        var up:Int64=0,down:Int64=0,ownsPeak=false
        for (i,p) in list.enumerated(){
            if i==0 || p.gap || p.used==nil{high=p.level.free;low=high;ownsPeak=false;continue}
            let free=p.level.free
            high=max(high,free)
            if high-free>rise{rise=high-free;when=p.level.at;low=free;recovered=0;ownsPeak=true}
            else if ownsPeak{recovered=max(recovered,min(rise,free-low))}
            if let n=p.used{up+=max(0,n);down+=max(0,-n)}
        }
        peak=rise;peakAt=when;rebound=recovered;ascent=up;fall=down
    }
    func evidence(_ zone:GrowthZone)->GrowthLine?{
        periods.dropFirst().filter{!$0.gap}.flatMap(\.rows).filter{$0.zone==zone && $0.strength>0 && $0.added>0}
            .max{a,b in a.strength==b.strength ? a.added<b.added:a.strength<b.strength}
    }
}

