import AppKit
import SwiftUI

struct DiskItem: Decodable, Identifiable {
    let id, title, path: String
    let bytes: Int64
    let exact: Bool
    let reason: String
    let actionable: Bool
    let group: String
    var frames: RenderSequence?
    var clone_group: String?

    var isFrame: Bool { group == "render" || group == "proof" }
    var isSequence: Bool { group == "sequence" && frames != nil }

    var canRelease: Bool {
        group == "cache" && actionable && exact && bytes > 0 && !id.isEmpty && !id.contains(",")
    }
}

struct WorkActivity: Decodable, Identifiable {
    let path, largest_path: String
    let bytes, largest_bytes: Int64
    let files: Int
    let latest: Date
    var id: String { path }
    var folder: URL { URL(fileURLWithPath: path, isDirectory: true) }
}

struct DiskReport: Decodable {
    var recent_work: [WorkActivity]?
    let scanned_at: Date
    let free_bytes, total_bytes: Int64
    let items: [DiskItem]
    let notes: [String]

    var caches: [DiskItem] { items.filter(\.canRelease) }

    static func occupied(_ items: [DiskItem]) -> Int64 {
        var seen = Set<String>()
        var total: Int64 = 0
        for item in items {
            if let clone = item.clone_group, !clone.isEmpty, !seen.insert(clone).inserted { continue }
            total += item.bytes
        }
        return total
    }
}

struct DiskInspection {
    enum Phase { case idle, scanning, confirming, releasing, staging }
    var phase: Phase = .idle
    var report: DiskReport?
    var picks = Set<String>()
    var error: String?

    var selected: [DiskItem] {
        report?.items.filter { $0.group != "stomach" && picks.contains($0.id) } ?? []
    }

    var selectedCaches: [DiskItem] {
        selected.filter(\.canRelease)
    }

    var canStageSelection: Bool {
        !selected.isEmpty && selected.count == picks.count && selected.allSatisfy(\.exact)
    }

    var canCleanSelection: Bool {
        !selected.isEmpty && selected.count == picks.count && selectedCaches.count == selected.count
    }

    mutating func accept(_ report: DiskReport) {
        self = DiskInspection(report: report)
    }
}

struct ReleaseResult: Decodable {
    struct Skipped: Decodable {
        let id, why: String
    }
    let deleted_bytes: Int64
    let deleted_count: Int
    let free_change: Int64?
    let skipped: [Skipped]
}

extension AppModel {
    func inspectDisk() {
        guard canAct else { return }
        disk = DiskInspection(phase: .scanning)
        ForageCLI.shared.run(["disk", "--budget", "20s"], as: DiskReport.self) { response in
            switch response {
            case .success(let report):
                if let reading = DiskReading.current() { self.diskPulse.record(reading) }
                self.disk.accept(report)
                self.status?.disk = PetStatus.DiskInfo(free: report.free_bytes, total: report.total_bytes)
                self.onChange?()
            case .failure(let error):
                self.disk = DiskInspection(error: error.localizedDescription)
            }
        }
    }

    func confirmCacheRelease() {
        let items = disk.selectedCaches
        guard canAct, disk.canCleanSelection, items.count == disk.picks.count else { return }
        disk.phase = .confirming
        let warning = NSAlert()
        warning.alertStyle = .warning
        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
        warning.messageText = "永久删除 \(items.count) 项缓存，共 \(Fmt.bytes(total))？"
        warning.informativeText = "清理后无法撤回。下次使用时，应用可能需要重新下载或编译。"
        let paths = NSHostingView(rootView: ConfirmationPaths(items: items))
        paths.frame.size = NSSize(width: 410, height: min(230, 48 * items.count))
        warning.accessoryView = paths
        warning.addButton(withTitle: "取消")
        warning.addButton(withTitle: "永久删除").hasDestructiveAction = true
        guard warning.runModal() == .alertSecondButtonReturn else {
            disk.phase = .idle
            return
        }

        disk.phase = .releasing
        let ids = items.map(\.id).joined(separator: ",")
        ForageCLI.shared.run(["release", "--confirm", "--ids", ids], as: ReleaseResult.self) { response in
            self.disk = DiskInspection()
            self.refreshAll()
            self.inspectDisk()
            switch response {
            case .success(let result):
                let title = (result.deleted_count == 0
                    ? "本次未删除缓存"
                    : "已删除 \(result.deleted_count) 项缓存，共 \(Fmt.bytes(result.deleted_bytes))") + Fmt.diskChange(result.free_change)
                let skipped = result.skipped.map { skip in
                    let name = items.first { $0.id == skip.id }?.title ?? "缓存"
                    return "已跳过「\(name)」\n\(skip.why)"
                }
                let detail = skipped.isEmpty ? "正在重新检查磁盘可用空间。" : skipped.joined(separator: "\n\n")
                self.alert(title, detail)
            case .failure(let error):
                self.alert("清理中断，请核对扫描结果和暂存记录", error.localizedDescription)
            }
        }
    }

