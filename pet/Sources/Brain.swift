import Foundation
import Security
import LocalAuthentication

/// Settings and secrets for her AI brain (Pi running DeepSeek).
enum BrainConfig {
    static var dir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/brain")
    }

    // MARK: local encrypted credential
    enum SavedKey {case missing, unavailable, found(String)}
    enum OneRead {case value(String),busy,blocked,missing,cancelled,failed}
    static let keyWait:TimeInterval=8
    static func loadKey()->SavedKey {LocalCredential.current.load()}
    static func readLocalForAnalysis(_ context:LAContext)->OneRead {
        guard !Thread.isMainThread else{return .blocked}
        switch loadKey(){
        case .found(let key):return .value(key)
        case .missing:return .missing
        case .unavailable:return .failed
        }
    }
    static func validToken(_ key:String)->Bool{
        (1...512).contains(key.utf8.count) && key.utf8.allSatisfy{(33...126).contains($0)}
    }
    /// Only accept the product's DeepSeek API key input format in the UI.
    static func acceptsInput(_ key:String)->Bool{
        key.hasPrefix("sk-") && key.utf8.count>3 && validToken(key)
    }
    static func saveKey(_ key:String)->Bool{LocalCredential.current.save(key)}
    static func deleteKey()->Bool{LocalCredential.current.remove()}

    // This opt-in stores only the current build number. Previous releases
    // had no explicit silent-start permission. Never transfer it on upgrade.
    private static let autoKey="brainSilentFileOptIn.v1"
    static var build:String? {Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String}
    static var autoBuild:String? {UserDefaults.standard.string(forKey:autoKey)}
    static var autoConnect:Bool {
        get {mayResume(enabled:enabled,build:build,approved:autoBuild,afterUpgrade:false)}
        set {
            if newValue,let build,!build.isEmpty{UserDefaults.standard.set(build,forKey:autoKey)}
            else{UserDefaults.standard.removeObject(forKey:autoKey)}
        }
    }
    static func mayResume(enabled:Bool,build:String?,approved:String?,afterUpgrade:Bool)->Bool{
        guard enabled,!afterUpgrade,let build,!build.isEmpty else{return false}
        return approved==build
    }

    // MARK: preferences

    @PetPreference("brainEnabled") static var enabled = true

    /// May she start talking on her own now and then (welcome back, found food)?
    @PetPreference("brainProactive") static var proactive = true

    /// Her brain decides everything she does and says (not only what she says
    /// when you talk to her). Off: built-in reactions, the brain only for chats.
    @PetPreference("brainAutonomy") static var autonomy = true

    /// How often she thinks of something to do by herself: 0 quiet, 1 normal, 2 lively.
    @PetPreference("brainLiveliness") static var liveliness = 1

    /// Daily spending cap in US dollars (Pi reports cost in USD).
    static var dailyBudget: Double {
        get { let v = UserDefaults.standard.double(forKey: "brainBudget"); return v.isFinite && v > 0 ? v : 0.15 }
        set { UserDefaults.standard.set(newValue, forKey: "brainBudget") }
    }

    static var spentToday: Double {
        UserDefaults.standard.string(forKey: "brainSpentDay") == Life.today() ? UserDefaults.standard.double(forKey: "brainSpent") : 0
    }

    static func addSpent(_ usd: Double) {
        guard usd.isFinite else{return}
        let d = UserDefaults.standard
        if d.string(forKey: "brainSpentDay") != Life.today() {
            d.set(Life.today(), forKey: "brainSpentDay")
            d.set(0, forKey: "brainSpent")
        }
        let value=d.double(forKey:"brainSpent")+usd
        if value.isFinite { d.set(max(0,value),forKey:"brainSpent") }
    }

    // Explicit, per-user opt-in. Keep the former amount intact for rollback.
    // nil is the absence of a local cap. Never interpret zero, corrupt input,
    // NaN, or a large substitute amount as a request to lift the cap.
    static let manualKey="brainManualUncapped.v1"
    static let explicitChoice="foreground-unlimited-v1"
    static var manualUncapped:Bool {
        get { optedIn(UserDefaults.standard) }
        set { UserDefaults.standard.set(newValue ? explicitChoice:"",forKey:manualKey) }
    }
    static func optedIn(_ defaults:UserDefaults)->Bool {
        // The preferences store may equate integer 1 with true. An explicit
        // string keeps corrupt numeric defaults from enabling or masking it.
        (defaults.object(forKey:manualKey) as? String)==explicitChoice
    }
    static var spendingLimit:Double? {manualUncapped ? nil:dailyBudget}
    static func permits(_ limit:Double?, spent:Double, estimate:Double)->Bool {
        guard spent.isFinite,spent>=0,estimate.isFinite,estimate>=0,(spent+estimate).isFinite else{return false}
        guard let limit else{return true}
        return limit.isFinite && limit>0 && spent+estimate<=limit
    }
    static var overBudget: Bool {
        guard let limit=spendingLimit else{return false}
        return spentToday>=limit
    }

    // MARK: finding Pi

    /// The `pi` command. Desktop apps do not get the shell's PATH, so look
    /// where it is usually installed (nvm first, newest Node first).
    static func findPi() -> URL? {
        let home = NSHomeDirectory()
        let fm = FileManager.default
        var candidates: [String] = []
        let nvm = home + "/.nvm/versions/node"
        if let versions = try? fm.contentsOfDirectory(atPath: nvm) {
            let sorted = versions.sorted { a, b in
                let pa = a.dropFirst().split(separator: ".").compactMap { Int($0) }
                let pb = b.dropFirst().split(separator: ".").compactMap { Int($0) }
                return pa.lexicographicallyPrecedes(pb) == false && pa != pb
            }
            candidates += sorted.map { "\(nvm)/\($0)/bin/pi" }
        }
        candidates += ["/opt/homebrew/bin/pi", "/usr/local/bin/pi", home + "/.local/bin/pi", home + "/.bun/bin/pi",
                       home + "/.npm-global/bin/pi", home + "/.volta/bin/pi", home + "/Library/pnpm/pi"]
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// Bundled brain files: the personality and the Pi extension.
    static var bundled: URL? {
        guard let d = Bundle.main.resourceURL?.appendingPathComponent("brain"),
              FileManager.default.fileExists(atPath: d.appendingPathComponent("pet-brain.ts").path) else { return nil }
        return d
    }
}

