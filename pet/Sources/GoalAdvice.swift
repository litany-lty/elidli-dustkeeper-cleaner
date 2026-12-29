import Foundation

/// This is the entire remote input. No chat, target amounts, file or process identities.
struct GoalAdviceFacts: Equatable {
    let gap, busy, alternatives, rebound: Bool
}

/// Isolated read-only Flash transport. A goal question and a cleanup
/// ranking have different consent, inputs, cost caps and output grammars.
/// No scope gains access to chat or execution tools.
enum GoalAdvisor {
    private static let endpoint = URL(string: "https://api.deepseek.com/chat/completions")!
    private static let model = "deepseek-flash"
    private static let maxOutput = 768
    private static let maxInput = 1024

    // Peak USD estimates, matching brain/pet-brain.ts. The output limit includes thinking.
    private static func estimate(input: Int, hits: Int, output: Int) -> Double {
        (Double(input - hits) * 0.30 + Double(hits) * 0.006 + Double(output) * 1.20) / 1_000_000
    }
    static let reserveUSD = estimate(input: maxInput, hits: 0, output: maxOutput)

    /// Injection is per call. Production never substitutes a host, model or protocol.
    struct Environment {
        let enabled: () -> Bool
        let budget: () -> Double?
        let spent: () -> Double
        let day: () -> String
        let charge: (Double) -> Void
        let readKey: (Bool) -> BrainConfig.SavedKey
        let testProtocol: URLProtocol.Type?
        var timeout: TimeInterval = 15

        // Individual batches narrow a live ticket. Settlement still updates
        // the original account, even after a view closes.
        func gated(_ active:@escaping()->Bool, onCharge:@escaping(Double)->Void={_ in})->Self {
            Self(enabled:{ active() && enabled() }, budget:budget, spent:spent, day:day,
                 charge:{ charge($0); onCharge($0) }, readKey:readKey, testProtocol:testProtocol, timeout:timeout)
        }
    }

    static let cleanupReserveUSD=estimate(input:CleanupQuestion.maxInput,hits:0,output:CleanupQuestion.maxOutput)

    static func affordable(_ amount:Double,_ env:Environment?) -> Bool {
        let limit=env.map{$0.budget()} ?? BrainConfig.spendingLimit
        return BrainConfig.permits(limit,spent:env?.spent() ?? BrainConfig.spentToday,estimate:amount)
    }
    static func batchEnvironment(_ session:BrainSession,live:Bool, timeout:TimeInterval=120)->Environment {
        let ticket=session.ticket
        return Environment(enabled:{ticket != nil && session.ticket==ticket && (!live || BrainConfig.enabled)},
                           budget:{BrainConfig.spendingLimit},spent:{BrainConfig.spentToday},day:{Life.today()},
                           charge:BrainConfig.addSpent,readKey:{_ in session.read(ticket)},testProtocol:nil,timeout:timeout)
    }

    // The transport never receives a path, a real action or a caller-supplied URL.
    // Encode once, before looking up credentials. The typed decoder belongs to this request.
    private static func ask<T>(_ messages:Messages?, batch:Bool=false, allowed:Bool, environment:Environment?,
                               parse:@escaping(String)->T?, completion:@escaping(T?)->Void)->Handle {
        let prompt=Prompt(messages,batch:batch)
        let env=environment ?? batchEnvironment(.live,live:true,timeout:batch ? 120:15)
        let h=Handle(prompt,env){ completion($0.flatMap(parse)) }
        DispatchQueue.main.async{ h.start(allowed:allowed && prompt.body != nil) }
        return h
    }

    @discardableResult
    static func request(_ facts:GoalAdviceFacts,allowed:Bool,environment:Environment?=nil,
                        completion:@escaping(String?)->Void)->Handle {
        ask(messages(facts),allowed:allowed,environment:environment,parse:{question($0,facts:facts)},completion:completion)
    }

    @discardableResult
    static func diagnose(_ facts:ResourceAdvice.Facts,allowed:Bool,environment:Environment?=nil,
                         completion:@escaping(String?)->Void)->Handle {
        ask(ResourceAdvice.messages(facts),allowed:allowed,environment:environment,
            parse:{ResourceAdvice.parse($0,facts:facts)},completion:completion)
    }

