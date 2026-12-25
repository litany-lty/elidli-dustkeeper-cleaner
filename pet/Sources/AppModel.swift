import AppKit
import SwiftUI

enum Busy { case none, foraging, eating }

/// Shared state behind the menu bar item, the pet and the windows.
final class AppModel: ObservableObject {
    @Published var status: PetStatus?
    @Published var menu: ForageMenu?
    @Published var stomach: [StomachEntry] = []
    @Published var selected = Set<String>()
    @Published var busy: Busy = .none
    @Published var working = false
    @Published var protectedPaths: [String] = []
    @Published var issue: String?
    @Published var lastDigest: DigestResult?
    @Published var pane: CleanerPane = .menu
    @Published var disk = DiskInspection()
    @Published var diskPulse = DiskPulse()
    var diskFree: Int64? { diskPulse.current?.free ?? status?.disk.free }
    @Published var diskFilter = DiskFilter.all
    var onOpenStomach: (() -> Void)?
    var onReviewNeeded: (() -> Void)?
    @Published var reviewPicks = Set<String>()
    @Published var reliefSummary: String?
    @Published var reliefRunning = false
    var reliefSchedule = ReliefSchedule()
    var reviewPending = false

    var canAct: Bool { !working && busy == .none && disk.phase == .idle }
    var newestEntry: StomachEntry? { stomach.max { $0.eaten_at < $1.eaten_at } }
    var undoLabel: String {
        guard let last = newestEntry else { return "撤回" }
        if let id = last.batch_id {
            let batch = stomach.filter { $0.batch_id == id }
            return "撤回最近一批 · \(batch.count) 样"
        }
        return "撤回最近一项"
    }
    var retention: String {
        guard let hours = menu?.snack_digest_hours else {
            return "暂存后可撤回，除可再生零食外，永久删除都要你确认"
        }
        let snacks = hours % 24 == 0 ? "\(hours / 24) 天" : "\(hours) 小时"
        return autoRelief ? "空间不足时清理可再生缓存，其余等你确认" : "零食暂存 \(snacks)，其余等你确认删除"
    }

    weak var pet: PetController?
    var onChange: (() -> Void)?
    private let cli = ForageCLI.shared

