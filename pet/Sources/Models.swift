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
    var keep_path: String?
}

struct SpaceItem: Codable, Identifiable {
    var group: String
    var name: String
    var path: String
    var bytes: Int64
    var delta_bytes: Int64
    var exact: Bool
    var anomaly: Bool
    var id: String { [group, path, name].joined(separator: "\0") }
}

struct SpaceReport: Codable {
    var scanned_at: Date
    var previous_at: Date?
    var total_bytes: Int64
    var items: [SpaceItem]
}

struct ForageMenu: Codable {
    var snapshot_id: String?
    var snack_digest_hours: Int?
    var meal_digest_days: Int?
    var space: SpaceReport?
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
    var restored_to: String?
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
    var batch_id: String?
    var digest_paused: Bool?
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
    var free_change: Int64?
}

struct SpitResult: Codable {
    var entry: StomachEntry?
    var entries: [StomachEntry]?
    var restored_paths: [String]?
    var skipped: [SkipItem]?
}

struct IgnoredResult: Decodable { let ignored: [String] }
struct ProtectedResult: Decodable { let paths: [String] }
struct UnprotectedResult: Decodable { let ok: Bool }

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
        var paused: Int?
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
    var auto_relief: Bool?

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
        if n == 0 { return "0 KB" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f.string(fromByteCount: n)
    }

    static func diskUsage(remaining: Double) -> String {
        let used = Int(((1 - remaining) * 100).rounded())
        if used == 100 && remaining > 0 { return "已用超过 99%" }
        return "已用 \(used)%"
    }

    static func diskChange(_ delta: Int64?) -> String {
        guard let delta else { return "" }
        if delta == 0 { return " · 可用空间暂未变化" }
        return " · 可用空间净变化 " + (delta > 0 ? "+" : "−") + bytes(abs(delta))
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
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    d.dateDecodingStrategy = .custom { decoder in
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        if let date = fractional.date(from: s) ?? plain.date(from: s) { return date }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad date \(s)")
    }
    return d
}
