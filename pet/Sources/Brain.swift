import Foundation
import Security
import LocalAuthentication

/// Settings and secrets for her AI brain (Pi running DeepSeek).
enum BrainConfig {
    private static let service = "com.dustkeeper.pet.deepseek"
    private static let account = "DEEPSEEK_API_KEY"

    static var dir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/brain")
    }

    // MARK: key in the Keychain

    enum SavedKey { case missing, unavailable, found(String) }

    static func loadKey(allowInteraction: Bool) -> SavedKey {
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context
        ]
        var out: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &out)
        if result == errSecItemNotFound { return .missing }
        guard result == errSecSuccess, let data = out as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return .unavailable }
        return .found(key)
    }

    @discardableResult
    static func saveKey(_ key: String) -> Bool {
        deleteKey()
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecValueData as String: Data(key.utf8),
                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func deleteKey() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }

    // MARK: preferences

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "brainEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "brainEnabled") }
    }

    /// May she start talking on her own now and then (welcome back, found food)?
    static var proactive: Bool {
        get { UserDefaults.standard.object(forKey: "brainProactive") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "brainProactive") }
    }

    /// Her brain decides everything she does and says (not only what she says
    /// when you talk to her). Off: built-in reactions, the brain only for chats.
    static var autonomy: Bool {
        get { UserDefaults.standard.object(forKey: "brainAutonomy") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "brainAutonomy") }
    }

    /// How often she thinks of something to do by herself: 0 quiet, 1 normal, 2 lively.
    static var liveliness: Int {
        get { UserDefaults.standard.object(forKey: "brainLiveliness") as? Int ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "brainLiveliness") }
    }

    /// Daily spending cap in US dollars (Pi reports cost in USD).
    static var dailyBudget: Double {
        get { let v = UserDefaults.standard.double(forKey: "brainBudget"); return v > 0 ? v : 0.15 }
        set { UserDefaults.standard.set(newValue, forKey: "brainBudget") }
    }

    static var spentToday: Double {
        UserDefaults.standard.string(forKey: "brainSpentDay") == Life.today() ? UserDefaults.standard.double(forKey: "brainSpent") : 0
    }

    static func addSpent(_ usd: Double) {
        let d = UserDefaults.standard
        if d.string(forKey: "brainSpentDay") != Life.today() {
            d.set(Life.today(), forKey: "brainSpentDay")
            d.set(0, forKey: "brainSpent")
        }
        d.set(d.double(forKey: "brainSpent") + usd, forKey: "brainSpent")
    }

    static var overBudget: Bool { spentToday >= dailyBudget }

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
final class Brain {
    enum Status: Equatable { case off, locked, starting, ready, busy, failed(String) }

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
    var onLocalRequest: ((String, String) -> String?)?
    /// The extension asks you something (id, title, message).
    var onConfirm: ((String, String, String) -> Void)?

    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var replyStarted = false
    private var replyError: String?
    private var nextID = 0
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

    private let readKey: (Bool) -> BrainConfig.SavedKey
    private var pendingStart: UUID?
    private(set) var keyHint = ""

    init(readKey: @escaping (Bool) -> BrainConfig.SavedKey = BrainConfig.loadKey) {
        self.readKey = readKey
    }

    /// A Keychain prompt can stay open indefinitely. Keep the menu and local
    /// tools responsive and discard late replies after stop or restart.
    func start(fake: Bool = false, allowInteraction: Bool = false) {
        guard process == nil, pendingStart == nil else { return }
        self.fake = fake
        stopping = false
        if fake {
            launch(key: nil)
            return
        }
        let request = UUID()
        pendingStart = request
        status = .starting
        DispatchQueue.global(qos: .userInitiated).async { [weak self, readKey] in
            let result = readKey(allowInteraction)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingStart == request else { return }
                self.pendingStart = nil
                self.keyHint = ""
                switch result {
                case .missing: self.status = .off
                case .unavailable: self.status = .locked
                case .found(let key):
                    self.keyHint = "已保存在钥匙串：\(key.prefix(5))…\(key.suffix(4))"
                    self.launch(key: key)
                }
            }
        }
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
                     : ["--provider", "deepseek", "--model", "deepseek-flash", "--thinking", "off"]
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
        if let key = key { env["DEEPSEEK_API_KEY"] = key }

