import AppKit
import SwiftUI

// MARK: - her body language

/// How her AI brain moves her body: tags written inline in what she says,
/// "[dance:3] 跳个舞给你看～". The words outside the brackets are spoken; the
/// tags are done in order, as they arrive.
enum BodyTag {
    /// Poses of the full-body set, with how long each lasts unless the tag
    /// says otherwise ("[read:8]").
    static let poses: [String: Double] = [
        "idle": 2, "hum": 3, "wave": 2.4, "joy": 2.4, "shy": 2.6, "think": 3, "listen": 3, "headpat": 2.6,
        "tickle": 2.4, "tail": 2.6, "peace": 2.4, "love": 3, "proud": 2.6, "celebrate": 2.6, "cheer": 3,
        "dance": 4, "spin": 2.2, "spout": 2.8, "surprise": 2.6, "angry": 2.6, "sulk": 4, "cry": 3,
        "dizzy": 2.6, "sneeze": 2.4, "yawn": 3, "stretch": 2.8, "pillow": 5, "aah": 3, "hungry": 4,
        "tea": 6, "coffee": 4, "read": 6, "typing": 6, "gaming": 6, "music": 5, "search": 4, "sweep": 4,
        "talk": 3, "nod": 2, "pout": 3, "curtsy": 2.6, "write": 4, "lookaround": 3.4,
        "tailwag": 3, "scratch": 2.6, "clap": 2.4, "lounge": 6, "hug": 3, "sigh": 2.8,
    ]
    /// Getting about the desktop (the full-body set only).
    static let moves: Set<String> = ["walk", "run", "come", "go", "swim", "peek", "sit", "nap"]
    /// Effects, a sound, a passing thought, a pause, or a reaction she made up.
    static let others: Set<String> = ["fx", "hop", "sound", "thought", "wait", "do"]
    static let sounds: Set<String> = ["kyu", "pi", "hmph", "splash", "yawn", "ding", "pop", "nom"]

    static func isKnown(_ name: String) -> Bool {
        poses[name] != nil || moves.contains(name) || others.contains(name)
    }
}

/// Cuts a reply that arrives in pieces into words and body tags. A tag may
/// arrive split over several pieces; a bracket that turns out not to start a
/// tag is let through as text.
struct TagStream {
    enum Piece: Equatable {
        case text(String)
        case tag(String, String?)
    }

    private var pending = ""

    mutating func feed(_ s: String) -> [Piece] {
        pending += s
        return drain(final: false)
    }

    /// The reply ended: whatever is left is text.
    mutating func finish() -> [Piece] { drain(final: true) }

    private mutating func drain(final: Bool) -> [Piece] {
        var out: [Piece] = []
        var text = ""
        func flush() {
            if !text.isEmpty { out.append(.text(text)); text = "" }
        }
        while !pending.isEmpty {
            guard let open = pending.firstIndex(where: { $0 == "[" || $0 == "［" }) else {
                text += pending
                pending = ""
                break
            }
            text += pending[..<open]
            let rest = pending[pending.index(after: open)...]
            if let close = rest.firstIndex(where: { $0 == "]" || $0 == "］" }) {
                let inside = String(rest[..<close])
                pending = String(rest[rest.index(after: close)...])
                if let tag = Self.parse(inside) {
                    flush()
                    // A word in tag form she does not have is dropped: it was meant for her body.
                    if BodyTag.isKnown(tag.0) { out.append(.tag(tag.0, tag.1)) }
                } else {
                    // Words in brackets ("[笑]") are an action written out: shown as one.
                    let t = inside.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty { text += "（\(t)）" }
                }
            } else if final || rest.count > 40 {
                // No closing bracket is coming: it was only a bracket.
                text.append(pending[open])
                pending = String(rest)
            } else {
                pending = String(pending[open...]) // the rest of the tag is still on its way
                break
            }
        }
        flush()
        return out
    }

    /// "dance", "dance:3", "go:up", "fx:✨" → (name, argument).
    static func parse(_ s: String) -> (String, String?)? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let parts = t.split(maxSplits: 1, whereSeparator: { $0 == ":" || $0 == "：" || $0 == "=" })
        guard let first = parts.first else { return nil }
        let name = String(first).trimmingCharacters(in: .whitespaces).lowercased()
        guard !name.isEmpty, name.count <= 12,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "_") }) else { return nil }
        var arg: String?
        if parts.count > 1 {
            let a = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard a.count <= 24 else { return nil }
            arg = a.isEmpty ? nil : a
        }
        return (name, arg)
    }

    /// The words of a script without its tags (for checking what she would say).
    static func words(of script: String) -> String {
        var s = TagStream()
        return (s.feed(script) + s.finish()).compactMap { p -> String? in
            if case .text(let t) = p { return t }
            return nil
        }.joined()
    }
}

