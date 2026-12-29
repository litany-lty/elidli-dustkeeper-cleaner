import Foundation

/// A home-volume balance, never a measurement of a particular writer.
/// Only consecutive losses justify a predictive start above the minimum.
struct GoalWaterline:Equatable {
    static let mib:Int64=1<<20,gib:Int64=1<<30
    let volume:String
    let began,observedAt:Date
    let floor,free,capacity:Int64
    let seconds:Int
    let net:Int64
    let lossPerMinute:Int64?
    let swapShift:Int64?
    let swapMoved,burst:Bool
    let recentSeconds:Int
    let recentLoss:Int64
    let trigger,stop:Int64
    var deficit:Int64{max(0,floor-free)}
    var needsCheck:Bool{free<trigger}
    var tooFast:Bool{burst || (lossPerMinute ?? 0)>GoalKeeper.roundLimit}
    var eta:Int?{estimate(until:floor)}
    var lowETA:Int?{estimate(until:2*Self.gib)}
    private func estimate(until amount:Int64)->Int?{
        guard let rate=lossPerMinute,rate>0,free>amount else{return nil}
        let delay=Double(free-amount)*60/Double(rate)
        return delay<=1800 ? max(1,Int(delay.rounded(.up))):nil
    }
    var balance:String {
        guard seconds>=30 else{return "正在观察可用空间变化"}
        let span=seconds<60 ? "\(seconds) 秒":"\(seconds/60) 分钟"+(seconds%60==0 ? "":" \(seconds%60) 秒")
        let change=abs(net)<Self.mib ? "基本持平":(net>0 ? "净增 ":"净减 ")+GoalMath.space(abs(net))
        return "近 "+span+"，全盘可用空间"+change
    }
    var trend:String? {
        if swapMoved{
            if let shift=swapShift{
                return "同期系统交换区"+(shift>0 ? "扩大 ":"缩小 ")+GoalMath.space(abs(shift))+"，等余量变化稳定后再预测。"
            }
            return "交换区读数不完整，暂不预测。"
        }
        if tooFast{
            let change=recentLoss>0 ? "最近 \(recentSeconds) 秒可用空间少了 "+GoalMath.space(recentLoss)+"。":""
            return change+"清缓存可能跟不上，请先保存工作。"
        }
        guard let rate=lossPerMinute else{return nil}
        let pace="每分钟净少约 "+GoalMath.space(rate)
        if let t=eta ?? lowETA{
            let label=t<60 ? "不到 1 分钟":"约 \(Int(ceil(Double(t)/60))) 分钟"
            let warning=eta != nil ? "低于目标。":"只剩 2 GiB，请先保存工作。"
            return pace+"，照此速度"+label+"后可能"+warning
        }
        return pace+"。"
    }

    init?(_ history:[DiskReading],goal:SpaceGoal,now:Date,since:Date?=nil){
        guard let last=history.last,let volume=last.volume,!volume.isEmpty,
              !goal.incremental,goal.volume==volume,goal.capacity==last.total,
              last.total>0,(0...last.total).contains(last.free),last.date>=goal.began,
              (0...45).contains(now.timeIntervalSince(last.date)),goal.matches(last,at:now) else{return nil}
        self.volume=volume;began=goal.began;observedAt=last.date
        free=last.free;capacity=last.total;floor=goal.target
        let start=max(goal.began,since ?? goal.began)
        guard last.date>=start else{return nil}
        var end=last,previous=last,steps=[Double]()
        var shift:Int64?,truncated=false,missing=false
        var latestSeconds=0,latestLoss:Int64=0
        // Avoid treating five second UI updates as more evidence than the
        // thirty second background sampler. A gap/sleep ends this window.
        for d in history.dropLast().reversed(){
            guard d.date>=start,d.total==last.total,d.volume==volume,
                  (0...d.total).contains(d.free),(0...75).contains(previous.date.timeIntervalSince(d.date)),
                  last.date.timeIntervalSince(d.date)<=190 else{break}
            // A previous gain can hide a later swap expansion in the
            // window total. Inspect each interval before downsampling. Never
            // infer a writer from a paired change or bridge across one.
            let delta:Int64?
            if let a=d.swapAllocated,let b=previous.swapAllocated,a>=0,b>=0{delta=b-a}
            else{delta=nil}
            if delta.map({abs($0)>=128*Self.mib}) ?? true {
                // Include the first clean observation after the boundary,
                // even when the final partial bucket is under 20 seconds.
                if !truncated,steps.count>=2,last.date.timeIntervalSince(previous.date)>=55{
                    end=previous
                    break
                }
                if !truncated{shift=delta}
                missing = missing || delta==nil
                truncated=true
            }
            previous=d
            let dt=end.date.timeIntervalSince(d.date)
            guard dt>=20 else{continue}
            if steps.isEmpty{latestSeconds=Int(dt);latestLoss=d.free-end.free}
            steps.append(Double(d.free-end.free)*60/dt)
            end=d
        }
        seconds=Int(last.date.timeIntervalSince(end.date))
        net=free-end.free
        if !truncated,let a=end.swapAllocated,let b=last.swapAllocated,a>=0,b>=0,abs(b-a)>=128*Self.mib{
            shift=b-a
        }
        swapMoved=missing || shift != nil
        swapShift=shift
        recentSeconds=latestSeconds;recentLoss=latestLoss
        let fast=steps.filter{$0>=Double(4*Self.mib)}.sorted()
        let recent=steps.first ?? 0
        burst = !swapMoved && (recent>Double(2*Self.gib) || net < -2*Self.gib && seconds<=60)
        if !swapMoved,seconds>=55,net <= -32*Self.mib,steps.count>=2,
           fast.count*4>=steps.count*3,recent>0,
           !steps.contains(where:{$0 < -Double(16*Self.mib)}) {
            let conservative=min(fast[(fast.count-1)/2],Double(-net)*60/Double(seconds))
            lossPerMinute=Int64(min(Double(100*Self.gib),conservative))
        }else{lossPerMinute=nil}
        // The two thresholds prevent repeated re-entry around the exact
        // percentage. In a stable period, do not pre-emptively clear.
        let pace=min(Self.gib,lossPerMinute ?? 0)
        let lead=pace==0 ? 0:min(Self.gib,max(64*Self.mib,2*pace))
        let pad=min(2*Self.gib,max(256*Self.mib,5*pace))
        trigger=min(capacity,GoalMath.add(floor,lead))
        stop=min(capacity,GoalMath.add(floor,pad))
    }
}