    // Both page types must fit the encoded request, not just a row limit.
    static func pages(count:Int,limit:Int,fits:(Range<Int>)->Bool)->[Range<Int>]?{
        var pages=[Range<Int>](),start=0
        while start<count{
            var end=min(start+limit,count)
            while end>start && !fits(start..<end){end-=1}
            guard end>start else{return nil}
            pages.append(start..<end)
            start=end
        }
        return pages
    }
    static func fits(_ q:CleanupQuestion)->Bool {Prompt(q.message(),batch:true).body != nil}
    static func fits(_ q:NeutralQuestion)->Bool {Prompt(q.message(),batch:true).body != nil}

    static func compare(_ q:NeutralQuestion,environment:Environment,
                        completion:@escaping([NeutralQuestion.Finding]?)->Void)->Handle {
        ask(q.message(),batch:true,allowed:true,environment:environment,parse:q.parse,completion:completion)
    }

    @discardableResult
    static func judge(_ q:CleanupQuestion,allowed:Bool,environment:Environment?=nil,
                      completion:@escaping([CleanupQuestion.Finding]?)->Void)->Handle {
        ask(q.message(),batch:true,allowed:allowed && q.valid,environment:environment,parse:q.parse,completion:completion)
    }

    /// A local reason code only. No error object, URL, body, message,
    /// credential or reasoning text can enter the published view state.
    enum Failure: String, Equatable {
        case unavailable, budget, authorization, balance, limited, timeout, network, rejected, incompatible, unreliable
        var explanation:String {
            switch self {
            case .unavailable:return "连接未就绪或已经断开，未采用在线判断。"
            case .budget:return "今天剩余的分析预算不足。"
            case .authorization:return "DeepSeek 没有接受当前凭据，请在大脑设置中检查连接。"
            case .balance:return "DeepSeek 账户余额不足，本次没有继续。"
            case .limited:return "DeepSeek 暂时限制了请求，请稍后再试。"
            case .timeout:return "DeepSeek 等待超时，未自动重试。"
            case .network:return "这次未能连通 DeepSeek，未自动重试。"
            case .rejected:return "DeepSeek 拒绝了请求格式，已停止后续批次。"
            case .incompatible:return "无法核对服务返回的格式或用量。"
            case .unreliable:return "返回的判断不完整或与本机证据不符。"
            }
        }
        static func from(_ code:Int)->Self {
            switch code {
            case 400,422:return .rejected
            case 401,403:return .authorization
            case 402:return .balance
            case 429:return .limited
            case 408,504:return .timeout
            case 500...599:return .network
            default:return .incompatible
            }
        }
    }

    fileprivate typealias Messages=[[String:String]]
    fileprivate struct Prompt {
        let body:Data?
        let batch:Bool
        var inputLimit:Int {batch ? CleanupQuestion.maxInput:maxInput}
        var outputLimit:Int {batch ? CleanupQuestion.maxOutput:maxOutput}
        var reserve:Double {batch ? cleanupReserveUSD:reserveUSD}

        init(_ messages:Messages?,batch:Bool=false){
            self.batch=batch
            guard let messages,messages.count==2,messages[0]["role"]=="system",
                  messages[0]["content"]?.lowercased().contains("json")==true,
                  messages[1]["role"]=="user" else{body=nil;return}
            let payload:[String:Any]=["model":model,"thinking":["type":"enabled"],"reasoning_effort":"low",
                "response_format":["type":"json_object"],"stream":false,
                "max_tokens":batch ? CleanupQuestion.maxOutput:maxOutput,"messages":messages]
            let data=try? JSONSerialization.data(withJSONObject:payload,options:.sortedKeys)
            body=data.flatMap{$0.count <= (batch ? CleanupQuestion.maxInput:maxInput) ? $0:nil}
        }
    }