// MARK: - reactions she made up

/// A reaction she made up herself with her AI brain ("[spin][spout] 噗～"),
/// kept so she can do it again, also when the brain is off.
struct Reaction: Codable {
    var name: String
    /// When it fits: idle, happy, bored, sleepy, hungry, pat, poke, tail, fed, back, morning, night,
    /// working, gaming, music, video.
    var when: String
    var script: String
    var made: String?
}

/// ~/.dustkeeper-pet/brain/repertoire.json, written by her brain (pet_invent).
enum Repertoire {
    static var url: URL { BrainConfig.dir.appendingPathComponent("repertoire.json") }
    private static var cache: (date: Date, list: [Reaction])?

    static func all() -> [Reaction] {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = attrs?[.modificationDate] as? Date ?? .distantPast
        if let c = cache, c.date == mtime { return c.list }
        struct File: Codable { var reactions: [Reaction] }
        let list = (try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)))?.reactions ?? []
        let ok = list.filter { !$0.name.isEmpty && $0.name.count <= 16 && !$0.script.isEmpty && $0.script.count <= 160 }
        cache = (mtime, ok)
        return ok
    }

    static func named(_ name: String) -> Reaction? { all().first { $0.name == name } }

    static func pick(for whens: [String]) -> Reaction? { all().filter { whens.contains($0.when) }.randomElement() }

    /// Names for her brain's "此刻" (the most recent ones).
    static func names(limit: Int = 12) -> [String] { all().suffix(limit).map { "\($0.name)（\($0.when)）" } }
}

// MARK: - her diary

/// ~/.dustkeeper-pet/diary/<day>.md, one file a day (written by her brain, pet_diary).
enum Diary {
    static var dir: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/diary") }

    static func file(for day: String) -> URL { dir.appendingPathComponent("\(day).md") }

    static var writtenToday: Bool { FileManager.default.fileExists(atPath: file(for: Life.today()).path) }

    struct Entry: Identifiable {
        var id: String { day }
        let day: String
        let text: String
    }

    static func entries(limit: Int = 60) -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.sorted(by: >).prefix(limit).compactMap { n in
            guard let t = try? String(contentsOf: dir.appendingPathComponent(n), encoding: .utf8) else { return nil }
            let text = t.replacingOccurrences(of: "## ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Entry(day: String(n.dropLast(3)), text: text)
        }
    }
}

struct DiaryView: View {
    let entries: [Diary.Entry]
    var openFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("鲸鱼娘的日记").font(.system(size: 16, weight: .bold, design: .rounded))
            if entries.isEmpty {
                Text("还没有日记。接上大脑以后，她每天晚上会自己写一篇。")
                    .font(.system(size: 12)).foregroundColor(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(entries) { e in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(e.day).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                                Text(e.text).font(.system(size: 13)).lineSpacing(3)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 380)
            }
            HStack {
                Spacer()
                Button("打开日记文件夹") { openFolder() }
            }
        }
        .padding(18)
        .frame(width: 440)
    }
}

// MARK: - sticky notes

struct NoteView: View {
    let text: String
    let tilt: Double
    var close: () -> Void

    static let cardWidth: CGFloat = 168
    static let margin: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundColor(Color(red: 0.25, green: 0.2, blue: 0.1))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            Text("—— 鲸鱼娘").font(.system(size: 10, design: .rounded))
                .foregroundColor(Color(red: 0.45, green: 0.38, blue: 0.2))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(width: NoteView.cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 3)
                .fill(LinearGradient(colors: [Color(red: 1, green: 0.95, blue: 0.62), Color(red: 1, green: 0.91, blue: 0.5)],
                                     startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.22), radius: 4, x: 1, y: 2)
        )
        .overlay(alignment: .top) {
            // A strip of tape holding it up.
            Rectangle().fill(Color(red: 0.75, green: 0.85, blue: 1).opacity(0.75))
                .frame(width: 44, height: 11)
                .offset(y: -5)
        }
        .rotationEffect(.degrees(tilt))
        .padding(Self.margin)
        .contentShape(Rectangle())
        .onTapGesture { close() }
        .help("点一下收起")
    }
}

/// Little notes she sticks on your desktop. Click one to take it down; each
/// also comes down by itself after a while.
final class NoteBoard {
    private struct Note {
        let panel: FloatingPanel
        let host: NSHostingView<NoteView>
        let text: String
        let tilt: Double
        let cardHeight: CGFloat
        var work: DispatchWorkItem?
    }
    private var notes: [Note] = []
    private var passthroughTimer: Timer?

    deinit { passthroughTimer?.invalidate() }

    var count: Int { notes.count }

