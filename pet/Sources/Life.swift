import AppKit
import IOKit.ps

/// Her inner state that the forage side does not know about: how awake she
/// is, how she feels right now, and how close she is to you. Hunger lives in
/// the forage state (state.json) because eating changes it.
/// Saved to ~/.dustkeeper-pet/life.json.
final class Life: Codable {
    static let shared = Life.load()

    /// 0 = exhausted, 100 = wide awake. Drops while awake, refills asleep.
    private(set) var energy: Double = 80
    /// -100...100, drifts back to 0. Pats and food push it up, being shaken pulls it down.
    private(set) var mood: Double = 10
    /// 0...100, grows slowly with care. Changes how she talks to you.
    private(set) var affection: Double = 20
    private(set) var firstMet = Date()
    private(set) var updatedAt = Date()
    /// Local date ("2026-12-10") of the last morning greeting.
    var greetedDay = ""
    /// Meal reminders already given today, e.g. ["2026-12-10 lunch"].
    var reminded: [String] = []
    /// Today's affection gains by source, to stop farming it with a click bot.
    private var gains: [String: Double] = [:]
    private var gainsDay = ""

    private static var url: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/life.json")
    }

    private static func load() -> Life {
        if let d = try? Data(contentsOf: url), let l = try? JSONDecoder.life.decode(Life.self, from: d) { return l }
        return Life()
    }

    func save() {
        guard let d = try? JSONEncoder.life.encode(self) else { return }
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.url, options: .atomic)
    }

    // MARK: time passing

    /// Called every few seconds. Energy drains awake and refills asleep;
    /// mood relaxes back towards calm.
    func tick(asleep: Bool, now: Date = Date()) {
        let h = max(0, min(6, now.timeIntervalSince(updatedAt) / 3600))
        updatedAt = now
        energy = clamp(energy + (asleep ? 32 * h : -5.5 * h), 0, 100)
        mood *= pow(0.5, h * 3) // half-life of 20 minutes
    }

    func tired(by x: Double) { energy = clamp(energy - x, 0, 100) }

    /// A good meal or a nap perks her up.
    func rest(_ x: Double) { energy = clamp(energy + x, 0, 100) }

    /// Debug channel only.
    func debugSet(energy e: Double? = nil, mood m: Double? = nil, affection a: Double? = nil) {
        if let e = e { energy = clamp(e, 0, 100) }
        if let m = m { mood = clamp(m, -100, 100) }
        if let a = a { affection = clamp(a, 0, 100) }
    }

    func feel(_ delta: Double) { mood = clamp(mood + delta, -100, 100) }

    /// Affection from one source, capped per day.
    func bond(_ delta: Double, source: String, dailyCap: Double = 8) {
        let day = Life.today()
        if gainsDay != day {
            gainsDay = day
            gains = [:]
            reminded = reminded.filter { $0.hasPrefix(day) }
        }
        let used = gains[source] ?? 0
        let d = delta > 0 ? min(delta, max(0, dailyCap - used)) : delta
        gains[source] = used + max(0, d)
        affection = clamp(affection + d, 0, 100)
    }

    /// 0 strangers, 1 used to each other, 2 close, 3 best friends.
    var tier: Int {
        switch affection {
        case ..<30: return 0
        case ..<60: return 1
        case ..<85: return 2
        default: return 3
        }
    }

    var tierName: String { ["刚认识", "熟悉", "亲近", "最喜欢主人"][tier] }

    var daysTogether: Int {
        max(1, (Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: firstMet),
                                                to: Calendar.current.startOfDay(for: Date())).day ?? 0) + 1)
    }

    static func today(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }

    // MARK: Codable (keys kept explicit so old files keep loading)

    enum CodingKeys: String, CodingKey {
        case energy, mood, affection, firstMet, updatedAt, greetedDay, reminded, gains, gainsDay
    }

    init() {}

    required init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        energy = (try? c.decode(Double.self, forKey: .energy)) ?? 80
        mood = (try? c.decode(Double.self, forKey: .mood)) ?? 10
        affection = (try? c.decode(Double.self, forKey: .affection)) ?? 20
        firstMet = (try? c.decode(Date.self, forKey: .firstMet)) ?? Date()
        updatedAt = (try? c.decode(Date.self, forKey: .updatedAt)) ?? Date()
        greetedDay = (try? c.decode(String.self, forKey: .greetedDay)) ?? ""
        reminded = (try? c.decode([String].self, forKey: .reminded)) ?? []
        gains = (try? c.decode([String: Double].self, forKey: .gains)) ?? [:]
        gainsDay = (try? c.decode(String.self, forKey: .gainsDay)) ?? ""
    }
}

