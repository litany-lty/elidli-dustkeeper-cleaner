import Foundation

/// Observations have no execution capability. Stable keys can only match a watch
/// record. A new generation can raise a warning, never inherit an authorization.
struct LegacyItem:Identifiable {
    enum Kind:String,Codable {case process, file, container}
    let id,family:String
    let kind:Kind
    let name,detail:String
    let bytes:Int64
    var identity:ServiceIdentity?
    var role:ServiceRole?
    var pid:Int32?
    var ai="",folder=""
    var pastSource=false
    var cpu:Double?
    var rate:Double?
    var connected=0,children=0
    var busy=false,complete=false
    var ports=[Int]()
    var samples=1,seconds=0
    var peers=0
    var issue:ResourceAdvice.Issue {
        if kind == .file {return .disk}
        if connected>0 || children>0 || busy || (rate ?? 0)>=2 {return .busy}
        if !complete {return .unverified}
        if peers>0 {return .shared}
        if kind == .container {return .noOwner}
        if samples>=3 && seconds>=30 {return .repeated}
        return .uncertain
    }
    var candidate:Bool {
        guard kind == .process,issue == .repeated,samples>=3,seconds>=120,bytes>=256*1024*1024 else{return false}
        return !ai.isEmpty || role?.service==true || !ports.isEmpty
    }
    var status:String {
        if kind == .file{return "句柄未释放"}
        if kind == .container{return detail}
        switch issue {
        case .busy:return "有活动"
        case .unverified:return "证据不足"
        case .shared:return "可能共用"
        case .repeated:return "持续低活动"
        default:return "观察中"
        }
    }
    var icon:String {
        switch kind {
        case .file:return "doc.badge.clock"
        case .container:return "shippingbox"
        case .process:
            if role == .model {return "brain"}
            if !ports.isEmpty {return "network"}
            return role == .gradle || role == .kotlin ? "hammer":"cpu"
        }
    }
    var summary:String {
        if kind == .file {return "文件已删除，仍有打开的句柄。请在原应用完成工作并正常关闭文件，再复测磁盘。"}
        if kind == .container {return "已读取本机引擎清单。容器可能挂载数据或服务于其他任务，请在原项目核对。"}
        if busy || connected>0 || children>0 || (rate ?? 0)>=2 {return "检测到运行、连接或子任务迹象。继续保留，等活动结束后再核对。"}
        if !complete {return "无法完整核实身份、连接或活动。保留当前实例，不作空闲判断。"}
        if peers>0 {return "同一组还有其他实例，先分别核对使用者。"}
        if issue == .repeated {return "这段时间活动较少。还可能有排队、调试或外部使用者，需由原任务核实。"}
        return "需要多轮连续读数。接手后会继续观察，不会代为退出。"
    }
    static func key(_ pid:Int32,_ start:UInt64)->String {LeaseEntry.digest("pid/\(pid)/\(start)")}
    static func family(_ id:ServiceIdentity)->String {
        guard !id.executable.isEmpty else{return ""}
        return LeaseEntry.digest("group/\(id.restartKey)")
    }
}