struct GuardOrder:Encodable,Equatable {
    let volume:String
    let capacity,floor,trigger,stop,limit,began_ms,issued_ms:Int64
    let epoch:String
}
struct GuardResult:Decodable,Equatable {
    let before:Int64
    let after:Int64?
    let bytes:Int64
    let count,skipped,watching,larger:Int
    let reason:String
    func valid(_ q:GuardOrder)->Bool{
        guard (0...q.limit).contains(bytes),(0...q.capacity).contains(before),
              after.map({(0...q.capacity).contains($0)}) ?? (reason=="volume" || reason=="stopped"),
              min(count,skipped,watching,larger)>=0,watching<=1024,
              (count==0 || bytes>0),reason != "recovered" || (count==0 && bytes==0),
              (skipped==0 || ["stopped","revoked","volume","changed"].contains(reason)) else{return false}
        return ["stopped","volume","enough","limit","recovered","revoked","limited","empty","changed","checked"].contains(reason)
    }
    var summary:String {
        let main=bytes>0 ? "本次处理 "+GoalMath.space(bytes)+" 缓存":"本次未清理"
        guard let after else{return main+"，全盘变化待核实。"}
        let net=after-before
        if net==0{return main+"，全盘余量持平。"}
        return main+"，同期全盘可用空间"+(net>0 ? "净增 ":"净减 ")+GoalMath.space(abs(net))+"。"
    }
}

/// A non-persistent, explicitly confirmed session. No file names, selectable
/// tickets, assistant access or service termination paths live here.
struct GoalKeeper {
    static let sessionLimit:Int64=8<<30
    static let roundLimit:Int64=2<<30
    private(set) var goal:SpaceGoal?
    private(set) var epoch:String?
    private(set) var order:GuardOrder?
    private(set) var spent:Int64=0
    private(set) var nextCheck:Date?
    private(set) var last:GuardResult?
    private(set) var message:String?
    private var emptyCount=0
    private var earlier:Date?
    private var earlierTick:TimeInterval?
    private var belowSince:Date?
    private var lastNotice:Date?
    private var lastGrade=0
    private(set) var observationStart:Date?
    var enabled:Bool{goal != nil}
    var running:Bool{order != nil}
    var available:Int64{max(0,Self.sessionLimit-spent)}