    var candidates: [Candidate] { menu?.candidates ?? [] }
    var mealCount: Int { candidates.filter { $0.tier == "meal" }.count }
    var selectedBytes: Int64 { candidates.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.bytes } }

    private func changed() { onChange?() }

    // MARK: loading

    func refreshAll(_ then: (() -> Void)? = nil) {
        refreshStatus(then)
        loadMenu()
        loadStomach()
        loadProtected()
    }

    func refreshStatus(_ then: (() -> Void)? = nil) {
        cli.status { r in
            switch r {
            case .success(let status): self.status = status
            case .failure(let error): self.issue = error.localizedDescription
            }
            self.changed()
            then?()
        }
    }

    func loadMenu(announceGrowth: Bool = false) {
        cli.menu { r in
            switch r {
            case .success(let m):
                self.menu = m
                self.keepPicks(m)
                if announceGrowth { self.mentionGrowth(m) }
            case .failure:
                self.menu = nil
                self.selected = []
            }
            self.changed()
        }
    }

    private func mentionGrowth(_ menu: ForageMenu) {
        guard BrainConfig.proactive, let item = menu.space?.items.filter({ $0.anomaly }).max(by: { $0.delta_bytes < $1.delta_bytes }) else { return }
        pet?.mention("「\(item.name.prefix(22))」比上次多了 \(Fmt.bytes(item.delta_bytes))，空间分析里可以查看～")
    }

    func loadProtected() {
        cli.protectedPaths { result in
            switch result {
            case .success(let response): self.protectedPaths = response.paths
            case .failure(let error): self.issue = error.localizedDescription
            }
        }
    }

    func ignore(ids: [String], always: Bool = false) {
        guard canAct, !ids.isEmpty, Set(ids).isSubset(of: candidates.map(\.id)) else { return }
        working = true
        cli.ignore(ids: ids, always: always) { result in
            self.working = false
            switch result {
            case .success(let response):
                let hidden = Set(response.ignored)
                self.selected.subtract(hidden)
                self.menu?.candidates?.removeAll { hidden.contains($0.id) }
            case .failure(let error):
                self.alert("没能保存清理偏好", error.localizedDescription)
            }
            self.refreshAll()
        }
    }

    func unprotect(_ path: String) {
        guard canAct else { return }
        working = true
        cli.unprotect(path) { result in
            self.working = false
            if case .failure(let error) = result { self.alert("没能解除保护", error.localizedDescription) }
            self.loadProtected()
        }
    }

    /// Nothing on the menu is picked until you pick it (you order for her).
    /// A reload keeps your picks that are still on it.
    private func keepPicks(_ m: ForageMenu) {
        selected.formIntersection((m.candidates ?? []).map { $0.id })
    }

    func loadStomach(_ then: (() -> Void)? = nil) {
        cli.stomach { r in
            switch r {
            case .success(let entries): self.stomach = entries.sorted { $0.digest_at < $1.digest_at }
            case .failure(let error):
                self.stomach = []
                self.issue = error.localizedDescription
            }
            self.changed()
            then?()
        }
    }

    // MARK: actions

    /// The periodic heartbeat: digest what is due, look for food when hungry
    /// or when the menu is old, and eat snacks if allowed.
    func tick() {
        guard canAct else { return }
        working = true
        cli.tick { r in
            self.working = false
            switch r {
            case .success(let t):
                self.status = t.status
                let errors = (t.errors ?? []) + (t.digested?.errors?.map(\.why) ?? [])
                if let first = errors.first { self.issue = first }
                let removed = t.digested?.bytes ?? 0
                if removed > 0 { self.lastDigest = t.digested }
                if let a = t.ate, let eaten = a.eaten, !eaten.isEmpty {
                    self.pet?.ate(bytes: a.bytes, count: eaten.count, snacks: true)
                } else if removed > 0 {
                    self.pet?.mention("消化完成，已删除 \(Fmt.bytes(removed)) 的文件～")
                } else if t.scanned, BrainConfig.proactive {
                    self.reactToFoundFood(t.status)
                }
                self.loadMenu(announceGrowth: t.scanned)
                self.loadStomach()
            case .failure(let e):
                self.issue = e.localizedDescription
                self.pet?.mention("这次清理遇到了问题，可以打开菜单查看。")
                self.refreshAll()
            }
            self.changed()
        }
    }

    func scan() {
        guard canAct else { return }
        busy = .foraging
        pet?.startForaging()
        changed()
        cli.scan { r in
            self.busy = .none
            switch r {
            case .success(let m):
                self.menu = m
                self.keepPicks(m)
                self.mentionGrowth(m)
                self.refreshStatus { self.reactToFoundFood(self.status) }
            case .failure(let e):
                self.pet?.oops(e.localizedDescription)
            }
            self.pet?.stopForaging()
            self.changed()
        }
    }

    private func reactToFoundFood(_ s: PetStatus?) {
        guard let s = s else { return }
        pet?.found(meal: s.totals("meal"), snack: s.totals("snack"), maybe: s.totals("maybe"))
    }

    func eatSelected() { eat(ids: Array(selected)) }

    /// Eats these menu items (from the menu window, or after she asked and you said yes).
    func eat(ids: [String]) {
        guard canAct, !ids.isEmpty, Set(ids).isSubset(of: candidates.map(\.id)) else { return }
        busy = .eating
        let wanted = Set(ids)
        pet?.startEating(bytes: candidates.filter { wanted.contains($0.id) }.reduce(0) { $0 + $1.bytes })
        changed()
        cli.eat(ids: ids) { r in
            self.busy = .none
            switch r {
            case .success(let res):
                let n = res.eaten?.count ?? 0
                if n > 0 { self.pet?.ate(bytes: res.bytes, count: n, snacks: false) } else { self.pet?.stopEating() }
                if let skipped = res.skipped, !skipped.isEmpty {
                    let lines = skipped.prefix(12).map { (s: SkipItem) -> String in
                        var where_ = ""
                        if let p = s.path { where_ = "（" + (p as NSString).lastPathComponent + "）" }
                        return "· " + s.title + where_ + "：" + s.why
                    }
                    self.alert("有 \(skipped.count) 样没吃", lines.joined(separator: "\n"))
                }
            case .failure(let e):
                self.pet?.stopEating()
                self.alert("没吃成", e.localizedDescription)
            }
            self.refreshAll()
        }
    }

    /// Files dragged onto the pet.
    func feed(_ urls: [URL]) {
        guard canAct else {
            pet?.say("等我吃完这口……", seconds: 2)
            return
        }
        busy = .eating
        pet?.startEating()
        changed()
        // How big her bowl should be: measure what you gave her (a quick, capped look).
        DispatchQueue.global(qos: .utility).async {
            let bytes = Self.roughSize(urls)
            DispatchQueue.main.async { if self.busy == .eating { self.pet?.mealSize(bytes) } }
        }
        cli.feed(paths: urls.map { $0.path }) { r in
            self.busy = .none
            switch r {
            case .success(let res):
                let n = res.eaten?.count ?? 0
                let skipped = res.skipped ?? []
                if n > 0 {
                    self.pet?.ate(bytes: res.bytes, count: n, snacks: false)
                    if !skipped.isEmpty {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                            self.pet?.say("有 \(skipped.count) 样没吃：\(skipped[0].why)", seconds: 4)
                        }
                    }
                } else if let first = skipped.first {
                    self.pet?.refused(skipped.count == 1 ? "这个不能吃：\(first.why)" : "这些都不能吃：\(first.why)")
                } else {
                    self.pet?.stopEating()
                }
            case .failure(let e):
                self.pet?.oops(e.localizedDescription)
            }
            self.refreshAll()
        }
    }

    /// Total size of some files and folders, looking at no more than 20 000 files.
    static func roughSize(_ urls: [URL]) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0, seen = 0
        for u in urls {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey])
            if v?.isDirectory != true {
                total += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
                continue
            }
            guard let e = fm.enumerator(at: u, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]) else { continue }
            for case let f as URL in e {
                seen += 1
                if seen > 20_000 { return total }
                let fv = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey])
                if fv?.isRegularFile == true { total += Int64(fv?.totalFileAllocatedSize ?? fv?.fileSize ?? 0) }
            }
        }
        return total
    }

    func spit(_ entry: StomachEntry, batch: Bool = false, rename: Bool = false) {
        guard canAct, stomach.contains(where: { $0.id == entry.id }) else { return }
        working = true
        cli.spit(entry, batch: batch, rename: rename) { result in
            self.working = false
            switch result {
            case .success(let response):
                let skipped = response.skipped ?? []
                let paths = response.restored_paths ?? []
                var lines = skipped.map { "· \($0.path ?? $0.title)　\($0.why)" }
                if rename, !paths.isEmpty { lines += ["已恢复到"] + paths }
                if !lines.isEmpty {
                    self.alert(skipped.isEmpty ? "恢复完成" : "部分文件待恢复", lines.joined(separator: "\n"))
                } else {
                    self.pet?.say("放回原处啦～")
                }
            case .failure(let err):
                self.alert("恢复失败", err.localizedDescription)
            }
            self.refreshAll()
        }
    }

    func digestNow(_ e: StomachEntry) {
        guard canAct else { return }
        let a = NSAlert()
        a.messageText = "现在就消化「\(e.title)」？"
        a.informativeText = "会永久删除 \(Fmt.bytes(e.bytes))，之后就吐不出来了。"
        a.addButton(withTitle: "再等等")
        a.addButton(withTitle: "永久删除").hasDestructiveAction = true
        a.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertSecondButtonReturn, canAct, stomach.contains(e) else { return }
        working = true
        cli.digestNow(ids: [e.id]) { r in
            self.working = false
            switch r {
            case .success(let d):
                if d.bytes > 0 { self.lastDigest = d }
                if let errs = d.errors, !errs.isEmpty {
                    self.alert("没消化干净", errs.map { "· \($0.path ?? $0.title)：\($0.why)" }.joined(separator: "\n"))
                } else {
                    self.pet?.say("已删除 \(Fmt.bytes(d.bytes)) 的文件。")
                }
            case .failure(let err):
                self.alert("消化失败", err.localizedDescription)
            }
            self.refreshAll()
        }
    }

    /// A treat from your hand (white rice and friends).
    func treat(_ kind: String) {
        guard canAct else {
            pet?.say("等我吃完这口……", seconds: 2)
            return
        }
        cli.treat(kind: kind) { r in
            switch r {
            case .success(let t): self.pet?.treated(t)
            case .failure(let e): self.pet?.oops(e.localizedDescription)
            }
            self.refreshStatus()
        }
    }

    func setAutoSnacks(_ on: Bool) {
        do {
            try PetConfig.set("auto_snacks", on)
            refreshStatus()
        } catch {
            alert("没能保存清理设置", error.localizedDescription)
        }
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
