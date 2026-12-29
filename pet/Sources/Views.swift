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
    case disk = "智能扫描", menu = "食物菜单", space = "空间分析", protected = "已保护"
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
                AgentTabs("查看", Binding(get: { model.pane }, set: { pane in
                    model.pane = pane
                    if pane == .disk { model.inspectDisk() }
                    if pane == .protected {model.loadProtected()}
                    if (pane == .space || pane == .menu) && model.menu == nil && model.canAct {model.scan()}
                }), CleanerPane.allCases.map { ($0,$0.rawValue) }).fixedSize().disabled(model.disk.phase != .idle)
                Spacer()
                if !model.canAct { ProgressView().controlSize(.small) }
                if let date = model.pane == .disk ? model.disk.report?.scanned_at : model.menu?.scanned_at {
                    Text(date.formatted(date: .omitted, time: .shortened) + " 扫描").reviewNote(.caption)
                }
                Button {
                    if model.pane == .disk { model.inspectDisk(force:true,workspace:model.disk.report?.workspace) }
                    else {
                        model.selected.removeAll()
                        model.scan(review: model.pane == .menu ? model.foodFilter : nil)
                    }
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
            case .space: SpaceView(report: model.menu?.space, notes: model.menu?.notes ?? [])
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

private extension FoodFilter {
    var scope: String {
        switch self {
        case .duplicates:
            return "扫描下载和桌面。1 MiB 起的文件还会在两层普通子目录中跨目录查重。较小文件和文件夹仅比对顶层近名副本。最近一天改动过的文件会跳过。"
        case .downloads:
            return "检查下载和桌面顶层的中断下载。文件需占用至少 1 MiB，连续 7 天没有变动，且确认当前没有占用。"
        case .installers:
            return "检查下载与桌面中的安装包，至少放置 3 天才会列出。"
        case .development:
            return "检查项目依赖、Xcode 和 Gradle 构建缓存、Homebrew 安装包及 npx 临时工具。正在使用或无法完整读取的目录会跳过。"
        case .cache:
            return "缓存近 3 天有改动、正在使用或包含用户数据时保留。npx 临时工具需至少闲置 14 天。"
        case .recommended:
            return "优先列出可再生缓存、旧安装包、下载残留和已比对的副本，需能完整计量且预计可腾出空间。"
        case .all:
            return "检查下载、桌面、应用缓存与日志、开发项目及部分主目录文件。已保护路径和恢复后未改动的文件会跳过。"
        }
    }
}

private struct ScanDetails: View {
    let scope: String
    let notes: [String]
    @State private var presented = false

    var body: some View {
        Button(notes.isEmpty ? "扫描范围" : "范围与跳过原因 (\(notes.count))") { presented.toggle() }
            .buttonStyle(.link).fixedSize()
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("扫描范围").font(.headline)
                    Text(scope).fixedSize(horizontal: false, vertical: true)
                    if !notes.isEmpty {
                        Divider()
                        Text("本次扫描记录").font(.headline)
                        AgentPreview(spacing:10){
                            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                                Text(note).fixedSize(horizontal: false, vertical: true)
                            }
                        }.frame(height: min(220, CGFloat(notes.count) * 56))
                    }
                }
                .textSelection(.enabled).padding(16).frame(width: 370)
            }
    }
}

private struct CandidateList: View {
    @ObservedObject var model: AppModel
    private let tiers = ["snack", "meal", "maybe"]

