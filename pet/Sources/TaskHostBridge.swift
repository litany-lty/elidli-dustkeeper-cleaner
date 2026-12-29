import Foundation
import Darwin

struct HostedTask:Codable,Equatable,Identifiable {
    let id,alias,source:String
    var display:String{alias+" · "+String(id.prefix(6))}
}

struct HostedResource:Codable,Equatable,Identifiable {
    let id,name,kind:String
    let size,port:Int
    let pid:Int32
    let started,created,changed:Int64
    let state:String
    let version:UInt64
    let auto,held:Bool
    let origin:HostedTask
    let owners:[HostedTask]
    let last:HostedTask
    let transfers,pending,active,quiet:Int
    let due:Int64
    let reason:String

    var isKnown:Bool {
        started>0 && pid>1 && version>0 && (0...8).contains(pending) && active>=0 && transfers>=0 &&
        !id.isEmpty && ["slot","memory","scratch","preview","tool"].contains(kind) &&
        (kind=="preview" ? (1...65535).contains(port):port==0)
    }
    var checked:Bool {isKnown && state=="closed" && pending==0 && active==0 && owners.isEmpty && !auto && !held && reason.isEmpty}
    var evidencedState:String {
        if state=="starting" || state=="conflict" {return state}
        guard isKnown else{return "unknown"}
        switch state {
        case "using" where owners.isEmpty && active==0,
             "waiting" where !owners.isEmpty || pending==0 || active>0,
             "idle" where !owners.isEmpty || pending>0 || active>0,
             "closed" where !checked:return "unknown"
        default:return state
        }
    }
    var isLive:Bool {["using","waiting","idle"].contains(evidencedState)}
    var symbol:String{
        switch kind{
        case "preview":return "network"
        case "memory":return "memorychip"
        case "scratch":return "doc"
        case "slot":return "person.2"
        default:return "terminal"
        }
    }
    var category:String{
        switch kind{
        case "preview":return "本机预览"
        case "memory":return "临时内存"
        case "scratch":return "匿名暂存"
        case "slot":return "独占名额"
        default:return "协作工具"
        }
    }
    var status:String{
        switch evidencedState{
        case "using":
            if held{return "用户保留"}
            if owners.count>1{return "\(owners.count) 个任务共用"}
            if pending>0{return "等待交接"}
            if transfers>0 && !owners.isEmpty{return "已接手 · 使用中"}
            return "使用中"
        case "waiting":return "等待接手"
        case "idle":return held ? "用户保留":auto ? "连续复核中":"待确认归还"
        case "draining":return "已请求归还"
        case "verifying":return "已退出 · 复查中"
        case "closed":return "已独立核实"
        case "conflict":return "占用重新出现"
        case "starting":return "正在创建"
        default:return "无法核实"
        }
    }
    var evidence:String{
        if isLive && held {return "自动归还已撤回，仍可继续使用。"}
        switch evidencedState {
        case "starting":return "正在记录这次分配和启动身份。"
        case "using":
            if !owners.isEmpty{return "借用中的任务仍可继续工作。最后一个借用者离开后才开始复查。"}
            return "仍有连接或子进程，继续保留。"
        case "waiting":return "发起任务已离开，交接邀请尚有效。接手或邀请过期前不会归还。"
        case "idle":
            if !auto{return "已无登记借用。授权后还要检查交接、新活动和实例身份。"}
            return "已连续观察 \(min(quiet,30)) 秒。满 30 秒后再次检查，出现新活动就重新计时。"
        case "draining":return "只通知原实例一次。等待系统确认退出，不强制终止。"
        case "verifying":return "系统确认原进程已退出，正在等待第二次复核。"
        case "closed":
            if kind=="preview"{return "系统确认原进程已退出，间隔至少 30 秒复测原监听端口均可用。"}
            if kind=="tool"{return "系统复查原进程及同组任务均已离开。外部挂载、费用和独立后台服务需另行核对。"}
            return "系统确认独立持有进程已退出，间隔至少 30 秒再次核对。分配容量不代表整机可用空间的变化。"
        case "conflict":return "原端口被再次占用或同组任务重新出现。可能是新任务，不会继续关闭。"
        default:return "身份、托管连接或退出结果不完整。保留记录，不重复发出请求。"
        }
    }
    func attention(_ time:LeaseClock)->Bool{
        guard Double(due)<=time.wall else{return false}
        return ["unknown","conflict"].contains(evidencedState) || (evidencedState=="idle" && !auto && !held) ||
            (held && !reason.isEmpty) || (evidencedState=="waiting" && time.wall-Double(changed)>90)
    }
    func advice(_ pressure:Bool)->ResourceAdvice.Facts {
        let busy = !owners.isEmpty || active>0 || pending>0
        let issue:ResourceAdvice.Issue
        switch evidencedState{
        case "unknown":issue = .unverified
        case "conflict":issue = .rebound
        case "verifying","draining":issue = .pending
        default:issue = owners.count>1 ? .shared:busy ? .busy:.idle
        }
        var d=ResourceAdvice.Detail()
        d.shared=owners.count>1
        d.adopted=transfers>0
        d.stale=evidencedState=="unknown"
        d.conflict=evidencedState=="conflict"
        d.independent=checked || evidencedState=="verifying"
        d.restarting=evidencedState=="conflict"
        d.queued=pending>0
        d.protected=held
        d.reuseLikely=transfers>0 || pending>0
        d.recovery=kind=="slot" ? .easy:kind=="tool" ? .unknown:.costly
        return .init(issue:issue,multiple:owners.count>1,costly:size>=16*1024*1024,pressure:pressure,hasActivity:busy,detail:d)
    }
}

