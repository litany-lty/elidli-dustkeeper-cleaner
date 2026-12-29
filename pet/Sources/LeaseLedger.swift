import Foundation
import Darwin
import CryptoKit

// Each provider owns its own instance. No field can designate a process, a URL,
// a file to remove, an executable, or a cleanup command.
enum LeaseKind:String, Codable, CaseIterable {
    case compute, memory, model, service, environment, storage, network, device, cloud, quota, other
    var title:String {
        switch self {
        case .compute:return "计算任务"
        case .memory:return "内存与缓存"
        case .model:return "本地模型"
        case .service:return "服务"
        case .environment:return "容器与虚拟环境"
        case .storage:return "存储"
        case .network:return "网络连接"
        case .device:return "设备"
        case .cloud:return "云资源"
        case .quota:return "名额与配额"
        case .other:return "其他资源"
        }
    }
}

enum LeaseFailure:Error {
    case invalid, inaccessible, stale, blocked, full
    var text:String {
        switch self {
        case .invalid:return "登记数据不完整或格式不符，未处理。"
        case .inaccessible:return "无法核实本机收尾记录，已暂停操作。"
        case .stale:return "状态已经改变，请重新核对。"
        case .blocked:return "使用中、证据不足或未授权，已保留。"
        case .full:return "收尾记录已满，请先查看已完成记录。"
        }
    }
}

// The reporter must account for all users, not just its own original process.
// A missing field is not negative evidence.
struct LeaseFacts:Codable,Equatable {
    let finished:Bool
    let users:Int
    let busy,queued,writing,restarting,protected:Bool
    let exclusive,canReturn,canVerify:Bool
    let revision:Int
    var safe:Bool {
        finished && users==0 && !busy && !queued && !writing && !restarting &&
            !protected && exclusive && canReturn && canVerify
    }
    var valid:Bool { (0...1000000).contains(users) && revision>0 && revision<1<<52 }
}
struct LeaseProof:Codable,Equatable {
    let released,peersSafe,billingClear,restarted:Bool
    var clean:Bool {released && peersSafe && billingClear && !restarted}
}

