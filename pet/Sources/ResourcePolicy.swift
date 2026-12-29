import Foundation

/// Anonymous counters only. Never subtract swap usage from the free-space delta.
struct MemoryReading {
    let date:Date
    let memory,compressed:Int64
    let swapUsed,swapCapacity:Int64?
    let pressure:Int32?
    let pageSize:UInt64
    let swapIns,swapOuts:UInt64?
    let uptime:TimeInterval
    var wired:Int64?=nil
    var anonymous:Int64?=nil
    var purgeable:Int64?=nil

    var pressureText:String {
        switch pressure {
        case 1:return "平稳"
        case 2:return "偏高"
        case 4:return "高"
        default:return "未读到"
        }
    }
    var elevated:Bool {pressure==2 || pressure==4}
    func paging(since older:MemoryReading)->(read:Int64,written:Int64,seconds:Int)? {
        let dt=date.timeIntervalSince(older.date)
        guard (1...90).contains(dt),abs(uptime-older.uptime-dt)<3,pageSize>0,pageSize==older.pageSize,
              let i=swapIns,let o=swapOuts,let a=older.swapIns,let b=older.swapOuts,
              i>=a,o>=b,max(i-a,o-b)<=UInt64(Int64.max)/pageSize else{return nil}
        return (Int64((i-a)*pageSize),Int64((o-b)*pageSize),Int(dt.rounded()))
    }
}

/// Identities live in RAM for one observation. Only verified services get an
/// audit token. No launch arguments, network addresses or log messages persist.
struct ServiceIdentity:Hashable {
    let pid:Int32,uid:UInt32,start:UInt64,parent:Int32,parentStart:UInt64
    let executable,cwd:String
    let generation:UInt32
    var name:String {(executable as NSString).lastPathComponent}
    var restartKey:String {"\(uid)\t\(executable)\t\(cwd)"}
}
enum ServiceRole:String {
    case gradle="Gradle 编译服务",kotlin="Kotlin 编译服务",model="本地模型",app="应用",editor="创作与开发",system="系统与后台",worker="正在运行的任务"
    var service:Bool {self == .gradle || self == .kotlin || self == .model}
    var quietFor:TimeInterval {self == .model ? 600:480}
    var cost:String {
        switch self {
        case .model:return "下次推理要重新加载模型。保留主服务和模型文件。"
        case .gradle,.kotlin:return "下次构建会重新启动编译服务，首次编译可能变慢。"
        default:return "请在应用中保存工作、结束任务或正常退出。"
        }
    }
}

struct ServiceEvidence:Identifiable {
    let id:ServiceIdentity
    let title:String
    let role:ServiceRole
    let date:Date,uptime:TimeInterval
    let footprint,rss:Int64
    let cpu:Double
    var parentName:String=""
    var footprintKnown=true
    var observed=true
    var exited=false
    var consumers:Int?=nil
    var listeners=0
    var childCount=0
    var busy=false
    var managed=false
    var completion:UInt64=0
    var proof:String=""
    var rank:Int64 {footprintKnown ? footprint:rss}

    func isFresh(at now:Date,uptime tick:TimeInterval)->Bool {
        let age=now.timeIntervalSince(date),elapsed=tick-uptime
        return (0...18).contains(age) && (0...18).contains(elapsed) && abs(age-elapsed)<2
    }

    func visibleFootprint(at now:Date,uptime tick:TimeInterval)->Int64? {
        guard isFresh(at:now,uptime:tick),observed,footprintKnown,footprint>0,
              !exited,rss>0,id.generation != 0,id.start>0,id.pid>1 else{return nil}
        return footprint
    }
    var scope:String {
        if !role.service{return role.rawValue}
        let path=(id.cwd as NSString).lastPathComponent
        return [role.rawValue,path=="/" ? "":path, "PID \(id.pid)"].filter{!$0.isEmpty}.joined(separator:" · ")
    }
    var restriction:String? {
        if exited || rss<=0{return "已退出或驻留为零，保留进程记录，不重复操作。"}
        if !role.service{return role == .system ? "系统或后台组件，始终保留。" : role.cost}
        if !observed || !footprintKnown || id.generation==0 || id.start==0 || id.executable.isEmpty || id.cwd.isEmpty || id.pid<=1 {
            return "身份或占用无法完整复核，已保留。"
        }
        if busy || childCount>0{return "仍有构建、子任务或调试活动，已保留。"}
        guard let consumers else{return "连接状态不完整，已保留。"}
        if consumers>0{return "仍有 \(consumers) 个连接，已撤销空闲判断。"}
        if listeners<=0{return "未能确认服务在等待新任务，已保留。"}
        if role == .model{return "暂未看到连接，无法确认任务已结束。先保留，等任务结束后复测。"}
        if role == .kotlin{return "缺少可靠的编译完成记录，交给开发工具管理。"}
        if !managed{return "未核实管理它的应用和重启方式，只展示占用。"}
        if completion==0{return "未确认上次任务已完成，只展示占用。"}
        return nil
    }
}

