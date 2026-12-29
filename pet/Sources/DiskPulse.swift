import Darwin
import Foundation

/// Reading the home volume counters never starts a scan or cleanup.
struct DiskReading {
    let date: Date
    let free, total: Int64
    var swap: Int64?
    var swapAllocated: Int64?
    var volume:String?
    // fstypename is not an identity. f_fsid identifies the mounted volume.
    // Treat a new mount conservatively and ask for a fresh target.
    static func mountID(_ fs:statfs)->String? {
        let pair=fs.f_fsid.val
        guard pair.0 != 0 || pair.1 != 0 else{return nil}
        return String(pair.0)+"."+String(pair.1)
    }

    static func current() -> DiskReading? {
        var fs = statfs()
        guard statfs(NSHomeDirectory(), &fs) == 0 else { return nil }
        var vm = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swap = sysctlbyname("vm.swapusage", &vm, &size, nil, 0) == 0 ? Int64(vm.xsu_used) : nil
        return DiskReading(date: Date(), free: Int64(fs.f_bavail) * Int64(fs.f_bsize),
                           total: Int64(fs.f_blocks) * Int64(fs.f_bsize), swap: swap,
                           swapAllocated: swap == nil ? nil : Int64(vm.xsu_total),volume:mountID(fs))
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
    private var lastFast:(date:Date,free:Int64)?
    private var reserveNotice:(floor:Int64,below:Bool,at:Date)?
    mutating func resetReserveNotice() { reserveNotice=nil }
    var current: DiskReading? { readings.last }
    var timeline:[DiskReading]{readings}

    mutating func record(_ value: DiskReading) {
        guard value.total > 0, value.free >= 0, value.free <= value.total else { return }
        if let last = current, last.total != value.total || last.volume != value.volume || value.date < last.date {
            readings.removeAll()
            lastNotice = nil
            reserveNotice = nil
            lastFast=nil
        }
        readings.removeAll { value.date.timeIntervalSince($0.date) > 600 }
        // Keep an anchored sample every five seconds even when the panel
        // refreshes several times a second. Only the live tail can move.
        if let last=current, last.date==value.date ||
            (readings.count>=2 && last.date.timeIntervalSince(readings[readings.count-2].date)<5) {
            readings.removeLast()
        }
        readings.append(value)
    }

    // An inline warning follows the latest volume. It never modifies a goal,
    // elects a candidate, or implies that swap alone caused a disk change.
    func goalAlert(at now:Date)->(title:String,detail:String?)? {
        guard let sample=current, sample.volume != nil,
              (0...18).contains(now.timeIntervalSince(sample.date)),pressure.needsAttention || rapidDrop else {return nil}
        let urgent=pressure == .urgent
        let title=urgent ? "即将写满，先保存工作":pressure == .critical ? "空间告急":"空间骤减"
        if let delta=change,delta.bytes<0,let trendText,let swapTrend {
            return (title,"可用空间"+trendText+"，"+swapTrend+"。请先保存工作，交换区由系统管理。")
        }
        if rapidDrop,let trendText {return (title,"可用空间"+trendText+"。请先保存工作，检查正在写入的任务。")}
        return (title,urgent ? "先暂停新的下载或渲染，保留正在运行的任务。":nil)
    }

    var change: (bytes: Int64, minutes: Int)? {
        guard let first = readings.first, let last = current else { return nil }
        let seconds = last.date.timeIntervalSince(first.date)
        guard seconds >= 30 else { return nil }
        return (last.free - first.free, max(1, Int((seconds / 60).rounded())))
    }

    // Estimate only during sustained writes. A one-off download, a long
    // sleep, a free-space rebound or a matching swap swing cancels the ETA.
    func runway(floor bytes:Int64) -> CreationRunway? {
        guard let last=current,bytes>0,bytes<=last.total else {return nil}
        let stable=CreationRunway(floor:bytes,minutes:nil,remaining:last.free)
        guard last.free>bytes,swapTrend==nil else {return stable}
        let window=readings.filter { last.date.timeIntervalSince($0.date)<=210 }
        guard window.count>=4,let first=window.first,
              last.date.timeIntervalSince(first.date)>=85, first.free-last.free >= 256*1024*1024 else {return stable}
        var rates=[Double]()
        for (a,b) in zip(window,window.dropFirst()) {
            let dt=b.date.timeIntervalSince(a.date)
            guard dt>0,dt<75,b.free<=a.free+4*1024*1024 else {return stable}
            rates.append(Double(a.free-b.free)/dt)
        }
        let running=rates.filter{$0>1024*1024}
        guard running.count*4>=rates.count*3, let recent=rates.last,recent>0 else {return stable}
        let rate=min(running.sorted()[running.count/2], Double(first.free-last.free)/last.date.timeIntervalSince(first.date))
        let minutes=Double(last.free-bytes)/rate/60
        guard minutes.isFinite,minutes<=30 else {return stable}
        return CreationRunway(floor:bytes,minutes:max(1,Int(ceil(minutes))),remaining:last.free)
    }
    mutating func reserveWarning(_ bytes:Int64,at now:Date)->String? {
        guard let latest=current, (0...90).contains(now.timeIntervalSince(latest.date)),
            let info=runway(floor:bytes), info.remaining<bytes || info.minutes != nil else {return nil}
        let below=info.remaining<bytes
        if let prev=reserveNotice,prev.floor==bytes,now>=prev.at,
           now.timeIntervalSince(prev.at)<3600 && (prev.below || !below) {return nil}
        reserveNotice=(bytes,below,now)
        if pressure != .normal {lastNotice=(pressure,now)}
        return info.warning+" 可以说「先查占用」。"
    }

    var pressure: DiskPressure {
        guard let s = current else { return .normal }
        if s.free < 2 * Self.gib { return .urgent }
        if s.free < 10 * Self.gib { return .critical }
        if s.free < s.total / 20 { return .low }
        if s.free < 100 * Self.gib, let delta = change, delta.bytes <= -5 * Self.gib { return .dropping }
        return .normal
    }

    /// Swap reservation and swap usage are different. Describe only
    /// simultaneous changes, never promise that closing a task frees space.
    var swapTrend: String? {
        guard let change, let first = readings.first?.swapAllocated,
              let last = current?.swapAllocated, first >= 0, last >= 0 else { return nil }
        let delta = last - first
        guard abs(delta) >= Self.gib, abs(change.bytes) >= Self.gib,
              (change.bytes < 0) != (delta < 0), abs(delta) >= abs(change.bytes) / 2 else { return nil }
        return "同期交换空间分配" + (delta > 0 ? "增加" : "减少") + " " + Fmt.bytes(abs(delta))
    }

    var swapUsageTrend:String? {
        guard let first=readings.first?.swap,let last=current?.swap,first>=0,last>=0,
              let delta=change,abs(delta.bytes)>=Self.gib,abs(last-first)>=Self.gib else{return nil}
        return "同期交换已用量"+(last>first ? "增加 ":"减少 ")+Fmt.bytes(abs(last-first))
    }
    var rapidDrop:Bool { (change?.bytes ?? 0) <= -5*Self.gib }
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
        // A sharp new drop can matter inside the ordinary low-space cooldown.
        // Never use this signal to grant cleanup or infer which app wrote data.
        let fast=rapidDrop && (lastFast.map{prior in
            now.timeIntervalSince(prior.date)>=180 && prior.free-sample.free>=5*Self.gib ||
                now.timeIntervalSince(prior.date)>=600
        } ?? true)
        if let last = lastNotice, level.rawValue <= last.pressure.rawValue,
           !(fast && now.timeIntervalSince(last.date)>=30) {
            let cooldown: TimeInterval = level == .urgent ? 900 : level == .critical ? 1800 : 3600
            guard now.timeIntervalSince(last.date) >= cooldown else { return nil }
        }
        lastNotice = (level, now)
        if fast {lastFast=(now,sample.free)}
        if let trend = swapTrend ?? swapUsageTrend, let change, change.bytes < 0 {
            let lead=fast ? (trendText ?? "空间骤减")+"，" : ""
            return "\(lead)还剩 \(Fmt.bytes(sample.free))。\(trend)。先保存工作，可在「资源体检」查占用。"
        }
        let prefix = level == .dropping || fast ? (trendText ?? level.label) : level.label
        return "\(prefix)，还剩 \(Fmt.bytes(sample.free))。右键选「清理空间 → 目标模式」。"
    }
}
