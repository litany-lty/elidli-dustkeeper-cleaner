import AppKit
import SwiftUI

struct ReliefSchedule {
    private var lastRun: (level: DiskPressure, date: Date)?
    private var lastPrompt: Date?
    private var retryAfter: Date?

    mutating func begin(_ level: DiskPressure, at now: Date) -> Bool {
        guard level.rawValue >= DiskPressure.low.rawValue else { return false }
        if let lastRun, now >= lastRun.date, level.rawValue <= lastRun.level.rawValue {
            let interval: TimeInterval = level == .urgent ? 300 : level == .critical ? 900 : 1800
            let next = retryAfter ?? lastRun.date.addingTimeInterval(interval)
            guard now >= next else { return false }
        }
        lastRun = (level, now)
        retryAfter = nil
        return true
    }

    mutating func failed(at now: Date) {
        retryAfter = now.addingTimeInterval(120)
    }

    mutating func offerReview(at now: Date) -> Bool {
        if let lastPrompt, now >= lastPrompt, now.timeIntervalSince(lastPrompt) < 6 * 3600 { return false }
        lastPrompt = now
        return true
    }
}

struct ReliefResult: Decodable {
    let ran, incomplete: Bool
    let deleted_count: Int
    let deleted_bytes: Int64
    let free_change: Int64?
    let skipped: [ReleaseResult.Skipped]

    var summary: String {
        var message = deleted_count == 0 ? "本次没有可直接清理的闲置缓存"
            : "自动清理了 \(deleted_count) 项缓存，\(Fmt.bytes(deleted_bytes))" + Fmt.diskChange(free_change)
        if !skipped.isEmpty { message += " · 跳过 \(skipped.count) 项" }
        if incomplete { message += " · 部分缓存待复查" }
        return message
    }
}

extension AppModel {
    var autoRelief: Bool { status?.auto_relief == true }

    func setAutoRelief(_ enabled: Bool) {
        guard canAct else { return }
        do {
            try PetConfig.set("auto_relief", enabled)
            status?.auto_relief = enabled
            refreshStatus()
        } catch {
            alert("没能保存自动清理设置", error.localizedDescription)
        }
    }

    // Only startup, wake and the 30-second sampler call this. Opening the
    // disk inspector and clicking rescan are always read-only.
    func checkForRelief() {
        guard autoRelief, canAct, let reading = diskPulse.current,
              (0...90).contains(Date().timeIntervalSince(reading.date)) else { return }
        offerPendingReview()
        guard reliefSchedule.begin(diskPulse.pressure, at: reading.date) else { return }

        working = true
        reliefRunning = true
        ForageCLI.shared.run(["relieve", "--budget", "25s"], as: ReliefResult.self) { result in
            if let reading = DiskReading.current() { self.diskPulse.record(reading) }
            switch result {
            case .failure(let error):
                self.reliefSchedule.failed(at: Date())
                self.reliefSummary = "自动清理未完成 · " + error.localizedDescription
                self.issue = self.reliefSummary
                self.finishRelief(prompt: false)
                self.refreshAll()
            case .success(let report):
                guard report.ran else {
                    self.finishRelief(prompt: false)
                    self.refreshStatus()
                    return
                }
                self.reliefSummary = report.summary
                if report.deleted_count > 0 || !report.skipped.isEmpty {
                    self.disk = DiskInspection()
                }
                self.refreshStatus()
                self.updateReview(after: report)
            }
        }
    }

    private func updateReview(after report: ReliefResult) {
        // Avoid a full project scan on every pressure reading. Refresh
        // the menu on the first review, after deletions or when it expires.
        let stale = menu.map { Date().timeIntervalSince($0.scanned_at) > 3600 } ?? true
        let refresh = (stale || report.deleted_count > 0) && selected.isEmpty && reviewPicks.isEmpty
        let load: (@escaping (Result<ForageMenu, Error>) -> Void) -> Void =
            refresh ? ForageCLI.shared.scan : ForageCLI.shared.menu
        load { response in
            switch response {
            case .success(let menu):
                self.menu = menu
                self.selected.formIntersection((menu.candidates ?? []).map(\.id))
            case .failure(let error):
                self.menu = nil
                self.selected = []
                self.issue = error.localizedDescription
            }
            self.loadStomach { self.finishRelief(prompt: true) }
        }
    }

    private func finishRelief(prompt: Bool) {
        reliefRunning = false
        working = false
        if let reading = DiskReading.current() { diskPulse.record(reading) }
        onChange?()
        guard prompt else { return }
        reviewPending = !reviewItems.isEmpty && diskPulse.pressure.rawValue >= DiskPressure.low.rawValue
        if reviewPending {
            offerPendingReview()
        } else if let reliefSummary {
            pet?.mention(reliefSummary)
        }
    }

    private func offerPendingReview() {
        guard reviewPending else { return }
        guard !reviewItems.isEmpty, diskPulse.pressure.rawValue >= DiskPressure.low.rawValue else {
            reviewPending = false
            return
        }
        guard pet?.canShowReview == true else { return }
        reviewPending = false
        guard reliefSchedule.offerReview(at: Date()) else { return }
        pet?.mention("还有 \(reviewItems.count) 项等你确认，右键点我查看「待确认」。")
        onReviewNeeded?()
    }
}

