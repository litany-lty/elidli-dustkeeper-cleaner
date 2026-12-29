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
    var duplicate_files: [DuplicateFile]?
    var keep_locked: Bool?

    /// Earlier scans describe only a whole group. Require a complete, unambiguous
    /// inventory before showing controls that can change its paths.
    var duplicateFiles: [DuplicateFile]? {
        guard kind == "duplicate", let keep_path, let files = duplicate_files,
              files.count == paths.count + 1, !paths.isEmpty else { return nil }
        let members = Set(files.map(\.path))
        guard members.count == files.count, members == Set(paths + [keep_path]) else { return nil }
        return files
    }
}

struct DuplicateFile: Codable, Identifiable, Hashable {
    let path: String
    let bytes: Int64
    var clone_group: String?
    var id: String { path }
    var shared: Bool { !(clone_group ?? "").isEmpty }
}

struct DuplicateChoice: Codable, Equatable {
    var keep_path: String
    var paths: [String]

    /// A clone held by any unselected copy still occupies its data blocks.
    /// Count a fully selected group once, regardless of selection order.
    func estimatedBytes(in files: [DuplicateFile]) -> Int64 {
        let picked = Set(paths)
        var seen = Set(files.filter { !picked.contains($0.path) }.compactMap(\.clone_group))
        var total: Int64 = 0
        for file in files where picked.contains(file.path) {
            if let group = file.clone_group, !group.isEmpty, !seen.insert(group).inserted { continue }
            total += file.bytes
        }
        return total
    }
}

struct SpaceItem: Codable, Identifiable {
    var group: String
    var name: String
    var path: String
    var bytes: Int64
    var delta_bytes: Int64
    var exact: Bool
    var anomaly: Bool
    var review: String? = nil
    var id: String { [group, path, name].joined(separator: "\0") }
}

struct SpaceReport: Codable {
    var scanned_at: Date
    var previous_at: Date?
    var total_bytes: Int64
    var items: [SpaceItem]

    var orderedGroups: [String] {
        let totals = Dictionary(grouping: items, by: \.group).mapValues { rows in
            rows.reduce(Int64(0)) { $0 + $1.bytes }
        }
        return totals.keys.sorted { lhs, rhs in
            let a = totals[lhs] ?? 0, b = totals[rhs] ?? 0
            return a == b ? lhs < rhs : a > b
        }
    }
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
    // Use the engine's existing directory bit even after staging renames it.
    struct Shape: Codable, Hashable { let is_dir: Bool? }
    var fingerprint: Shape?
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
    var sort_active: Bool?
    var held: Bool?
    var manual_blocked: Bool?
    var archive_kind: String?
    var archive_active: Bool?
    var archive_earliest: Date?
    var digest_paused: Bool?
    var keep_path: String?

    var pendingBites: [Bite] { (bites ?? []).filter { $0.gone != true && $0.restored_to == nil } }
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

    var returned:[StomachEntry] {entries ?? [entry].compactMap{$0}}
    func matches(_ group:[StomachEntry],rename:Bool)->Bool {
        let rows=returned,paths=restored_paths ?? [],errors=skipped ?? []
        guard !group.isEmpty,(entries==nil) != (entry==nil),Set(group.map(\.id)).count==group.count,
              rows.count==group.count,Set(rows.map(\.id))==Set(group.map(\.id)),
              Set(paths).count==paths.count,paths.count+errors.count==group.flatMap(\.pendingBites).count else{return false}
        let index=Dictionary(uniqueKeysWithValues:group.map{($0.id,$0)})
        var destinations=Set<String>()
        for row in rows {
            guard let old=index[row.id],row.batch_id==old.batch_id,row.candidate_id==old.candidate_id,
                  let before=old.bites,let after=row.bites,after.count==before.count else{return false}
            for (b,a) in zip(before,after) where b.gone != true && b.restored_to==nil {
                guard a.orig==b.orig,a.stored==b.stored,a.bytes==b.bytes else{return false}
                if let path=a.restored_to {
                    guard a.gone==true,(path as NSString).deletingLastPathComponent==(b.orig as NSString).deletingLastPathComponent,
                          rename || path==b.orig,destinations.insert(path).inserted else{return false}
                }else if a.gone==true || !errors.contains(where:{$0.id==row.id && $0.path==b.orig}){return false}
            }
        }
        return destinations==Set(paths)
    }