struct LegacyInventory {
    struct Sample {var wall,tick,cpu,since:Double;var count:Int}
    private var samples=[String:Sample]()
    private var origins=[String:String]()
    mutating func merge(_ scan:ServiceScan,_ survey:LegacySurvey.Report,now:LeaseClock)->[LegacyItem]{
        var list=[String:LegacyItem]()
        for p in scan.tasks where !p.exited && p.id.pid>1 && p.id.start>0 && p.role != .system {
            let k=LegacyItem.key(p.id.pid,p.id.start)
            let title=LegacySurvey.safeLabel(p.title)
            var r=LegacyItem(id:k,family:LegacyItem.family(p.id),kind:.process,
                name:title.isEmpty ? "本机进程":title,detail:p.role.rawValue,bytes:max(0,p.rank))
            r.identity=p.id;r.pid=p.id.pid;r.role=p.role;r.cpu=p.cpu
            r.children=p.childCount;r.connected=p.consumers ?? 0;r.busy=p.busy
            r.complete=p.role.service && p.observed && p.footprintKnown && p.consumers != nil && !scan.partial
            r.folder=LegacySurvey.safeLabel((p.id.cwd as NSString).lastPathComponent)
            list[k]=r
        }
        for p in survey.processes {
            let k=LegacyItem.key(p.pid,p.startMicros)
            var r=list[k] ?? LegacyItem(id:k,family:p.cwdKey.isEmpty ? "":LeaseEntry.digest("dir/\(p.cwdKey)/\(p.name)"),
                kind:.process,name:p.name,detail:"本机进程",bytes:Int64(clamping:p.footprintBytes))
            r.pid=p.pid;r.ai=p.aiAncestor;r.folder=p.cwdLabel
            r.cpu=p.cpuSeconds;r.connected=max(p.connections,r.connected);r.children=max(p.children,r.children)
            r.ports=p.ports
            r.complete=p.complete && (r.role?.service != true || r.complete) && !scan.partial
            list[k]=r
        }
        for f in survey.files {
            let k=LeaseEntry.digest("inode/\(f.device)/\(f.inode)")
            let owners=f.pids.prefix(6).map{String($0)}.joined(separator:"、")
            list[k]=LegacyItem(id:k,family:"",kind:.file,name:"已删除但仍打开",detail:"\(f.pids.count) 个持有进程 · PID "+owners,
                               bytes:Int64(clamping:f.bytes),complete:survey.filesComplete)
        }
        for c in survey.containers {
            let k=LeaseEntry.digest("container/\(c.fullID.isEmpty ? c.id:c.fullID)")
            list[k]=LegacyItem(id:k,family:LeaseEntry.digest("engine/\(c.scope)/\(c.name)"),kind:.container,
                name:c.name,detail:c.state,bytes:0,folder:c.scope,complete:survey.dockerComplete)
        }
        var next=[String:Sample]()
        let families=Dictionary(grouping:list.values.filter{!$0.family.isEmpty},by:{$0.family})
        var rows=[LegacyItem]()
        for var item in list.values {
            if item.ai.isEmpty,let old=origins[item.id]{item.ai=old;item.pastSource=true}
            item.peers=max(0,(families[item.family]?.count ?? 1)-1)
            if let cpu=item.cpu,cpu.isFinite,cpu>=0 {
                var s=Sample(wall:now.wall,tick:now.up,cpu:cpu,since:now.up,count:1)
                if let old=samples[item.id],let delta=now.elapsed(old.wall,old.tick),delta<=85,cpu>=old.cpu {
                    if delta<1 {s=old}
                    else {
                        item.rate=min(100000,(cpu-old.cpu)*100/delta)
                        if item.complete && item.issue != .busy && old.count>0 {
                            s.since=old.since;s.count=old.count+1
                        }
                    }
                }
                if !item.complete || item.issue == .busy {s.since=now.up;s.count=0}
                item.samples=s.count;item.seconds=Int(max(0,now.up-s.since))
                next[item.id]=s
            }
            rows.append(item)
        }
        samples=next
        origins=Dictionary(uniqueKeysWithValues:rows.filter{!$0.ai.isEmpty}.map{($0.id,$0.ai)})
        return rows.sorted{
            func priority(_ r:LegacyItem)->Int{
                if r.kind == .file{return 5}
                if r.kind == .container || r.issue == .repeated{return 4}
                if !r.ai.isEmpty || r.role?.service==true{return 3}
                if !r.ports.isEmpty || (r.rate ?? 0)>=20{return 2}
                return 1
            }
            return (priority($0),$0.bytes,$0.id) > (priority($1),$1.bytes,$1.id)
        }
    }
}

/// Local follow-up retains only opaque fingerprints, timestamps and the type.
/// A missing list item cannot prove termination. For processes use the entire
/// PID enumeration (including below-threshold processes). No signals are sent.
struct LegacyWatch:Codable,Identifiable,Equatable {
    enum State:String,Codable {
        case observing="已接手",kept="已保留",awaiting="等待退出",missing="本轮未见",ended="原实例已退出",similar="发现相似实例",unknown="需重新核实"
    }
    let id,family:String
    let kind:LegacyItem.Kind
    let began:Double
    var state:State
    var due=0.0,absent=0.0,absentUp=0.0
    var suggested=false
    var originalAI:String?
    var exitRequested=false
    var siblings:[String]=[]
    var pidKey=""
    static func pidKey(_ pid:Int32)->String {LeaseEntry.digest("visible/\(pid)")}
    var attention:Bool {state == .similar || state == .unknown}
    var title:String {suggested && state == .observing ? "待认领":state.rawValue}
    var terminal:Bool {state == .ended || state == .similar}
    static func make(_ item:LegacyItem,all:[LegacyItem],state:State,now:LeaseClock)->Self{
        var w=Self(id:item.id,family:item.family,kind:item.kind,began:now.wall,state:state)
        w.originalAI=item.ai.isEmpty ? nil:item.ai
        w.exitRequested=state == .awaiting
        if let pid=item.pid{w.pidKey=pidKey(pid)}
        w.siblings=all.filter{!item.family.isEmpty && $0.family==item.family && $0.id != item.id}.prefix(64).map(\.id)
        return w
    }
    mutating func reconcile(_ rows:[LegacyItem],seen:Set<String>,partial:Bool,survey:LegacySurvey.Report,now:LeaseClock){
        guard state != .kept,state != .similar else{return}
        let same=rows.first{$0.id==id}
        if same != nil {
            if absent>0 && (kind == .container || kind == .file){state = .similar;return}
            absent=0;absentUp=0
            if exitRequested {state=now.wall-began>90 ? .unknown:.awaiting}
            else {state = .observing}
            return
        }
        if !family.isEmpty && rows.contains(where:{$0.family==family && !siblings.contains($0.id)}) {
            state = .similar;return
        }
        if state == .ended {return}
        let known:Bool
        switch kind{
        case .process:known = !partial && !pidKey.isEmpty && !seen.contains(pidKey)
        case .file:known=survey.filesComplete
        case .container:known=survey.dockerComplete
        }
        guard known else{absent=0;absentUp=0;state = .unknown;return}
        if absent==0 || now.elapsed(absent,absentUp)==nil {absent=now.wall;absentUp=now.up}
        if kind == .process && (now.elapsed(absent,absentUp) ?? 0)>=30 {state = .ended}
        else {state = .missing}
    }
}