/// Her AI brain: Pi in RPC mode as a child process, speaking JSON lines.
/// Pi runs DeepSeek with only her own tools (no shell, no files), her own
/// personality instead of the coding-assistant prompt, and its own config
/// folder so it never touches your ~/.pi.
enum PetModelPolicy {
    static let chatRoute=["--provider", "deepseek", "--model", "deepseek-flash", "--thinking", "off"]
    static let rejection = "模型或服务地址不在允许范围。此版本不接入 Anthropic 旗下服务及 Claude 系列模型，已切回本地互动。"

    // Pi can restore a different model from a session. Verify the effective
    // route before handing it a prompt, even after starting a new session.
    static func accepts(_ model: [String: Any]?, fake: Bool) -> Bool {
        guard let model, let id = model["id"] as? String, let provider = model["provider"] as? String,
              let base = model["baseUrl"] as? String, let url = URLComponents(string: base),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              model["api"] as? String == "openai-completions" else { return false }
        if fake {
            return id == "fake" && provider == "petfake" && url.scheme == "http" &&
                url.host == "127.0.0.1" && (47000..<48000).contains(url.port ?? 0) && url.path == "/v1"
        }
        return provider == "deepseek" && id == "deepseek-flash" &&
            ["https://api.deepseek.com","https://api.deepseek.com/","https://api.deepseek.com/v1"].contains(base)
    }
}

final class Brain {
    enum Status: Equatable { case off, missing, locked, keyTimeout, starting, ready, busy, failed(String) }