// The IDs of pending menu choices and already-staged entries are in
// different namespaces. Only explicit checks in the review window count.
struct ReviewItem: Identifiable, Hashable {
    let sourceID, title, reason: String
    let bytes: Int64
    let paths, locations: [String]
    let staged: Bool

    var id: String { (staged ? "stored:" : "menu:") + sourceID }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && !value.contains(",") && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init?(_ c: Candidate) {
        guard c.tier != "snack", c.size_exact, !c.paths.isEmpty, Self.validID(c.id) else { return nil }
        sourceID = c.id
        title = c.title
        reason = c.reason
        bytes = c.bytes
        paths = c.paths
        locations = c.paths
        staged = false
    }

    init?(_ e: StomachEntry) {
        // Disputed and legacy entries need individual inspection in 胃里.
        guard e.state == "in_stomach", e.digest_paused == true, e.note?.isEmpty != false,
              let bites = e.bites, Self.validID(e.id) else { return nil }
        let remaining = bites.filter { $0.gone != true && $0.restored_to == nil }
        guard !remaining.isEmpty else { return nil }
        sourceID = e.id
        title = e.title
        reason = e.reason
        bytes = e.bytes
        paths = remaining.map(\.orig)
        locations = remaining.map(\.stored)
        staged = true
    }

    // Never digest a different candidate or a partially moved selection.
    static func confirmedEntries(_ items: [ReviewItem], moved: [StomachEntry]) -> [String] {
        var ids = items.filter(\.staged).map(\.sourceID)
        for entry in moved {
            guard validID(entry.id), entry.state == "in_stomach", let bites = entry.bites,
                  let item = items.first(where: { !$0.staged && $0.sourceID == entry.candidate_id }),
                  item.bytes == entry.bytes, bites.map(\.orig) == item.paths else { continue }
            ids.append(entry.id)
        }
        return ids
    }
}

extension AppModel {
    var reviewItems: [ReviewItem] {
        let items = candidates.compactMap(ReviewItem.init) + stomach.compactMap(ReviewItem.init)
        return items.sorted { $0.bytes > $1.bytes }
    }

    func confirmReview() {
        let items = reviewItems.filter { reviewPicks.contains($0.id) }
        guard canAct, !items.isEmpty, items.count == reviewPicks.count else { return }
        working = true
        let box = NSAlert()
        box.alertStyle = .warning
        box.messageText = "永久删除所选 \(items.count) 项，共 \(Fmt.bytes(items.reduce(0) { $0 + $1.bytes }))？"
        box.informativeText = "删除后无法撤回。请核对下列原始路径，目录包含其中的全部内容。"
        let paths = NSHostingView(rootView: ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title + " · " + Fmt.bytes(item.bytes)).fontWeight(.medium)
                        Text(item.paths.joined(separator: "\n")).font(.callout)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 10)
        })
        paths.frame.size = NSSize(width: 430, height: min(270, items.flatMap(\.paths).count * 80))
        box.accessoryView = paths
        box.addButton(withTitle: "取消")
        box.addButton(withTitle: "永久删除").hasDestructiveAction = true
        guard box.runModal() == .alertSecondButtonReturn,
              Set(items) == Set(reviewItems.filter { reviewPicks.contains($0.id) }) else {
            working = false
            return
        }
        reviewPicks = []
        let fresh = items.filter { !$0.staged }.map(\.sourceID)
        if fresh.isEmpty {
            releaseReviewed(items, moved: [])
            return
        }
        ForageCLI.shared.eat(ids: fresh) { result in
            switch result {
            case .success(let batch):
                self.releaseReviewed(items, moved: batch.eaten ?? [])
            case .failure(let error):
                self.finishReview("暂存中断，请检查暂存记录", error.localizedDescription)
            }
        }
    }

    private func releaseReviewed(_ items: [ReviewItem], moved: [StomachEntry]) {
        let ids = ReviewItem.confirmedEntries(items, moved: moved)
        guard !ids.isEmpty else {
            finishReview("本次未删除文件", "文件已变化或暂存不完整，请重新核对。")
            return
        }
        ForageCLI.shared.digestNow(ids: ids) { result in
            switch result {
            case .success(let d):
                let count = d.digested?.count ?? 0
                let skipped = items.count - count
                let detail = skipped > 0 ? "已跳过 \(skipped) 项，请核对暂存记录和文件状态。" : "选定项目已清理。"
                self.finishReview("已删除 \(count) 项，共 \(Fmt.bytes(d.bytes))" + Fmt.diskChange(d.free_change), detail)
            case .failure(let error):
                self.finishReview("删除中断，请检查暂存记录", error.localizedDescription)
            }
        }
    }

    private func finishReview(_ title: String, _ message: String) {
        if let reading = DiskReading.current() { diskPulse.record(reading) }
        disk = DiskInspection()
        working = false
        refreshAll()
        alert(title, message)
    }
}