    /// Explicit manual staging from the disk review. This is the same feed path
    /// as dragging files onto her; the stomach keeps the original locations.
    func stageDisk() {
        let items = disk.selected
        guard canAct, !items.isEmpty, items.count == disk.picks.count,
              items.allSatisfy(\.exact) else { return }
        disk.phase = .staging
        busy = .eating
        pet?.startEating(bytes: items.reduce(0) { $0 + $1.bytes })
        onChange?()
        ForageCLI.shared.feed(paths: items.map(\.path)) { response in
            self.busy = .none
            var notice: (String, String)?
            switch response {
            case .success(let result):
                let count = result.eaten?.count ?? 0
                if count > 0 {
                    self.pet?.ate(bytes: result.bytes, count: count, snacks: false)
                } else {
                    self.pet?.stopEating()
                }
                if let skipped = result.skipped, !skipped.isEmpty {
                    let lines = skipped.prefix(12).map { (skip: SkipItem) -> String in
                        var where_ = ""
                        if let path = skip.path {
                            where_ = "（" + (path as NSString).lastPathComponent + "）"
                        }
                        return "· " + skip.title + where_ + "：" + skip.why
                    }
                    notice = ("有 \(skipped.count) 样没吃", lines.joined(separator: "\n"))
                }
            case .failure(let error):
                self.pet?.stopEating()
                notice = ("没放进胃里", error.localizedDescription)
            }
            self.disk = DiskInspection()
            self.refreshAll()
            self.inspectDisk()
            if let notice { self.alert(notice.0, notice.1) }
        }
    }
}

private struct ConfirmationPaths: View {
    let items: [DiskItem]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(item.title).fontWeight(.medium)
                            Spacer()
                            Text(Fmt.bytes(item.bytes)).monospacedDigit()
                        }
                        Text(item.path.compactPath).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }
            .padding(.trailing, 12)
        }
    }
}

enum DiskFilter: String, CaseIterable {
    case all = "全部", recent = "最近变动", cache = "可清理缓存", projects = "渲染工程", frames = "渲染文件", review = "其他占用"

    func includes(_ item: DiskItem) -> Bool {
        if item.group == "stomach" { return false }
        switch self {
        case .all: return true
        case .recent: return false
        case .cache: return item.canRelease
        case .projects: return item.isSequence
        case .frames: return item.isFrame
        case .review: return !item.canRelease && !item.isFrame && !item.isSequence
        }
    }
}

struct DiskCleanupView: View {
    @ObservedObject var model: AppModel
    @State private var sequenceID: String?
    private var filter: DiskFilter { model.diskFilter }

    var body: some View {
        if let report = model.disk.report {
            VStack(spacing: 0) {
                capacity(report)
                Divider()
                let rows = report.items.filter(filter.includes)
                if filter == .recent {
                    RecentWorkList(rows: report.recent_work ?? [])
                } else if rows.isEmpty {
                    EmptyList(icon: "checkmark.shield", text: filter == .cache ? "暂无通过检查的闲置缓存" : "本次扫描没有这类文件")
                } else if filter == .projects {
                    RenderProjects(model: model, rows: rows, selection: $sequenceID)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            directoryRows(rows)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                    }
                    .id(filter)
                }
                if filter != .projects || rows.isEmpty {
                    Divider()
                    actions(report)
                }
            }
            .onChange(of: filter) { value in
                guard let report = model.disk.report else { return }
                if value == .recent || value == .projects {
                    model.disk.picks.removeAll()
                } else {
                    model.disk.picks.formIntersection(Set(report.items.filter(value.includes).map(\.id)))
                }
            }
        } else if let error = model.disk.error {
            EmptyList(icon: "exclamationmark.triangle", text: error)
                .padding(24).textSelection(.enabled)
        } else {
            VStack(spacing: 14) {
                if let reading = model.diskPulse.current {
                    Text("可用 \(Fmt.bytes(reading.free))")
                        .font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(model.diskPulse.pressure.needsAttention ? Color.red : Color.primary)
                }
                ProgressView()
                Text(model.disk.phase == .scanning ? "正在核对缓存、工作目录和渲染工程…" : "正在等上一次操作结束…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.canAct) { ready in
                if ready && model.disk.error == nil && model.disk.report == nil { model.inspectDisk() }
            }
        }
    }