    // Never run a body-side effect from arguments or from an old response.
    final class Turn {
        private var calls=[String:String]()
        let began=LeaseClock.now
        private var webCalls=Set<String>()
        private var localEvidence=false
        func local()->Bool{
            guard fresh,webCalls.isEmpty else{return false}
            localEvidence=true
            return true
        }
        func web(_ request:String,given:String,limit:Double?,spent:Double)->Bool{
            guard fresh,!localEvidence,webCalls.count<3,
                  request.utf8.count<=3200,let values=try? JSONDecoder().decode([String].self,from:Data(request.utf8)),
                  values.count==2,!webCalls.contains(values[0]),
                  calls[values[0]]==(values[1].isEmpty ? "pet_search":"pet_read_url"),
                  BrainConfig.permits(limit,spent:spent,estimate:GoalAdvisor.reserveUSD*Double(1+webCalls.filter{calls[$0] != ""}.count)) else{return false}
            let id=values[0],link=values[1]
            if !link.isEmpty {
                guard let url=URL(string:link),PetIntent.shareableLink(url),
                      let detector=try? NSDataDetector(types:NSTextCheckingResult.CheckingType.link.rawValue),
                      detector.matches(in:given,range:NSRange(given.startIndex...,in:given)).contains(where:{
                          guard let range=Range($0.range,in:given) else{return false}
                          return String(given[range])==link || $0.url?.absoluteString==link
                      }) else{return false}
            }
            return webCalls.insert(id).inserted
        }
        func start(_ id:String,_ name:String)->Bool{
            guard !id.isEmpty,!name.isEmpty,calls[id]==nil,calls.count<128 else{return false}
            calls[id]=name
            return true
        }
        func finish(_ id:String,_ name:String)->Bool{
            guard !name.isEmpty,calls[id]==name else{return false}
            calls[id]=""
            return true
        }
        var fresh:Bool{(LeaseClock.now.elapsed(began.wall,began.up) ?? .infinity)<=120}
        static func note(_ details:[String:Any])->(String,Double)? {
            guard let text=details["text"] as? String,(1...60).contains(text.utf16.count),
                  !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  text.range(of:#"(?i)sk-[a-z0-9_-]{8,}|\d{12,}|密码|password|passwd|token|身份证|银行卡|卡号|[\p{Cc}\p{Cf}\u2028\u2029]"#,options:.regularExpression)==nil,
                  let minutes=(details["minutes"] as? NSNumber)?.doubleValue,(1...240).contains(minutes) else{return nil}
            return (text,minutes)
        }
    }
    private(set) var turn:Turn?
    private(set) var status: Status = .off { didSet { if status != oldValue { onStatus?(status) } } }
    var onStatus: ((Status) -> Void)?
    /// The reply starts / grows / ends (error text on failure).
    var onReplyStart: (() -> Void)?
    var onText: ((String) -> Void)?
    var onReplyEnd: ((String?) -> Void)?
    /// A tool started (name, arguments): her body reacts to these.
    var onTool: ((String, [String: Any]) -> Void)?
    /// A tool finished (name, its details).
    var onToolEnd: ((String, [String: Any]) -> Void)?
    var onWorkspace:((String,@escaping(String?)->Void)->Void)?
    var onLocalRequest: ((String, String) -> String?)?
    /// The extension asks you something (id, title, message).
    var onConfirm: ((String, String, String) -> Void)?

    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var replyStarted = false
    private var replyError: String?
    private var nextID = 0
    private var expectedCheck: String?
    private var restarts = 0
    private var fake = false
    private var stopping = false
    private var resetContext = false
    private var sessionDay = ""
    private var dayKey: String { fake ? "brainTestSessionDay" : "brainSessionDay" }
    /// Diagnostics: bytes read from Pi, and how many of its first lines were logged.
    private(set) var bytesIn = 0
    private var linesLogged = 0
    private(set) var pid: Int32 = 0

    var isReady: Bool { status == .ready }

    // MARK: lifecycle

