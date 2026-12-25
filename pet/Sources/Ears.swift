import AVFoundation
import Foundation

/// Her ears: the microphone, and speech to text on this Mac with Qwen3-ASR-0.6B
/// (open sourced by Alibaba's Qwen team, Apache 2.0) through sherpa-onnx (Apache
/// 2.0). Nothing leaves the Mac and it costs nothing; the model (about 1 GB) is
/// downloaded once, when you first want to talk to her.
///
/// The build links sherpa-onnx when it could fetch it (SHERPA is then defined);
/// without it she has no ears and you type.
final class Ears: NSObject, URLSessionDownloadDelegate {
    static let shared = Ears()

    enum End { case pause, clicked, long, nothing, failed }

    static let modelName = "sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
    static let modelURL = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/\(modelName).tar.bz2")!
    static var dir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dustkeeper-pet/asr", isDirectory: true) }
    static var modelDir: URL { dir.appendingPathComponent(modelName, isDirectory: true) }

    /// This build can hear: sherpa-onnx is linked in (weakly) and its library loaded.
    static var available: Bool {
        #if SHERPA
        return dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SherpaOnnxCreateOfflineRecognizer") != nil // RTLD_DEFAULT
        #else
        return false
        #endif
    }

    var modelReady: Bool {
        let fm = FileManager.default
        return ["conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx", "tokenizer/vocab.json"]
            .allSatisfy { fm.fileExists(atPath: Self.modelDir.appendingPathComponent($0).path) }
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
            // The test recordings are not needed.
            try? FileManager.default.removeItem(at: Self.modelDir.appendingPathComponent("test_wavs"))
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

    // MARK: - the microphone

    /// You have let her use the microphone.
    var micAllowed: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    func requestMic(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    private let engine = AVAudioEngine()
    private(set) var listening = false
    private var samples: [Float] = []
    private var onEnd: (([Float], End) -> Void)?
    private var elapsed = 0.0, quietFor = 0.0
    private var noise: Float = 0.01
    private var heardSpeech = false
    /// How long she waits for you to start talking.
    private var patience: Double = 7

    private var listeningSession = 0

    /// Listen until you pause after speaking (about a second), you click her,
    /// 30 seconds pass, or nothing is said for `patience` seconds. 16 kHz mono.
    func listen(patience: Double = 7, onEnd: @escaping ([Float], End) -> Void) throws {
        guard !listening else { return }
        listeningSession += 1
        let token = listeningSession
        self.patience = patience
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: from, to: to) else {
            throw NSError(domain: "Ears", code: 1)
        }
        samples = []
        samples.reserveCapacity(16_000 * 10)
        elapsed = 0
        quietFor = 0
        noise = 0.01
        heardSpeech = false
        self.onEnd = onEnd
        input.installTap(onBus: 0, bufferSize: 4096, format: from) { [weak self] buf, _ in
            let cap = AVAudioFrameCount(Double(buf.frameLength) * 16_000 / from.sampleRate + 64)
            guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: cap) else { return }
            var given = false
            var err: NSError?
            _ = conv.convert(to: out, error: &err) { _, status in
                if given {
                    status.pointee = .noDataNow
                    return nil
                }
                given = true
                status.pointee = .haveData
                return buf
            }
            guard out.frameLength > 0, let ch = out.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
            DispatchQueue.main.async {
                guard self?.listeningSession == token else { return }
                self?.took(chunk)
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.onEnd = nil
            throw error
        }
        listening = true
        // Loading the model takes a moment: do it while you speak.
        warmUp()
    }

    /// You clicked her: that is the end of what you said.
    func stop() { finish(.clicked) }

    func cancel() {
        onEnd = nil
        finish(.nothing)
    }

    private func took(_ chunk: [Float]) {
        guard listening, !chunk.isEmpty else { return }
        samples += chunk
        let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
        let dt = Double(chunk.count) / 16_000
        elapsed += dt
        // The room's own noise, learnt from the quiet bits.
        if elapsed < 0.4 { noise = max(0.004, min(noise, rms)) }
        let speech = rms > max(0.012, noise * 2.8)
        if speech {
            heardSpeech = true
            quietFor = 0
        } else {
            quietFor += dt
            if elapsed >= 0.4 { noise = noise * 0.97 + rms * 0.03 }
        }
        if heardSpeech && quietFor > 1.1 { finish(.pause) }
        else if !heardSpeech && elapsed > patience { finish(.nothing) }
        else if elapsed > 30 { finish(.long) }
    }

    private func finish(_ why: End) {
        guard listening else { return }
        listening = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let got = samples
        samples = []
        let done = onEnd
        onEnd = nil
        unloadLater()
        done?(got, heardSpeech ? why : .nothing)
    }

    // MARK: - speech to text

    private let queue = DispatchQueue(label: "dustkeeper.ears", qos: .userInitiated)
    private var unload: DispatchWorkItem?
    #if SHERPA
    private var recognizer: OpaquePointer?
    #endif

    /// Load the model (on her own queue), if it is not loaded.
    func warmUp() {
        #if SHERPA
        guard Self.available, modelReady else { return }
        unloadLater()
        queue.async { [weak self] in
            guard let self = self, self.recognizer == nil else { return }
            self.recognizer = self.makeRecognizer()
        }
        #endif
    }

    /// What was said, or nil.
    func transcribe(_ audio: [Float], done: @escaping (String?) -> Void) {
        #if SHERPA
        guard Self.available else { done(nil); return }
        unload?.cancel()
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.recognizer == nil { self.recognizer = self.makeRecognizer() }
            var text: String?
            if let rec = self.recognizer, let stream = SherpaOnnxCreateOfflineStream(rec) {
                audio.withUnsafeBufferPointer { b in
                    SherpaOnnxAcceptWaveformOffline(stream, 16_000, b.baseAddress, Int32(b.count))
                }
                SherpaOnnxDecodeOfflineStream(rec, stream)
                if let r = SherpaOnnxGetOfflineStreamResult(stream) {
                    if let t = r.pointee.text { text = String(cString: t) }
                    SherpaOnnxDestroyOfflineRecognizerResult(r)
                }
                SherpaOnnxDestroyOfflineStream(stream)
            }
            DispatchQueue.main.async {
                done(text.map(Self.tidy))
                self.unloadLater()
            }
        }
        #else
        done(nil)
        #endif
    }