    static func validEpoch(_ id:String?)->Bool{
        guard let id,id.utf8.count==64 else{return false}
        return id.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)}
    }
    mutating func start(_ goal:SpaceGoal,epoch:String,reading:DiskReading,now:Date)->Bool{
        guard !running,!enabled,Self.validEpoch(epoch),
              GoalWaterline([reading],goal:goal,now:now) != nil else{return false}
        self=GoalKeeper()
        self.goal=goal;self.epoch=epoch
        return true
    }
    mutating func revoke(_ why:String) {
        guard enabled || running else{return}
        goal=nil;epoch=nil;nextCheck=nil;belowSince=nil
        message=why
        // Leave order until the actual child acknowledges the stop.
    }
    mutating func discontinuity(_ date:Date){
        observationStart=date
        belowSince=nil;earlier=nil;earlierTick=nil
    }
    mutating func alert(_ b:GoalWaterline,at now:Date)->String?{
        let imminent=b.lowETA.map{$0<=300}==true
        let grade=imminent ? 4:b.tooFast ? 3:(b.eta.map{$0<=300}==true ? 2:0)
        guard grade>0 else{lastGrade=0;return nil}
        if let lastNotice,now.timeIntervalSince(lastNotice)<(grade>lastGrade ? 600:1800){return nil}
        lastGrade=grade;lastNotice=now
        if imminent{return "磁盘可能在 5 分钟内只剩 2 GiB。请先保存工作，暂缓新的生成任务。"}
        if b.tooFast{return "可用空间短时下降很快，清缓存可能追不上。请先保存工作。"}
        return "按最近的速度，磁盘可能在 5 分钟内低于目标。请先保存工作。"
    }
    mutating func request(_ b:GoalWaterline,goal current:SpaceGoal,epoch active:String?,
                          at now:Date,uptime:TimeInterval,allowed:Bool)->GuardOrder? {
        guard enabled,!running,let goal,let epoch else{return nil}
        guard goal==current,let volume=goal.volume,active==epoch,b.capacity==goal.capacity,
              b.floor==goal.target,b.volume==volume,b.began==goal.began,
              (0...45).contains(now.timeIntervalSince(b.observedAt)),uptime.isFinite,uptime>=0,
              goal.valid(at:now,total:b.capacity) else{
            revoke("目标、数据卷或授权已变化，自动守护已停止。");return nil
        }
        if let earlier,let earlierTick{
            let delta=now.timeIntervalSince(earlier),ticks=uptime-earlierTick
            if delta<0 || ticks<0 || abs(delta-ticks)>3 || delta>90{
                discontinuity(now)
                return nil
            }
        }
        earlier=now;earlierTick=uptime
        guard allowed,b.needsCheck,b.observedAt>=(observationStart ?? goal.began) else{belowSince=nil;return nil}
        let first=belowSince ?? b.observedAt
        belowSince=first
        guard nextCheck.map({now >= $0}) ?? true else{return nil}
        // A large real deficit is urgent. Confirm minor oscillations with
        // another sample. Reaching the line never causes a last sweep.
        guard b.deficit>=256<<20 || b.observedAt.timeIntervalSince(first)>=20 || b.lossPerMinute != nil else{return nil}
        guard available>0 else{revoke("已用完本轮守护额度，自动守护已停止。");return nil}
        let q=GuardOrder(volume:volume,capacity:b.capacity,floor:b.floor,trigger:b.trigger,stop:b.stop,
                        limit:min(available,Self.roundLimit),began_ms:Int64(goal.began.timeIntervalSince1970*1000),
                        issued_ms:Int64(now.timeIntervalSince1970*1000),epoch:epoch)
        order=q;belowSince=nil;nextCheck=now.addingTimeInterval(60);message=nil
        return q
    }
    mutating func finish(_ q:GuardOrder,result:GuardResult?,at now:Date){
        guard order==q else{return}
        order=nil
        guard let result,result.valid(q) else{
            if enabled{revoke("未能核实处理结果，自动守护已停。请检查暂存和回执。")}
            return
        }
        spent=GoalMath.add(spent,result.bytes)
        last=result
        if result.bytes>0{observationStart=now}
        guard enabled else{return}
        guard !["stopped","revoked","changed","volume"].contains(result.reason) else {
            revoke("数据卷、授权或文件状态变化，已停手。请先核对暂存和余量。");return
        }
        guard available>0 else{revoke("已用完本轮 8 GiB 额度，自动守护已停止。");return}
        if result.bytes==0 && result.reason != "recovered" && result.reason != "enough" {
            emptyCount=min(3,emptyCount+1)
            let minutes=[0,15,30,60][emptyCount]
            nextCheck=now.addingTimeInterval(TimeInterval(minutes*60))
            let why=result.larger>0 ? "有整组缓存超出本次范围，已跳过。":result.reason=="limited" ? "本次未能查完。":"暂无满足条件的缓存。"
            message=why+"\(minutes) 分钟后按需再查。"
        }else{
            emptyCount=0
            nextCheck=now.addingTimeInterval(60)
            if let after=result.after,after<q.floor,after<=result.before,result.bytes>0{
                message="回收没抵过同期消耗。先检查正在生成的文件。"
            }else{message=nil}
        }
    }
}