    private let readKey:()->BrainConfig.SavedKey
    private var pendingStart:UUID?
    private let keyWait:TimeInterval
    private let session:BrainSession
    var storage:BrainSession.Storage? {session.storage}
    var keyHint:String {
        switch storage{
        case .encryptedFile:return "正在使用本机加密文件"
        case .memory:return "密钥仅本次使用，断开或退出即清除"
        case nil:return ""
        }
    }
    init(session:BrainSession=BrainSession(),keyWait:TimeInterval=BrainConfig.keyWait,
         readKey:@escaping ()->BrainConfig.SavedKey=BrainConfig.loadKey) {
        self.session=session
        self.keyWait=keyWait
        self.readKey=readKey
    }

    /// A normal launch cannot touch a user's old entry. The optional auto
    /// connection must have been deliberately granted for this same build.
    func resumeIfApproved(enabled:Bool,build:String?,approved:String?,afterUpgrade:Bool){
        guard BrainConfig.mayResume(enabled:enabled,build:build,approved:approved,afterUpgrade:afterUpgrade) else{return}
        connectSaved()
    }

    /// No synchronous credential access on the main thread. A failed lookup
    /// has no retry timer. A late result cannot resurrect a stopped session.
    func connectSaved(){
        guard process==nil,pendingStart==nil,storage==nil else{return}
        let request=UUID()
        pendingStart=request
        status = .starting
        DispatchQueue.main.asyncAfter(deadline:.now()+keyWait){[weak self] in
            guard let self,self.pendingStart==request,self.process==nil else{return}
            self.pendingStart=nil
            self.status = .keyTimeout
        }
        DispatchQueue.global(qos:.userInitiated).async{[weak self,readKey] in
            let result=readKey()
            DispatchQueue.main.async{[weak self] in
                guard let self,self.pendingStart==request else{return}
                self.pendingStart=nil
                switch result{
                case .missing:self.status = .missing
                case .unavailable:self.status = .locked
                case .found(let key):
                    guard self.session.accept(key,as:.encryptedFile) else{self.status = .locked;return}
                    self.restarts=0
                    self.start()
                }
            }
        }
    }
    func connectInput(_ key:String,save:Bool){
        guard BrainConfig.acceptsInput(key),status != .busy else{return}
        stop()
        guard session.accept(key,as:save ? .encryptedFile:.memory) else{return}
        restarts=0
        start()
    }

    /// Background restarts, including Pi crash recovery, are memory-only.
    func start(fake:Bool=false){
        guard process==nil,pendingStart==nil else{return}
        self.fake=fake
        stopping=false
        if fake{launch(key:nil);return}
        guard case .found(let key)=session.read(session.ticket) else{status = .off;return}
        status = .starting
        launch(key:key)
    }

