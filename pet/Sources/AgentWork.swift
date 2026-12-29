import Foundation
import Combine

enum WorkTopic:String,CaseIterable {
    case overview, growth, memory, tasks, cleanup, works, archive, restore, goal, policies, inventory
}

struct LeaseClock {
    let wall,up:Double
    static var now:Self {Self(wall:Date().timeIntervalSince1970,up:ProcessInfo.processInfo.systemUptime)}
    func elapsed(_ start:Double,_ tick:Double)->Double? {
        let interval=up-tick
        guard interval>=0,wall>=start,abs(interval-(wall-start))<2 else{return nil}
        return interval
    }
}

/// Local, typed evidence. It cannot be constructed from model arguments and
/// never goes into the chat transcript, a persisted grant or a receipt summary.
struct AgentSubject:Hashable {
    enum Effect:String {
        case observe="跟进", unprotect="解除保护", clear="清理", store="暂存", restore="恢复", share="共享", exit="退出", returnItem="归还", arm="授权", keep="保留", archive="归档"
    }
    let topic:WorkTopic
    let effect:Effect
    fileprivate var evidence:AnyHashable?
    init<T:Hashable>(_ topic:WorkTopic,_ effect:Effect,_ evidence:T){
        self.topic=topic
        self.effect=effect
        self.evidence=evidence
    }
}

final class AgentWork:ObservableObject,Identifiable {
    enum Phase:String {
        case discovered="已发现", analyzed="已分析", preview="待核对", confirming="待确认", executing="处理中"
        case waiting="等待使用结束", verifying="复查中", reported="收到报告，未独立核实"
        case verified="已核实", partial="部分处理", unknown="结果待核实", conflict="状态反复"
        case preserved="已保留", stale="条件已变化，未开始"
    }
    let id=UUID()
    fileprivate(set) var target:AgentSubject
    fileprivate let start:LeaseClock
    fileprivate let safety:Int
    fileprivate weak var owner:ResourceAgent?
    fileprivate(set) var phase=Phase.discovered {
        didSet { DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() } }
    }
    fileprivate init(_ item:AgentSubject,by agent:ResourceAgent,at time:LeaseClock) {
        target=item
        owner=agent
        safety=agent.safety()
        start=time
    }
}

/// A discovery reference carries no approval. Only native code can invoke
/// execute. The modal loop can run nested events so recheck after it returns.
final class ResourceAgent:ObservableObject {
    private let now:()->LeaseClock
    var safety:()->Int={0}
    private var handling:AgentWork?
    func tracks(_ work:AgentWork)->Bool {handling===work || history.contains{$0===work}}
    @Published private(set) var history=[AgentWork]()
    init(now:@escaping()->LeaseClock = { .now }) {self.now=now}

    func discover(_ target:AgentSubject)->AgentWork {
        AgentWork(target,by:self,at:now())
    }
    func current(_ work:AgentWork)->Bool {
        work.owner===self && work.safety==safety() && (now().elapsed(work.start.wall,work.start.up) ?? .infinity)<=120
    }
    func permits(_ work:AgentWork,for target:AgentSubject)->Bool {
        work.phase == .executing && work.target==target && current(work)
    }
    func analyze(_ work:AgentWork)->Bool {
        guard work.phase == .discovered,current(work) else{return false}
        work.phase = .analyzed
        return true
    }
    func present(_ work:AgentWork)->Bool {
        guard work.phase == .analyzed,current(work) else{return false}
        work.phase = .preview
        return true
    }
    func preview(_ target:AgentSubject)->AgentWork? {
        let work=discover(target)
        return analyze(work) && present(work) ? work:nil
    }
    func discard(_ work:AgentWork){
        guard work.owner===self else{return}
        switch work.phase {
        case .discovered,.analyzed,.preview,.confirming:work.phase = .preserved
        default:break
        }
    }

    @discardableResult
    func execute(_ target:AgentSubject,proposal:AgentWork?=nil,valid:()->Bool,
                 confirm:()->Bool,perform:(AgentWork)->Void)->Bool {
        guard handling==nil,let work=proposal ?? preview(target) else{return false}
        return consume(work,for:target,valid:valid,modal:true,confirm:confirm,perform:perform)
    }

    /// A click in a native sheet consumes the displayed ticket. It can
    /// never issue a fresh one, even if the user's selection is identical.
    @discardableResult
    func commit(_ work:AgentWork,for target:AgentSubject,valid:()->Bool,perform:(AgentWork)->Void)->Bool {
        consume(work,for:target,valid:valid,modal:false,confirm:{true},perform:perform)
    }

    private func consume(_ work:AgentWork,for target:AgentSubject,valid:()->Bool,
                         modal:Bool,confirm:()->Bool,perform:(AgentWork)->Void)->Bool {
        precondition(Thread.isMainThread)
        guard handling==nil,work.owner===self,work.target==target,work.phase == .preview else{return false}
        handling=work
        defer {handling=nil}
        func ready(_ phase:AgentWork.Phase)->Bool {
            guard work.phase==phase,current(work),valid(),work.phase==phase,current(work) else {
                if work.phase==phase {work.phase = .stale}
                return false
            }
            return true
        }
        if modal {
            guard ready(.preview) else{return false}
            work.phase = .confirming
            guard confirm() else{discard(work);return false}
            guard ready(.confirming) else{return false}
        }else if !ready(.preview) {return false}
        work.phase = .executing
        perform(work)
        // Synchronous subscribers must never run between the last guard
        // and the native operation.
        history=Array(([work]+history).prefix(32))
        return true
    }

    /// A successful dispatch is not an independent observation. Only the
    /// adapter that followed this exact operation may settle the receipt.
    func record(_ work:AgentWork,_ result:AgentWork.Phase){
        guard work.owner===self else{return}
        switch work.phase {
        case .executing,.waiting,.verifying,.reported,.unknown:break
        case .verified:guard result == .conflict else{return}
        default:return
        }
        switch result {
        case .discovered,.analyzed,.preview,.confirming,.executing,.stale:return
        default:
            // The local ledger needs phase and effect, never the selected files.
            work.target.evidence=nil
            if work.phase != result {work.phase=result}
        }
    }
    func summary(_ topic:WorkTopic)->String{
        guard let work=history.first(where:{$0.target.topic==topic || topic == .overview}) else{
            return "本次运行还没有该类操作的回执。"
        }
        return "最近一次本机"+work.target.effect.rawValue+" · "+work.phase.rawValue+"。"
    }
}
