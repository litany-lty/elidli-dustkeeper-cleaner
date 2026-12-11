import Foundation

// JSON shapes printed by `dustkeeper-pet --json`.

struct Totals: Codable {
    var count: Int
    var bytes: Int64
}

struct Candidate: Codable, Identifiable, Hashable {
    var id: String
    var tier: String
    var kind: String
    var title: String
    var reason: String
    var paths: [String]
    var bytes: Int64
    var size_exact: Bool
    var selected: Bool
}

struct ForageMenu: Codable {
    var scanned_at: Date
    var home: String
    var duration_ms: Int64
    var candidates: [Candidate]?
    var notes: [String]?
}

struct Bite: Codable, Hashable {
    var orig: String
    var stored: String
    var bytes: Int64
    var gone: Bool?
}

struct StomachEntry: Codable, Identifiable, Hashable {
    var id: String
    var candidate_id: String
    var title: String
    var reason: String
    var tier: String
    var kind: String
    var eaten_at: Date
    var digest_at: Date
    var bytes: Int64
    var bites: [Bite]?
    var state: String
    var note: String?
}

struct SkipItem: Codable, Hashable {
    var id: String
    var title: String
    var path: String?
    var why: String
}

struct EatResult: Codable {
    var eaten: [StomachEntry]?
    var skipped: [SkipItem]?
    var bytes: Int64
    var fullness: Int
}

struct DigestResult: Codable {
    var digested: [StomachEntry]?
    var bytes: Int64
    var errors: [SkipItem]?
}

struct SpitResult: Codable {
    var entry: StomachEntry?
    var skipped: [SkipItem]?
}

struct PetStatus: Codable {
    struct MenuInfo: Codable {
        var exists: Bool
        var fresh: Bool
        var scanned_at: Date?
        var totals: [String: Totals]
    }
    struct StomachInfo: Codable {
        var count: Int
        var bytes: Int64
        var next_digest_at: Date?
    }
    struct DiskInfo: Codable {
        var free: Int64
        var total: Int64
    }
    var fullness: Int
    var mood: String
    var mood_text: String
    var last_meal_at: Date?
    var last_scan_at: Date?
    var last_scan_empty: Bool
    var total_eaten_bytes: Int64
    var meals: Int
    var last_treat_at: Date?
    var treats_today: Int?
    var menu: MenuInfo
    var stomach: StomachInfo
    var disk: DiskInfo
    var auto_snacks: Bool

    var isHungry: Bool { mood == "hungry" || mood == "starving" }
    func totals(_ tier: String) -> Totals { menu.totals[tier] ?? Totals(count: 0, bytes: 0) }
}

struct TreatResult: Codable {
    var kind: String
    var name: String
    var eaten: Bool
    var refused: String?
    var fullness: Int
    var treats_today: Int
}

struct TickResult: Codable {
    var digested: DigestResult?
    var scanned: Bool
    var found: Int
    var ate: EatResult?
    var status: PetStatus
    var log: [String]?
    var errors: [String]?
}

struct CLIError: Codable, Error, LocalizedError {
    var error: String
    var errorDescription: String? { error }
}

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f.string(fromByteCount: n)
    }

    static func when(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .full
        return f.localizedString(for: d, relativeTo: Date())
    }

    /// "40 分钟", "3 小时", "2 天".
    static func duration(_ t: TimeInterval) -> String {
        if t < 3600 { return "\(max(1, Int(t / 60))) 分钟" }
        if t < 86400 { return "\(Int(t / 3600)) 小时" }
        return "\(Int(t / 86400)) 天"
    }

    static func tierName(_ t: String) -> String {
        switch t {
        case "snack": return "零食"
        case "meal": return "正餐"
        default: return "看不准"
        }
    }
}

/// Go prints times as RFC 3339 with up to nine fractional digits.
func makeDecoder() -> JSONDecoder {
    let d = JSONDecoder()
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    let frac = try! NSRegularExpression(pattern: "\\.\\d+")
    d.dateDecodingStrategy = .custom { decoder in
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        let stripped = frac.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        if let date = plain.date(from: stripped) { return date }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad date \(s)")
    }
    return d
}