    var hasNameConflict: Bool { (skipped ?? []).contains { $0.why.contains("同名") } }

    /// The first entry in a batch may already be fully restored. A retry must
    /// start from one of the pending entries in this request.
    var retryEntry: StomachEntry? {
        let pending = Set((skipped ?? []).map(\.id))
        return returned.first { pending.contains($0.id) }
    }
}

struct ProtectedResult: Decodable { let paths: [String] }
enum Protection:Hashable {
    case location(String,Bool), web(CareChoice), skip([String],Bool)
    var args:[String] {
        switch self {
        case let .location(path,keep):return [keep ? "protect-path":"unprotect","--path",path]
        case let .web(app):return ["protect-web","--id",app.id]
        case let .skip(ids,always):return ["ignore","--ids",ids.joined(separator:",")]+(always ? ["--always"]:[])
        }
    }
    var effect:AgentSubject.Effect {
        if case .location(_,false)=self {return .unprotect}
        return .keep
    }
}

struct ProtectionReply:Decodable {
    var ok:Bool?,path:String?,ignored:[String]?
    func matches(_ request:Protection)->Bool {
        switch request {
        case .location:return ok==true && path==nil && ignored==nil
        case let .skip(ids,_):
            guard ok==nil,path==nil,let ignored,!ids.isEmpty,ignored.count==ids.count else{return false}
            return Set(ids).count==ids.count && Set(ignored)==Set(ids)
        case let .web(app):
            guard ok==nil,ignored==nil,let path,let name=app.webApp,
                  let prefix=app.path.range(of:"/Library/Application Support/",options:.backwards) else{return false}
            return path.utf8.elementsEqual((String(app.path[..<prefix.upperBound])+name).utf8)
        }
    }
}

struct RenewalSummary: Codable {
    let checked: Date
    let observed_bytes, deleted_bytes: Int64
    let watching, deleted_count, skipped: Int
    let limited: Bool
    let free_change: Int64?

    var summary: String {
        let time = checked.formatted(date:.abbreviated,time:.shortened)
        var s = time + (limited ? " 部分检查" : " 已检查")
        if watching > 0 { s += "，观察中 \(watching) 项 · " + Fmt.bytes(observed_bytes) }
        if deleted_bytes > 0 { s += "，已删除 " + Fmt.bytes(deleted_bytes) }
        if skipped > 0 { s += "，跳过 \(skipped) 项" }
        return s
    }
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
        var paused: Int?
        var unavailable: Bool?
        var archive_approved: Int?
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
    var menu: MenuInfo
    var stomach: StomachInfo
    var disk: DiskInfo
    var snack_digest_hours: Int?
    var auto_snacks: Bool
    var auto_relief: Bool?
    var update_observation: UpdateObservation?
    var update_observation_blocked: Bool?
    var web_observation: WebObservation?
    var web_observation_blocked: Bool?
    var auto_profile_scripts: Bool?
    var auto_web: Bool?
    var auto_archives: Bool?
    var auto_sort: Bool?
    var sorting: SortSummary?
    var auto_renewable: Bool?
    var renewal_epoch: String?
    var web_watch: WebWatch?
    var profile_scripts_watch: WebWatch?
    var archives: ArchiveSummary?
    var renewal: RenewalSummary?

    var isHungry: Bool { mood == "hungry" || mood == "starving" }
    func totals(_ tier: String) -> Totals { menu.totals[tier] ?? Totals(count: 0, bytes: 0) }
}

struct SortSummary:Codable {
    var samples:[String]? = nil
    let checked:Date
    let watching,staged,holding,retained,cleared:Int
    let deleted_bytes:Int64
    let limited:Bool
}

struct TickResult: Codable {
    var sorting:SortSummary?
    var web_watch: WebWatch?
    var profile_scripts_watch: WebWatch?
    var archives: ArchiveSummary?
    var renewal: RenewalSummary?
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
