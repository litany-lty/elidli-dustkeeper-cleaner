import AppKit
import SwiftUI

struct TierDot: View {
    let tier: String
    var color: Color {
        switch tier {
        case "snack": return Color(red: 0.3, green: 0.78, blue: 0.62)
        case "meal": return Color(red: 1, green: 0.58, blue: 0.25)
        default: return Color.gray
        }
    }
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

enum CleanerPane: String, CaseIterable {
    case disk = "磁盘急救", menu = "候选文件", space = "空间分析", protected = "已保护"
}

extension String {
    var compactPath: String { (self as NSString).abbreviatingWithTildeInPath }
}

func reveal(_ paths: [String]) {
    NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
}

struct MenuView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let img = Bundle.main.image(forResource: "menubar") {
                    Image(nsImage: img).resizable().interpolation(.high).frame(width: 36, height: 36)
                }
                Picker("查看", selection: Binding(get: { model.pane }, set: { pane in
                    model.pane = pane
                    if pane == .disk { model.inspectDisk() }
                })) {
                    ForEach(CleanerPane.allCases, id: \.self) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                if !model.canAct { ProgressView().controlSize(.small) }
                if let date = model.pane == .disk ? model.disk.report?.scanned_at : model.menu?.scanned_at {
                    Text(date.formatted(date: .omitted, time: .shortened) + " 扫描").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    if model.pane == .disk { model.inspectDisk() } else { model.scan() }
                } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
                    .disabled(!model.canAct)
            }
            .padding(.horizontal, 18).frame(height: 62)
            Divider()
            if model.pane != .disk, let issue = model.issue {
                HStack {
                    Label(issue, systemImage: "exclamationmark.triangle").lineLimit(2).help(issue)
                    Spacer()
                    Button { model.issue = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("关闭提示")
                }
                .font(.callout).padding(12).background(Color.orange.opacity(0.12))
            }
            switch model.pane {
            case .disk: DiskCleanupView(model: model)
            case .menu: CandidateList(model: model)
            case .space: SpaceView(report: model.menu?.space)
            case .protected: ProtectedList(model: model)
            }
        }
        .frame(minWidth: 740, idealWidth: 800, minHeight: 540, idealHeight: 600)
    }
}

struct EmptyList: View {
    let icon: String
    let text: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 32, weight: .light))
            Text(text)
        }
        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CandidateList: View {
    @ObservedObject var model: AppModel
    private let tiers = ["snack", "meal", "maybe"]

    private func toggleAll(_ ids: Set<String>) {
        if ids.isSubset(of: model.selected) { model.selected.subtract(ids) }
        else { model.selected.formUnion(ids) }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.selected.contains(id) }, set: { on in
            if on { model.selected.insert(id) } else { model.selected.remove(id) }
        })
    }

    var body: some View {
        let groups = Dictionary(grouping: model.candidates, by: \.tier)
        let notes = model.menu?.notes ?? []
        if model.candidates.isEmpty && notes.isEmpty {
            EmptyList(icon: "sparkles", text: model.menu == nil ? "扫描后会在这里列出候选文件" : "这次没有待清理的文件")
        } else {
            List {
                ForEach(tiers, id: \.self) { tier in
                    if let items = groups[tier] {
                        let ids = Set(items.map(\.id))
                        Section {
                            ForEach(items.sorted { $0.bytes > $1.bytes }) { c in
                                CandidateRow(c: c, isOn: binding(c.id), model: model)
                            }
                        } header: {
                            HStack(spacing: 7) {
                                TierDot(tier: tier)
                                Text(Fmt.tierName(tier))
                                Text("\(items.count) 样 · \(Fmt.bytes(items.reduce(0) { $0 + $1.bytes }))")
                                    .fontWeight(.regular)
                                Spacer()
                                if tier != "maybe" {
                                    Button(ids.isSubset(of: model.selected) ? "全不选" : "全选") { toggleAll(ids) }
                                        .buttonStyle(.link)
                                }
                            }
                        }
                    }
                }
                if !notes.isEmpty {
                    Section("本次跳过") {
                        ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                            Label(note, systemImage: "shield.lefthalf.filled").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .disabled(!model.canAct)
        }
        Divider()
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.selected.isEmpty ? "共 \(model.candidates.count) 样" : "已选 \(model.selected.count) 样 · \(Fmt.bytes(model.selectedBytes))")
                    .fontWeight(.semibold).monospacedDigit()
                Text(model.retention).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !model.selected.isEmpty {
                Menu("保留") {
                    Button("跳过这次") { model.ignore(ids: Array(model.selected)) }
                    Button("始终保护这些路径") { model.ignore(ids: Array(model.selected), always: true) }
                }
                .fixedSize().disabled(!model.canAct)
            } else if let last = model.newestEntry {
                Button(model.undoLabel) { model.spit(last, batch: true) }.disabled(!model.canAct)
            }
            Button { model.eatSelected() } label: { Label("放进胃里", systemImage: "takeoutbag.and.cup.and.straw") }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .disabled(model.selected.isEmpty || !model.canAct)
        }
        .padding(16)
    }
}