struct ServiceDecision:Identifiable {
    var id:ServiceIdentity {sample.id}
    let sample:ServiceEvidence
    let since:TimeInterval
    let count:Int
    let hold:String?
    var seconds:Int {max(0,Int(sample.uptime-since))}
    var eligible:Bool {hold==nil && count>=3 && sample.uptime-since>=sample.role.quietFor && sample.restriction==nil}
    var explanation:String {
        if let hold{return hold}
        if let restriction=sample.restriction{return restriction}
        return eligible ? "已连续观察 \(seconds/60) 分钟。可选择复核退出。" : "暂未看到连接。已观察 \(seconds/60) 分 \(seconds%60) 秒。需连续 \(Int(sample.role.quietFor)/60) 分钟。"
    }
    func continues(_ old:ServiceDecision)->Bool {
        let dt=sample.uptime-old.sample.uptime,wall=sample.date.timeIntervalSince(old.sample.date)
        let delta=sample.cpu-old.sample.cpu
        return id==old.id && sample.role==old.sample.role && sample.completion==old.sample.completion &&
            (0.1...25).contains(dt) && abs(wall-dt)<2 && delta>=0 && delta<=0.012*dt+0.008 &&
            sample.restriction==nil && old.sample.restriction==nil && sample.listeners==old.sample.listeners &&
            sample.rank-old.sample.rank<=32*1024*1024
    }
}

/// A confirmation is tied to the exact observation run, not a name or PID.
/// Losing one observation restarts the entire quiet interval.
struct ServiceLedger {
    private(set) var previous=[ServiceIdentity:ServiceDecision]()
    private var protected=Set<ServiceIdentity>()
    private var released=Set<String>()
    mutating func keep(_ id:ServiceIdentity){protected.insert(id);previous[id]=nil}
    mutating func sent(_ id:ServiceIdentity){released.insert(id.restartKey);previous[id]=nil}
    mutating func interrupt(){previous.removeAll()}
    mutating func update(_ samples:[ServiceEvidence])->[ServiceDecision] {
        var fresh=[ServiceIdentity:ServiceDecision]()
        var rows=[ServiceDecision]()
        for sample in samples {
            let id=sample.id
            let current=ServiceDecision(sample:sample,since:sample.uptime,count:1,hold:nil)
            var start=sample.uptime,count=1,hold=sample.restriction
            if protected.contains(id){hold="这次启动已设为保留。"}
            else if released.contains(id.restartKey){hold="同一服务再次出现，已停止建议退出，避免反复加载。"}
            else if hold==nil,let old=previous[id] {
                if current.continues(old) && old.hold==nil{
                    start=old.since;count=old.count+1
                }else if old.hold==nil{
                    hold="活动、内存或采样间隔有变化，已重新计时。"
                }
            }
            let decision=ServiceDecision(sample:sample,since:start,count:count,hold:hold)
            if sample.role.service{fresh[id]=decision}
            rows.append(decision)
        }
        previous=fresh
        return rows
    }
}

/// Transient state for a single explicit click. Target selection alone is
/// insufficient. Require a second quiet sample after the confirmation.
struct ExitReview {
    let selected:ServiceDecision
    let confirmed:TimeInterval
    let nonce=UUID()
    init?(_ row:ServiceDecision,now:TimeInterval){
        guard row.eligible,(0...18).contains(now-row.sample.uptime) else{return nil}
        selected=row
        confirmed=now
    }
    func valid(_ current:ServiceDecision,at now:TimeInterval)->Bool {
        current.eligible && current.id==selected.id && current.since==selected.since &&
        current.sample.role==selected.sample.role && current.sample.completion==selected.sample.completion &&
        current.count>selected.count && (10...22).contains(current.sample.uptime-confirmed) &&
        (0...2).contains(now-current.sample.uptime)
    }
    static func outcome(original:ServiceIdentity,live:ServiceEvidence?,known:Bool)->String{
        if !known{return "暂时读不到进程状态，未再次请求退出。"}
        guard let live else{return "原实例已退出。"}
        if live.id.pid==original.pid && live.id.uid==original.uid && live.id.start==original.start && (live.exited || live.rss<=0){
            return live.rss<=0 ? "原实例驻留已归零，仍有进程记录，不重复处理。" : "原实例正在退出，不重复处理。"
        }
        if live.id != original{return "原实例已结束或身份已变化，新实例保留。"}
        return "原实例仍在运行，不强制退出。"
    }
}