    /// The model takes about a gigabyte of memory: let it go when she has not
    /// listened for a few minutes (loading it again takes a second or two).
    private func unloadLater() {
        #if SHERPA
        unload?.cancel()
        let w = DispatchWorkItem { [weak self] in
            self?.queue.async {
                guard let self = self, let r = self.recognizer else { return }
                SherpaOnnxDestroyOfflineRecognizer(r)
                self.recognizer = nil
            }
        }
        unload = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 240, execute: w)
        #endif
    }

    /// The model may say which language it heard before the text ("language Chinese<asr_text>…").
    private static func tidy(_ s: String) -> String {
        var t = s
        if let r = t.range(of: "<asr_text>") { t = String(t[r.upperBound...]) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #if SHERPA
    private func makeRecognizer() -> OpaquePointer? {
        let d = Self.modelDir.path
        var keep: [UnsafeMutablePointer<CChar>] = []
        defer { keep.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar>? {
            guard let p = strdup(s) else { return nil }
            keep.append(p)
            return UnsafePointer(p)
        }
        var cfg = SherpaOnnxOfflineRecognizerConfig()
        cfg.feat_config.sample_rate = 16_000
        cfg.feat_config.feature_dim = 80
        cfg.model_config.qwen3_asr.conv_frontend = c(d + "/conv_frontend.onnx")
        cfg.model_config.qwen3_asr.encoder = c(d + "/encoder.int8.onnx")
        cfg.model_config.qwen3_asr.decoder = c(d + "/decoder.int8.onnx")
        cfg.model_config.qwen3_asr.tokenizer = c(d + "/tokenizer")
        cfg.model_config.qwen3_asr.max_new_tokens = 256
        cfg.model_config.num_threads = Int32(max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
        cfg.model_config.provider = c("cpu")
        cfg.decoding_method = c("greedy_search")
        return SherpaOnnxCreateOfflineRecognizer(&cfg)
    }
    #endif
}