private struct CandidateRow: View {
    let c: Candidate
    @Binding var isOn: Bool
    let model: AppModel
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(c.title, isOn: $isOn).labelsHidden().toggleStyle(.checkbox).padding(.top, 7)
            Image(nsImage: NSWorkspace.shared.icon(forFile: c.paths.first ?? "/"))
                .resizable().interpolation(.high).frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(c.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(c.reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(expanded ? c.paths : Array(c.paths.prefix(1)), id: \.self) { path in
                    Button(path.compactPath) { reveal([path]) }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .font(.caption).lineLimit(1).truncationMode(.middle).help(path)
                }
                if c.paths.count > 1 {
                    Button(expanded ? "收起" : "查看全部 \(c.paths.count) 个路径") { expanded.toggle() }
                        .font(.caption).buttonStyle(.link)
                }
                if let keep = c.keep_path {
                    Button("保留原件　" + keep.compactPath) { reveal([keep]) }
                        .font(.caption).buttonStyle(.link).lineLimit(1).truncationMode(.middle).help(keep)
                }
            }
            Spacer()
            Text((c.size_exact ? "" : "≥ ") + Fmt.bytes(c.bytes)).fontWeight(.medium).monospacedDigit().fixedSize()
            Menu {
                Button("在访达中显示") { reveal(c.paths) }
                Divider()
                Button("跳过这次") { model.ignore(ids: [c.id]) }
                Button("始终保护") { model.ignore(ids: [c.id], always: true) }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button("在访达中显示") { reveal(c.paths) }
            Button("跳过这次") { model.ignore(ids: [c.id]) }
            Button("始终保护") { model.ignore(ids: [c.id], always: true) }
        }
    }
}

private struct ProtectedList: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if model.protectedPaths.isEmpty {
            EmptyList(icon: "shield", text: "在候选文件中选择「始终保护」，以后扫描就会跳过它")
        } else {
            List(model.protectedPaths, id: \.self) { path in
                HStack(spacing: 12) {
                    Image(systemName: "shield.fill").foregroundStyle(.teal)
                    Button(path.compactPath) { reveal([path]) }.buttonStyle(.plain)
                        .lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    Button("解除保护") { model.unprotect(path) }.disabled(!model.canAct)
                }.padding(.vertical, 7)
            }
        }
    }
}

private struct SpaceView: View {
    let report: SpaceReport?
    @State private var group = "app"
    @State private var growthFirst = false
    private let scopes = ["app": "应用缓存", "project": "项目依赖与产物", "category": "文件类别"]
    private let hues: [String: Color] = ["app": .teal, "project": .indigo, "category": .orange]

    var body: some View {
        if let report, !report.items.isEmpty {
            let rows = report.items.filter { $0.group == group }.sorted {
                if growthFirst && $0.delta_bytes != $1.delta_bytes { return $0.delta_bytes > $1.delta_bytes }
                return $0.bytes > $1.bytes
            }
            let peak = max(1, rows.map(\.bytes).max() ?? 1)
            let approximate = report.items.contains { !$0.exact }
            VStack(alignment: .leading, spacing: 15) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("扫描范围内").foregroundStyle(.secondary)
                    Text((approximate ? "≥ " : "") + Fmt.bytes(report.total_bytes))
                        .font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                    Spacer()
                    if let previous = report.previous_at {
                        Text("对比 \(previous.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("按增长排序", isOn: $growthFirst).toggleStyle(.switch).controlSize(.small)
                    }
                }
                HStack(spacing: 12) {
                    ForEach(["app", "project", "category"], id: \.self) { key in
                        let items = report.items.filter { $0.group == key }
                        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
                        let selected = group == key
                        let hue = hues[key] ?? .teal
                        Button { group = key } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Circle().fill(hue).frame(width: 8, height: 8)
                                    Text(scopes[key] ?? "").fontWeight(.medium)
                                    Spacer()
                                }
                                Text((items.contains { !$0.exact } ? "≥ " : "") + Fmt.bytes(total))
                                    .monospacedDigit().font(.title3.weight(.semibold))
                            }
                            .padding(12).background(selected ? hue.opacity(0.12) : Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? hue : .clear, lineWidth: 1.3))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }.padding(20)
            Divider()
            if rows.isEmpty {
                EmptyList(icon: "chart.bar", text: "本次扫描没有这类记录")
            } else {
                List(rows) { item in
                    Button { reveal([item.path]) } label: {
                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    if item.anomaly { Image(systemName: "arrow.up.right.circle.fill").foregroundStyle(.orange) }
                                }
                                Text(item.path.compactPath).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            GeometryReader { geo in
                                Capsule().fill(Color.primary.opacity(0.06))
                                Capsule().fill(hues[group] ?? .teal)
                                    .frame(width: geo.size.width * CGFloat(item.bytes) / CGFloat(peak))
                            }.frame(width: 160, height: 7)
                            Text((item.exact ? "" : "≥ ") + Fmt.bytes(item.bytes)).fontWeight(.medium)
                                .frame(width: 98, alignment: .trailing)
                            if report.previous_at != nil {
                                Text(item.delta_bytes == 0 ? "" : (item.delta_bytes > 0 ? "+" : "−") + Fmt.bytes(abs(item.delta_bytes)))
                                    .foregroundColor(item.anomaly ? .orange : .secondary)
                                    .frame(width: 92, alignment: .trailing)
                            }
                        }.monospacedDigit().padding(.vertical, 7).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("在访达中显示 " + item.path)
                }
            }
        } else {
            EmptyList(icon: "chart.bar", text: "重新扫描后查看空间分布")
        }
    }
}

