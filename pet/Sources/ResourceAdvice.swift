import Foundation

/// Only coarse classes cross this boundary. Checks are display advice and
/// cannot become permissions, operation targets or execution evidence.
enum ResourceAdvice {
    enum Issue: String, CaseIterable {
        case uncertain, repeated, busy, noOwner, idle, rebound, pending, disk, shared, unverified
        var title: String { review.title }
        fileprivate var review: (title: String, checks: [Focus]) {
            switch self {
            case .uncertain: return ("仍在观察", [.sample, .owner])
            case .repeated: return ("持续低活动", [.trend, .sample])
            case .busy: return ("任务忙碌", [.work, .clients])
            case .noOwner: return ("归属待查", [.owner, .clients])
            case .idle: return ("暂时空闲", [.clients, .reuse])
            case .rebound: return ("归还后有变化", [.returnSource, .trend])
            case .pending: return ("结果待核实", [.progress, .sample])
            case .disk: return ("磁盘占用", [.writes, .space])
            case .shared: return ("可能共用", [.sharing, .owner])
            case .unverified: return ("证据不足", [.proof, .sample])
            }
        }
    }
    enum Recovery: String, CaseIterable {
        case unknown, easy, costly, unavailable
        var title: String { advice.title }
        fileprivate var advice: (title: String, hint: String) {
            switch self {
            case .unknown: return ("恢复成本未知", "恢复成本未知，先确认如何恢复。")
            case .easy: return ("恢复成本较低", "恢复成本较低，仍要核对未保存的进度。")
            case .costly: return ("恢复成本较高", "恢复成本较高，先估计重建所需时间。")
            case .unavailable: return ("无可用恢复途径", "缺少恢复途径，先保留。")
            }
        }
    }

    struct Detail: Equatable {
        var shared = false, adopted = false, stale = false, differentGeneration = false
        var conflict = false, independent = false, restarting = false, recurring = false
        var queued = false, writing = false, protected = false, billingPending = false
        var reuseLikely = false
        var recovery: Recovery = .unknown
    }

    struct Facts: Equatable {
        let issue: Issue
        let multiple, costly, pressure, hasActivity: Bool
        var detail: Detail? = nil
    }

    static var reserveUSD: Double { GoalAdvisor.reserveUSD }

    @discardableResult
    static func request(_ facts: Facts, allowed: Bool,
                        completion: @escaping (String?) -> Void) -> GoalAdvisor.Handle {
        GoalAdvisor.diagnose(facts, allowed: allowed, completion: completion)
    }

    fileprivate enum Focus: String {
        case sample, trend, work, owner, clients, reuse, returnSource, progress, writes, space, sharing, proof
        case compare, impact, pressure
        case generation, heartbeat, reconcile, handoff, restart, queue, protect, billing

        // A short prompt label and a fixed local interpretation of the same check.
        var wording: (label: String, hint: String) {
            switch self {
            case .sample: return ("复测读数", "再看一轮读数，确认前后是同一项资源，且中间没有漏测。")
            case .trend: return ("持续占用", "对照任务忙碌和空闲时的读数，看看占用是否会自行回落。")
            case .work: return ("任务进度", "先在原应用里看任务进度。等当前工作结束，再复测占用。")
            case .owner: return ("归属", "先查是哪一个应用或项目在使用它。归属不明时先保留。")
            case .clients: return ("依赖任务", "核对是否还有连接或子任务。暂时没有活动，也可能在等下一步。")
            case .reuse: return ("近期复用", "看看接下来的工作是否还会用到它，尤其要考虑重新加载的时间。")
            case .returnSource: return ("回升原因", "核对占用回升时有没有新任务开始，或同一项资源被重新加载。")
            case .progress: return ("待确认结果", "先核对上一次操作有没有结果。结果未明时，避免重复操作。")
            case .writes: return ("磁盘写入", "对照磁盘变化和下载、同步或导出的时间，看是否仍在写入。")
            case .space: return ("磁盘余量", "等写入平稳后再看磁盘可用空间，对照前后两次读数。")
            case .sharing: return ("共用范围", "核对还有哪些任务共用它。多处显示的占用可能重叠，不能直接相加。")
            case .proof: return ("证据缺口", "先核对缺失或过期的读数。无法复核时，保留当前状态。")
            case .compare: return ("多项对比", "逐项对照占用变化，先看哪一项在任务结束后仍维持高位。")
            case .impact: return ("实际影响", "对照这项占用和整机余量的变化，别把占用量直接当作可释放量。")
            case .pressure: return ("整机压力", "先看整机压力是否持续偏高，再核对它与这项占用是否同时变化。")
            case .generation: return ("任务代次", "分别核对原任务和新实例，旧回执与授权不能沿用。")
            case .heartbeat: return ("报告时效", "等原管理端恢复报告，再核对任务是否结束。失联期间先保留。")
            case .reconcile: return ("独立核验", "对齐同一实例和采样时点，逐项比对管理端报告和独立读数。")
            case .handoff: return ("接手范围", "请原任务和接手方分别核对还有谁在用，接手观察不会转移授权。")
            case .restart: return ("重启来源", "对照托管设置和新任务的启动时间，区分自动拉起与按需复用。")
            case .queue: return ("排队任务", "先查队列中的依赖任务。当前没有写入也可能在等资源。")
            case .protect: return ("保护范围", "先保留，核对原任务设定的保护范围及未保存的工作。")
            case .billing: return ("费用结算", "到原服务核对计费是否已停止，归还回执不能代替结算结果。")
            }
        }
    }

    private typealias Risk = (code: String, title: String, checks: [Focus])
    private typealias Cost = (code: String, hint: String)

