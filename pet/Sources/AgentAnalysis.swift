import Foundation
import LocalAuthentication

/// Binds the frozen local scope to anonymous rows. This map is never encoded.
/// Distinct groups can share a model judgment, never an authorization.
struct AgentAnalysisPages {
    typealias Fact = CleanupQuestion.Fact
    let patterns: [Fact]
    let mapping: [[String]]
    let lookup: [String:Int]
    let pages: [Range<Int>]

    init?(_ ordered: [(String, Fact)], merge: Bool = true, smaller: Bool = false) {
        var facts = [Fact](), groups = [[String]](), lookup = [String:Int]()
        var seen = [Fact:Int]()
        for (id, fact) in ordered {
            let index = seen[fact] ?? facts.count
            guard lookup.updateValue(index, forKey: id) == nil else { return nil }
            if index == facts.count {
                if merge { seen[fact] = index }
                facts.append(fact)
                groups.append([])
            }
            groups[index].append(id)
        }
        guard let ranges = WorkBatch.partition(facts) else { return nil }
        patterns = facts
        mapping = groups
        self.lookup = lookup
        pages = smaller ? ranges.flatMap { range in
            stride(from: range.lowerBound, to: range.upperBound, by: 4).map { $0..<min($0+4, range.upperBound) }
        } : ranges
    }
    func question(_ page: Int, _ preference: CleanupQuestion.Preference, partial: Bool, gap: Bool) -> CleanupQuestion {
        CleanupQuestion(facts: Array(patterns[pages[page]]), preference: preference,
                        limited: partial || pages.count > 1, gap: gap)
    }
    func decode(page: Int, answer: [CleanupQuestion.Finding], after: Int = 0) -> [PriorityChoice]? {
        guard pages.indices.contains(page) else { return nil }
        let range = pages[page]
        guard answer.count == range.count, Set(answer.map(\.index)) == Set(0..<range.count) else { return nil }
        var result = [PriorityChoice]()
        for (rank, item) in answer.enumerated() {
            let i = range.lowerBound + item.index
            guard patterns[i].options.contains(item.call) else { return nil }
            for key in mapping[i] {
                result.append(.init(id: key, page: after+page+1, rank: rank+1, call: item.call))
            }
        }
        return result
    }
}

/// Created only by a foreground consent path. A temporary connection is
/// scoped to the job. Persisting one requires the manual review's own opt-in.
struct BatchAccess {
    let lookup: OneBatchAccess.Lookup
    var seconds = BrainConfig.keyWait
    var connected: (BrainSession) -> Bool = { _ in false }
}
typealias BatchJudgment = AgentAnalysis<BatchAccess>
typealias PriorityAnalysis = AgentAnalysis<PriorityPlan>

final class AgentAnalysis<Scope>: ObservableObject {
    typealias Call = CleanupQuestion.Call
    struct PageEvidence: Codable {
        let page: Int
        let transport: GoalAdvisor.Handle.Meter
        let outcome: String
    }
    struct Evidence: Codable {
        let page: Int
        let status: Int?
        let sent: Bool
        let accepted: Int
        let usd: Double?
        let outcome: String
    }

    @Published private(set) var busy = false
    @Published private(set) var waiting = false
    @Published private(set) var attempted = false
    @Published private(set) var invalid = false
    @Published private(set) var done = 0
    @Published private(set) var received = 0
    @Published private(set) var spent = 0.0
    @Published private(set) var calls = [String:Call]()
    @Published private(set) var note: String?
    private(set) var evidence = [PageEvidence]()
    private(set) var receipts = [Evidence]()
    private(set) var picks = [PriorityChoice]()
    private(set) var ranked = [Int:PriorityChoice]()
    var ranks: [Int:Int] { ranked.mapValues(\.rank) }
    private(set) var comparisons = [Int:NeutralQuestion.Finding]()
    private(set) var stopped = false
    private(set) var failure: GoalAdvisor.Failure?
    private let scope: Scope
    private let environment: GoalAdvisor.Environment?
    private(set) var gap: Bool
    private var allowed: () -> Bool
    private var batch: WorkBatch?
    private var access: OneBatchAccess?
    private var temporary: BrainSession?
    private var current: GoalAdvisor.Handle?
    private var changed: ((AgentAnalysis) -> Void)?
    private var page = 0
    private var priorPages = 0
    private var failures = 0

    init(_ scope: Scope, environment: GoalAdvisor.Environment?, gap: Bool, allowed: @escaping () -> Bool) {
        self.scope = scope
        self.environment = environment
        self.gap = gap
        self.allowed = allowed
    }
    deinit { access?.cancel(); temporary?.clear(); current?.cancel() }

