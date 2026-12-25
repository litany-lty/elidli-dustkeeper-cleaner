import AVFoundation
import CoreAudio
import Foundation

/// Her mouth: she says things out loud, on this Mac, with Kokoro v1.1-zh
/// (82M parameters, Apache 2.0; 55 Chinese female voices) through sherpa-onnx
/// (Apache 2.0), the same library as her ears. Nothing leaves the Mac and it
/// costs nothing; the model (about 140 MB) is downloaded once, when you let her speak.
final class Mouth: NSObject, URLSessionDownloadDelegate {
    static let shared = Mouth()

    /// off: silent (the little "pi-pu" blips as before); replies: when she
    /// answers you, reminds you or tells you about your day; all: everything she says.
    enum Mode: String { case off, replies, all }

    /// How much a line wants to be said out loud.
    enum Level {
        /// Never (your own words echoed back, error text).
        case never
        /// Small talk: only when everything she says is read out, you are here and not busy.
        case chatter
        /// Her answer to you.
        case reply
        /// Reminders and today's plan: the reason to have a voice at all.
        case alert

        /// A line does not cut off one that matters more.
        var rank: Int {
            switch self {
            case .never: return 0
            case .chatter: return 1
            case .reply: return 2
            case .alert: return 3
            }
        }
    }

    /// The voice window is open: she keeps her small talk to herself.
    var studioOpen = false

    static let modelName = "kokoro-int8-multi-lang-v1_1"
    static let modelURL = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/\(modelName).tar.bz2")!
    static var dir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dustkeeper-pet/tts", isDirectory: true) }
    static var modelDir: URL { dir.appendingPathComponent(modelName, isDirectory: true) }

    /// The model's Chinese female voices (speaker ids; 0–2 are English, 58+ male).
    static let voices = Array(3...57)
    /// Where her own mixed voice goes, in her copy of the voices file
    /// (speaker 102, a male voice she never uses).
    static let mixSlot = 102

    /// How she sounds: one voice (or a mix of two), and how it is played back.
    struct Tone: Equatable {
        var voice: Int
        /// A second voice mixed in: a voice of her own.
        var mix: Int?
        /// How much of `voice` is in the mix (0.2…0.8).
        var share: Double
        /// Played back higher (+) or lower (−), in cents.
        var pitch: Int
        var speed: Double
    }

    // MARK: - settings

    private static let d = UserDefaults.standard
    static var mode: Mode {
        get { Mode(rawValue: d.string(forKey: "mouth.mode") ?? "") ?? .off }
        set { d.set(newValue.rawValue, forKey: "mouth.mode") }
    }
    static var voice: Int {
        get { let v = d.integer(forKey: "mouth.voice"); return voices.contains(v) ? v : voices[0] }
        set { d.set(newValue, forKey: "mouth.voice") }
    }
    static var mix: Int? {
        get { let v = d.integer(forKey: "mouth.mix"); return voices.contains(v) ? v : nil }
        set { d.set(newValue ?? 0, forKey: "mouth.mix") }
    }
    static var share: Double {
        get { let v = d.double(forKey: "mouth.share"); return v > 0 ? min(0.8, max(0.2, v)) : 0.5 }
        set { d.set(newValue, forKey: "mouth.share") }
    }
    /// Cents; a little higher by default, like a small girl.
    static var pitch: Int {
        get {
            if let p = d.object(forKey: "mouth.pitch") as? Int { return p }
            return (d.object(forKey: "mouth.cute") as? Bool) == false ? 0 : 160
        }
        set { d.set(newValue, forKey: "mouth.pitch") }
    }
    static var speed: Double {
        get {
            let v = d.double(forKey: "mouth.speed")
            return v > 0 ? v : (d.bool(forKey: "mouth.fast") ? 1.15 : 1.0)
        }
        set { d.set(newValue, forKey: "mouth.speed") }
    }
    /// 0.3…1.0 of the system volume.
    static var volume: Double {
        get { let v = d.double(forKey: "mouth.volume"); return v > 0 ? min(1, max(0.3, v)) : 0.95 }
        set { d.set(newValue, forKey: "mouth.volume") }
    }
    static var cute: Bool {
        get { pitch > 0 }
        set { pitch = newValue ? 160 : 0 }
    }
    static var fast: Bool {
        get { speed >= 1.1 }
        set { speed = newValue ? 1.15 : 1.0 }
    }
    static var tone: Tone {
        get { Tone(voice: voice, mix: mix, share: share, pitch: pitch, speed: speed) }
        set {
            voice = newValue.voice
            mix = newValue.mix
            share = newValue.share
            pitch = newValue.pitch
            speed = newValue.speed
        }
    }
    /// She asked once whether she may speak (after you first talked to her by voice).
    static var offered: Bool {
        get { d.bool(forKey: "mouth.offered") }
        set { d.set(newValue, forKey: "mouth.offered") }
    }