private extension JSONDecoder {
    static var life: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

private extension JSONEncoder {
    static var life: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

/// What she can tell about you and the computer without asking for any
/// permission: how long since you last touched the keyboard or mouse, the
/// time of day, the app in front, the battery.
final class Presence {
    static let shared = Presence()
    let playback = PlayerActivity()

    enum AppKind: String { case code, terminal, video, music, chat, design, office, game, browser, other }

    /// Debug channel: pretend you have been idle this long (nil = real value).
    var debugIdle: TimeInterval?

    /// Seconds since the last keyboard or mouse input anywhere.
    var idle: TimeInterval {
        if let d = debugIdle { return d }
        // ~0 is "any input event type".
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    var hour: Int { Calendar.current.component(.hour, from: Date()) }
    var minute: Int { Calendar.current.component(.minute, from: Date()) }
    /// Hours as a decimal, e.g. 12.5 for half past noon.
    var clock: Double { Double(hour) + Double(minute) / 60 }

    /// Late night (her bedtime).
    var isNight: Bool { hour >= 1 && hour < 6 }
    var isLateEvening: Bool { clock >= 23.5 || hour < 1 }

    private var lastSampleIdle: TimeInterval = 0

    /// Call every tick. Returns how long you were away if you just came back.
    func sampleReturn(threshold: TimeInterval = 20 * 60) -> TimeInterval? {
        let now = idle
        defer { lastSampleIdle = now }
        if lastSampleIdle >= threshold && now < 30 { return lastSampleIdle }
        return nil
    }

    // MARK: the app in front

    var frontApp: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    func kind(of app: NSRunningApplication?) -> AppKind {
        guard let app = app else { return .other }
        let id = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        func has(_ keys: [String]) -> Bool { keys.contains { id.contains($0) || name.contains($0) } }
        if has(["jetbrains", "intellij", "xcode", "vscode", "com.microsoft.vscode", "cursor", "zed", "sublime", "pycharm", "goland", "webstorm", "android.studio", "nova", "bbedit"]) { return .code }
        if has(["terminal", "iterm", "warp", "ghostty", "alacritty", "kitty", "wezterm"]) { return .terminal }
        if has(["iina", "quicktime", "vlc", "infuse", "bilibili", "youku", "iqiyi", "tencent.tenvideo", "netflix", "potplayer", "movist"]) { return .video }
        if playback.confirmed(app) { return .music }
        if has(["qqmusic", "cloudmusic", "neteasemusic"]) { return .other }
        if has(["wechat", "xinwechat", "qq", "telegram", "discord", "slack", "feishu", "lark", "dingtalk", "whatsapp", "messages"]) { return .chat }
        if has(["figma", "sketch", "photoshop", "illustrator", "procreate", "pixelmator", "affinity", "blender", "krita"]) { return .design }
        if has(["word", "excel", "powerpoint", "pages", "numbers", "keynote", "wps", "notion", "obsidian"]) { return .office }
        if has(["steam", "minecraft", "genshin", "league", "battle.net", "epic"]) { return .game }
        if has(["safari", "chrome", "firefox", "edge", "arc", "brave", "opera"]) { return .browser }
        return .other
    }

    /// Whether the app in front fills a whole screen (a film, a slideshow, a game).
    var frontIsFullscreen: Bool {
        guard let app = frontApp, app.processIdentifier != getpid(),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let screens = NSScreen.screens.map { $0.frame.size }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if screens.contains(where: { abs($0.width - r.width) < 1 && abs($0.height - r.height) < 1 }) { return true }
        }
        return false
    }

    // MARK: battery

    struct Battery { var percent: Int; var charging: Bool; var onBattery: Bool }

    /// nil on a Mac without a battery.
    var battery: Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            let state = d[kIOPSPowerSourceStateKey] as? String
            return Battery(percent: cur * 100 / max,
                           charging: (d[kIOPSIsChargingKey] as? Bool) ?? false,
                           onBattery: state == kIOPSBatteryPowerValue)
        }
        return nil
    }
}