// Single serialized, bounded, local control channel. Untrusted client
// commands are not forwarded through this channel.
final class TaskHostBridge {
    struct Command:Encodable {
        let op:String
        var ready=false,auto=false
        var id:String?
        var version:UInt64?
    }
    private struct Response:Decodable {
        let ok:Bool
        let rows:[HostedResource]?
    }
    private let queue=DispatchQueue(label:"dustkeeper.taskHost",qos:.utility)
    private let grants=NSLock()
    private var revision=UUID()
    func withdrawPending(){grants.withLock{revision=UUID()}}
    private var process:Process?
    private var input:FileHandle?
    private var output:FileHandle?
    private let executable:URL?
    private let home:String
    init(executable:URL?=Bundle.main.url(forResource:"whale-task",withExtension:nil),home:String=NSHomeDirectory()){
        self.executable=executable;self.home=home
    }
    private func launch()throws{
        if process?.isRunning==true{return}
        guard let url=executable else{throw LeaseFailure.inaccessible}
        let cmd=Process(),source=Pipe(),sink=Pipe()
        cmd.executableURL=url
        cmd.arguments=["host"]
        cmd.environment=["HOME":home,"PATH":"/usr/bin:/bin","TMPDIR":NSTemporaryDirectory()]
        cmd.standardInput=source;cmd.standardOutput=sink;cmd.standardError=FileHandle.nullDevice
        _=fcntl(source.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1)
        try cmd.run()
        input=source.fileHandleForWriting;output=sink.fileHandleForReading;process=cmd
    }
    private func read()throws->[HostedResource]{
        guard let fd=output?.fileDescriptor else{throw LeaseFailure.inaccessible}
        var bytes=Data(),buffer=[UInt8](repeating:0,count:16384)
        let until=ProcessInfo.processInfo.systemUptime+6
        while bytes.count<2*1024*1024,ProcessInfo.processInfo.systemUptime<until {
            var p=pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let ready=poll(&p,1,250)
            if ready==0{continue}
            guard ready>0 else{break}
            let count=Darwin.read(fd,&buffer,buffer.count)
            guard count>0 else{break}
            bytes.append(contentsOf:buffer.prefix(count))
            if bytes.last==10{
                let reply=try JSONDecoder().decode(Response.self,from:bytes)
                guard reply.ok else{throw LeaseFailure.stale}
                let rows=reply.rows ?? []
                guard rows.count<=256,Set(rows.map(\.id)).count==rows.count,
                      rows.allSatisfy({$0.id.count==48 && $0.owners.count<=16 && $0.name.utf8.count<=90}) else{throw LeaseFailure.invalid}
                return rows
            }
        }
        throw LeaseFailure.inaccessible
    }
    func send(_ command:Command,reply:@escaping(Result<[HostedResource],LeaseFailure>)->Void){
        let start=LeaseClock.now
        if (command.op=="policy" && !command.ready) || ["keep","later","forget"].contains(command.op) {withdrawPending()}
        let ticket=grants.withLock{revision}
        queue.async{[self] in
            do{
                try launch()
                guard let input else{throw LeaseFailure.inaccessible}
                let data=try JSONEncoder().encode(command)+Data([10])
                // Only the small control write is serialized with withdrawal.
                // Never wait on the peer while holding the grant lock.
                try grants.withLock {
                    if command.ready || command.op=="arm" {
                        guard ticket==revision,(LeaseClock.now.elapsed(start.wall,start.up) ?? .infinity)<=5 else{throw LeaseFailure.stale}
                    }
                    try input.write(contentsOf:data)
                }
                let rows=try read()
                DispatchQueue.main.async{reply(.success(rows))}
            }catch{
                let problem=(error as? LeaseFailure) ?? .inaccessible
                if case .inaccessible=problem {withdrawPending();disconnect()}
                DispatchQueue.main.async{reply(.failure(problem))}
            }
        }
    }
    private func disconnect(){
        try? input?.close();try? output?.close()
        input=nil;output=nil;process=nil
    }
    func detach(){withdrawPending();queue.async{[self] in disconnect()}}
}