    /// A single ordered vocabulary for consent, prompt, reply and fallback.
    /// The model chooses within the most restrictive applicable evidence tier.
    private struct Review {
        let observed: [Risk]
        let allowed: [Risk]
        let costs: [Cost]

        init(_ facts: Facts) {
            var checks = facts.issue.review.checks
            if facts.multiple { checks.append(.compare) }
            if facts.costly { checks.append(.impact) }
            if facts.pressure { checks.append(.pressure) }
            if facts.hasActivity && !checks.contains(.work) { checks.append(.work) }
            let status: Risk = ("status", facts.issue.title, checks)
            let d = facts.detail ?? Detail()
            let gaps: [Risk] = [
                d.differentGeneration ? ("differentGeneration", "任务代次不同", [.generation, .owner]) : nil,
                d.conflict ? ("conflict", "核验结果矛盾", [.reconcile, .generation]) : nil,
                d.stale ? ("stale", "缺少有效新报告", [.heartbeat, .proof]) : nil
            ].compactMap { $0 }
            let blockers: [Risk] = [
                d.protected ? ("protected", "受保护", [.protect, .owner]) : nil,
                d.writing ? ("writing", "仍有写入", [.writes, .work]) : nil,
                d.queued ? ("queued", "仍有排队任务", [.queue, .clients]) : nil,
                d.shared ? ("shared", "未证实独占", [.sharing, .clients]) : nil,
                d.adopted ? ("adopted", "接手观察", [.handoff, .owner]) : nil,
                d.restarting ? ("restarting", "有重启迹象", [.restart, .returnSource]) : nil,
                d.recurring ? ("recurring", "反复出现", [.restart, .trend]) : nil,
                d.billingPending ? ("billingPending", "结算待核实", [.billing, .progress]) : nil
            ].compactMap { $0 }
            let secondary: [Risk] = [
                d.independent ? ("independent", "有独立核验", [.reconcile, .sample]) : nil,
                d.reuseLikely ? ("reuseLikely", "可能很快复用", [.reuse, .clients]) : nil
            ].compactMap { $0 }
            observed = gaps + blockers + secondary
            allowed = !gaps.isEmpty ? gaps : !blockers.isEmpty ? blockers : [status] + secondary
            var costs: [Cost] = [("recovery", d.recovery.advice.hint)]
            if d.recovery != .unavailable {
                if d.billingPending { costs.append(("billing", "结算未明，先核对后续费用。")) }
                if d.reuseLikely { costs.append(("reuse", "近期可能复用，留意重复加载的等待时间。")) }
                if d.recovery != .costly {
                    if facts.pressure { costs.append(("pressure", "对照整机压力的变化，再估计实际收益。")) }
                    if facts.costly { costs.append(("impact", "占用量不等于可释放量。")) }
                }
            }
            self.costs = costs
        }

        var prompt: String {
            let pairs = allowed.map { $0.code + ":" + $0.checks.map(\.rawValue).joined(separator: "|") }
            return """
            只读复核。先保工作，失联不等于结束。选首要风险及对应补查，再权衡复用、恢复和实际收益。status 指原问题。
            risk:check \(pairs.joined(separator: " "))
            cost \(costs.map(\.code).joined(separator: "|"))
            只回 JSON {"risk":"代号","check":"代号","cost":"代号"}。
            """
        }
    }
    static func preview(_ f: Facts) -> String {
        let first = [f.issue.title, f.multiple ? "多项" : "单项",
                     f.costly ? "高占用" : "未标记高占用",
                     f.pressure ? "整机压力偏高" : "未见高压力",
                     f.hasActivity ? "有活动迹象" : "未见活动迹象"].joined(separator: " · ")
        guard let d = f.detail else { return first }
        return first + "\n" + (Review(f).observed.map(\.title) + [d.recovery.title]).joined(separator: " · ")
    }
    static func local(_ facts: Facts) -> String {
        let review = Review(facts), risk = review.allowed[0]
        let hint = risk.checks[0].wording.hint
        return facts.detail == nil ? hint : risk.title + "。" + hint + review.costs[0].hint
    }
    static func parse(_ text: String, facts: Facts) -> String? {
        let review = Review(facts)
        if facts.detail != nil {
            guard let answer = GoalAdvisor.fields(text, keys: ["risk","check","cost"], limit: 192),
                  let risk = review.allowed.first(where: { $0.code == answer["risk"] }),
                  let check = risk.checks.first(where: { $0.rawValue == answer["check"] }),
                  let cost = review.costs.first(where: { $0.code == answer["cost"] }) else { return nil }
            return risk.title + "。" + check.wording.hint + cost.hint
        }
        guard let raw = GoalAdvisor.fields(text, keys: ["focus"], limit: 128)?["focus"] else { return nil }
        return review.allowed[0].checks.first { $0.rawValue == raw }?.wording.hint
    }
    static func messages(_ f: Facts) -> [[String: String]]? {
        let review = Review(f)
        var flags: [String: Any] = ["issue": f.issue.rawValue, "multiple": f.multiple,
            "costly": f.costly, "pressure": f.pressure, "hasActivity": f.hasActivity]
        if let d = f.detail {
            flags["evidence"] = review.observed.map(\.code)
            flags["recovery"] = d.recovery.rawValue
            return GoalAdvisor.messages(review.prompt, flags)
        }
        let options = review.allowed[0].checks.map { "\($0.rawValue)=\($0.wording.label)" }.joined(separator: ", ")
        let system = """
        你只判断资源观察的补查优先级。根据问题类型、是否多项、占用较高、整机压力和活动迹象，选择最有助于区分原因的一项。优先避免干扰工作，单凭占用不能认定闲置。
        候选：\(options)
        只返回 JSON 对象 {"focus":"候选英文代号"}，禁止其他字段、解释和操作指令。
        """
        return GoalAdvisor.messages(system, flags)
    }
}
