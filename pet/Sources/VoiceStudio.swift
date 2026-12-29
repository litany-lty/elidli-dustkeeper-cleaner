import SwiftUI

/// Picking her voice: hear all 55 one after another, tap a number to hear that
/// one, set pitch and speed, or mix two voices into one of her own.
final class VoiceStudio: ObservableObject {
    @Published var voice: Int
    @Published var mixOn: Bool { didSet { saved = false } }
    @Published var mixWith: Int { didSet { saved = false } }
    @Published var share: Double { didSet { saved = false } }
    @Published var pitch: Double { didSet { saved = false } }
    @Published var speed: Double { didSet { saved = false } }
    /// Takes effect at once (no need to save).
    @Published var volume: Double { didSet { Mouth.volume = volume } }
    /// The voice being heard right now (lit up in the grid).
    @Published var playing: Int?
    @Published var touring = false
    @Published var saved = true

    static let line = "主人，今天也要好好吃饭哦～"

    init() {
        let t = Mouth.tone
        voice = t.voice
        mixOn = t.mix != nil
        mixWith = t.mix ?? (Mouth.voices.first { $0 != t.voice } ?? Mouth.voices[0])
        share = t.share
        pitch = Double(t.pitch)
        speed = t.speed
        volume = Mouth.volume
        saved = true
    }

    var tone: Mouth.Tone {
        Mouth.Tone(voice: voice, mix: mixOn ? mixWith : nil, share: share, pitch: Int(pitch), speed: speed)
    }

    func number(_ sid: Int) -> Int { (Mouth.voices.firstIndex(of: sid) ?? 0) + 1 }

    /// One voice as it is (no mix), with the pitch and speed set below.
    private func plain(_ sid: Int) -> Mouth.Tone {
        Mouth.Tone(voice: sid, mix: nil, share: 0.5, pitch: Int(pitch), speed: speed)
    }

    func pick(_ sid: Int) {
        stop()
        voice = sid
        if mixWith == sid { mixWith = Mouth.voices.first { $0 != sid } ?? sid }
        saved = false
        play(plain(sid), "\(number(sid))号。" + Self.line, lit: sid)
    }

    /// Hear what is set now (with the mix, if on).
    func listen() {
        stop()
        play(tone, mixOn ? "这是主人给我调的声音。" + Self.line : Self.line, lit: voice)
    }

    /// All the voices, one after another (about two minutes).
    func tour() {
        stop()
        touring = true
        step(0)
    }

    private func step(_ i: Int) {
        guard touring, i < Mouth.voices.count else {
            touring = false
            playing = nil
            return
        }
        let sid = Mouth.voices[i]
        playing = sid
        let ok = Mouth.shared.say("\(i + 1)号。主人辛苦啦～", tone: plain(sid), anyway: true) { [weak self] in
            self?.step(i + 1)
        }
        if !ok {
            touring = false
            playing = nil
        }
    }

    func stop() {
        touring = false
        playing = nil
        Mouth.shared.hush()
    }

    func bumpMix(_ by: Int) {
        let others = Mouth.voices.filter { $0 != voice }
        guard !others.isEmpty else { return }
        let i = others.firstIndex(of: mixWith) ?? 0
        mixWith = others[(i + by + others.count) % others.count]
    }

    func save() {
        stop()
        Mouth.tone = tone
        if Mouth.mode == .off { Mouth.mode = .replies }
        play(tone, "好，以后就用这个声音啦～", lit: voice)
        saved = true
    }

    private func play(_ t: Mouth.Tone, _ text: String, lit: Int) {
        playing = lit
        let ok = Mouth.shared.say(text, tone: t, anyway: true) { [weak self] in
            guard let self = self, !self.touring else { return }
            self.playing = nil
        }
        if !ok { playing = nil }
    }
}

struct VoiceStudioView: View {
    @StateObject private var studio = VoiceStudio()
    private let cols = Array(repeating: GridItem(.fixed(34), spacing: 6), count: 11)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !Mouth.shared.installed {
                Text("还没装声音模型：右键她 → 设置 → 声音与语音 → 让她开口说话").foregroundColor(.secondary)
            }
            HStack {
                Text("挑一个声音").font(.headline)
                Spacer()
                Button(studio.touring ? "■ 停" : "▶︎ 全部听一遍（约 2 分钟）") {
                    if studio.touring { studio.stop() } else { studio.tour() }
                }
            }
            LazyVGrid(columns: cols, alignment: .leading, spacing: 6) {
                ForEach(Mouth.voices, id: \.self) { sid in
                    Button {
                        studio.pick(sid)
                    } label: {
                        Text("\(studio.number(sid))")
                            .font(.system(size: 12, weight: sid == studio.voice ? .bold : .regular))
                            .frame(width: 32, height: 26)
                            .background(RoundedRectangle(cornerRadius: 6).fill(fill(sid)))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(sid == studio.voice ? Color.accentColor : Color.clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("点数字听那个声音（选中的有框）；全部听一遍时，正在念的会亮起来。")
                .font(.caption).foregroundColor(.secondary)

            Divider()
            Text("调一调").font(.headline)
            HStack {
                Text("音调").frame(width: 40, alignment: .leading)
                Slider(value: $studio.pitch, in: -300...600, step: 50)
                Text(pitchName).frame(width: 64, alignment: .trailing)
            }
            HStack {
                Text("语速").frame(width: 40, alignment: .leading)
                Slider(value: $studio.speed, in: 0.8...1.3, step: 0.05)
                Text(String(format: "%.2f 倍", studio.speed)).frame(width: 64, alignment: .trailing)
            }
            HStack {
                Text("音量").frame(width: 40, alignment: .leading)
                Slider(value: $studio.volume, in: 0.3...1.0, step: 0.05)
                Text("\(Int((studio.volume * 100).rounded()))%").frame(width: 64, alignment: .trailing)
            }
            Toggle("混合另一个声音，调一个只属于她的", isOn: $studio.mixOn)
            if studio.mixOn {
                HStack(spacing: 8) {
                    Text("\(studio.number(studio.voice)) 号和")
                    Stepper("\(studio.number(studio.mixWith)) 号",
                            onIncrement: { studio.bumpMix(1) }, onDecrement: { studio.bumpMix(-1) })
                        .fixedSize()
                    Text("混合，\(studio.number(studio.voice)) 号占")
                    Slider(value: $studio.share, in: 0.2...0.8, step: 0.05)
                    Text("\(Int((studio.share * 100).rounded()))%").frame(width: 40, alignment: .trailing)
                }
            }

            HStack {
                Button("▶︎ 试听现在这样") { studio.listen() }
                Spacer()
                if studio.saved { Text("✓ 用的就是这个").foregroundColor(.secondary) }
                Button("就用这个") { studio.save() }
                    .keyboardShortcut(.defaultAction)
            }
            Text("都在这台 Mac 上合成，不上传、不花钱。音调是播放时升高或降低的；混合是把两个声音按比例调在一起。")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(18)
        .frame(width: 540)
        .onAppear { Mouth.shared.studioOpen = true }
        .onDisappear {
            studio.stop()
            Mouth.shared.studioOpen = false
        }
    }

    private func fill(_ sid: Int) -> Color {
        if studio.playing == sid { return Color.accentColor.opacity(0.4) }
        if sid == studio.voice { return Color.accentColor.opacity(0.15) }
        return Color.gray.opacity(0.12)
    }

    private var pitchName: String {
        let p = studio.pitch
        if p == 0 { return "原声" }
        if p < 0 { return "低一点" }
        if p <= 200 { return "软萌一点" }
        if p <= 400 { return "很萌" }
        return "超萌"
    }
}
