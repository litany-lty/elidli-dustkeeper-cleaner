import SwiftUI
import UniformTypeIdentifiers

extension Array {
    /// Replies only compare items on their own page. Permute those slots;
    /// locally held, unreviewed and other-page positions stay unchanged.
    func orderedByAgent(_ choice: (Element) -> PriorityChoice?) -> Self {
        var pages = [Int: [(index: Int, rank: Int)]]()
        for (i, row) in enumerated() {
            guard let answer = choice(row) else { continue }
            pages[answer.page, default: []].append((i, answer.rank))
        }
        var result = self
        for slots in pages.values {
            for (target, source) in zip(slots, slots.sorted(by: { $0.rank < $1.rank })) {
                result[target.index] = self[source.index]
            }
        }
        return result
    }
}

/// Import is read-only. A saved scope or receipt cannot authorize execution.
enum AgentDocument {
    static func choose(_ prompt: String? = nil, folder: Bool = false, title: String? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.canChooseDirectories = folder
        panel.canChooseFiles = !folder
        if folder { panel.canCreateDirectories = false } else { panel.allowedContentTypes = [.json] }
        if let title { panel.title = title }
        if let prompt { panel.prompt = prompt }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func read(_ url: URL, limit: Int, localScope: Bool = false) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (localScope ? O_NOFOLLOW_ANY : O_NOFOLLOW))
        guard fd >= 0 else { throw ArchiveIssue("无法打开清单，请选择本机导出的范围文件。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard let id = try? ArchiveID.descriptor(fd), id.regular, id.owner == getuid(), id.links == 1,
              !localScope || id.flags & 0x40000000 == 0, id.size > 0, id.size <= limit,
              let data = try? file.read(upToCount: Int(id.size) + 1), data.count == id.size,
              (try? ArchiveID.descriptor(fd)) == id else {
            throw ArchiveIssue("清单不可用，请选择本机导出的范围文件。")
        }
        return data
    }

    static func destination(_ filename: String, title: String? = nil, note: String? = nil) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = filename
        if let title { panel.title = title }
        if let note { panel.message = note }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

extension View {
    /// The visible group set is frozen before the dialog opens. Only the
    /// personal shelf offers persistent access, and only via a separate button.
    func confirmAnalysis(_ pending: Binding<PersonalDesk.AnalysisRequest?>, model: AppModel, desk: PersonalDesk,
                         deep: Bool, prepare: @escaping () -> Void) -> some View {
        let request = pending.wrappedValue
        let shown = Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } })
        return alert("用 DeepSeek 分析这 \(request?.plan.units.count ?? 0) 组？", isPresented: shown, presenting: request) { choice in
            Button("取消", role: .cancel) {}.keyboardShortcut(.defaultAction)
            if deep || desk.connected {
                Button("确认付费分析") {
                    prepare()
                    if deep && !desk.connected { desk.authorize(model, remember: false, deep: true, request: choice) }
                    else { desk.ask(model, deep: deep, request: choice) }
                }
            } else {
                Button("仅本次付费分析") { prepare(); desk.authorize(model, remember: false, request: choice) }
                Button("付费分析并记住连接") { prepare(); desk.authorize(model, remember: true, request: choice) }
            }
        } message: { choice in Text(choice.plan.confirmation(deep: deep, connected: desk.connected)) }
    }
}

/// Local browsing state never authorizes an action. A tool supplies its filtered
/// rows and its own validated selection, even while the visible subset changes.
struct AgentBrowse {
    var section = 0
    var query = ""
    var expanded = Set<String>()

    subscript(open id: String) -> Bool {
        get { expanded.contains(id) }
        set { if newValue { expanded.insert(id) } else { expanded.remove(id) } }
    }
}

/// The selected scope is a native typed value, independent of display order
/// and of translated titles or counts supplied by a fresh scan.
func AgentTabs<Value: Hashable>(_ label: String, _ choice: Binding<Value>, _ tabs: [(Value, String)]) -> some View {
    Picker(label, selection: choice) {
        ForEach(tabs, id: \.0) { option in Text(option.1).tag(option.0) }
    }.pickerStyle(.segmented).labelsHidden()
}