    private func launch(key: String?) {
        guard let pi = BrainConfig.findPi() else { status = .failed("没找到 pi（Pi 编程代理）"); return }
        guard let files = BrainConfig.bundled else { status = .failed("App 里缺少大脑文件"); return }

        let dir = BrainConfig.dir
        let agentDir = dir.appendingPathComponent("agent")
        // Test runs (the scripted stand-in model) keep their chats apart from real ones.
        let sessions = dir.appendingPathComponent(fake ? "sessions-test" : "sessions")
        // Pi gets a home folder of its own, and works in a temporary folder outside
        // your home. Otherwise it looks through ~/.agents/skills, ~/.pi and every
        // .agents folder above where it runs, follows links from there into
        // ~/Documents, and macOS stops it to ask you about the Documents folder.
        let home = dir.appendingPathComponent("home")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("dustkeeper-brain")
        let fm = FileManager.default
        try? fm.createDirectory(at: agentDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        writeSettings(agentDir)
        // Pi runs copies of the brain files, so nothing it caches lands inside the signed app.
        let runtime = dir.appendingPathComponent("runtime")
        try? fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        var brainFiles = files
        var copied = true
        for f in ["soul.md", "pet-brain.ts"] {
            let dst = runtime.appendingPathComponent(f)
            try? fm.removeItem(at: dst)
            do { try fm.copyItem(at: files.appendingPathComponent(f), to: dst) } catch { copied = false }
        }
        if copied { brainFiles = runtime }

        // One conversation per day: memory.md carries what matters across days.
        let d = UserDefaults.standard
        sessionDay = Life.today()
        let sameDay = d.string(forKey: dayKey) == sessionDay
        resetContext = false

        var args = ["--mode", "rpc",
                    "--system-prompt", brainFiles.appendingPathComponent("soul.md").path,
                    "--no-context-files", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-mcp",
                    "-ne", "-e", brainFiles.appendingPathComponent("pet-brain.ts").path,
                    "--tools", "pet_*", "-na",
                    "--session-dir", sessions.path]
        args += fake ? ["--provider", "petfake", "--model", "fake"]
                     : PetModelPolicy.chatRoute
        if sameDay { args.append("-c") }

        // Only what Pi needs: not your shell's other API keys, not your proxy settings
        // (DeepSeek is reached directly), not your PWD.
        let inherited = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        for k in ["USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"] {
            if let v = inherited[k] { env[k] = v }
        }
        env["HOME"] = home.path
        let piDir = pi.deletingLastPathComponent().path
        env["PATH"] = [piDir, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        env["PI_CODING_AGENT_DIR"] = agentDir.path
        env["PI_SKIP_VERSION_CHECK"] = "1"
        env["PI_TELEMETRY"] = "0"
        env["DUSTKEEPER_PET_DATA"] = dir.deletingLastPathComponent().path
        env["DUSTKEEPER_BRAIN_DIR"] = dir.path
        if fake { env["DUSTKEEPER_BRAIN_FAKE"] = "1" }

        let p = Process()
        if key != nil {
            // Keep the token out of argv, the initial environment and the RPC
            // stream. The Node bootstrap consumes exactly one framed secret
            // before Pi sees stdin. Unknown wrappers receive no credentials.
            guard let entry=BrainBootstrap.nodeEntry(pi) else{
                status = .failed("聊天需要标准 Node 版 Pi。清理判断仍可使用。");return
            }
            p.executableURL=URL(fileURLWithPath:"/usr/bin/env")
            p.arguments=["node","-e",BrainBootstrap.script,entry.path]+args
        }else{
            p.executableURL = pi
            p.arguments = args
        }
        p.environment = env
        p.currentDirectoryURL = work
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        // A plain reading thread per pipe (blocking reads until Pi closes it).
        // Output of an old Pi (after a restart) must not touch the new one.
        let out = outPipe.fileHandleForReading, err = errPipe.fileHandleForReading
        let outReader = Thread { [weak self] in
            while true {
                let data = out.availableData
                if data.isEmpty { break } // end of output
                DispatchQueue.main.async {
                    guard let self = self, self.process === p else { return }
                    self.receive(data)
                }
            }
        }
        outReader.name = "pet-brain-stdout"
        let errReader = Thread {
            while true {
                let data = err.availableData
                if data.isEmpty { break }
                // Never persist arbitrary provider diagnostics or credential fragments.
            }
        }
        errReader.name = "pet-brain-stderr"
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.ended(proc, code: proc.terminationStatus) }
        }
        do {
            if let key {
                // Only one sub-kilobyte frame. The read end is still owned
                // locally, even if launching the child subsequently fails.
                try BrainBootstrap.write(key,to:inPipe.fileHandleForWriting)
            }
            try p.run()
        } catch {
            status = .failed("启动不了 pi：\(error.localizedDescription)")
            return
        }
        pendingPrompt = nil
        process = p
        pid = p.processIdentifier
        stdin = inPipe.fileHandleForWriting
        bytesIn = 0
        linesLogged = 0
        outReader.start()
        errReader.start()
        status = .starting
        BrainLog.write("started \(pi.path) pid=\(p.processIdentifier) fake=\(fake) continue=\(sameDay) files=\(brainFiles.path)")
        requestCheck("get_state")
        // Pi answers get_state within a second; if it does not, say so instead of "starting" forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self = self, self.process === p, self.status == .starting else { return }
            BrainLog.write("no answer to get_state after 20 s: running=\(p.isRunning) bytesIn=\(self.bytesIn)")
            self.status = .failed("pi 启动后没有回应（详情见 ~/.dustkeeper-pet/brain/brain.log）")
        }
    }

