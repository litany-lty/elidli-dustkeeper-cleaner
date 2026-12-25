import Foundation
import SwiftUI

enum MemoryKind: String, CaseIterable {
    case preference = "喜好", habit = "习惯", important = "重要事件", temporary = "临时", legacy = "其他"
}

struct MemoryNote: Identifiable {
    let id = UUID()
    var kind: MemoryKind
    var text: String
    var day: String

    var line: String {
        let date = day.isEmpty ? "" : "（\(day)）"
        return "- [\(kind.rawValue)] \(text)\(date)"
    }

    init(kind: MemoryKind, text: String, day: String = Life.today()) {
        self.kind = kind
        self.text = text
        self.day = day
    }

    /// Accept both the original “- text（date）” and categorized lines.
    init?(line: String) {
        guard line.hasPrefix("- ") else { return nil }
        var value = String(line.dropFirst(2))
        var day = ""
        if let range = value.range(of: #"（\d{4}-\d{2}-\d{2}）$"#, options: .regularExpression) {
            day = String(value[range].dropFirst().dropLast())
            value.removeSubrange(range)
        }
        let kind = MemoryKind.allCases.first { value.hasPrefix("[\($0.rawValue)] ") }
        if let kind { value = String(value.dropFirst(kind.rawValue.count + 3)) }
        guard !value.isEmpty else { return nil }
        self.init(kind: kind ?? .legacy, text: value, day: day)
    }

    func expired(at now: Date) -> Bool {
        guard kind == .temporary, let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) else { return false }
        return day < Life.today(yesterday)
    }
}

struct LocalTask: Identifiable, Codable, Equatable {
    let id: UUID
    var text: String
    var done: Bool
}

/// The app is the sole writer. Pi asks for a snapshot through its private RPC channel.
final class MemoryBook: ObservableObject {
    static let shared = MemoryBook(directory: BrainConfig.dir)
    @Published private(set) var notes: [MemoryNote] = []
    @Published private(set) var tasks: [LocalTask] = []
    @Published var showingTasks = false
    @Published var draft = ""
    @Published var error: String?
    var onRevision: (() -> Void)?

    private let directory: URL
    private var memoryFile: URL { directory.appendingPathComponent("memory.md") }
    private var taskFile: URL { directory.appendingPathComponent("tasks.json") }
    private var source: String?
    private var taskSource: Data?
    private var otherLines: [String] = []
    private var day = ""

    init(directory: URL) {
        self.directory = directory
        reload()
    }

    private func read(_ file: URL) throws -> Data {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return Data() }
    }

    func reload(now: Date = Date()) {
        do {
            let data = try read(memoryFile)
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            source = text
            let lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
            let all = lines.compactMap(MemoryNote.init(line:))
            otherLines = lines.filter { MemoryNote(line: $0) == nil }
            notes = all.filter { !$0.expired(at: now) }
            day = Life.today(now)
            if notes.count != all.count { _ = save(notes) }
        } catch {
            source = nil
            notes = []
            self.error = "读取记忆失败 · " + error.localizedDescription
        }
        do {
            let data = try read(taskFile)
            tasks = data.isEmpty ? [] : try JSONDecoder().decode([LocalTask].self, from: data)
            taskSource = data
        } catch {
            taskSource = nil
            self.error = "读取待办失败 · " + error.localizedDescription
        }
    }

    func refreshDay() {
        if day != Life.today() { reload() }
    }

    func context() -> String {
        refreshDay()
        return notes.suffix(60).map(\.line).joined(separator: "\n")
    }

    func remember(_ text: String, kind: MemoryKind, replacing id: UUID? = nil) -> Bool {
        refreshDay()
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty, clean.count <= 80 else { error = "每条记忆需要 1 到 80 个字"; return false }
        guard clean.range(of: #"(?i)sk-[a-z0-9]{8,}|\d{12,}|密码|password|passwd|token|密钥|身份证|银行卡|卡号"#,
                          options: .regularExpression) == nil else {
            error = "这条内容可能包含敏感信息"
            return false
        }
        var updated = notes
        if let id {
            guard let index = updated.firstIndex(where: { $0.id == id }) else { error = "记录已更新，请重新选择"; return false }
            updated.remove(at: index)
        } else if notes.contains(where: { $0.text == clean }) { return true }
        updated.append(MemoryNote(kind: kind, text: clean))
        guard save(updated) else { return false }
        if id != nil { onRevision?() }
        return true
    }

    func forget(_ id: UUID) {
        if save(notes.filter { $0.id != id }) { onRevision?() }
    }

    private func save(_ changes: [MemoryNote]) -> Bool {
        do {
            let data = try read(memoryFile)
            guard let source, data == Data(source.utf8) else {
                error = "记忆文件有更新，请重新打开窗口"
                return false
            }
            let text = (otherLines + changes.map(\.line)).map { $0 + "\n" }.joined()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try text.write(to: memoryFile, atomically: true, encoding: .utf8)
            self.source = text
            notes = changes
            return true
        } catch {
            self.error = "保存失败 · " + error.localizedDescription
            return false
        }
    }

    func addTask() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if saveTasks(tasks + [LocalTask(id: UUID(), text: text, done: false)]) { draft = "" }
    }

    func toggle(_ task: LocalTask) {
        var updated = tasks
        guard let i = updated.firstIndex(of: task) else { return }
        updated[i].done.toggle()
        saveTasks(updated)
    }

    func remove(_ task: LocalTask) {
        saveTasks(tasks.filter { $0.id != task.id })
    }

    @discardableResult
    private func saveTasks(_ changes: [LocalTask]) -> Bool {
        do {
            let existing = try read(taskFile)
            guard existing == taskSource else { error = "待办文件有更新，请重新打开窗口"; return false }
            let data = try JSONEncoder().encode(changes)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: taskFile, options: .atomic)
            taskSource = data
            tasks = changes
            return true
        } catch {
            self.error = "保存失败 · " + error.localizedDescription
            return false
        }
    }
}