    static func messages(_ system:String,_ facts:Any)->[[String:String]]? {
        guard let data=try? JSONSerialization.data(withJSONObject:facts,options:.sortedKeys) else{return nil}
        return [["role":"system","content":system],["role":"user","content":String(decoding:data,as:UTF8.self)]]
    }
    private static func messages(_ facts:GoalAdviceFacts)->Messages? {
        let flags = ["gap_remains": facts.gap, "in_use": facts.busy,
                     "has_alternatives": facts.alternatives, "rebound": facts.rebound]
        let system = """
        你是资源目标取舍顾问。分析哪些事实会改变用户下一步的决定，只选一个成立的问题。
        in_use 为真可选 busy/wait 等工作结束，gap_remains 为真可选 gap/stage 看阶段方案，
        has_alternatives 为真可选 trade/compare 比较代价，rebound 为真可选 rebound/recheck 复测。
        只返回 JSON 对象，例如 {"focus":"busy","ask":"wait"}。没有适用项返回 {}。禁止添加字段或指令。
        """
        return messages(system,flags)
    }

    // Model replies contain closed ASCII tokens only. A decoded object alone
    // would accept duplicate keys, booleans as indexes or trailing commas.
    private static func compact(_ text:String)->[UInt8] {
        text.utf8.filter{![9,10,13,32].contains($0)}
    }
    static func fields(_ text:String,keys:Set<String>?=nil,limit:Int)->[String:String]? {
        guard text.utf8.count<=limit,
              let result=try? JSONDecoder().decode([String:String].self,from:Data(text.utf8)),
              keys.map({Set(result.keys)==$0}) ?? true else{return nil}
        let raw=String(decoding:compact(text),as:UTF8.self)
        let entries=raw.dropFirst().dropLast().split(separator:",",omittingEmptySubsequences:false)
        guard raw.first=="{",raw.last=="}",entries.count==result.count,
              Set(entries.map(String.init))==Set(result.map{#""\#($0.key)":"\#($0.value)""#}) else{return nil}
        return result
    }

    static func rows<T>(_ text:String,key:String,count:Int,decode:(Int,[String])->T?)->[T]? {
        guard text.utf8.count<=1024, count>0,
              let object=try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any],
              let rows=object[key] as? [[Any]],rows.count==count else{return nil}
        var indexes=Set<Int>(),result=[T](),canonical=[String]()
        for row in rows {
            guard let i=row.first as? Int,(0..<count).contains(i),indexes.insert(i).inserted,
                  let tokens=Array(row.dropFirst()) as? [String],let value=decode(i,tokens) else{return nil}
            canonical.append("[\(i),\""+tokens.joined(separator:"\",\"")+"\"]")
            result.append(value)
        }
        let exact="{\"\(key)\":["+canonical.joined(separator:",")+"]}"
        return compact(text).elementsEqual(exact.utf8) ? result:nil
    }

    static func question(_ content:String,facts:GoalAdviceFacts)->String? {
        guard content.utf8.count<=512 else{return nil}
        if !facts.gap && !facts.busy && !facts.alternatives && !facts.rebound,compact(content).elementsEqual("{}".utf8){
            return "暂无可比较的事项。请以本机测量为准。"
        }
        guard let answer=fields(content,keys:["focus","ask"],limit:512),
              let focus=answer["focus"],let ask=answer["ask"] else{return nil}
        switch (focus, ask) {
        case ("gap", "stage") where facts.gap: return "离总目标还差一些。要先看看分阶段能做到多少吗？"
        case ("busy", "wait") where facts.busy: return "还有工作在进行。要等它结束后再复测吗？"
        case ("trade", "compare") where facts.alternatives: return "要比较一下各个方案对下次使用的影响吗？"
        case ("rebound", "recheck") where facts.rebound: return "余量又降了。要等工作量稳定后再复测吗？"
        default: return nil
        }
    }

    // Each response is consumed once on the main queue and immediately discarded.
    // A typed decoder skips reasoning_content instead of copying it into app state.
    private struct Reply: Decodable {
        let model, object: String
        let choices: [Choice]
        let usage: Usage

        struct Choice: Decodable {
            let index: Int
            let finish_reason: String
            let message: Message
        }
        struct Message: Decodable {
            let role, content: String
        }
        struct Usage: Decodable {
            let prompt_tokens, completion_tokens, total_tokens: Int
            let prompt_cache_hit_tokens, prompt_cache_miss_tokens: Int
            func cost(_ prompt:Prompt) -> Double? {
                guard (1...prompt.inputLimit).contains(prompt_tokens), (1...prompt.outputLimit).contains(completion_tokens),
                      (0...prompt_tokens).contains(prompt_cache_hit_tokens),
                      prompt_cache_miss_tokens == prompt_tokens - prompt_cache_hit_tokens,
                      total_tokens == prompt_tokens + completion_tokens else { return nil }
                return estimate(input: prompt_tokens, hits: prompt_cache_hit_tokens, output: completion_tokens)
            }
        }
    }

    /// Reject duplicate or unexpected envelope keys (including all forms of tool call)
    /// before decoding. Values, including thinking text, are never used as field names.
    private static func validEnvelope(_ data: Data) -> Bool {
        let allowed: [String: Set<String>] = [
            "": ["id", "model", "object", "created", "system_fingerprint", "choices", "usage"],
            "choices": ["index", "finish_reason", "message", "logprobs"],
            "message": ["role", "content", "reasoning_content"],
            "usage": ["prompt_tokens", "completion_tokens", "total_tokens", "prompt_tokens_details",
                      "prompt_cache_hit_tokens", "prompt_cache_miss_tokens", "completion_tokens_details"],
            "prompt_tokens_details": ["cached_tokens"],
            "completion_tokens_details": ["reasoning_tokens", "safety_tokens"]
        ]
        var stack: [(kind: String, keys: Set<String>)] = []
        var quoted = false, escaped = false, start = 0, end = 0, key = "", afterComma = false
        for (index, byte) in data.enumerated() {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false; end = index }
                continue
            }
            if byte == 9 || byte == 10 || byte == 13 || byte == 32 { continue }
            switch byte {
            case 34: quoted = true; start = index + 1
            case 123:
                guard allowed[key] != nil, stack.count < 3 else { return false }
                stack.append((key, []))
            case 125: guard !afterComma, stack.popLast() != nil else { return false }
            case 93: guard !afterComma else { return false }
            case 58:
                guard let kind = stack.last?.kind, start < end, end - start <= 40 else { return false }
                key = String(decoding: data[start..<end], as: UTF8.self)
                guard allowed[kind]?.contains(key) == true, stack[stack.count - 1].keys.insert(key).inserted
                else { return false }
            default: break
            }
            afterComma = byte == 44
        }
        return stack.isEmpty && !quoted
    }

    /// URLSession callbacks, timeouts, spending and completion share the main
    /// queue with Brain. The isolated session lookup never calls Keychain.
    final class Handle: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let prompt: Prompt
        private let env: Environment
        private var completion: ((String?) -> Void)?
        private var session: URLSession?
        private var buffer = Data()
        private var chargedDay: String?
        private var cancelled = false
        private(set) var failure:Failure = .unavailable
        // Numeric transport evidence only. Do not retain provider IDs, headers,
        // answer text or reasoning, even for a rejected answer.
        struct Meter:Codable {
            // Only a closed finish code is saved, never provider text.
            var finish:String?
            var outputLimit:Int?
            var sent=false
            var status:Int?
            var input,cacheHits,output:Int?
            var estimateUSD:Double?
            var cost:Double? { estimateUSD ?? ([400,401,402,403,404,422,429].contains(status ?? 0) ? 0:nil) }
        }
        private(set) var meter=Meter()
        private var responseBytes:Int{prompt.batch ? 256*1024:64*1024}

        fileprivate init(_ prompt: Prompt, _ env: Environment, _ completion: @escaping (String?) -> Void) {
            self.prompt = prompt
            self.env = env
            self.completion = completion
        }

        func cancel() {
            guard Thread.isMainThread else { DispatchQueue.main.async { self.cancel() }; return }
            cancelled = true
            finish(.unavailable)
        }

        // Check once before credential access and again after the off-main read.
        private func authorized() -> Bool {
            guard env.enabled(), completion != nil else { finish(.unavailable); return false }
            guard affordable(prompt.reserve,env) else {
                finish(.budget)
                return false
            }
            return true
        }

        fileprivate func start(allowed: Bool) {
            guard allowed else { finish(.unavailable); return }
            guard authorized() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + env.timeout) { [weak self] in self?.finish(.timeout) }
            DispatchQueue.global(qos:.userInitiated).async { [self] in
                let key = env.readKey(false)
                DispatchQueue.main.async { self.send(key) }
            }
        }

        private func send(_ saved: BrainConfig.SavedKey) {
            guard authorized(), case .found(let key) = saved, BrainConfig.validToken(key), let body = prompt.body
            else { finish(.unavailable); return }
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.timeoutIntervalForResource = env.timeout
            if let testProtocol = env.testProtocol { config.protocolClasses = [testProtocol] }
            var request = URLRequest(url:endpoint,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:env.timeout)
            request.httpMethod = "POST"
            request.httpBody = body
            request.allHTTPHeaderFields = ["Authorization":"Bearer \(key)", "Content-Type":"application/json",
                "Accept":"application/json", "Cache-Control":"no-store", "User-Agent":"ResourceAdvisor", "Accept-Language":"zh"]

            // Reserve before sending. Rotation or cancellation during a ledger
            // notification must not start another request with the prior key.
            let day = env.day(), hold = env.spent() + prompt.reserve
            env.charge(prompt.reserve)
            guard day == env.day(), env.spent() >= hold else { finish(.unavailable); return }
            guard env.enabled(), completion != nil,
                  BrainConfig.permits(env.budget(), spent:env.spent(), estimate:0) else {
                if day == env.day(), env.spent() >= hold { env.charge(-prompt.reserve) }
                finish(.unavailable)
                return
            }
            chargedDay = day
            meter.sent = true
            meter.outputLimit = prompt.outputLimit
            let session = URLSession(configuration:config,delegate:self,delegateQueue:.main)
            self.session = session
            session.dataTask(with:request).resume()
        }

        private func finish(_ reason: Failure, answer: String? = nil) {
            guard let completion else { return }
            self.completion = nil
            failure = reason
            session?.invalidateAndCancel()
            session = nil
            buffer = Data()
            // Credit only this request's unused share on its original day.
            // A sent request with unknown usage retains the reservation.
            if let cost = meter.cost, chargedDay == env.day(), env.spent() >= prompt.reserve {
                env.charge(cost - prompt.reserve)
            }
            DispatchQueue.main.async { [self] in
                guard !cancelled, env.enabled() else { failure = .unavailable; completion(nil); return }
                completion(answer)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
            finish(.unavailable)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard completion != nil, response.url == endpoint, let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.unavailable)
                return
            }
            meter.status = http.statusCode
            guard http.statusCode == 200, response.mimeType == "application/json",
                  response.expectedContentLength <= responseBytes else {
                completionHandler(.cancel)
                finish(.from(http.statusCode))
                return
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard completion != nil else { return }
            guard data.count <= responseBytes - buffer.count else { finish(.incompatible); return }
            buffer.append(data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard completion != nil else { return }
            if let error { finish((error as? URLError)?.code == .timedOut ? .timeout:.network); return }
            guard task.currentRequest?.url == endpoint,
                  validEnvelope(buffer), let reply = try? JSONDecoder().decode(Reply.self, from:buffer),
                  reply.model == model, reply.object == "chat.completion", let cost = reply.usage.cost(prompt)
            else { finish(.incompatible); return }
            meter.input = reply.usage.prompt_tokens
            meter.cacheHits = reply.usage.prompt_cache_hit_tokens
            meter.output = reply.usage.completion_tokens
            meter.estimateUSD = cost
            guard reply.choices.count == 1, let choice = reply.choices.first else { finish(.unreliable); return }
            let code = choice.finish_reason
            meter.finish = ["stop","length","content_filter","insufficient_system_resource"].contains(code) ? code:"other"
            // The typed decoder, not an HTTP success, decides whether to adopt.
            let valid = choice.index == 0 && code == "stop" && choice.message.role == "assistant"
            finish(.unreliable, answer:valid ? choice.message.content:nil)
        }
    }
}