    func add(_ text: String, minutes: Double, near head: NSPoint, screen: NSScreen?) {
        if notes.count >= 3 { remove(notes[0].panel) }
        let tilt = Double.random(in: -3...3)
        let panel = FloatingPanel(size: NSSize(width: 10, height: 10), mouse: true)
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: NoteView(text: text, tilt: tilt) {})
        host.rootView = NoteView(text: text, tilt: tilt) { [weak self, weak panel] in
            guard let p = panel else { return }
            self?.remove(p)
        }
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let cardHeight = size.height - NoteView.margin * 2
        // Beside her head, a little apart from the other notes.
        var x = head.x + 46 + CGFloat(notes.count) * 26
        var y = head.y - size.height * 0.4 - CGFloat(notes.count) * 18
        if let vf = screen?.visibleFrame {
            if x + size.width > vf.maxX { x = head.x - 46 - size.width - CGFloat(notes.count) * 26 }
            x = min(max(vf.minX + 4, x), vf.maxX - size.width - 4)
            y = min(max(vf.minY + 4, y), vf.maxY - size.height - 4)
        }
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        #if CLOSEOUT_TESTS
        if NSApp.activationPolicy() == .prohibited {panel.setFrameOrigin(NSPoint(x:-30000,y:-30000))}
        #endif
        fade(panel, in: true, duration: 0.3)
        var note = Note(panel: panel, host: host, text: text, tilt: tilt, cardHeight: cardHeight, work: nil)
        let work = DispatchWorkItem { [weak self, weak panel] in
            guard let p = panel else { return }
            self?.remove(p)
        }
        note.work = work
        notes.append(note)
        startPassthrough()
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1, minutes) * 60, execute: work)
    }

    private func remove(_ panel: FloatingPanel) {
        guard let i = notes.firstIndex(where: { $0.panel === panel }) else { return }
        notes[i].work?.cancel()
        notes.remove(at: i)
        panel.ignoresMouseEvents = true
        if notes.isEmpty { stopPassthrough() }
        fade(panel, in: false, duration: 0.25)
    }

    /// A note window has a 12-point margin for its shadow. Only the card should
    /// take clicks; the transparent margin falls through to whatever is below.
    private func startPassthrough() {
        guard passthroughTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 25, repeats: true) { [weak self] _ in self?.updatePassthrough() }
        timer.tolerance = timer.timeInterval * 0.3
        RunLoop.main.add(timer, forMode: .common)
        passthroughTimer = timer
        updatePassthrough()
    }

    private func stopPassthrough() {
        passthroughTimer?.invalidate()
        passthroughTimer = nil
    }

    private func updatePassthrough() {
        let mouse = NSEvent.mouseLocation
        for note in notes {
            let frame = note.panel.frame
            let ignore: Bool
            if frame.contains(mouse) {
                let point = note.panel.convertPoint(fromScreen: mouse)
                ignore = !isOnCard(point, frame: frame, tilt: note.tilt, cardHeight: note.cardHeight)
            } else {
                ignore = true
            }
            if note.panel.ignoresMouseEvents != ignore { note.panel.ignoresMouseEvents = ignore }
        }
    }

    private func isOnCard(_ p: NSPoint, frame: NSRect, tilt: Double, cardHeight: CGFloat) -> Bool {
        let dx = p.x - frame.width / 2
        let dy = p.y - frame.height / 2
        let a = CGFloat(tilt) * .pi / 180
        let x = dx * cos(a) - dy * sin(a)
        let y = dx * sin(a) + dy * cos(a)
        let halfW = NoteView.cardWidth / 2
        let halfH = cardHeight / 2
        // A little slack for the rounded corners, antialiasing and the tape.
        return abs(x) <= halfW + 1 && y >= -halfH - 1 && y <= halfH + 5
    }

    func clear() { notes.map { $0.panel }.forEach { remove($0) } }

    var texts: [String] { notes.map { $0.text } }

    func snapshots() -> [Data] { notes.compactMap { pngOf($0.host) } }
}

// MARK: - things for her brain to react to

/// Something for her AI brain to react to. Events of one key waiting
/// together are merged ("patted 3 times").
struct MindEvent {
    /// In order of how much it matters that she answers.
    enum Kind: Int {
        case tick = 0, diary, life, feed, touch, chat
    }

    let key: String
    var text: String
    let kind: Kind
    var count = 1
    var at = Date()

    /// How long it is still worth reacting to.
    var ttl: TimeInterval {
        switch kind {
        case .touch: return 25
        case .tick: return 60
        case .feed: return 120
        case .life: return 300
        case .diary: return 3 * 3600
        case .chat: return 600
        }
    }

    var message: String {
        switch kind {
        case .chat: return text
        case .tick: return "【空闲】" + text
        case .diary: return "【写日记】" + text
        default: return "【事件】" + text + (count > 1 ? "（这会儿一共 \(count) 次）" : "")
        }
    }
}