struct MemoryView: View {
    @ObservedObject var book: MemoryBook
    @State private var editing: UUID?
    @State private var text = ""
    @State private var kind = MemoryKind.preference
    @State private var deleting: MemoryNote?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("内容", selection: $book.showingTasks) {
                    Text("她的记忆").tag(false)
                    Text("本地待办").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 200)
                Spacer()
                if !book.showingTasks {
                    Text("记忆会用于 AI 对话").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(16)
            Divider()
            if book.showingTasks {
                taskList
            } else {
                noteList
            }
            if let message = book.error {
                HStack {
                    Text(message).foregroundStyle(.orange)
                    Spacer()
                    Button("知道了") { book.error = nil }
                }.padding(.horizontal, 16)
            }
            Divider()
            HStack {
                if book.showingTasks {
                    TextField("添加待办", text: $book.draft).focused($focused).onSubmit { book.addTask() }
                    Button("添加") { book.addTask() }.disabled(book.draft.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    Picker("类别", selection: $kind) {
                        ForEach(MemoryKind.allCases, id: \.self) { k in Text(k.rawValue).tag(k) }
                    }.labelsHidden().frame(width: 100)
                    TextField(kind == .temporary ? "明天结束时自动忘记" : "写一件希望她记住的事", text: $text)
                        .focused($focused).onSubmit(save)
                    if editing != nil { Button("取消") { reset() } }
                    Button(editing == nil ? "记住" : "保存", action: save).disabled(text.isEmpty)
                }
            }.controlSize(.large).padding(16)
        }
        .frame(minWidth: 600, idealWidth: 640, minHeight: 430, idealHeight: 500)
        .alert("忘记这条记忆？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { note in
            Button("取消", role: .cancel) {}
            Button("忘记", role: .destructive) {
                book.forget(note.id)
                if editing == note.id { reset() }
            }
        } message: { note in Text(note.text) }
    }

    private var noteList: some View {
        List {
            ForEach(MemoryKind.allCases, id: \.self) { group in
                let items = book.notes.reversed().filter { $0.kind == group }
                if !items.isEmpty {
                    Section(group.rawValue) {
                        ForEach(items) { note in
                            HStack(spacing: 12) {
                                Text(note.text).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Text(note.day).font(.caption).foregroundStyle(.secondary)
                                Button("编辑") {
                                    editing = note.id
                                    text = note.text
                                    kind = note.kind
                                    focused = true
                                }
                                Button("忘记") { deleting = note }
                            }.padding(.vertical, 6)
                        }
                    }
                }
            }
        }.overlay { if book.notes.isEmpty { Text("还没有记下的事").foregroundStyle(.secondary) } }
    }

    private var taskList: some View {
        List(book.tasks.sorted { !$0.done && $1.done }) { task in
            HStack {
                Toggle(isOn: Binding(get: { task.done }, set: { _ in book.toggle(task) })) {
                    Text(task.text).strikethrough(task.done).foregroundColor(task.done ? .secondary : .primary)
                }.toggleStyle(.checkbox)
                Spacer()
                if task.done {
                    Button("移除") { book.remove(task) }.buttonStyle(.link)
                }
            }.padding(.vertical, 7)
        }.overlay { if book.tasks.isEmpty { Text("待办都处理完啦").foregroundStyle(.secondary) } }
    }

    private func reset() {
        editing = nil
        text = ""
    }

    private func save() {
        if book.remember(text, kind: kind, replacing: editing) { reset() }
    }
}
