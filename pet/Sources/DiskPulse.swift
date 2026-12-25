import Darwin
import Foundation

/// Reading the home volume counters never starts a scan or cleanup.
struct DiskReading {
    let date: Date
    let free, total: Int64
    var swap: Int64?

    static func current() -> DiskReading? {
        var fs = statfs()
        guard statfs(NSHomeDirectory(), &fs) == 0 else { return nil }
        var vm = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swap = sysctlbyname("vm.swapusage", &vm, &size, nil, 0) == 0 ? Int64(vm.xsu_used) : nil
        return DiskReading(date: Date(), free: Int64(fs.f_bavail) * Int64(fs.f_bsize),
                           total: Int64(fs.f_blocks) * Int64(fs.f_bsize), swap: swap)
    }
}

enum DiskPressure: Int {
    case normal, dropping, low, critical, urgent

    var label: String {
        switch self {
        case .normal: return ""
        case .dropping: return "空间骤减"
        case .low: return "空间偏低"
        case .critical: return "空间告急"
        case .urgent: return "即将写满"
        }
    }

    var needsAttention: Bool { self == .critical || self == .urgent }
}

struct DiskPulse {
    private static let gib: Int64 = 1 << 30
    private var readings: [DiskReading] = []
    private var lastNotice: (pressure: DiskPressure, date: Date)?
    var current: DiskReading? { readings.last }

    mutating func record(_ value: DiskReading) {
        guard value.total > 0, value.free >= 0, value.free <= value.total else { return }
        if let last = current, last.total != value.total || value.date < last.date {
            readings.removeAll()
            lastNotice = nil
        }
        readings.removeAll { value.date.timeIntervalSince($0.date) > 600 }
        if let last = current, value.date.timeIntervalSince(last.date) < 5 { readings.removeLast() }
        readings.append(value)
    }

    var change: (bytes: Int64, minutes: Int)? {
        guard let first = readings.first, let last = current else { return nil }
        let seconds = last.date.timeIntervalSince(first.date)
        guard seconds >= 30 else { return nil }
        return (last.free - first.free, max(1, Int((seconds / 60).rounded())))
    }

    var pressure: DiskPressure {
        guard let s = current else { return .normal }
        if s.free < 2 * Self.gib { return .urgent }
        if s.free < 10 * Self.gib { return .critical }
        if s.free < s.total / 20 { return .low }
        if s.free < 100 * Self.gib, let delta = change, delta.bytes <= -5 * Self.gib { return .dropping }
        return .normal
    }

    var trendText: String? {
        guard let delta = change, abs(delta.bytes) >= 64 * 1024 * 1024 else { return nil }
        let verb = delta.bytes < 0 ? "减少" : "增加"
        return "近 \(delta.minutes) 分钟\(verb) \(Fmt.bytes(abs(delta.bytes)))"
    }

    /// Escalate immediately, but suppress repeated warnings near a threshold.
    mutating func takeNotice(at now: Date) -> String? {
        let level = pressure
        guard level != .normal, let sample = current,
              (0...90).contains(now.timeIntervalSince(sample.date)) else { return nil }
        if let last = lastNotice, level.rawValue <= last.pressure.rawValue {
            let cooldown: TimeInterval = level == .urgent ? 900 : level == .critical ? 1800 : 3600
            guard now.timeIntervalSince(last.date) >= cooldown else { return nil }
        }
        lastNotice = (level, now)
        let prefix = level == .dropping ? (trendText ?? level.label) : level.label
        return "\(prefix)，还剩 \(Fmt.bytes(sample.free))。右键点我打开「磁盘急救」。"
    }
}
