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

    weak var pet: PetController?
    var onChange: (() -> Void)?
    private let cli = ForageCLI.shared

    var candidates: [Candidate] { menu?.candidates ?? [] }
    var mealCount: Int { candidates.filter { $0.tier == "meal" }.count }
    var selectedBytes: Int64 { candidates.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.bytes } }

    private func changed() { onChange?() }

    // MARK: loading

    func refreshAll() {
        refreshStatus()
        loadMenu()
        loadStomach()
    }

    func refreshStatus(_ then: (() -> Void)? = nil) {
        cli.status { r in
            if case .success(let s) = r { self.status = s }
            self.changed()
            then?()
        }
    }

    func loadMenu() {
        cli.menu { r in
            switch r {
            case .success(let m):
                self.menu = m
                self.keepPicks(m)
            case .failure:
                self.menu = nil
                self.selected = []
            }
            self.changed()
        }
    }

    /// Nothing on the menu is picked until you pick it (you order for her).
    /// A reload keeps your picks that are still on it.
    private func keepPicks(_ m: ForageMenu) {
        selected.formIntersection((m.candidates ?? []).map { $0.id })
    }

    func loadStomach() {
        cli.stomach { r in
            if case .success(let s) = r { self.stomach = s.sorted { $0.digest_at < $1.digest_at } }
            self.changed()
        }
    }

    // MARK: actions

    /// The periodic heartbeat: digest what is due, look for food when hungry
    /// or when the menu is old, and eat snacks if allowed.
    func tick() {
        guard busy == .none else { return }
        cli.tick { r in
            switch r {
            case .success(let t):
                self.status = t.status
                if let a = t.ate, let eaten = a.eaten, !eaten.isEmpty {
                    self.pet?.ate(bytes: a.bytes, count: eaten.count, snacks: true)
                } else if let d = t.digested, let list = d.digested, !list.isEmpty {
                    self.pet?.mention("消化掉 \(Fmt.bytes(d.bytes))，磁盘又空出来一点～")
                } else if t.scanned {
                    self.reactToFoundFood(t.status)
                }
                self.loadMenu()
                self.loadStomach()
            case .failure(let e):
                self.pet?.oops(e.localizedDescription)
            }
            self.changed()
        }
    }

    func scan() {
        guard busy == .none else { return }
        busy = .foraging
        pet?.startForaging()
        changed()
        cli.scan { r in
            self.busy = .none
            switch r {
            case .success(let m):
                self.menu = m
                self.keepPicks(m)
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
        guard !ids.isEmpty, busy == .none else { return }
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
        guard busy == .none else {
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

    func spit(_ e: StomachEntry) {
        cli.spit(id: e.id) { r in
            switch r {
            case .success(let res):
                if let s = res.skipped, !s.isEmpty {
                    self.alert("有的没能放回去", s.map { "· \($0.path ?? $0.title)：\($0.why)" }.joined(separator: "\n"))
                } else {
                    self.pet?.say("吐出来了，「\(e.title)」已经放回原处。")
                }
            case .failure(let err):
                self.alert("吐不出来", err.localizedDescription)
            }
            self.refreshAll()
        }
    }

    func digestNow(_ e: StomachEntry) {
        let a = NSAlert()
        a.messageText = "现在就消化「\(e.title)」？"
        a.informativeText = "会永久删除 \(Fmt.bytes(e.bytes))，之后就吐不出来了。"
        a.addButton(withTitle: "消化掉")
        a.addButton(withTitle: "再等等")
        a.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        cli.digestNow(ids: [e.id]) { r in
            switch r {
            case .success(let d):
                if let errs = d.errors, !errs.isEmpty {
                    self.alert("没消化干净", errs.map { "· \($0.path ?? $0.title)：\($0.why)" }.joined(separator: "\n"))
                } else {
                    self.pet?.say("消化掉 \(Fmt.bytes(d.bytes))，磁盘空出来了！")
                }
            case .failure(let err):
                self.alert("消化失败", err.localizedDescription)
            }
            self.refreshAll()
        }
    }

    /// A treat from your hand (white rice and friends).
    func treat(_ kind: String) {
        guard busy == .none else {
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
        PetConfig.set("auto_snacks", on)
        refreshStatus()
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