    @ViewBuilder
    private func directoryRows(_ rows: [DiskItem]) -> some View {
        let proofs = rows.filter { $0.group == "proof" }
        if proofs.isEmpty {
            files(rows)
        } else {
            files(rows.filter(\.canRelease))
            let bytes = DiskReport.occupied(proofs)
            Text("疑似画质校验帧 · \(proofs.count) 项占用 \(Fmt.bytes(bytes))")
                .font(.headline).padding(.top, 8)
            files(proofs)
            let others = rows.filter { !$0.canRelease && $0.group != "proof" }
            if !others.isEmpty {
                Text("其他待核对文件").font(.headline).padding(.top, 8)
                files(others)
            }
        }
    }

    private func files(_ items: [DiskItem]) -> some View {
        ForEach(items) { item in
            DiskRow(item: item, picks: $model.disk.picks) {
                sequenceID = item.id
                model.diskFilter = .projects
            }
            .disabled(model.disk.phase != .idle)
        }
    }

    private func capacity(_ report: DiskReport) -> some View {
        let pulse = model.diskPulse
        let free = max(0, pulse.current?.free ?? report.free_bytes)
        let total = max(1, pulse.current?.total ?? report.total_bytes)
        let remaining = min(1, Double(free) / Double(total))
        let low = pulse.pressure != .normal || remaining < 0.05 || free < 10 * 1_073_741_824
        let accent: Color = pulse.pressure.needsAttention ? .red : low ? .orange : .accentColor
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("可用").foregroundStyle(.secondary)
                        Text(Fmt.bytes(free)).font(.system(size: 25, weight: .semibold, design: .rounded))
                            .foregroundStyle(low ? accent : Color.primary).monospacedDigit()
                        Text("/ \(Fmt.bytes(total))").foregroundStyle(.secondary)
                        if low, pulse.pressure != .normal {
                            Text(pulse.pressure.label).font(.callout.weight(.medium)).foregroundStyle(accent)
                        }
                        Spacer()
                        Text(Fmt.diskUsage(remaining: remaining)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    GeometryReader { proxy in
                        Capsule().fill(Color.secondary.opacity(0.14))
                            .overlay(alignment: .leading) {
                                Capsule().fill(accent)
                                    .frame(width: proxy.size.width * (1 - remaining))
                            }
                    }.frame(height: 5).accessibilityHidden(true)
                }
                let stored = report.items.first { $0.group == "stomach" }
                let storedBytes = model.status?.stomach.bytes ?? stored?.bytes ?? 0
                if storedBytes > 0 {
                    Button { model.onOpenStomach?() } label: {
                        Label("暂存 \(Fmt.bytes(storedBytes))", systemImage: "tray.full")
                    }.controlSize(.large).help("查看暂存文件、恢复或消化")
                }
            }
            if pulse.trendText != nil || pulse.current?.swap != nil {
                HStack(spacing: 18) {
                    if let trend = pulse.trendText {
                        Label(trend, systemImage: (pulse.change?.bytes ?? 0) < 0 ? "arrow.down.right" : "arrow.up.right")
                            .foregroundStyle(low ? accent : Color.secondary)
                    }
                    if let swap = pulse.current?.swap {
                        Label("系统交换空间 \(Fmt.bytes(swap))", systemImage: "memorychip")
                            .help("macOS 随内存需求调节的磁盘占用")
                    }
                }.foregroundStyle(.secondary).font(.callout).monospacedDigit()
            }
            HStack(spacing: 10) {
                Picker("显示", selection: $model.diskFilter) {
                    ForEach(DiskFilter.allCases, id: \.self) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if !report.notes.isEmpty {
                    Button { model.alert("扫描范围", report.notes.joined(separator: "\n")) } label: {
                        ViewThatFits(in: .horizontal) {
                            Label("扫描提示", systemImage: "exclamationmark.circle").fixedSize()
                            Image(systemName: "exclamationmark.circle").accessibilityLabel("扫描提示")
                        }
                    }.buttonStyle(.link).help("扫描提示")
                }
                if filter == .recent {
                    Text("\(report.recent_work?.count ?? 0) 个目录").font(.callout).foregroundStyle(.secondary)
                } else {
                    let matches = report.items.filter(filter.includes)
                    let bytes = DiskReport.occupied(matches)
                    let estimate = matches.contains { !$0.exact } ? "至少 " : ""
                    Text("\(matches.count) 项占用 " + estimate + Fmt.bytes(bytes))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        .help("同一组 APFS 完整克隆只计一次。实际可用空间以消化后的系统读数为准。")
                }
            }
        }.padding(.horizontal, 21).padding(.vertical, 15)
    }

    private func actions(_ report: DiskReport) -> some View {
        let caches = report.caches
        let rows = report.items.filter(filter.includes)
        let selected = model.disk.selected
        let cacheIDs = Set(caches.map(\.id))
        let allCachesSelected = !caches.isEmpty && cacheIDs.isSubset(of: model.disk.picks)
        let cacheFilter = filter == .all || filter == .cache
        let hasStageItem = rows.contains { $0.exact }
        return HStack(spacing: 14) {
            if model.disk.phase == .releasing {
                ProgressView().controlSize(.small)
                Text("正在复核并清理所选缓存…")
                Spacer()
            } else if model.disk.phase == .staging {
                ProgressView().controlSize(.small)
                Text("正在把所选放进胃里…")
                Spacer()
            } else if filter == .recent {
                Text("近 24 小时有变动的工作文件 · 按当前占用排序，含共享数据块")
                    .foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("查看可清理缓存") { model.diskFilter = .cache }
            } else if rows.isEmpty {
                Label(filter == .cache ? "暂无通过检查的闲置缓存" : "本次扫描没有这类文件",
                      systemImage: filter == .cache ? "checkmark.shield" : "tray")
                    .foregroundStyle(.secondary)
                Spacer()
                if !caches.isEmpty {
                    Button("查看可清理缓存") { model.diskFilter = .cache }
                } else {
                    Button("查看候选文件") { model.pane = .menu }
                }
            } else {
                if cacheFilter && !caches.isEmpty {
                    Button(allCachesSelected ? "取消选中缓存" : "全选可清理缓存") {
                        if allCachesSelected {
                            model.disk.picks.subtract(cacheIDs)
                        } else {
                            model.disk.picks.formUnion(cacheIDs)
                        }
                    }
                }
                if selected.isEmpty {
                    if cacheFilter && !caches.isEmpty {
                        Text("可清理 " + Fmt.bytes(caches.reduce(0) { $0 + $1.bytes }))
                            .foregroundStyle(.secondary)
                    } else if hasStageItem {
                        Text("勾选后可放进胃里")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("已选 \(selected.count) 项，共 \(Fmt.bytes(selected.reduce(0) { $0 + $1.bytes }))")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !cacheFilter && !caches.isEmpty {
                    Button("查看可清理缓存") { model.diskFilter = .cache }
                }
                if cacheFilter && !caches.isEmpty {
                    Button("核对并清理…") { model.confirmCacheRelease() }
                        .buttonStyle(.bordered).controlSize(.large)
                        .disabled(!model.disk.canCleanSelection || !model.canAct)
                        .help(model.disk.canCleanSelection ? "核对路径和大小后永久删除所选缓存" :
                                (model.disk.selected.isEmpty ? "勾选可清理缓存后可永久清理" : "所选里有不能直接清理的项目，可改用放进胃里"))
                }
                if hasStageItem {
                    Button { model.stageDisk() } label: {
                        Label("放进胃里", systemImage: "takeoutbag.and.cup.and.straw")
                    }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(!model.disk.canStageSelection || !model.canAct)
                        .help("先暂存，仍占空间；可在胃里放回或消化")
                }
            }
        }.padding(.horizontal, 20).frame(height: 59).disabled(!model.canAct)
    }
}

private struct DiskRow: View {
    let item: DiskItem
    @Binding var picks: Set<String>
    let compare: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Toggle(item.title, isOn: Binding(get: { picks.contains(item.id) }, set: { checked in
                if checked { picks.insert(item.id) } else { picks.remove(item.id) }
            })).toggleStyle(.checkbox).labelsHidden().frame(width: 18)
                .disabled(!item.exact)
                .help(item.exact ? "勾选后可放进胃里" : "这项没有完整盘点，暂时不能放进胃里")
            Image(systemName: icon)
                .foregroundStyle(item.isFrame || item.isSequence ? Color.indigo : Color.secondary)
                .font(.system(size: 17)).frame(width: 23)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if let frames = item.frames {
                        Text("\(frames.count) 帧").foregroundStyle(.secondary).fixedSize()
                    } else if item.clone_group != nil {
                        Label("已共享", systemImage: "square.on.square").font(.callout).foregroundStyle(.secondary).fixedSize()
                    }
                    if item.canRelease {
                        Label("可清理", systemImage: "checkmark.shield.fill")
                            .font(.callout).foregroundStyle(.green).fixedSize()
                    }
                }
                Text(item.reason).foregroundStyle(.secondary).font(.callout).lineLimit(2).help(item.reason)
                Text(item.path.compactPath).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if item.isSequence {
                Button("对照画面", action: compare).buttonStyle(.link)
            }
            Text((item.exact ? "" : "≥ ") + Fmt.bytes(item.bytes))
                .monospacedDigit().fontWeight(.medium).fixedSize()
            Button { reveal([item.path]) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示 \(item.title)")
        }.padding(.vertical, 7).padding(.horizontal, 4)
    }

    private var icon: String {
        if item.isSequence { return "photo.on.rectangle.angled" }
        if item.isFrame { return "film.stack" }
        if item.group == "cache" { return "archivebox" }
        return "doc.text.magnifyingglass"
    }
}