        let p = Process()
        p.executableURL = pi
        p.arguments = args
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
                BrainLog.write("stderr: " + String(decoding: data.prefix(2000), as: UTF8.self))
            }
        }
        errReader.name = "pet-brain-stderr"
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.ended(proc, code: proc.terminationStatus) }
        }
        do {
            try p.run()
        } catch {
            status = .failed("启动不了 pi：\(error.localizedDescription)")
            return
        }
        process = p
        pid = p.processIdentifier
        stdin = inPipe.fileHandleForWriting
        bytesIn = 0
        linesLogged = 0
        outReader.start()
        errReader.start()
        status = .starting
        BrainLog.write("started \(pi.path) pid=\(p.processIdentifier) fake=\(fake) continue=\(sameDay) files=\(brainFiles.path)")
        send(["type": "get_state"])
        // Pi answers get_state within a second; if it does not, say so instead of "starting" forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self = self, self.process === p, self.status == .starting else { return }
            BrainLog.write("no answer to get_state after 20 s: running=\(p.isRunning) bytesIn=\(self.bytesIn)")
            self.status = .failed("pi 启动后没有回应（详情见 ~/.dustkeeper-pet/brain/brain.log）")
        }
    }

    func stop() {
        pendingStart = nil
        keyHint = ""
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
        pendingStart = nil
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
    func ask(_ text: String) -> Bool {
        guard status == .ready, !BrainConfig.overBudget || fake else { return false }
        status = .busy
        replyStarted = false
        replyError = nil
        if sessionDay != Life.today() || resetContext {
            resetContext = false
            sessionDay = Life.today()
            pendingPrompt = text
            send(["type": "new_session"])
        } else {
            send(["type": "prompt", "message": text])
        }
        return true
    }

    func abort() { send(["type": "abort"]) }

    func answerConfirm(id: String, yes: Bool) {
        send(["type": "extension_ui_response", "id": id, "confirmed": yes])
    }

    private var pendingPrompt: String?

    func forgetContext() {
        UserDefaults.standard.removeObject(forKey: dayKey)
        resetContext = true
        if status == .busy { abort() }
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
                BrainLog.write("out: " + String(decoding: line.prefix(200), as: UTF8.self))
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
            if cmd == "new_session", let text = pendingPrompt {
                pendingPrompt = nil
                if ok, !resetContext {
                    send(["type": "prompt", "message": text])
                } else {
                    resetContext = true
                    finishReply(error: "会话更新中，请再说一次")
                }
            } else if cmd == "get_state" && ok {
                restarts = 0
                status = .ready
            } else if cmd == "prompt" && !ok {
                BrainLog.write("prompt rejected: \(m["error"] ?? "?")")
                finishReply(error: (m["error"] as? String) ?? "大脑没接住这句话")
            } else if !ok {
                BrainLog.write("command \(cmd) failed: \(m["error"] ?? "?")")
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
               let total = (cost["total"] as? NSNumber)?.doubleValue, total > 0, !fake {
                BrainConfig.addSpent(total) // the stand-in test model costs nothing
            }
            if (msg["stopReason"] as? String) == "error" {
                replyError = (msg["errorMessage"] as? String) ?? "大脑出错了"
            }
        case "tool_execution_start":
            let name = m["toolName"] as? String ?? ""
            onTool?(name, m["args"] as? [String: Any] ?? [:])
        case "tool_execution_end":
            let name = m["toolName"] as? String ?? ""
            let details = (m["result"] as? [String: Any])?["details"] as? [String: Any] ?? [:]
            // A tool that asks the model by itself (pet_search) says what that cost.
            if let usd = (details["usd"] as? NSNumber)?.doubleValue, usd > 0, usd < 1, !fake {
                BrainConfig.addSpent(usd)
            }
            onToolEnd?(name, details)
        case "agent_settled":
            finishReply(error: replyError)
        case "extension_ui_request":
            let method = m["method"] as? String ?? ""
            let id = m["id"] as? String ?? ""
            if method == "confirm" {
                onConfirm?(id, m["title"] as? String ?? "", m["message"] as? String ?? "")
            } else if method == "input", !resetContext,
                      let value = onLocalRequest?(m["title"] as? String ?? "", m["placeholder"] as? String ?? "") {
                send(["type": "extension_ui_response", "id": id, "value": value])
            } else if ["select", "input", "editor"].contains(method) {
                send(["type": "extension_ui_response", "id": id, "cancelled": true])
            }
        case "extension_error":
            BrainLog.write("extension error: \(m["event"] ?? "?") \(m["error"] ?? "?")")
        case "auto_retry_end":
            if (m["success"] as? Bool) == false { replyError = (m["finalError"] as? String) ?? replyError }
        default:
            break
        }
    }

    private func finishReply(error: String?) {
        if let e = error { BrainLog.write("reply error: \(e)") }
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