struct StomachView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("暂存 " + Fmt.bytes(model.stomach.reduce(0) { $0 + $1.bytes })).font(.title2.bold())
                    if let last = model.lastDigest {
                        Text("上次删除 \(Fmt.bytes(last.bytes))" + Fmt.diskChange(last.free_change))
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("暂存仍占用磁盘空间，消化前可以撤回").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let last = model.newestEntry {
                    Button { model.spit(last, batch: true) } label: { Label(model.undoLabel, systemImage: "arrow.uturn.backward") }
                        .controlSize(.large).disabled(!model.canAct)
                }
            }.padding(18)
            Divider()
            if model.stomach.isEmpty {
                EmptyList(icon: "takeoutbag.and.cup.and.straw", text: "胃里空空的")
            } else {
                List(model.stomach) { entry in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if entry.digest_paused == true {
                                Label("等待确认删除", systemImage: "pause.circle").foregroundStyle(.orange)
                            } else {
                                Text("预计 \(entry.digest_at.formatted(date: .abbreviated, time: .shortened)) 删除")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if let note = entry.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                            ForEach((entry.bites ?? []).filter { $0.gone != true && $0.restored_to == nil }, id: \.stored) { bite in
                                Text(bite.orig.compactPath).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(bite.orig)
                            }
                        }
                        Spacer()
                        Text(Fmt.bytes(entry.bytes)).monospacedDigit().fixedSize()
                        Button("放回原处") { model.spit(entry) }
                        Menu {
                            Button("重名时改名恢复") { model.spit(entry, rename: true) }
                            Divider()
                            Button("现在消化…", role: .destructive) { model.digestNow(entry) }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
                    }.padding(.vertical, 7)
                }.disabled(!model.canAct)
            }
        }
        .frame(minWidth: 660, idealWidth: 720, minHeight: 400, idealHeight: 490)
    }
}

struct CreditsView: View {
    private var text: String {
        let parts = ["whale-girl-q", "whale-girl"].compactMap { dir -> String? in
            guard let u = Bundle.main.url(forResource: "CREDITS", withExtension: "md", subdirectory: dir) else { return nil }
            return try? String(contentsOf: u, encoding: .utf8)
        }
        return parts.isEmpty ? "找不到 CREDITS.md" : parts.joined(separator: "\n\n———\n\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                Text(text).font(.system(size: 12)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Link("上善（Bilibili）", destination: URL(string: "https://space.bilibili.com/4456176")!)
                    Link("ZipZipPipe（Bilibili）", destination: URL(string: "https://space.bilibili.com/4168597")!)
                    Link("CC BY-NC-SA 4.0", destination: URL(string: "https://creativecommons.org/licenses/by-nc-sa/4.0/deed.zh-hans")!)
                }
                HStack {
                    Link("vlln/whale-girl", destination: URL(string: "https://github.com/vlln/whale-girl")!)
                }
                HStack {
                    Text("用到时才下载（Apache 2.0）：")
                    Link("Qwen3-ASR", destination: URL(string: "https://github.com/QwenLM/Qwen3-ASR")!)
                    Link("Kokoro", destination: URL(string: "https://huggingface.co/hexgrad/Kokoro-82M-v1.1-zh")!)
                    Link("sherpa-onnx", destination: URL(string: "https://github.com/k2-fsa/sherpa-onnx")!)
                    Text("· 天气：")
                    Link("Open-Meteo.com（CC BY 4.0）", destination: URL(string: "https://open-meteo.com/")!)
                }
            }
            .font(.caption)
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 420)
    }
}