    static func canContinue(unreliable:Bool, independent:Bool, work:Bool, consecutive:Int)->Bool {
        unreliable && (independent || (work && consecutive == 1))
    }
    func cancel() {
        guard busy,!stopped,!invalid else { return }
        stopped = true
        finish(note:"已停止，未判断的作品继续保留。")
    }
    func invalidate() {
        guard !invalid else { return }
        invalid = true
        calls.removeAll()
        ranked.removeAll()
        picks.removeAll()
        comparisons.removeAll()
        finish(.unavailable, note:"清单、连接或保护设置已变化。请返回重新核对。")
    }
    private func record(_ meter: GoalAdvisor.Handle.Meter, _ outcome: String, _ accepted: Int = 0) {
        if batch != nil {
            evidence.append(.init(page:page, transport:meter, outcome:outcome))
        } else {
            spent += meter.cost ?? 0
            receipts.append(.init(page:priorPages+page+1, status:meter.status, sent:meter.sent,
                                  accepted:accepted, usd:meter.cost, outcome:outcome))
        }
    }
    private func finish(_ failure: GoalAdvisor.Failure? = nil, note: String? = nil) {
        self.failure = failure
        self.note = note
        if let current, batch != nil || current.meter.sent || invalid {
            record(current.meter, invalid && batch == nil ? "invalidated":"cancelled")
        }
        current?.cancel()
        current = nil
        access?.cancel()
        access = nil
        temporary?.clear()
        temporary = nil
        batch = nil
        allowed = { false }
        waiting = false
        busy = false
        let callback = changed
        changed = nil
        callback?(self)
    }

    private enum Answer {
        case priority([PriorityChoice])
        case observation(Int, [NeutralQuestion.Finding])
    }
    private func accept(_ answer: Answer, meter: GoalAdvisor.Handle.Meter) {
        failures = 0
        switch answer {
        case .priority(let rows):
            record(meter,"accepted",rows.count)
            if let batch {
                for row in rows {
                    if let pattern = batch.lookup[row.id] { ranked[pattern] = row }
                }
                calls.merge(rows.map { ($0.id,$0.call) }) { _,new in new }
            } else { picks += rows }
        case .observation(let start, let rows):
            record(meter,"accepted",rows.count)
            for row in rows { comparisons[start + row.index] = row }
        }
        received += 1
    }

    // Access, cancellation and page dispatch belong to the same job.
    // Recheck the entire remaining budget after an asynchronous key lookup.
    private func begin(_ projection:AgentAnalysisPages, _ preference:CleanupQuestion.Preference, partial:Bool,
                       using env:GoalAdvisor.Environment?, opening credential:BatchAccess?) {
        let cost=batch?.limit ?? Double(projection.pages.count)*GoalAdvisor.cleanupReserveUSD
        guard cost>0,GoalAdvisor.affordable(cost,env) else{
            finish(.budget,note:credential != nil ? "今日预算不足，未读取加密文件。":"剩余预算不足以覆盖这些批次。可缩小筛选范围，或继续看本机判断。")
            return
        }
        attempted=true
        busy=true
        guard let credential else{
            guard let env else{invalidate();return}
            run(projection,preference,partial:partial,env:env)
            return
        }
        waiting=true
        changed?(self)
        guard busy else{return}
        guard allowed(),env?.enabled() != false else{invalidate();return}
        access=OneBatchAccess.open(credential.lookup,timeout:credential.seconds){[weak self] answer in
            guard let self,self.busy else{return}
            self.access=nil
            guard self.allowed(),env?.enabled() != false else{self.invalidate();return}
            guard GoalAdvisor.affordable(cost,env) else{self.finish(.budget,note:GoalAdvisor.Failure.budget.explanation);return}
            let session=BrainSession()
            if let problem=session.restore(answer){self.finish(note:problem);return}
            if !credential.connected(session) {self.temporary=session}
            self.waiting=false
            let bound=env ?? GoalAdvisor.batchEnvironment(session,live:false)
            self.run(projection,preference,partial:partial,env:bound)
        }
    }