    func stop() {
        turn=nil
        expectedCheck = nil
        pendingPrompt = nil
        pendingStart = nil
        session.clear()
        stopping = true
        try? stdin?.close()
        if let p = process, p.isRunning {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
        }
        process = nil
        stdin = nil
        status = .off
    }

    /// The app is quitting: end Pi right away.
    func shutdown() {
        turn=nil
        pendingStart = nil
        session.clear()
        stopping = true
        try? stdin?.close()
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        stdin = nil
    }

    func restart(fake: Bool = false) {
        stop()
        scheduleStart(after: 0.5, fake: fake)
    }

    private func scheduleStart(after delay: TimeInterval, fake: Bool) {
        let request = UUID()
        pendingStart = request
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pendingStart == request else { return }
            self.pendingStart = nil
            self.start(fake: fake)
        }
    }

    private func ended(_ proc: Process, code: Int32) {
        BrainLog.write("pi exited \(code)")
        guard proc === process else { return } // an old Pi from before a restart
        process = nil
        stdin = nil
        if replyStarted || status == .busy { finishReply(error: "大脑突然断线了") }
        guard !stopping else { return }
        if restarts < 3 {
            restarts += 1
            status = .starting
            scheduleStart(after: Double(restarts * 3), fake: fake)
        } else {
            status = .failed("pi 退出了（\(code)），看 ~/.dustkeeper-pet/brain/brain.log")
        }
    }

    /// Compaction kicks in early, so each request stays small and cheap.
    private func writeSettings(_ agentDir: URL) {
        let settings: [String: Any] = [
            "quietStartup": true,
            "compaction": ["enabled": true, "reserveTokens": 16384, "keepRecentTokens": 6000,
                           "modelOverrides": ["deepseek/deepseek-flash": ["reserveTokens": 970000, "keepRecentTokens": 6000]]],
        ]
        if let d = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: agentDir.appendingPathComponent("settings.json"), options: .atomic)
        }
    }

    // MARK: talking

    /// Sends something to her. Returns false if she cannot think right now.
    @discardableResult
    func ask(_ text: String, userRequested:Bool=false) -> Bool {
        guard !BrainConfig.manualUncapped || userRequested || fake else{return false}
        guard status == .ready, !BrainConfig.overBudget || fake else { return false }
        turn=Turn()
        status = .busy
        replyStarted = false
        replyError = nil
        pendingPrompt = text
        if sessionDay != Life.today() || resetContext {
            resetContext = false
            sessionDay = Life.today()
            requestCheck("new_session")
        } else {
            requestCheck("get_state")
        }
        return true
    }

    func abort() {
        turn=nil
        expectedCheck = nil
        let waiting = pendingPrompt != nil
        pendingPrompt = nil
        send(["type": "abort"])
        if waiting { finishReply(error: "已取消") }
    }

    func answerConfirm(id: String, yes: Bool) {
        send(["type": "extension_ui_response", "id": id, "confirmed": yes])
    }

    private var pendingPrompt: String?

    func forgetContext() {
        UserDefaults.standard.removeObject(forKey: dayKey)
        resetContext = true
        if status == .busy { abort() }
    }

    // A late response from a cancelled request cannot approve a later prompt.
    private func requestCheck(_ command: String) {
        let id = UUID().uuidString
        expectedCheck = id
        send(["type":command, "id":id])
        DispatchQueue.main.asyncAfter(deadline:.now()+20) { [weak self] in
            guard let self, self.expectedCheck == id, self.status == .busy else {return}
            self.stop()
            let error = "模型核对超时，消息没有发出。"
            self.status = .failed(error)
            self.finishReply(error:error)
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let h = stdin else { return }
        var o = obj
        if o["id"] == nil, (o["type"] as? String) != "extension_ui_response" {
            nextID += 1
            o["id"] = "pet-\(nextID)"
        }
        guard var d = try? JSONSerialization.data(withJSONObject: o) else { return }
        d.append(0x0A)
        do { try h.write(contentsOf: d) } catch { BrainLog.write("write failed: \(error)") }
    }

    // MARK: reading

    private func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        bytesIn += data.count
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            var line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if line.last == 0x0D { line.removeLast() }
            if linesLogged < 3 {
                linesLogged += 1
                BrainLog.write("received RPC response")
            }
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            handle(obj)
        }
    }

    private func handle(_ m: [String: Any]) {
        let type = m["type"] as? String ?? ""
        switch type {
        case "response":
            let cmd = m["command"] as? String ?? ""
            let ok = m["success"] as? Bool ?? false
            if cmd == "get_state" || cmd == "new_session" {
                guard let check = expectedCheck, m["id"] as? String == check else {return}
                expectedCheck = nil
            }
            if cmd == "new_session", pendingPrompt != nil {
                if ok, !resetContext {
                    requestCheck("get_state")
                } else {
                    pendingPrompt = nil
                    resetContext = true
                    finishReply(error: "会话更新中，请再说一次")
                }
            } else if cmd == "get_state" {
                let route = (m["data"] as? [String: Any])?["model"] as? [String: Any]
                guard ok && PetModelPolicy.accepts(route, fake: fake) else {
                    let waiting = pendingPrompt != nil
                    stop()
                    status = .failed(PetModelPolicy.rejection)
                    if waiting { finishReply(error: PetModelPolicy.rejection) }
                    return
                }
                restarts = 0
                if let text = pendingPrompt, status == .busy {
                    pendingPrompt = nil
                    if resetContext { finishReply(error: "请再说一次") }
                    else { send(["type":"prompt","message":text]) }
                } else if status == .starting { status = .ready }
            } else if cmd == "prompt" && !ok {
                BrainLog.write("prompt rejected")
                finishReply(error: (m["error"] as? String) ?? "大脑没接住这句话")
            } else if !ok {
                BrainLog.write("RPC command failed")
            }
        case "message_update":
            guard let ev = m["assistantMessageEvent"] as? [String: Any], (ev["type"] as? String) == "text_delta",
                  let delta = ev["delta"] as? String, !delta.isEmpty else { return }
            if !replyStarted {
                if !resetContext { UserDefaults.standard.set(sessionDay, forKey: dayKey) }
                replyStarted = true
                onReplyStart?()
            }
            onText?(delta)
        case "message_end":
            guard let msg = m["message"] as? [String: Any], (msg["role"] as? String) == "assistant" else { return }
            if let usage = msg["usage"] as? [String: Any], let cost = usage["cost"] as? [String: Any],
               let total = (cost["total"] as? NSNumber)?.doubleValue, total.isFinite, total > 0, !fake {
                BrainConfig.addSpent(total) // the stand-in test model costs nothing
            }
            if (msg["stopReason"] as? String) == "error" {
                replyError = (msg["errorMessage"] as? String) ?? "大脑出错了"
            }
        case "tool_execution_start":
            let name = m["toolName"] as? String ?? ""
            if status == .busy,!resetContext,turn?.start(m["toolCallId"] as? String ?? "",name)==true {
                onTool?(name,m["args"] as? [String:Any] ?? [:])
            }
        case "tool_execution_end":
            let name = m["toolName"] as? String ?? ""
            let result=m["result"] as? [String:Any]
            let details=result?["details"] as? [String:Any] ?? [:]
            // A tool that asks the model by itself (pet_search) says what that cost.
            if let usd = (details["usd"] as? NSNumber)?.doubleValue, usd.isFinite, usd > 0, !fake {
                BrainConfig.addSpent(usd)
            }
            guard status == .busy,!resetContext,let turn,turn.finish(m["toolCallId"] as? String ?? "",name) else{return}
            let ok=m["isError"] as? Bool != true && result?["isError"] as? Bool != true && turn.fresh
            onToolEnd?(name,ok ? details:[:])
        case "agent_settled":
            finishReply(error: replyError)
        case "extension_ui_request":
            let method = m["method"] as? String ?? ""
            let id = m["id"] as? String ?? ""
            if method == "confirm" {
                onConfirm?(id, m["title"] as? String ?? "", m["message"] as? String ?? "")
            } else if method=="input",m["title"] as? String=="dustkeeper.workspace",!resetContext,
                      let process,status == .busy,let turn,turn.fresh,let onWorkspace {
                onWorkspace(m["placeholder"] as? String ?? "") { [weak self,weak process] value in
                    guard let self,let process,self.process===process,self.turn===turn,self.status == .busy,!self.resetContext else{return}
                    if let value {self.send(["type":"extension_ui_response","id":id,"value":value])}
                    else {self.send(["type":"extension_ui_response","id":id,"cancelled":true])}
                }
            } else if method == "input", !resetContext,
                      let value = onLocalRequest?(m["title"] as? String ?? "", m["placeholder"] as? String ?? "") {
                send(["type": "extension_ui_response", "id": id, "value": value])
            } else if ["select", "input", "editor"].contains(method) {
                send(["type": "extension_ui_response", "id": id, "cancelled": true])
            }
        case "extension_error":
            BrainLog.write("extension error")
        case "auto_retry_end":
            if (m["success"] as? Bool) == false { replyError = (m["finalError"] as? String) ?? replyError }
        default:
            break
        }
    }

    private func finishReply(error: String?) {
        turn=nil
        if error != nil { BrainLog.write("reply error") }
        let started = replyStarted
        replyStarted = false
        replyError = nil
        if process != nil { status = .ready }
        onReplyEnd?(started ? error : (error ?? ""))
    }
}

