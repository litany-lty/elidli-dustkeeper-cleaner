import Foundation

/// Installed only in the injected advice session. Never use live credentials or spending.
private final class ResourceAdviceStub: URLProtocol {
    static var bodies = [Data]()
    static var response: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = stream.read(&bytes, maxLength: bytes.count)
                guard n > 0 else { break }
                body.append(bytes, count: n)
            }
        }
        DispatchQueue.main.async { [self, body] in
            ResourceAdviceStub.bodies.append(body)
            guard let data = ResourceAdviceStub.response else { return }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

func checkResourceAdvice() {
    typealias Advice = ResourceAdvice
    typealias Stub = ResourceAdviceStub
    defer { Stub.response = nil; Stub.bodies.removeAll() }
    func facts(_ issue: Advice.Issue, _ mask: Int = 0) -> Advice.Facts {
        .init(issue: issue, multiple: mask & 1 != 0, costly: mask & 2 != 0,
              pressure: mask & 4 != 0, hasActivity: mask & 8 != 0)
    }
    func selection(_ key: String) -> String { #"{"focus":"\#(key)"}"# }
    let alternatives: [Advice.Issue: [String]] = [
        .uncertain: ["sample", "owner"], .repeated: ["trend", "sample"], .busy: ["work", "clients"],
        .noOwner: ["owner", "clients"], .idle: ["clients", "reuse"], .rebound: ["returnSource", "trend"],
        .pending: ["progress", "sample"], .disk: ["writes", "space"], .shared: ["sharing", "owner"],
        .unverified: ["proof", "sample"]
    ]
    let signals = ["compare", "impact", "pressure", "work"]
    let keys = Set(alternatives.values.flatMap { $0 } + signals)
    for issue in Advice.Issue.allCases {
        for mask in 0..<16 {
            let f = facts(issue, mask)
            var valid = Set(alternatives[issue] ?? [])
            for (bit, key) in signals.enumerated() where mask & (1 << bit) != 0 { valid.insert(key) }
            let choices = keys.compactMap { key -> String? in
                let hint = Advice.parse(selection(key), facts: f)
                check((hint != nil) == valid.contains(key), "resource hints require local evidence")
                return hint
            }
            check(Set(choices).count >= 2 && choices.contains(Advice.local(f)), "distinct checks and local fallback")
        }
    }
    let f = facts(.disk, 15)
    let good = selection("space")
    check(Advice.parse(" \r\n{ \"focus\" : \"space\"\t} ", facts: f) != nil, "allow JSON whitespace")
    for invalid in ["", "{}", good + good, good + String(repeating: " ", count: 129), selection("owner"),
                    selection("write"), selection("sp ace"), #"{"focus":"space","focus":"space"}"#,
                    #"{"focus":"space","action":"stop"}"#, #"{"focus":"space",}"#, #"{"focus":"sp\u0061ce"}"#] {
        check(Advice.parse(invalid, facts: f) == nil, "reject malformed, extraneous and out-of-scope advice")
    }

    func review(_ risk: String, _ check: String, _ cost: String = "recovery") -> String {
        #"{"risk":"\#(risk)","check":"\#(check)","cost":"\#(cost)"}"#
    }
    func detailed(_ d: Advice.Detail) -> Advice.Facts {
        var result = facts(.unverified, 6)
        result.detail = d
        return result
    }
    let plain = detailed(.init())
    let known: [(WritableKeyPath<Advice.Detail, Bool>, String, String, String)] = [
        (\.differentGeneration, "differentGeneration", "generation", "任务代次不同"),
        (\.conflict, "conflict", "reconcile", "核验结果矛盾"),
        (\.stale, "stale", "heartbeat", "缺少有效新报告"),
        (\.protected, "protected", "protect", "受保护"),
        (\.writing, "writing", "writes", "仍有写入"),
        (\.queued, "queued", "queue", "仍有排队任务"),
        (\.shared, "shared", "sharing", "未证实独占"),
        (\.adopted, "adopted", "handoff", "接手观察"),
        (\.restarting, "restarting", "restart", "有重启迹象"),
        (\.recurring, "recurring", "trend", "反复出现"),
        (\.billingPending, "billingPending", "billing", "结算待核实"),
        (\.independent, "independent", "reconcile", "有独立核验"),
        (\.reuseLikely, "reuseLikely", "reuse", "可能很快复用")
    ]
    for (path, risk, step, label) in known {
        var one = Advice.Detail()
        one[keyPath: path] = true
        let value = detailed(one)
        let answer = review(risk, step)
        check(value != plain && Advice.preview(value).contains(label) &&
              Advice.parse(answer, facts: value)?.contains(label) == true, "evidence in consent and result")
        check(Advice.parse(answer, facts: plain) == nil && Advice.parse(answer, facts: f) == nil,
              "no invented signals or cross-version replies")
    }
    let shared = detailed(.init(shared: true, adopted: true, reuseLikely: true, recovery: .costly))
    let handoff = review("adopted", "handoff", "reuse")
    check(Advice.parse(handoff, facts: shared)?.contains("转移授权") == true &&
          Advice.parse(review("shared", "clients"), facts: shared)?.contains("重建") == true,
          "review handoff and compare recovery with future reuse")
    check(Advice.parse(#" { "cost":"reuse", "check":"handoff", "risk":"adopted" } "#, facts: shared) ==
          Advice.parse(handoff, facts: shared), "allow reordering and JSON whitespace")
    for invalid in [selection("sharing"), review("shared", "handoff"), review("status", "sample"),
                    review("adopted", "handoff", "billing"), review("shared", "clients", "pressure"),
                    handoff + handoff, handoff + String(repeating: " ", count: 193),
                    #"{"risk":"adopted","check":"handoff","cost":"reuse","action":"stop"}"#,
                    #"{"risk":"adopted","check":"handoff","cost":"reuse","cost":"reuse"}"#,
                    #"{"risk":"adopted","check":"handoff","cost":"reuse",}"#,
                    #"{"risk":"adopted","check":"hand\u006fff","cost":"reuse"}"#,
                    #"{"risk":"adopted","check":"hand off","cost":"reuse"}"#,
                    #"{"risk":"adopted","check":"handoff"}"#] {
        check(Advice.parse(invalid, facts: shared) == nil, "strict, evidence-bound triple")
    }
    var all = Advice.Detail()
    for (path, _, _, _) in known { all[keyPath: path] = true }
    let conflict = detailed(all)
    check(Advice.local(conflict).contains("旧回执") &&
          Advice.parse(review("stale", "heartbeat"), facts: conflict)?.contains("失联") == true &&
          Advice.parse(review("conflict", "reconcile"), facts: conflict)?.contains("独立读数") == true &&
          Advice.parse(review("independent", "sample"), facts: conflict) == nil &&
          Advice.parse(handoff, facts: conflict) == nil, "gaps take precedence over partial evidence")
    all.differentGeneration = false
    all.stale = false
    all.conflict = false
    let widest = detailed(all)
    check(Advice.parse(review("recurring", "restart", "billing"), facts: widest)?.contains("按需复用") == true,
          "distinguish an automatic restart from a new job")
    let recovery = Advice.Recovery.allCases.map { kind -> String in
        let value = detailed(.init(reuseLikely: true, recovery: kind))
        check((Advice.parse(review("status", "proof", "reuse"), facts: value) != nil) == (kind != .unavailable),
              "cannot disregard lack of a recovery path")
        return Advice.parse(review("status", "proof"), facts: value) ?? ""
    }
    check(Set(recovery).count == 4 && !recovery.contains(""), "distinct fixed cost wording")

    func reply(_ content: String, extra: String = "") -> Data {
        let json = String(decoding: try! JSONEncoder().encode(content), as: UTF8.self)
        return Data("""
        {"model":"deepseek-flash","object":"chat.completion","choices":[{"index":0,"finish_reason":"stop",
        "message":{"role":"assistant","reasoning_content":"HIDDEN","content":\(json)\(extra)}}],
        "usage":{"prompt_tokens":200,"prompt_cache_hit_tokens":50,"prompt_cache_miss_tokens":150,
        "completion_tokens":90,"total_tokens":290}}
        """.utf8)
    }
    var enabled = true, budget = 1.0, spent = 0.0
    let reserve = Advice.reserveUSD
    let denied = GoalAdvisor.Environment(enabled: { enabled }, budget: { budget }, spent: { spent }, day: { "day" },
        charge: { _ in preconditionFailure("unauthorized charge") },
        readKey: { _ in preconditionFailure("unauthorized credential lookup") }, testProtocol: Stub.self)
    let env = GoalAdvisor.Environment(enabled: denied.enabled, budget: denied.budget, spent: denied.spent, day: denied.day,
        charge: { spent += $0 }, readKey: { interactive in
            precondition(!interactive)
            return .found("resource-fixture")
        }, testProtocol: Stub.self)
    func run(_ environment: GoalAdvisor.Environment, allowed: Bool = true, value: Advice.Facts? = nil) -> String? {
        var calls = [String?]()
        GoalAdvisor.diagnose(value ?? f, allowed: allowed, environment: environment) { calls.append($0) }
        check(waitForBrain { !calls.isEmpty } && calls.count == 1, "one resource callback")
        return calls[0]
    }
    check(run(denied, allowed: false) == nil && run(denied, allowed: false, value: widest) == nil,
          "explicit resource consent")
    enabled = false
    check(run(denied) == nil, "respect disconnected session")
    enabled = true
    budget = reserve / 2
    check(run(denied) == nil && run(denied, value: conflict) == nil && Stub.bodies.isEmpty && spent == 0,
          "budget before transport")
    budget = 1
    Stub.response = reply(good)
    check(run(env) == Advice.parse(good, facts: f) && Stub.bodies.count == 1, "only local wording survives")
    check(abs(spent - (150 * 0.30 + 50 * 0.006 + 90 * 1.20) / 1_000_000) < 1e-12, "settle resource usage")
    let payload = try! JSONSerialization.jsonObject(with: Stub.bodies[0]) as! [String: Any]
    let messages = payload["messages"] as! [[String: String]]
    check(Set(payload.keys) == ["model", "messages", "thinking", "reasoning_effort", "response_format", "stream", "max_tokens"] &&
          messages.map { $0["role"] } == ["system", "user"] && messages.allSatisfy { Set($0.keys) == ["role", "content"] },
          "no tools, context or history")
    check(messages.last?["content"] == #"{"costly":true,"hasActivity":true,"issue":"disk","multiple":true,"pressure":true}"# &&
          !String(decoding: Stub.bodies[0], as: UTF8.self).contains("resource-fixture"), "only anonymous resource facts")
    for unsafe in [reply(selection("clients")), reply(good, extra: #","tool_calls":[]"#), reply("HIDDEN"),
                   Data(#"{"error":"HIDDEN"}"#.utf8)] {
        Stub.response = unsafe
        check(run(env) == nil, "no tools, errors or arbitrary text from the service")
    }
    for (value, answer) in [(widest, handoff), (conflict, review("conflict", "reconcile")),
                            (plain, review("status", "proof"))] {
        Stub.response = reply(answer)
        let result = run(env, value: value)
        check(result != nil && result == Advice.parse(answer, facts: value), "detailed checks fit real transport")
        let body = Stub.bodies.last!
        let envelope = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
        let sent = envelope["messages"] as! [[String: String]]
        let factsJSON = sent.last!["content"]!
        let fields = try! JSONSerialization.jsonObject(with: Data(factsJSON.utf8)) as! [String: Any]
        let expected = known.filter { value.detail![keyPath: $0.0] }.map { $0.1 }
        check(body.count <= 1024 && envelope["max_tokens"] as? Int == 768 && sent == Advice.messages(value) &&
              Set(fields.keys) == ["issue", "multiple", "costly", "pressure", "hasActivity", "evidence", "recovery"] &&
              fields["evidence"] as? [String] == expected && fields["recovery"] as? String == "unknown" &&
              !factsJSON.contains(where: { $0.isNumber || $0 == "/" }), "send only approved tags and coarse flags")
    }
    Stub.response = reply(handoff)
    check(run(env, value: conflict) == nil, "cannot accept a lower priority answer from an earlier snapshot")
    Stub.response = nil
    let before = Stub.bodies.count, previous = spent
    var calls = [String?]()
    let handle = GoalAdvisor.diagnose(f, allowed: true, environment: env) { calls.append($0) }
    check(waitForBrain { Stub.bodies.count > before }, "offline transport started")
    handle.cancel()
    handle.cancel()
    check(waitForBrain { calls.count == 1 } && calls[0] == nil && abs(spent - previous - reserve) < 1e-12,
          "cancellation completes once and retains only the reservation")
}