func AgentTabs(_ label: String, _ choice: Binding<Int>, _ tabs: [String]) -> some View {
    AgentTabs(label, choice, Array(tabs.enumerated()))
}

struct AgentSearch: View {
    @Binding var browse: AgentBrowse
    let tabs: [(Int, String)]
    let width: CGFloat
    let prompt: String
    var label = "筛选"
    var find: String?
    var body:some View{
        AgentTabs(label,$browse.section,tabs).frame(maxWidth:width)
        AgentSearchField(query:$browse.query,prompt:prompt,find:find)
    }
}

struct AgentSearchField:View {
    @Binding var query:String
    let prompt:String
    var find:String?
    @FocusState private var focused:Bool
    var body:some View{
        HStack(spacing: 6) {
            if let find {
                Button { focused = true } label: { Image(systemName: "magnifyingglass").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command).accessibilityLabel(find)
                field.focused($focused).onExitCommand {
                    if query.isEmpty { focused = false } else { query = "" }
                }
            } else {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                field
            }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }.padding(.horizontal, 9).frame(minWidth: find == nil ? nil : 105, minHeight: 28)
            .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private var field: some View {
        TextField(prompt, text: $query).textFieldStyle(.plain).accessibilityLabel(prompt)
    }
}

/// Tool results, evidence and receipts share a lazy list. Keep a group as a
/// single SwiftUI identity so its expanded rows and local limits stay together.
struct AgentPreview<Rows: View>: View {
    var spacing: CGFloat = 0
    var side: CGFloat = 0
    var vertical: CGFloat = 0
    var trailing: CGFloat = 0
    var bottom: CGFloat = 0
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        ScrollView {
            LazyVStack(alignment: alignment, spacing: spacing, content: rows)
                .padding(.horizontal, side).padding(.vertical, vertical).padding(.trailing, trailing).padding(.bottom, bottom)
        }
    }
}

struct AgentFinding<Summary: View, Evidence: View>: View {
    struct Pick {
        let count, total: Int
        let label: String
        var enabled = true
        let change: (Bool) -> Void
    }

    let ink: Color
    let title, path, caption, amount: String
    @Binding var expanded: Bool
    var dish: WhaleDish?
    var symbol: String?
    var parent: String?
    var recommended = false
    var count: Int?
    var pick: Pick?
    @ViewBuilder var summary: () -> Summary
    @ViewBuilder var evidence: () -> Evidence

    var body: some View {
        let chosen = pick?.count ?? 0
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 11) {
                if let pick {
                    Button { pick.change(chosen != pick.total) } label: {
                        Image(systemName: chosen == 0 ? "square" : chosen == pick.total ? "checkmark.square.fill" : "minus.square.fill")
                            .font(.system(size: 19)).foregroundStyle(chosen == 0 ? Color.secondary : ink)
                            .frame(width: 26, height: 32).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(!pick.enabled)
                        .accessibilityLabel(pick.label).accessibilityValue("已选 \(chosen) 份")
                }
                if let dish { DishArt(dish: dish, size: 36) }
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 17)).frame(width: 35, height: 35)
                        .foregroundStyle(ink).background(ink.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: title).font(.headline).lineLimit(2).truncationMode(.middle).help(path)
                        if let parent { Text(verbatim: parent).reviewNote(.caption).lineLimit(1) }
                        if recommended { Text("建议").font(.caption.bold()).foregroundStyle(ink) }
                    }
                    Text(caption).reviewNote(symbol == nil ? .caption : .callout).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(amount).font(.headline).monospacedDigit().foregroundStyle(ink)
                    if let count {
                        Text(chosen > 0 && chosen < count ? "已选 \(chosen)/\(count)" : "\(count) 份").reviewNote(.caption)
                    }
                }.fixedSize()
                if symbol != nil {
                    Button { expanded.toggle() } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").frame(width: 22, height: 30).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel((expanded ? "收起 " : "查看文件 ") + title)
                }
            }
            summary()
            if expanded { evidence() }
        }.padding(14)
            .background(chosen > 0 ? ink.opacity(0.07) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(chosen > 0 ? ink.opacity(0.55) : ink.opacity(0.13)))
    }
}