    /// The bound environment is created once. Each page rechecks both the
    /// original ticket and the owner of the current scan before sending.
    private func run(_ projection:AgentAnalysisPages, _ pref:CleanupQuestion.Preference,
                     partial:Bool, env:GoalAdvisor.Environment) {
        let gated = env.gated({ [weak self] in self?.busy == true && self?.allowed() == true },
                              onCharge:{ [weak self] amount in if self?.batch != nil { self?.spent += amount } })
        func next(_ run:AgentAnalysis) {
            guard run.busy else { return }
            guard gated.enabled() else { run.invalidate(); return }
            let count = run.batch?.requestCount ?? projection.pages.count
            guard run.done < count else { run.finish(note:run.incomplete(count)); return }
            run.changed?(run)
            guard run.busy else { return }
            let n = run.batch?.originalPage(run.done) ?? run.done
            run.page = n
            let observation = n >= projection.pages.count
            let anonymous = run.batch?.groups.isEmpty == true
            let complete: (Answer?) -> Void = { [weak run] answer in
                guard let run, run.busy, run.page == n, let handle = run.current else { return }
                guard gated.enabled() else { run.invalidate(); return }
                run.current = nil
                if let answer {
                    run.accept(answer,meter:handle.meter)
                } else {
                    let failure = handle.failure
                    run.record(handle.meter, failure.rawValue)
                    if !observation { run.failures += 1 }
                    let independent = anonymous && run.batch?.additional.isEmpty == false
                    guard Self.canContinue(unreliable: failure == .unreliable, independent: independent,
                                          work: !anonymous, consecutive: run.failures) else {
                        let detail = observation ? "" : " 未通过的组按本机证据保留，未自动重发。"
                        run.finish(failure, note:failure.explanation+detail)
                        return
                    }
                }
                run.done += 1
                next(run)
            }
            if observation {
                guard anonymous, let batch = run.batch else { run.invalidate(); return }
                let q = batch.additional[n - projection.pages.count]
                run.current = GoalAdvisor.compare(q, environment:gated) { rows in
                    complete(rows.map { .observation(q.start, $0) })
                }
            } else {
                let q = projection.question(n, pref, partial:partial, gap:run.gap)
                let offset = run.priorPages
                run.current = GoalAdvisor.judge(q, allowed:true, environment:gated) { rows in
                    complete(rows.flatMap { projection.decode(page:n, answer:$0, after:offset) }.map(Answer.priority))
                }
            }
        }
        next(self)
    }
    private func incomplete(_ count:Int) -> String? {
        guard received < count else { return nil }
        let truncated = evidence.filter { $0.transport.finish == "length" }.count
        return truncated>0 ? "有 \(truncated) 批回答达到输出上限。未通过核验的组继续保留，未自动重发。":"有回答未通过核验，相关组没有采用在线建议。"
    }
}

extension PriorityAnalysis {
    convenience init(plan:PriorityPlan,gap:Bool,env:GoalAdvisor.Environment,allowed:@escaping ()->Bool) {
        self.init(plan,environment:env,gap:gap,allowed:allowed)
    }
    var plan:PriorityPlan { scope }
    var active:Bool { busy }
    func start(_ changed:@escaping(PriorityAnalysis)->Void) { start(after:0,changed) }
    func start(after pages:Int,opening credential:BatchAccess?=nil,_ changed:@escaping(PriorityAnalysis)->Void) {
        guard !attempted,!invalid,pages>=0,pages<=Int.max-plan.pages.count else{return}
        priorPages=pages
        self.changed=changed
        begin(plan.projection,plan.preference,partial:plan.partial,using:environment,opening:credential)
    }
}

extension BatchJudgment {
    convenience init(lookup:@escaping (LAContext)->BrainConfig.OneRead=BrainConfig.readLocalForAnalysis,
                     seconds:Double=BrainConfig.keyWait,testEnvironment:GoalAdvisor.Environment?=nil){
        self.init(BatchAccess(lookup:lookup,seconds:seconds),environment:testEnvironment,gap:false,allowed:{false})
    }
    var isolated:Bool {environment != nil}
    var connected:Bool {temporary?.ticket != nil}
    func stop(){cancel()}
    static func affordable(_ plan:WorkBatch,_ budget:Double?,_ spent:Double)->Bool{
        plan.requestCount>0 && BrainConfig.permits(budget,spent:spent,estimate:plan.limit)
    }
    func start(_ plan:WorkBatch,preference:CleanupQuestion.Preference,live:UUID?,valid:@escaping ()->Bool) {
        guard !attempted,!invalid else{return}
        guard plan.groups.isEmpty || plan.additional.isEmpty,
              (plan.repeatPages == nil) == (plan.parentReceipt == nil) else{invalidate();return}
        if let pages=plan.repeatPages {
            guard plan.groups.isEmpty,plan.parentReceipt != nil,!pages.isEmpty,pages==Set(pages).sorted(),
                  pages.allSatisfy({(0..<plan.totalPages).contains($0)}) else{invalidate();return}
        }
        guard valid() else{invalidate();return}
        if let live,live != BrainSession.live.ticket || !BrainConfig.enabled {invalidate();return}
        note=nil
        batch=plan
        gap=plan.gap
        allowed=valid
        let env=environment ?? (live==nil ? nil:GoalAdvisor.batchEnvironment(.live,live:true))
        begin(plan.projection,preference,partial:plan.partial,using:env,opening:live==nil ? scope:nil)
    }
}