    var body: some View {
        let items = model.visibleCandidates
        let groups = Dictionary(grouping: items, by: \.tier)
        HStack(spacing: 14) {
            if let source=model.coachSource{
                Label(source.label,systemImage:"folder").font(.headline).lineLimit(1).truncationMode(.middle).help(source.path)
                Spacer()
                Button("查看所有位置"){model.coachSource=nil}.buttonStyle(.link).disabled(!model.canAct)
            }else{
                AgentTabs("筛选", $model.foodFilter, FoodFilter.allCases.map { ($0,$0.rawValue) }).disabled(!model.canAct)
            }
            ScanDetails(scope: model.foodFilter.scope, notes: model.menu?.notes ?? [])
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        if model.busy == .foraging {
            VStack(spacing:8) {
                PetPortrait(pose:"search",animated:true).frame(width:110,height:110)
                Text("正在核对文件和占用情况…").foregroundStyle(.secondary)
                ProgressView().controlSize(.small)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        } else if items.isEmpty {
            VStack(spacing: 10) {
                Text(model.menu == nil ? "扫描后可以逐项选择文件" : model.coachSource != nil ? "这个位置先保留" : "这次没有符合「\(model.foodFilter.rawValue)」的文件")
                    .font(.headline)
                Text(model.coachSource==nil ? model.foodFilter.scope:"这里确实占用空间，但这次没有核实到可以单独暂存的文件。").foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 380)
                if let source=model.coachSource {
                    Text(source.cost).reviewNote()
                } else if let first = model.foodFilter.relevantNote(model.menu?.notes) {
                    Text(first).reviewNote()
                        .multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 470).help(first)
                }
                if model.coachSource==nil && !model.candidates.isEmpty && model.foodFilter != .all {
                    Button("查看全部候选") { model.foodFilter = .all }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(tiers, id: \.self) { tier in
                    if let rows = groups[tier] {
                        Section {
                            ForEach(rows.sorted { $0.bytes > $1.bytes }) { item in
                                if let files = item.duplicateFiles, let choice = model.duplicateChoice(for: item) {
                                    DuplicateRow(c: item, files: files, choice: choice, model: model)
                                } else {
                                    CandidateRow(c: item, model: model)
                                }
                            }
                        } header: {
                            tierHeader(tier, rows)
                        }
                    }
                }
            }
            .disabled(!model.canAct)
        }
        if model.busy != .foraging && (!items.isEmpty || model.cleanupNotice != nil || !model.selected.isEmpty || model.newestEntry != nil) {
            Divider()
            CandidateActions(model: model)
        }
    }

    private func tierHeader(_ tier: String, _ rows: [Candidate]) -> some View {
        let allPicked = rows.allSatisfy { item in
            if let choice = model.duplicateChoice(for: item) { return choice.paths.count == item.paths.count }
            return model.selected.contains(item.id)
        }
        let count = model.totals(rows).count
        return HStack(spacing: 7) {
            TierDot(tier: tier)
            Text(tier == "maybe" ? "逐项确认" : Fmt.tierName(tier))
            Text("\(count) 项可暂存").fontWeight(.regular)
            Spacer()
            if tier != "maybe" {
                Button(allPicked ? "取消全选" : "全选本组") {
                    for item in rows { model.pick(item, selected: !allPicked) }
                }.buttonStyle(.link)
            }
        }
    }
}

private struct CandidateActions: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let picked = model.visibleSelected
        let total = model.totals(model.visibleCandidates, selectedOnly: !picked.isEmpty)
        let hidden = model.hiddenSelectionCount
        let whole = picked.allSatisfy(model.canIgnore)
        VStack(alignment: .leading, spacing: 9) {
            if let notice = model.cleanupNotice {
                CleanupNotice(model: model, text: notice)
            }
            HStack(spacing: 10) {
                if total.count > 0 && (!picked.isEmpty || hidden == 0) {
                    Text((picked.isEmpty ? "可暂存 " : "已选 ") + "\(total.count) 项 · 占用 \(Fmt.bytes(total.bytes))")
                        .fontWeight(.semibold).monospacedDigit().fixedSize()
                }
                if hidden > 0 {
                    Text("筛选外另选 \(hidden) 项，本次跳过").foregroundStyle(.secondary)
                }
                if !model.selected.isEmpty {
                    Button("取消全部勾选") { model.selected.removeAll() }
                        .buttonStyle(.link).disabled(!model.canAct)
                }
                Spacer(minLength: 0)
                if model.foodFilter == .all, model.coachSource == nil, let last = model.newestEntry {
                    Button { model.spit(last, batch: true) } label: {
                        Label(model.undoLabel, systemImage: "arrow.uturn.backward")
                    }.controlSize(.small).fixedSize().disabled(!model.canAct).help(model.undoDetails)
                }
            }
            if total.count > 0 {
                actions(picked, total, whole)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func actions(_ picked: [Candidate], _ total: MenuTotals, _ whole: Bool) -> some View {
        HStack(spacing: 10) {
            if !picked.isEmpty {
                ViewThatFits(in:.horizontal) {
                    ServingTray(dishes:picked.prefix(5).map(\.dish)).fixedSize()
                    DishArt(dish:picked[0].dish,size:28)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                if total.shared {
                    Text("已分配 \(Fmt.bytes(total.allocated))，APFS 共享块只计一次，实际释放可能更少。")
                }
                Text("暂存可以撤回，仍占磁盘空间。永久删除会另行确认。")
                if !whole {
                    Text("跳过或保护仅适用于整组默认副本。")
                }
            }.reviewNote(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !picked.isEmpty {
                Button("跳过这次") { model.ignore(ids: picked.map(\.id)) }
                    .disabled(!model.canAct || !whole)
                    .help("从本次结果中移除，下次扫描可能再次列出")
                Button("始终保护") { model.ignore(ids: picked.map(\.id), always: true) }
                    .disabled(!model.canAct || !whole)
                    .help("今后扫描时跳过这些路径，可在「已保护」中解除")
            }
            Button(picked.isEmpty ? "移入暂存…" : "喂给她 · 移入暂存 \(total.count) 项…") { model.eatSelected() }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .disabled(picked.isEmpty || !model.canAct)
        }
    }
}

private struct CleanupNotice: View {
    @ObservedObject var model: AppModel
    let text: String
    var body: some View {
        HStack {
            Text(text).lineLimit(2).help(text)
            Spacer()
            Button { model.cleanupNotice = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("关闭提示")
        }
        .reviewNote()
    }
}

private struct CandidateOptions: View {
    let c: Candidate
    let model: AppModel
    var body: some View {
        Button("在访达中显示") { reveal(c.duplicateFiles?.map(\.path) ?? c.paths) }
        Divider()
        if model.canIgnore(c) {
            Button(c.kind == "duplicate" ? "跳过这组副本" : "跳过这次") { model.ignore(ids: [c.id]) }
            Button(c.kind == "duplicate" ? "始终保护这组副本" : "始终保护") { model.ignore(ids: [c.id], always: true) }
        } else {
            Button("还原本组的保留件与勾选") { model.resetDuplicate(c) }
        }
    }
}

private struct DuplicateRow: View {
    let c: Candidate
    let files: [DuplicateFile]
    let choice: DuplicateChoice
    let model: AppModel
    @State private var expanded = false

    var body: some View {
        let full = choice.paths.count == c.paths.count
        let total = model.totals([c], selectedOnly: !choice.paths.isEmpty)
        let preview = expanded ? files : Array(files.prefix(6))
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                FoodPlate(dish:c.dish,size:41,selected:!choice.paths.isEmpty)
                DishTitle(dish:c.dish,title:(choice.keep_path as NSString).lastPathComponent)
                Text("\(files.count) 份内容相同").foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 0)
                Button(full ? "取消勾选" : "全选其余 \(c.paths.count) 份") { model.pick(c, selected: !full) }
                    .buttonStyle(.link).fixedSize()
                Menu { CandidateOptions(c: c, model: model) } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
            }
            HStack(spacing: 10) {
                Text("保留").frame(width: 34)
                Text("暂存").frame(width: 34)
                Text("文件位置")
                Spacer()
                Text("已分配")
            }.reviewNote(.caption).padding(.horizontal, 5)
            VStack(spacing: 1) {
                ForEach(preview) { file in fileRow(file) }
            }
            if files.count > 6 {
                Button(expanded ? "收起" : "展开其余 \(files.count - 6) 份") { expanded.toggle() }
                    .buttonStyle(.link).font(.callout)
            }
            HStack(spacing: 8) {
                if c.keep_locked == true { Label("保留件已受保护", systemImage: "lock") }
                if files.contains(where: \.shared) { Text("APFS 共享") }
                Spacer()
                Text(choice.paths.isEmpty ? "可暂存 \(total.count) 份" : "已选 \(total.count) 份")
                Text("删除后预计释放 \(Fmt.bytes(total.bytes))").fontWeight(.medium).monospacedDigit()
            }.reviewNote()
        }
        .padding(.vertical, 8)
        .contextMenu { CandidateOptions(c: c, model: model) }
    }

    private func fileRow(_ file: DuplicateFile) -> some View {
        let kept = choice.keep_path == file.path
        let picked = choice.paths.contains(file.path)
        return HStack(spacing: 10) {
            Button { model.keep(file.path, in: c) } label: {
                Image(systemName: kept ? "largecircle.fill.circle" : "circle")
                    .foregroundColor(kept ? .accentColor : .secondary)
                    .frame(width: 34, height: 23).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(kept || c.keep_locked == true)
            .accessibilityLabel((kept ? "已保留 " : "改为保留 ") + file.path)
            .accessibilityAddTraits(kept ? .isSelected : [])
            .help(c.keep_locked == true ? "已保护的保留件必须留在原处" : "保留这份，其他文件需勾选后才会暂存")
            if kept {
                Text("—").foregroundStyle(.tertiary).frame(width: 34)
            } else {
                Toggle("暂存 \(file.path)", isOn: Binding(get: { picked }, set: { on in
                    model.stageCopy(file.path, in: c, selected: on)
                }))
                .toggleStyle(.checkbox).labelsHidden().frame(width: 34)
            }
            DishArt(dish:.file("",file.path),size:23)
            Button(file.path.compactPath) { reveal([file.path]) }
                .buttonStyle(.plain).lineLimit(1).truncationMode(.middle).help("在访达中显示 " + file.path)
            Spacer(minLength: 0)
            if file.shared { Text("共享").reviewNote(.caption) }
            Text(Fmt.bytes(file.bytes)).monospacedDigit().fixedSize()
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(kept ? Color.accentColor.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }
}

private struct CandidateRow: View {
    let c: Candidate
    @ObservedObject var model: AppModel
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(c.title, isOn: Binding(get: { model.selected.contains(c.id) }, set: { model.pick(c, selected: $0) }))
                .labelsHidden().toggleStyle(.checkbox).padding(.top, 7)
            Button {model.pick(c,selected:!model.selected.contains(c.id))} label:{
                FoodPlate(dish:c.dish,selected:model.selected.contains(c.id))
            }.buttonStyle(.plain).disabled(!model.canAct)
                .accessibilityLabel((model.selected.contains(c.id) ? "取消勾选":"勾选")+c.title+"，"+c.dish.name)
            VStack(alignment: .leading, spacing: 4) {
                DishTitle(dish:c.dish,title:c.title)
                Text(c.reason).reviewExplanation()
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
                if c.kind == "duplicate" {
                    Button("重新扫描可逐份选择副本和保留件") {
                        model.selected.removeAll()
                        model.scan(review: model.foodFilter)
                    }.font(.caption).buttonStyle(.link)
                }
            }
            Spacer()
            Text((c.size_exact ? "" : "≥ ") + Fmt.bytes(c.bytes)).fontWeight(.medium).monospacedDigit().fixedSize()
            Menu { CandidateOptions(c: c, model: model) } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
        }
        .padding(.vertical, 6)
        .contextMenu { CandidateOptions(c: c, model: model) }
    }
}

private struct ProtectedList: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing:0) {
            ReviewRow(Text("扫描和自动清理会跳过这些位置。").foregroundStyle(.secondary),
                Button("添加保护…") {model.chooseProtection()}.disabled(!model.canAct).controlSize(.large)).padding(16)
            Divider()
            protectedRows
        }
    }
    @ViewBuilder private var protectedRows: some View {
        if model.protectedPaths.isEmpty {
            EmptyList(icon: "shield", text: "可先添加文件或文件夹，也可在扫描后点「始终保护」")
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
    let notes: [String]
    @State private var chosenGroup: String?
    @State private var growthFirst = false
    private let scope = "汇总已盘点的应用缓存、项目依赖与构建产物，以及下载、桌面等位置的部分文件。这里显示扫描时的占用，暂存和共享文件也可能计入。"
    private let scopes = ["app": "应用缓存", "project": "项目依赖与产物", "category": "文件类别"]
    private let hues: [String: Color] = ["app": .teal, "project": .indigo, "category": .orange]

    var body: some View {
        if let report, !report.items.isEmpty {
            let groups = report.orderedGroups
            let group = chosenGroup.flatMap { groups.contains($0) ? $0 : nil } ?? groups.first ?? "app"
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
                    ScanDetails(scope: scope, notes: notes)
                    Spacer()
                    if let previous = report.previous_at {
                        Text("对比 \(previous.formatted(date: .abbreviated, time: .shortened))")
                            .reviewNote(.caption)
                        Toggle("按增长排序", isOn: $growthFirst).toggleStyle(.switch).controlSize(.small)
                    }
                }
                HStack(spacing: 12) {
                    ForEach(groups, id: \.self) { key in
                        let items = report.items.filter { $0.group == key }
                        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
                        let selected = group == key
                        let hue = hues[key] ?? .teal
                        Button { chosenGroup = key } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Circle().fill(hue).frame(width: 8, height: 8)
                                    Text(scopes[key] ?? key).fontWeight(.medium)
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
                                Text(item.review ?? item.path.compactPath).reviewNote(.caption)
                                    .lineLimit(2).truncationMode(.middle).help(item.path.compactPath)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            AgentBar(value:item.bytes,peak:peak,ink:hues[group] ?? .teal).frame(width:160,height:7)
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
            VStack(spacing: 10) {
                Text(report == nil ? "重新扫描后查看空间分布" : "扫描范围内暂无可显示的占用记录").font(.headline)
                ScanDetails(scope: scope, notes: notes)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct StomachView: View {
    @ObservedObject var model: AppModel
    @State private var group: StomachGroup?
    @State private var query=""
    @State private var preview: StomachEntry?
    @State private var practiceRecovery=false
    @FocusState private var searching:Bool
    @State var checking: String?
    @State var findings: [String: StoredFinding] = [:]

    private var rows: [StomachEntry] {
        let risk=Set(model.stomach.filter {model.missingKeeper($0)}.map(\.id))
        return model.stomach.filter { entry in
            (model.recoveryFilter?.ids.contains(entry.id) ?? (group == nil || entry.reviewGroup == group))
                && entry.matches(query)
        }.sorted {
            if risk.contains($0.id) != risk.contains($1.id) { return risk.contains($0.id) }
            return $0.bytes == $1.bytes ? $0.eaten_at > $1.eaten_at : $0.bytes > $1.bytes
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.stomachReady ? "胃里暂存 " + Fmt.bytes(model.stomach.reduce(0) { $0 + $1.bytes }) : (model.stomachLoading ? "正在核对暂存记录…" : "暂存记录未能读取")).font(.title2.bold())
                    Text(model.stomachReady ? "暂存仍占空间。想拿回来，点「恢复预览」。" : "暂时无法确认文件数量和大小。").reviewNote()
                    if model.cleanupNotice == nil, let last = model.lastDigest {
                        Text("上次删除 \(Fmt.bytes(last.bytes))" + Fmt.diskChange(last.free_change))
                            .reviewNote()
                    }
                }
                Spacer()
                Button("练习恢复"){practiceRecovery=true}.buttonStyle(.link)
                    .sheet(isPresented:$practiceRecovery){RecoveryPractice{practiceRecovery=false}}
                Button { model.onSpaceReview?() } label: {
                    Label(model.spaceChecking ? "复核中…" : "智能复核", systemImage: "doc.text.magnifyingglass")
                }.controlSize(.large).disabled(!model.stomachReady || (!model.canAct && !model.spaceChecking) || checking != nil)
                    .help(LocalSpaceReview.scope)
                if SpaceSteps.allowRecentUndo(search:query,group:group != nil,filter:model.recoveryFilter != nil), let last = model.newestEntry {
                    Button { model.spit(last, batch: true) } label: { Label(model.undoLabel, systemImage: "arrow.uturn.backward") }
                        .controlSize(.large).disabled(!model.canAct || checking != nil).help(model.undoDetails)
                }
            }.padding(18)
            if let notice = model.cleanupNotice {
                CleanupNotice(model: model, text: notice).padding(.horizontal, 18).padding(.bottom, 10)
            }
            Divider()
            if !model.stomachReady && !model.stomachLoading {
                VStack(spacing:14) {
                    Image(systemName:"externaldrive.badge.exclamationmark").font(.largeTitle).foregroundStyle(.orange)
                    Text("暂时无法查看文件").font(.title2.bold())
                    Text(model.stomachError ?? "暂存清单不可用，请核对后重试。")
                        .textSelection(.enabled).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重新读取") { model.refreshStatus(); model.loadStomach() }.controlSize(.large)
                }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if model.stomach.isEmpty && model.stomachLoading {
                ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if model.stomach.isEmpty {
                EmptyList(icon: "takeoutbag.and.cup.and.straw", text: "胃里空空的，暂存后可以在这里恢复文件")
            } else {
                HStack {
                    if let focus=model.recoveryFilter {
                        Text(focus.label).fontWeight(.medium).foregroundStyle(.orange)
                        Button("查看全部暂存"){model.recoveryFilter=nil;query="";group=nil}.buttonStyle(.link)
                        Spacer()
                    } else {
                        StomachGroupPicker(entries: model.stomach, group: $group)
                    }
                    TextField("搜名称或原路径",text:$query)
                        .focused($searching).textFieldStyle(.roundedBorder).frame(width:180)
                    Button {searching=true} label:{ Image(systemName:"magnifyingglass") }
                        .keyboardShortcut("f",modifiers:.command).buttonStyle(.borderless).accessibilityLabel("搜索暂存")
                }.padding(.horizontal,14).padding(.vertical,7)
                Divider()
                List(rows) { entry in
                    HStack(spacing: 12) {
                        FoodPlate(dish:entry.dish)
                        VStack(alignment: .leading, spacing: 4) {
                            DishTitle(dish:entry.dish,title:model.missingKeeper(entry) ? entry.title : entry.reviewTitle)
                            if findings[entry.id] == nil {
                                Text(model.missingKeeper(entry) ? "原保留件缺失 · 这可能是最后的副本，建议优先恢复。" : (entry.sort_active == true ? entry.reviewAdvice : (model.lastAdvice(entry)?.depth?.note ?? model.lastAdvice(entry)?.reason ?? entry.reviewAdvice))).font(.callout).foregroundColor(model.missingKeeper(entry) ? .orange : .secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            if entry.held == true {
                                Label("一直保留 · 可恢复原位",systemImage:"lock.fill").reviewNote()
                            } else if entry.archive_active == true {
                                Label(entry.archive_earliest.map { "已允许自动删除部分缓存 · 最早 "+$0.formatted(date:.abbreviated,time:.omitted)+" 复核" } ?? "已允许自动删除部分缓存 · 等待复核",systemImage:"clock")
                                    .font(.callout).foregroundStyle(.orange)
                            } else if entry.sort_active == true {
                                Label("已允许自动删除 · "+entry.digest_at.formatted(date:.abbreviated,time:.omitted)+" 起核对原位副本",systemImage:"clock")
                                    .font(.callout).foregroundStyle(.orange)
                            } else if entry.digest_paused == true {
                                Label("保留中 · 不会自动删除",systemImage:"shield.checkered").reviewNote(.caption)
                            } else {
                                Label("最早 \(entry.digest_at.formatted(date: .abbreviated, time: .shortened)) 复核后自动删除",systemImage:"clock")
                                    .font(.callout).foregroundStyle(.orange)
                            }
                            if entry.held != true && (entry.archive_active == true || entry.sort_active == true || entry.digest_paused == false) {
                                Button("一直保留") { model.changeRetention(entry,keep:true) }.buttonStyle(.link)
                            } else if entry.held != true && entry.archive_kind != nil && model.status?.auto_archives == true {
                                Button("允许自动清理本组旧缓存…") { model.changeRetention(entry,keep:false) }.buttonStyle(.link)
                            }
                            if let finding = findings[entry.id] {
                                Text(finding.message).font(.callout)
                                    .foregroundColor(finding.changed ? .orange : (finding.matched ? .teal : .secondary))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let note = entry.note { Text(note).reviewNote(.caption) }
                            if let keeper = entry.keep_path, entry.kind == "duplicate" {
                                Button("记录的保留件 " + keeper.compactPath) { reveal([keeper]) }
                                    .font(.caption).buttonStyle(.link).lineLimit(1).truncationMode(.middle).help(keeper)
                            }
                            ForEach(entry.pendingBites, id: \.stored) { bite in
                                HStack(spacing:5) {
                                    if (entry.bites?.count ?? 0) > 1 {
                                        DishArt(dish:.file(entry.kind == "duplicate" ? "":entry.kind,bite.orig,directory:bite.fingerprint?.is_dir == true),size:20)
                                    }
                                    Text(bite.orig.compactPath).reviewNote(.caption)
                                        .lineLimit(1).truncationMode(.middle).help(bite.orig)
                                }
                            }
                        }
                        Spacer()
                        Text(Fmt.bytes(entry.bytes)).monospacedDigit().fixedSize()
                        Button(checking == entry.id ? "核对中…" : "核对") { verify(entry) }
                            .disabled(checking != nil).help("只读复核暂存指纹，重复项还会核对记录的保留件")
                        Button("恢复预览…") { preview=entry }.disabled(checking != nil)
                        if model.recoveryFilter == nil { Menu {
                            if entry.held != true {
                                Button("一直保留") { model.changeRetention(entry,keep:true) }
                            }
                            Button("选择保留件核对…") { verify(entry, choose: true) }
                            Button("在访达中显示暂存") { reveal(entry.pendingBites.map(\.stored)) }
                            Divider()
                            Button("重名时改名恢复") { model.spit(entry, rename: true) }
                            Divider()
                            Button(entry.manual_blocked == true ? "记录不全，请先恢复" : "永久删除…", role: .destructive) { model.digestNow(entry) }
                                .disabled(entry.manual_blocked == true || entry.held == true || model.missingKeeper(entry) || findings[entry.id]?.changed == true || model.spaceReview?.stored.first(where: { $0.entry_id == entry.id })?.changed == true)
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作").disabled(checking != nil) }
                    }.padding(.vertical, 7)
                }.disabled(!model.canAct || !model.stomachReady)
                .id(model.recoveryFilter?.id)
                .overlay {
                    if rows.isEmpty {
                        if query.isEmpty {Text("这组暂存已变化，请重新复核。").foregroundStyle(.secondary)}
                        else {Button("无匹配结果，清除搜索"){query=""}.buttonStyle(.link)}
                    }
                }
            }
        }
        .onChange(of:model.recoveryFilter?.id) { _ in group=nil;query="";findings=[:];preview=nil }
        .sheet(item:$preview) { entry in RecoveryPreview(model:model,entry:entry) }
        .frame(minWidth: 720, idealWidth: 824, minHeight: 420, idealHeight: 540)
    }
}

struct CreditsView: View {
    private var text: String {
        let parts = ["whale-girl-q", "whale-girl"].compactMap { dir -> String? in
            guard let u = Bundle.main.url(forResource: "CREDITS", withExtension: "md", subdirectory: dir) else { return nil }
            return try? String(contentsOf: u, encoding: .utf8)
        }
        let licenses = [("ASSET-LICENSE","md"),("LICENSE","txt")].compactMap { name, ext -> String? in
            guard let u = Bundle.main.url(forResource: name, withExtension: ext) else { return nil }
            return try? String(contentsOf: u, encoding: .utf8)
        }
        let code = """
        鲸鱼娘 1.0 预览版 · 源码可见
        代码采用 MIT + NO CLAUDE 1.0。Anthropic 及其关联方、代表其行事者和为其利益运行的系统受第 2 条限制。独立用户例外见第 2(c) 条。鲸鱼娘不接入 Anthropic 旗下模型或服务。
        角色与素材单独授权，署名与许可如下。
        """
        return ([code] + parts + licenses).joined(separator: "\n\n———\n\n")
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