/// A measured result can lead to a closer look, an action, or a receipt.
/// The trailing control is supplied by the tool, including its local guards.
struct AgentResult<Controls: View>: View {
    let title, detail: String
    var dish: WhaleDish?
    var icon: String?
    var size: CGFloat = 38
    var ink: Color = .primary
    var amount: String?
    var compact = false
    @ViewBuilder var controls: () -> Controls

    var body: some View {
        HStack(spacing: 12) {
            if let dish { DishArt(dish: dish, size: size) }
            if let icon { Image(systemName: icon).font(.title2).foregroundStyle(ink).frame(width: size) }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).fontWeight(.semibold).lineLimit(compact ? 1 : nil).truncationMode(.middle)
                if !detail.isEmpty {
                    Text(detail).reviewNote(compact ? .caption : .callout).lineLimit(compact ? 2 : nil)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            if let amount { Text(amount).monospacedDigit().fontWeight(.medium).foregroundStyle(ink).fixedSize() }
            controls()
        }
    }
}

/// A review may replace its dismissal with a stop button while it owns work.
/// Keeping that choice in one toolbar avoids two active Escape shortcuts.
func AgentPanel<Tools: View, Content: View>(
    _ title: String, width: CGFloat, height: CGFloat? = nil, bar: CGFloat? = nil, dish: WhaleDish? = nil,
    exit: String = "完成", close: (() -> Void)? = nil, shortcut: KeyboardShortcut = .cancelAction,
    @ViewBuilder tools: () -> Tools = { EmptyView() }, @ViewBuilder content: () -> Content
) -> some View {
    VStack(alignment: bar == nil ? .leading : .center, spacing: bar == nil ? 15 : 0) {
        HStack(spacing: 12) {
            if let dish { DishArt(dish: dish, size: 38).accessibilityHidden(true) }
            Text(title).font(.title2.bold())
            Spacer()
            tools()
            if let close { Button(exit, action: close).keyboardShortcut(shortcut) }
        }.padding(.horizontal, bar == nil ? 0 : 20).frame(height: bar)
        content()
    }.padding(bar == nil ? 22 : 0).frame(width: width, height: height)
        .background(Color(nsColor: .windowBackgroundColor))
}

/// Expanded evidence stays owned by the current report, never by the row index.
func AgentDisclosure<Badge: View, Detail: View>(
    _ title: String, _ detail: String, amount: String, open: Bool?, icon: String? = nil,
    ink: Color = .primary, amountColor: Color = .primary, lines: Int = 1, minimumHeight: CGFloat? = nil,
    @ViewBuilder badge: () -> Badge = { EmptyView() },
    @ViewBuilder extra: () -> Detail = { EmptyView() }, toggle: @escaping () -> Void
) -> some View {
    Button(action: toggle) {
        HStack(spacing: 10) {
            if let icon {
                Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(ink)
                    .frame(width: 32, height: 33).background(ink.opacity(0.085), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: title).fontWeight(.semibold).lineLimit(lines).truncationMode(.middle)
                    badge()
                }
                Text(verbatim: detail).reviewNote().lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                Text(amount).fontWeight(.semibold).monospacedDigit().foregroundStyle(amountColor)
                extra()
            }.fixedSize()
            if let open {
                Image(systemName: open ? "chevron.down" : "chevron.right").reviewNote(.caption).frame(width: 12)
            }
        }.frame(minHeight: minimumHeight).contentShape(Rectangle())
    }.buttonStyle(.plain)
}

struct AgentBar: View {
    let value, peak: Int64
    let ink: Color
    var minimum: CGFloat = 0
    var body: some View {
        GeometryReader { area in
            let ratio = max(0, min(1, CGFloat(value) / CGFloat(max(1, peak))))
            Capsule().fill(ink.opacity(0.13))
            Capsule().fill(ink).frame(width: min(area.size.width, max(minimum, area.size.width * ratio)))
        }.accessibilityHidden(true)
    }
}