struct LeaseEntry:Identifiable,Codable,Equatable {
    enum Phase:String,Codable {case watching, requested, sent, verifying, pending, reported, closed, returned}
    enum Action {case arm, pause, once, keep, resume, later, forget}
    let id:UUID
    let keyDigest:String
    // The name and task alias are entered by the provider. They are not
    // identities or permissions. Only the digest of the generation is stored.
    let name,task,instance:String
    let kind:LeaseKind
    let adopted,temporary:Bool
    let created:Double
    var phase=Phase.watching
    var held=false
    var automatic=false
    var facts:LeaseFacts?
    var reportAt=0.0,reportTick=0.0
    var quietAt=0.0,quietTick=0.0
    var passes=0
    var laterUntil=0.0
    var requestedAt=0.0,requestedTick=0.0
    // Only a live desktop generation may issue a request. Do not consume
    // a short-lived approval after desktop exit or PID reuse.
    var desktopPID:Int32?
    var desktopStart:UInt64?
    private static func desktopBirth(_ pid:Int32)->UInt64? {
        var p=proc_bsdinfo()
        let size=Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard pid>1,proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&p,size)==size,p.pbi_uid==getuid(),
              p.pbi_pid==UInt32(pid),p.pbi_status != 5,p.pbi_flags & UInt32(PROC_FLAG_INEXIT)==0 else{return nil}
        return p.pbi_start_tvsec*1_000_000+p.pbi_start_tvusec
    }
    var receipt:UUID?
    var proofAt=0.0,proofTick=0.0
    var proof:LeaseProof?
    var witness:LeaseWitness?
    var observation:LeaseWitness.Outcome?
    var epoch=0
    var lastUpdate:Double {max(created,max(proofAt,max(reportAt,requestedAt)))}
    static func digest(_ value:String)->String {SHA256.hash(data:Data(value.utf8)).map{String(format:"%02x",$0)}.joined()}
    static func label(_ s:String)->Bool {
        // Short local aliases only. Reject paths, control chars, bidi overrides, prompts and URLs.
        guard !s.isEmpty, s.utf8.count<=100, s.count<=36, s==s.trimmingCharacters(in:.whitespacesAndNewlines) else{return false}
        let allowed=CharacterSet.alphanumerics.union(CharacterSet(charactersIn:" _-·.()（）"))
        return s.unicodeScalars.allSatisfy{allowed.contains($0)}
    }
    static func new(name:String,task:String,kind:LeaseKind,adopted:Bool,temporary:Bool,scope:String,key:String,now:LeaseClock)throws->Self {
        guard label(name),label(task),!scope.isEmpty,scope.utf8.count<=192,!key.isEmpty else{throw LeaseFailure.invalid}
        return LeaseEntry(id:UUID(),keyDigest:digest(key),name:name,task:task,instance:digest(scope),
            kind:kind,adopted:adopted,temporary:temporary,created:now.wall)
    }
    func fresh(_ now:LeaseClock)->Bool {
        guard facts != nil,let age=now.elapsed(reportAt,reportTick) else{return false}
        return age<=22
    }
    func ready(_ now:LeaseClock)->Bool {
        guard !held,temporary,phase == .watching || phase == .requested,fresh(now),facts?.safe==true,
              passes>=3,let interval=now.elapsed(quietAt,quietTick) else{return false}
        return interval>=30 && reportTick-quietTick>=30
    }
    var evidencedPhase:Phase {
        if phase == .closed && (receipt==nil || witness==nil || observation != .absent || proof?.clean != true) {return .reported}
        return phase
    }
    func needsAttention(_ now:LeaseClock)->Bool {
        if held || laterUntil>now.wall{return false}
        switch evidencedPhase {
        case .pending,.reported,.returned:return true
        case .sent,.verifying:return now.wall-lastUpdate>90
        case .requested:return now.wall-requestedAt>22
        case .watching:
            if !fresh(now){return now.wall-lastUpdate>90}
            return (ready(now) && !automatic) || (facts?.finished==true && facts?.users==0 && facts?.busy==false &&
                (facts?.protected==true || facts?.exclusive==false || facts?.canVerify==false || facts?.canReturn==false || !temporary))
        case .closed:return false
        }
    }
    mutating func clearQuiet() {
        quietAt=0;quietTick=0;passes=0
        if phase == .requested {phase = .watching;receipt=nil;requestedAt=0;requestedTick=0}
    }
    mutating func cancelGrant() {automatic=false;clearQuiet();epoch+=1}
    mutating func transition(_ action:Action,now:LeaseClock)throws {
        switch action{
        case .later:
            if phase == .watching || phase == .requested {automatic=false;clearQuiet()}
            laterUntil=now.wall+1800
        case .forget:guard phase == .closed || phase == .reported || phase == .returned || (held && phase == .watching) else{throw LeaseFailure.blocked}
        case .keep,.pause,.resume:
            guard phase == .watching || phase == .requested else{throw LeaseFailure.blocked}
            held=action == .keep || (held && action != .resume)
            automatic=false;clearQuiet();laterUntil=0
        case .arm:
            guard phase == .watching,temporary,!adopted,!held,fresh(now),
                  let f=facts,f.exclusive,f.canReturn,f.canVerify,!f.protected,!f.restarting else{throw LeaseFailure.blocked}
            automatic=true;laterUntil=0
        case .once:
            guard phase == .watching,ready(now) else{throw LeaseFailure.blocked}
            guard let start=Self.desktopBirth(getpid()) else{throw LeaseFailure.blocked}
            desktopPID=getpid();desktopStart=start
            phase = .requested;receipt=UUID();requestedAt=now.wall;requestedTick=now.up
            automatic=false;laterUntil=0
        }
        epoch+=1
    }
    // The desktop only proposes return. The owner must check again under
    // its own admission lock and refuse if the observed revision changed.
    mutating func observe(_ next:LeaseFacts,now:LeaseClock)throws->UUID? {
        guard next.valid else{throw LeaseFailure.invalid}
        guard phase == .watching || phase == .requested else{throw LeaseFailure.blocked}
        if let old=facts, next.revision<old.revision || (next != old && next.revision==old.revision) {
            cancelGrant()
            throw LeaseFailure.stale
        }
        let consistent=fresh(now) && next==facts
        if !consistent || !next.safe {
            if !consistent || passes>0 {epoch+=1}
            if facts != nil && (!fresh(now) || (facts?.finished==true && next != facts)) {automatic=false}
            clearQuiet()
        }
        if next.safe {
            if passes==0 {quietAt=now.wall;quietTick=now.up}
            if passes==0 || now.up-reportTick>=1 {passes=min(100000,passes+1)}
        }
        if next.protected || !next.exclusive || next.restarting || !next.canVerify || !next.canReturn {automatic=false}
        facts=next;reportAt=now.wall;reportTick=now.up
        if phase == .requested {
            guard let pid=desktopPID,let start=desktopStart,Self.desktopBirth(pid)==start,
                  let age=now.elapsed(requestedAt,requestedTick),age<=20,ready(now),let ticket=receipt else{cancelGrant();return nil}
            phase = .sent;epoch+=1;automatic=false
            return ticket
        }
        return nil
    }
    mutating func verify(_ value:LeaseProof,receipt expected:UUID,now:LeaseClock)throws {
        guard receipt==expected,[.sent,.verifying,.pending,.closed,.reported].contains(phase) else{throw LeaseFailure.stale}
        let evidence=witness?.inspect() ?? .unknown
        let unchanged=observation==evidence && proof==value
        observation=evidence
        if value.restarted || (phase == .closed && (!value.clean || evidence == .present)) {phase = .returned}
        else if phase == .closed {return}
        else if !value.clean || evidence == .present {
            if unchanged && phase == .pending{return}
            phase = .pending
        }
        else if evidence != .absent {
            if unchanged && phase == .reported{return}
            phase = .reported
        }
        else if phase == .verifying,let age=now.elapsed(proofAt,proofTick),age<30 {return}
        else if phase == .verifying,let age=now.elapsed(proofAt,proofTick),age<=90 {phase = .closed}
        else {phase = .verifying}
        proof=value;proofAt=now.wall;proofTick=now.up;epoch+=1
        automatic=false;laterUntil=0
    }
    mutating func housekeeping(now:LeaseClock,allow:Bool) {
        if evidencedPhase != phase {
            phase=evidencedPhase;epoch+=1
        }
        if phase == .requested && (!allow || (now.elapsed(requestedAt,requestedTick) ?? 100)>20 || !fresh(now)) {
            cancelGrant();return
        }
        if phase == .watching && facts != nil && !fresh(now) && (automatic || passes>0) {cancelGrant()}
        if (phase == .sent || phase == .verifying) && now.wall-lastUpdate>90 {
            phase = .pending;epoch+=1
        }
        if phase == .watching && automatic && allow && laterUntil<=now.wall && ready(now) {try? transition(.once,now:now)}
    }
}