    /// This build can speak: sherpa-onnx is linked in (weakly) and loaded.
    static var available: Bool {
        #if SHERPA
        return dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SherpaOnnxCreateOfflineTts") != nil // RTLD_DEFAULT
        #else
        return false
        #endif
    }

    private var modelFile: URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.modelDir.path)) ?? []
        return names.filter { $0.hasPrefix("model") && $0.hasSuffix(".onnx") }.sorted().first
            .map { Self.modelDir.appendingPathComponent($0) }
    }

    var modelReady: Bool {
        let fm = FileManager.default
        return modelFile != nil && ["voices.bin", "tokens.txt"]
            .allSatisfy { fm.fileExists(atPath: Self.modelDir.appendingPathComponent($0).path) }
    }

    /// Downloaded, and this build can use it.
    var installed: Bool { Self.available && modelReady }
    /// Installed and switched on.
    var ready: Bool { Self.mode != .off && installed }

    /// Another app is using the microphone right now (a call or a meeting):
    /// she does not talk over it. Asks Core Audio whether the default input
    /// device is running; needs no permission and records nothing.
    static var micInUse: Bool {
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr,
              dev != 0 else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    // MARK: - the model, downloaded once

    private(set) var downloading = false
    private var onProgress: ((Double) -> Void)?
    private var onDownloaded: ((Bool) -> Void)?
    private var session: URLSession?

    func download(progress: @escaping (Double) -> Void, done: @escaping (Bool) -> Void) {
        guard !downloading else { return }
        downloading = true
        onProgress = progress
        onDownloaded = done
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        session = s
        s.downloadTask(with: Self.modelURL).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file goes away when this returns: move it first.
        let archive = Self.dir.appendingPathComponent("model.tar.bz2")
        try? FileManager.default.removeItem(at: archive)
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, (try? FileManager.default.moveItem(at: location, to: archive)) != nil else {
            finishDownload(false)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xjf", archive.path, "-C", Self.dir.path]
            do {
                try tar.run()
                tar.waitUntilExit()
            } catch {}
            try? FileManager.default.removeItem(at: archive)
            // espeak-ng's data (GPL-3.0) comes in the archive but sherpa-onnx 2.x no longer reads it.
            try? FileManager.default.removeItem(at: Self.modelDir.appendingPathComponent("espeak-ng-data"))
            DispatchQueue.main.async { self.finishDownload(self.modelReady) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { finishDownload(false) }
    }

    private func finishDownload(_ ok: Bool) {
        guard downloading else { return }
        downloading = false
        session?.finishTasksAndInvalidate()
        session = nil
        let done = onDownloaded
        onDownloaded = nil
        onProgress = nil
        done?(ok)
    }

    // MARK: - speaking

    private let queue = DispatchQueue(label: "dustkeeper.mouth", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let shifter = AVAudioUnitTimePitch()
    /// The mix now in her copy of the voices file (and in the loaded model).
    private var blendLoaded: String?
    private var mineURL: URL { Self.dir.appendingPathComponent("voices-mine.bin") }
    private var wiredFormat: AVAudioFormat?
    /// hush() starts a new epoch: lines of an older one are dropped.
    private var epoch = 0
    private let epochLock = NSLock()
    private var pending = 0
    private var sleepWork: DispatchWorkItem?
    private var unload: DispatchWorkItem?
    #if SHERPA
    private var tts: OpaquePointer?
    #endif

    /// Lines being made or played right now.
    var speaking: Bool { pending > 0 }
    /// She starts / stops speaking (main thread).
    var onSpeaking: ((Bool) -> Void)?

    private var currentEpoch: Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        return epoch
    }

    /// Says a line after what she is already saying. False if she cannot
    /// (not installed, switched off, or nothing to say out loud). `anyway`:
    /// even when switched off (trying voices). `done`: after it has been heard.
    @discardableResult
    func say(_ text: String, tone: Tone? = nil, anyway: Bool = false, done: (() -> Void)? = nil) -> Bool {
        #if SHERPA
        guard anyway ? installed : (ready && SFX.on) else { return false }
        let line = Self.speakable(text)
        guard line.contains(where: { $0.isLetter }) else { return false }
        unload?.cancel()
        sleepWork?.cancel()
        let e = currentEpoch
        let t = tone ?? Self.tone
        setPending(pending + 1)
        queue.async { [weak self] in
            guard let self = self else { return }
            let buf = self.currentEpoch == e ? self.synth(line, tone: t) : nil
            DispatchQueue.main.async { self.play(buf, pitch: t.pitch, epoch: e, done: done) }
        }
        return true
        #else
        return false
        #endif
    }

    /// Stops talking now (you clicked her, she listens to you, or something newer to say).
    func hush() {
        epochLock.lock()
        epoch += 1
        epochLock.unlock()
        if player.engine != nil { player.stop() }
        setPending(0)
        sleepLater()
    }

    /// Load the model while you are still talking to her.
    func warmUp() {
        #if SHERPA
        guard ready, SFX.on else { return }
        sleepLater()
        queue.async { [weak self] in
            guard let self = self, self.tts == nil else { return }
            self.tts = self.makeTts()
        }
        #endif
    }

    private func setPending(_ n: Int) {
        let was = speaking
        pending = max(0, n)
        if was != speaking { onSpeaking?(speaking) }
    }

    private func play(_ buf: AVAudioPCMBuffer?, pitch cents: Int, epoch e: Int, done: (() -> Void)?) {
        guard e == currentEpoch else { return } // hushed meanwhile: hush() already reset the count
        guard let buf = buf else {
            setPending(pending - 1)
            sleepLater()
            done?()
            return
        }
        if wiredFormat == nil || wiredFormat != buf.format {
            if wiredFormat == nil {
                engine.attach(player)
                engine.attach(shifter)
            } else {
                engine.disconnectNodeOutput(player)
                engine.disconnectNodeOutput(shifter)
            }
            engine.connect(player, to: shifter, format: buf.format)
            engine.connect(shifter, to: engine.mainMixerNode, format: buf.format)
            wiredFormat = buf.format
        }
        shifter.pitch = Float(max(-1200, min(1200, cents)))
        shifter.rate = 1
        player.volume = Float(Self.volume)
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                setPending(pending - 1)
                sleepLater()
                done?()
                return
            }
        }
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, e == self.currentEpoch else { return }
                self.setPending(self.pending - 1)
                self.sleepLater()
                done?()
            }
        }
        if !player.isPlaying { player.play() }
    }

    /// Let the audio hardware sleep when she is quiet, and the model go after a while.
    private func sleepLater() {
        guard !speaking else { return }
        sleepWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.speaking else { return }
            if self.player.engine != nil { self.player.stop() }
            self.engine.stop()
        }
        sleepWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
        #if SHERPA
        unload?.cancel()
        let u = DispatchWorkItem { [weak self] in
            self?.queue.async {
                guard let self = self, let t = self.tts else { return }
                SherpaOnnxDestroyOfflineTts(t)
                self.tts = nil
            }
        }
        unload = u
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: u)
        #endif
    }

    #if SHERPA
    /// One line to audio (on her queue).
    private func synth(_ text: String, tone: Tone) -> AVAudioPCMBuffer? {
        if let m = tone.mix {
            // Her own voice: the two voices mixed into her copy of the voices file.
            let key = "\(tone.voice)+\(m)@\(Int((tone.share * 100).rounded()))"
            if key != blendLoaded {
                guard writeBlend(tone.voice, m, tone.share) else { return nil }
                if let t = tts { SherpaOnnxDestroyOfflineTts(t) }
                tts = nil
                blendLoaded = key
            }
        }
        if tts == nil { tts = makeTts() }
        guard let tts = tts else { return nil }
        var gen = SherpaOnnxGenerationConfig()
        gen.sid = Int32(tone.mix == nil ? tone.voice : Self.mixSlot)
        gen.speed = Float(max(0.6, min(1.6, tone.speed)))
        gen.silence_scale = 0.2
        guard let a = text.withCString({ SherpaOnnxOfflineTtsGenerateWithConfig(tts, $0, &gen, nil, nil) }) else { return nil }
        defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(a) }
        let n = Int(a.pointee.n)
        let rate = Double(a.pointee.sample_rate)
        guard n > 0, rate > 0, let src = a.pointee.samples,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)),
              let dst = buf.floatChannelData?[0] else { return nil }
        memcpy(dst, src, n * MemoryLayout<Float>.size)
        buf.frameLength = AVAudioFrameCount(n)
        return buf
    }

    /// Voices are stored one after another, 510 × 256 floats each: the mix of
    /// two goes into the slot of a voice she never uses, in her own copy.
    private func writeBlend(_ a: Int, _ b: Int, _ share: Double) -> Bool {
        let src = Self.modelDir.appendingPathComponent("voices.bin")
        let fm = FileManager.default
        let one = 510 * 256 * MemoryLayout<Float>.size
        if !fm.fileExists(atPath: mineURL.path) {
            do { try fm.copyItem(at: src, to: mineURL) } catch { return false }
        }
        guard let r = try? FileHandle(forReadingFrom: src), let w = try? FileHandle(forWritingTo: mineURL) else { return false }
        defer {
            try? r.close()
            try? w.close()
        }
        func voice(_ i: Int) -> [Float]? {
            guard (try? r.seek(toOffset: UInt64(i * one))) != nil,
                  let d = try? r.read(upToCount: one), d.count == one else { return nil }
            return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        guard let x = voice(a), let y = voice(b) else { return false }
        let s = Float(min(0.8, max(0.2, share)))
        var mixed = [Float](repeating: 0, count: x.count)
        for i in 0..<x.count { mixed[i] = s * x[i] + (1 - s) * y[i] }
        let data = mixed.withUnsafeBufferPointer { Data(buffer: $0) }
        do {
            try w.seek(toOffset: UInt64(Self.mixSlot * one))
            try w.write(contentsOf: data)
        } catch {
            return false
        }
        return true
    }

    private func makeTts() -> OpaquePointer? {
        guard let model = modelFile else { return nil }
        let dir = Self.modelDir
        let fm = FileManager.default
        var keep: [UnsafeMutablePointer<CChar>] = []
        defer { keep.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar>? {
            guard let p = strdup(s) else { return nil }
            keep.append(p)
            return UnsafePointer(p)
        }
        // American English words, then Chinese (the model reads both).
        let lexicons = ["lexicon-us-en.txt", "lexicon-zh.txt"].map { dir.appendingPathComponent($0).path }
            .filter { fm.fileExists(atPath: $0) }
        // Her copy of the voices (with her own mix in it), once there is one.
        let voices = fm.fileExists(atPath: mineURL.path) ? mineURL : dir.appendingPathComponent("voices.bin")
        var cfg = SherpaOnnxOfflineTtsConfig()
        cfg.model.kokoro.model = c(model.path)
        cfg.model.kokoro.voices = c(voices.path)
        cfg.model.kokoro.tokens = c(dir.appendingPathComponent("tokens.txt").path)
        cfg.model.kokoro.lexicon = c(lexicons.joined(separator: ","))
        cfg.model.kokoro.length_scale = 1
        let dict = dir.appendingPathComponent("dict")
        if fm.fileExists(atPath: dict.path) { cfg.model.kokoro.dict_dir = c(dict.path) }
        cfg.model.num_threads = Int32(max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
        cfg.model.provider = c("cpu")
        cfg.max_num_sentences = 1
        cfg.silence_scale = 0.2
        return SherpaOnnxCreateOfflineTts(&cfg)
    }
    #endif

    /// For the round-trip check in the debug channel: the line as audio (16 kHz mono), on her queue.
    func render16k(_ text: String, done: @escaping ([Float]?) -> Void) {
        #if SHERPA
        guard Self.available, modelReady else { done(nil); return }
        let line = Self.speakable(text), tone = Self.tone
        queue.async { [weak self] in
            guard let self = self, let buf = self.synth(line, tone: tone),
                  let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
                  let conv = AVAudioConverter(from: buf.format, to: to),
                  let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * 16_000 / buf.format.sampleRate + 64)) else {
                DispatchQueue.main.async { done(nil) }
                return
            }
            var given = false
            var err: NSError?
            _ = conv.convert(to: out, error: &err) { _, status in
                if given { status.pointee = .endOfStream; return nil }
                given = true
                status.pointee = .haveData
                return buf
            }
            let ch = out.floatChannelData?[0]
            let samples = ch.map { Array(UnsafeBufferPointer(start: $0, count: Int(out.frameLength))) }
            DispatchQueue.main.async { done(samples) }
        }
        #else
        done(nil)
        #endif
    }

    // MARK: - what goes out loud

    /// Her words as they should sound: no （actions）, no [tags], no emoji;
    /// numbers, times, temperatures and percentages read the Chinese way.
    static func speakable(_ s: String) -> String {
        var t = ""
        var depth = 0
        for ch in s {
            if ch == "（" || ch == "(" { depth += 1; continue }
            if ch == "）" || ch == ")" { depth = max(0, depth - 1); continue }
            if depth == 0 { t.append(ch) }
        }
        t = sub(t, #"[\[［][^\]］]{0,30}[\]］]"#) { _ in "" }
        t = t.replacingOccurrences(of: "°C", with: "度").replacingOccurrences(of: "℃", with: "度")
            .replacingOccurrences(of: "°", with: "度")
        t = englishWords(t)
        t = readNumbers(t)
        var out = ""
        for ch in t {
            if ch.isLetter || ch == " " {
                out.append(ch)
            } else if "，,、；;：:".contains(ch) {
                out.append("，")
            } else if "。.！!？?".contains(ch) {
                out.append(ch == "!" ? "！" : ch == "?" ? "？" : ch == "." ? "。" : ch)
            } else if "～~…\n—-".contains(ch) {
                out.append("，")
            } else if ch == "'" {
                out.append(ch) // English: don't, it's
            }
            // everything else (emoji, symbols, quotes, brackets) is not said
        }
        out = sub(out, #"\s+"#) { _ in " " }
        out = sub(out, #"[，]{2,}"#) { _ in "，" }
        out = sub(out, #"[，\s]+([。！？])"#) { m in m[1] }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "， ").union(.whitespacesAndNewlines))
    }

    /// Words the model reads oddly or not at all, the way people here say them.
    private static let sayAs: [String: String] = [
        "python": "派森", "deepseek": "Deep Seek", "github": "Git Hub", "chatgpt": "Chat G P T",
        "claude": "克劳德", "qwen": "千问", "kokoro": "Ko Ko Ro", "wifi": "Wi Fi", "macbook": "Mac Book",
        "iphone": "I Phone", "ipad": "I Pad", "macos": "Mac O S", "ios": "I O S", "youtube": "You Tube",
        "bilibili": "B站", "workbuddy": "Work Buddy", "dustkeeper": "Dust Keeper",
    ]

    /// English as she can say it: known words, units after numbers, CamelCase
    /// split into words the dictionary has, short capitals spelled out, emoticons dropped.
    static func englishWords(_ s: String) -> String {
        var t = s
        // Emoticons and internet laughs.
        t = sub(t, #"(?i)\b(QAQ|TAT|QwQ|OvO|owo|uwu|orz|xd|T_T|\^_\^)\b"#) { _ in "" }
        t = sub(t, #"(?i)\bh{3,}\b"#) { _ in "哈哈哈" }
        t = sub(t, #"(?i)\bw{3,}\b"#) { _ in "" }
        // Sizes after numbers: 2.6 GB → 2.6G, 300MB → 300兆.
        t = sub(t, #"(\d)\s*([KMGT])B\b"#) { m in m[1] + (m[2] == "M" ? "兆" : m[2]) }
        // Known words (any case).
        t = sub(t, #"[A-Za-z][A-Za-z0-9]*"#) { m in
            if let v = sayAs[m[0].lowercased()] { return v }
            var w = m[0]
            // CamelCase → words: WorkBuddy → Work Buddy, iPhone → i Phone.
            w = sub(w, #"([a-z])([A-Z])"#) { g in g[1] + " " + g[2] }
            // Short all-capital words not commonly read as words: spell them (PDF → P D F).
            w = sub(w, #"\b[A-Z]{2,5}\b"#) { g in ["OK", "AI"].contains(g[0]) ? g[0] : g[0].map(String.init).joined(separator: " ") }
            return w
        }
        return t
    }

    private static let digit = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]

    private static func digits(_ s: String) -> String {
        String(s.compactMap { $0.wholeNumberValue }.map { digit[$0] }.joined())
    }

    /// 0…99 999 999 the way it is said: 二十、一百零五、三万两千.
    static func chinese(_ n: Int) -> String {
        if n < 0 { return "负" + chinese(-n) }
        if n < 10 { return digit[n] }
        if n < 20 { return "十" + (n % 10 == 0 ? "" : digit[n % 10]) }
        func small(_ n: Int) -> String { // 0..<10000
            let units = ["千", "百", "十", ""]
            let ds = [n / 1000, n / 100 % 10, n / 10 % 10, n % 10]
            var s = ""
            var zero = false
            for (i, v) in ds.enumerated() {
                if v == 0 {
                    if !s.isEmpty { zero = true }
                    continue
                }
                if zero { s += "零"; zero = false }
                s += (v == 2 && i < 2 && s.isEmpty ? "两" : digit[v]) + units[i]
            }
            return s
        }
        if n < 10_000 { return small(n) }
        if n >= 100_000_000 { return digits(String(n)) }
        let hi = n / 10_000, lo = n % 10_000
        var s = small(hi) + "万"
        if lo > 0 { s += (lo < 1000 ? "零" : "") + small(lo) }
        return s
    }

    private static func number(_ s: String) -> String {
        let parts = s.split(separator: ".", maxSplits: 1).map(String.init)
        guard let whole = Int(parts[0]) else { return digits(s) }
        var r = parts[0].count > 9 ? digits(parts[0]) : chinese(whole)
        if parts.count > 1, !parts[1].isEmpty { r += "点" + digits(parts[1]) }
        return r
    }

    static func readNumbers(_ s: String) -> String {
        var t = s
        // 2026-12-11、2026/12/11、2026.12.11 → 二零二六年十二月十一日
        t = sub(t, #"(?<!\d)(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?!\d)"#) { m in
            digits(m[1]) + "年" + chinese(Int(m[2]) ?? 0) + "月" + chinese(Int(m[3]) ?? 0) + "日"
        }
        // 15:30 → 十五点半；9:05 → 九点零五分
        t = sub(t, #"(?<!\d)(\d{1,2})[:：](\d{2})(?!\d)"#) { m in
            let h = Int(m[1]) ?? 0, mm = Int(m[2]) ?? 0
            if mm == 0 { return chinese(h) + "点" }
            if mm == 30 { return chinese(h) + "点半" }
            return chinese(h) + "点" + (mm < 10 ? "零" + digit[mm] : chinese(mm)) + "分"
        }
        // -3 到 4 度、-8~-2℃、最低−3度
        t = sub(t, #"(?<![0-9.])[-−](\d+(?:\.\d+)?)(?=\s*(?:[到至~～–—-]\s*[-−]?\d+(?:\.\d+)?\s*)?(?:度|℃|°C))"#) { m in
            "零下" + number(m[1])
        }
        t = sub(t, #"(?<=[零一二三四五六七八九十百])\s*[~～\-–—至]\s*(?=零下|\d)"#) { _ in "到" }
        // 8~14、8-14、8–14 → 8到14
        t = sub(t, #"(\d+(?:\.\d+)?)\s*[~～\-–—至]\s*(\d+(?:\.\d+)?)"#) { m in m[1] + "到" + m[2] }
        // 30% → 百分之三十
        t = sub(t, #"(\d+(?:\.\d+)?)\s*[%％]"#) { m in "百分之" + number(m[1]) }
        // 2026年 → 二零二六年
        t = sub(t, #"(\d{4})(?=\s*年)"#) { m in digits(m[1]) }
        // phone numbers and other long digit strings: one by one
        t = sub(t, #"\d{5,}"#) { m in m[0].count >= 7 || m[0].hasPrefix("0") ? digits(m[0]) : number(m[0]) }
        // the rest
        t = sub(t, #"\d+(?:\.\d+)?"#) { m in number(m[0]) }
        return t
    }

    /// Regex replace with a function of the groups (whole match is m[0]).
    private static func sub(_ s: String, _ pattern: String, _ f: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            var groups: [String] = []
            for i in 0..<m.numberOfRanges {
                let r = m.range(at: i)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            out += f(groups)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}