/// ~/.dustkeeper-pet/brain/brain.log
enum BrainLog {
    static func write(_ s: String) {
        let url = BrainConfig.dir.appendingPathComponent("brain.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 512_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? FileManager.default.createDirectory(at: BrainConfig.dir, withIntermediateDirectories: true)
            try? Data(line.utf8).write(to: url)
        }
    }
}

enum BrainBootstrap {
    static func nodeEntry(_ path:URL)->URL? {
        let entry=path.resolvingSymlinksInPath()
        guard let source=try? FileHandle(forReadingFrom:entry) else{return nil}
        defer{try? source.close()}
        guard let head=try? source.read(upToCount:128),
              let first=String(decoding:head,as:UTF8.self).split(separator:"\n").first,
              first=="#!/usr/bin/env node" || first=="#!/usr/bin/node" else{return nil}
        return entry
    }
    static func write(_ value:String,to handle:FileHandle)throws{
        guard BrainConfig.acceptsInput(value) else{throw CocoaError(.fileWriteUnknown)}
        var count=UInt16(value.utf8.count).bigEndian
        var frame=withUnsafeBytes(of:&count){Data($0)}
        defer{frame.resetBytes(in:0..<frame.count)}
        frame.append(contentsOf:value.utf8)
        try handle.write(contentsOf:frame)
    }
    static let script = #"""
    const fs=require("node:fs"),url=require("node:url");
    function read(n){
      const data=Buffer.alloc(n);
      for(let p=0;p<n;){const k=fs.readSync(0,data,p,n-p,null);if(!k)process.exit(1);p+=k}
      return data;
    }
    const count=read(2).readUInt16BE(0);
    if(count<4||count>512)process.exit(1);
    const data=read(count);
    process.env.DEEPSEEK_API_KEY=data.toString("ascii");
    data.fill(0);
    import(url.pathToFileURL(process.argv[1]).href).catch(()=>process.exit(1));
    """#
}
