import AVFoundation
import Foundation

/// Her voice: tiny synthesized sounds instead of system beeps.
/// Talking is a soft "pi-pu-pa" blip per syllable (like animal villagers),
/// and a few one-off sounds for eating, petting, landing and so on.
/// Everything is generated in code, so there are no sound files to license.
final class Voice {
    static let shared = Voice()

    enum Tone { case normal, happy, sad, angry, sleepy }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let rate: Double = 44100
    private lazy var format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    private var attached = false
    private var broken = false
    private var stopWork: DispatchWorkItem?
    private var cache: [String: AVAudioPCMBuffer] = [:]
    private var lastBlip = Date.distantPast

    var volume: Float = 0.5
    var visible = false

    // MARK: playing

    func hush() {
        stopWork?.cancel()
        if attached { player.stop() }
        engine.stop()
    }

    private func play(_ buf: AVAudioPCMBuffer) {
        guard visible, SFX.on, !SFX.meeting, !broken, !Ears.shared.listening else { return }
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            attached = true
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                broken = true
                return
            }
        }
        if !player.isPlaying { player.play() }
        player.volume = volume
        player.scheduleBuffer(buf, completionHandler: nil)
        // Let the audio hardware sleep again when she is quiet.
        stopWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.player.stop()
            self.engine.stop()
        }
        stopWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: w)
    }

    // MARK: talking

    /// One syllable while the bubble types. Called for every character; it
    /// skips punctuation and keeps a natural syllable rate.
    func blip(_ ch: Character, tone: Tone = .normal) {
        guard ch.isLetter || ch.isNumber else { return }
        let now = Date()
        guard now.timeIntervalSince(lastBlip) > 0.075 else { return }
        lastBlip = now
        // A pentatonic step picked from the character, so the same words
        // always "sound" the same, plus a small random wobble.
        let steps: [Double] = [0, 2, 4, 7, 9, 12]
        let h = ch.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        var semis = steps[h % steps.count] + Double.random(in: -0.4...0.4)
        var base = 640.0
        switch tone {
        case .happy: base = 720
        case .sad: base = 520; semis -= 1
        case .angry: base = 560
        case .sleepy: base = 480
        case .normal: break
        }
        let f = base * pow(2, semis / 12)
        play(render(duration: 0.06, gain: 0.16, freq: { t, d in f * (1 - 0.1 * t / d) },
                    shape: { p, _ in sin(p) + 0.25 * sin(2 * p) }))
    }

    // MARK: sounds

    /// Named one-off sounds. Unknown names are ignored.
    func sound(_ name: String) {
        guard visible, SFX.on, !Ears.shared.listening, !Mouth.micInUse else { return }
        if let b = cache[name] { play(b); return }
        let b: AVAudioPCMBuffer?
        switch name {
        case "kyu": // being patted: a little rising chirp
            b = render(duration: 0.16, gain: 0.18, freq: { t, d in 620 + 520 * pow(t / d, 0.7) },
                       shape: { p, _ in sin(p) + 0.2 * sin(2 * p) })
        case "nom": // a bite
            b = render(duration: 0.12, gain: 0.22, freq: { t, d in 300 - 120 * t / d },
                       shape: { p, t in sin(p) + Double.random(in: -1...1) * 0.25 * max(0, 1 - t / 0.03) })
        case "hmph": // annoyed
            b = render(duration: 0.2, gain: 0.16, freq: { t, d in 420 - 200 * t / d },
                       shape: { p, _ in sin(p) + 0.3 * sin(3 * p) })
        case "ding": // something good happened
            b = render(duration: 0.55, gain: 0.12, decay: 6, freq: { _, _ in 1320 },
                       shape: { p, _ in sin(p) + 0.6 * sin(1.5 * p) })
        case "pop": // landing
            b = render(duration: 0.1, gain: 0.24, freq: { t, d in 190 - 100 * t / d }, shape: { p, _ in sin(p) })
        case "pi": // picked up, poked
            b = render(duration: 0.05, gain: 0.12, freq: { _, _ in 1450 }, shape: { p, _ in sin(p) })
        case "yawn": // a sleepy falling hum
            b = render(duration: 0.5, gain: 0.1, decay: 3, freq: { t, d in 520 - 220 * t / d }, shape: { p, _ in sin(p) })
        case "splash":
            b = render(duration: 0.3, gain: 0.12, decay: 9, freq: { _, _ in 900 },
                       shape: { p, _ in Double.random(in: -1...1) * 0.6 + 0.3 * sin(p) })
        default:
            b = nil
        }
        if let b = b {
            cache[name] = b
            play(b)
        }
    }

    // MARK: synthesis

    /// Renders a short mono buffer. `freq` gives the pitch at time t of a
    /// sound lasting d seconds; `shape` turns the running phase into a sample.
    private func render(duration: Double, gain: Double, decay: Double = 14,
                        freq: (Double, Double) -> Double,
                        shape: (Double, Double) -> Double) -> AVAudioPCMBuffer {
        let n = AVAudioFrameCount(duration * rate)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buf.frameLength = n
        let out = buf.floatChannelData![0]
        let attack = 0.006
        var phase = 0.0
        for i in 0..<Int(n) {
            let t = Double(i) / rate
            phase += 2 * .pi * freq(t, duration) / rate
            let env = min(1, t / attack) * exp(-decay * 0.35 * t / max(0.05, duration)) * max(0, 1 - t / duration)
            out[i] = Float(shape(phase, t) * env * gain)
        }
        return buf
    }
}
