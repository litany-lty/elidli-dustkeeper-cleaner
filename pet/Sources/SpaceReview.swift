import SwiftUI
import AppKit

struct LocalJudgment: Decodable {
    let kind, label, note: String
    let days: Int
    let shared_bytes: Int64?
}

struct StoredAssessment: Decodable, Identifiable {
    var depth: ReviewDepth?
    var verdict: StoredVerdict?
    var judgment: LocalJudgment?
    var archive: ArchiveAdvice?
    let entry_id, title, path, kind, reason: String
    let bytes: Int64
    let reference: String?
    let changed: Bool
    let details: [TemporaryFinding]?
    var id: String { entry_id }
}

struct TemporaryFinding: Decodable, Identifiable {
    var judgment: LocalJudgment?
    let kind, path, reason: String
    let bytes: Int64
    let reference: String?
    var id: String { path }
}

struct ReviewedWorkspace: Decodable, Identifiable {
    let path, reason: String
    let bytes, included: Int64
    let exact: Bool
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

struct LocalSpaceReview: Decodable {
    let workspaces: [ReviewedWorkspace]?
    let scanned_at: Date
    var stored: [StoredAssessment]
    let temporary: [TemporaryFinding]
    let stored_bytes, priority_bytes, temporary_bytes: Int64
    let limited: Bool
    let notes: [String]
    static let scope = "仅在本机查找保留件，含索引匹配的文稿目录视频。检查安装版本、缓存结构和占用，只展示建议。"

    func covers(_ entries: [StomachEntry]) -> Bool {
        let byID = Dictionary(entries.map { ($0.id,$0.bytes) }, uniquingKeysWith: { first,_ in first })
        return stored.count == entries.count && stored.allSatisfy { byID[$0.id] == $0.bytes }
    }
    var storedSharedBytes: Int64 {
        stored.filter { $0.kind == "verified_copy" }.reduce(Int64(0)) {
            $0 + min($1.bytes, max(0, $1.judgment?.shared_bytes ?? 0))
        }
    }
    var sharedBytes: Int64 {
        storedSharedBytes + temporary.filter { ["apk_copy","gradle_copy"].contains($0.kind) }.reduce(Int64(0)) {
            $0 + min($1.bytes, max(0, $1.judgment?.shared_bytes ?? 0))
        }
    }
    var partialBytes: Int64 {
        let groups = stored.filter { $0.kind == "keep" && $0.judgment?.kind == "partial" }
        return groups.flatMap { $0.details ?? [] }.filter { ["go_build","browser_payload","gradle_copy"].contains($0.kind) }
            .reduce(Int64(0)) { $0 + $1.bytes }
    }
    var keepReason: String {
        let first = stored.first { $0.kind == "keep" }
        guard let first else { return "没有需要保留的暂存记录。" }
        let why = "\(first.title) 占 \(Fmt.bytes(first.bytes))。" + (first.verdict?.note ?? first.judgment?.note ?? first.reason)
        if partialBytes == 0 { return why }
        return "其中 \(Fmt.bytes(partialBytes)) 属于缓存或匹配的生成包，旧记录或同组其他文件还需保护。\(why)"
    }
    var workFolders: [ReviewedWorkspace] { workspaces ?? [] }
    var workspaceBytes: Int64 { workFolders.reduce(0) { $0 + $1.bytes } }
    var workspaceLabel: String {
        (workFolders.contains { !$0.exact } ? "至少 " : "") + Fmt.bytes(workspaceBytes)
    }
    var firstCache: StoredAssessment? {
        stored.first { $0.kind == "rebuilt_cache" && !$0.changed }
    }
    func summary(focus: ReviewScope?, reading: DiskReading?) -> String {
        let prefix = limited ? "只核对了一部分。" : ""
        if focus == .temporary && !workFolders.isEmpty {
            return prefix + "看了 \(workFolders.count) 个临时目录，占用\(workspaceLabel)。" +
                (temporary_bytes > 0 ? "其中 \(Fmt.bytes(temporary_bytes)) 可以单独核对，别整包删。" : "这次都建议保留。")
        }
        if focus == .keep {
            let held = stored.filter { $0.kind == "keep" }
            if !held.isEmpty {
                return prefix + "建议保留 \(held.count) 组。\(keepReason)"
            }
        }
        if let reading, reading.free < 10 * (1 << 30), let cache = firstCache {
            return prefix + "可用空间 \(Fmt.bytes(reading.free))。优先看已重建的\(cache.title)，旧缓存占 \(Fmt.bytes(cache.bytes))。这次只检查。"
        }
        return spoken
    }
    var spoken: String {
        let prefix = limited ? "这次只核对了一部分。" : "核对好了。"
        if sharedBytes > 0 {
            return prefix + "有 \(Fmt.bytes(sharedBytes)) 与保留件共享数据块。单删这份预计省不下这些空间。都已保留。"
        }
        if priority_bytes == 0 && temporary_bytes == 0 { return prefix + "还没有足够证据推荐清理，先保留。" }
        return prefix + "胃里有 \(Fmt.bytes(priority_bytes))、临时目录有 \(Fmt.bytes(temporary_bytes)) 值得核对。我没动这些文件。"
    }
}

extension AppModel {
    func reviewLocalSpace(focus: ReviewScope? = nil) {
        guard canAct else { return }
        evidenceFilter = nil
        reviewFocus = focus ?? nextReviewFocus
        nextReviewFocus = nil
        spaceChecking = true
        spaceReview = nil
        spaceReviewError = nil
        inspect("review-space",budget:"180s",as:LocalSpaceReview.self) { result in
            self.spaceChecking = false
            switch result {
            case .failure(let error):
                self.spaceReviewError = error.localizedDescription
                self.pet?.chat.inspectionFinished("这轮复核没有完成。可以在智能复核里查看原因。",detail:.inspection)
            case .success(let report):
                self.spaceReview = report
                let text = report.summary(focus:self.reviewFocus,reading:DiskReading.current())
                self.pet?.chat.inspectionFinished(text,detail:.inspection)
                self.pet?.mention(text)
            }
        }
    }
}

enum ReviewScope: String, CaseIterable {
    case priority = "暂存待核对"
    case temporary = "临时目录"
    case keep = "建议保留"

    func bytes(_ report: LocalSpaceReview) -> Int64 {
        switch self {
        case .priority: return report.priority_bytes
        case .temporary: return report.temporary_bytes
        case .keep: return max(0,report.stored_bytes - report.priority_bytes)
        }
    }
    var kinds: [(String,String,String)] {
        switch self {
        case .priority:
            return [("rebuilt_cache","已重新生成","arrow.triangle.2.circlepath"),
                    ("installed_version","同版本已安装 · 需确认用途","shippingbox"),
                    ("verified_copy","已逐项核对完整内容 · 请确认原路径是否仍有用","doc.on.doc")]
        case .temporary:
            return [("swift_modules","闲置的 Swift 编译缓存","hammer"),
                    ("go_build","闲置的 Go 构建缓存","hammer"),
                    ("clang_modules","闲置的 Clang 编译缓存","hammer"),
                    ("gradle_copy","已有完整副本的 Gradle 生成包","doc.on.doc"),
                    ("apk_copy","整套安装包均有独立副本","doc.on.doc")]
        case .keep: return [("keep","暂存中建议保留的项目","lock")]
        }
    }
}

struct SpaceReviewView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var appearance

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("智能复核").font(.title2.bold())
                    if let review = model.spaceReview {
                        let time = review.scanned_at.formatted(date: .omitted, time: .shortened)
                        Text("\(time) · " + (review.limited ? "部分结果" : "本机快照") + " · 占用含共享数据块，实际可释放量可能更少。")
                            .reviewNote()
                    } else {
                        Text(LocalSpaceReview.scope).reviewExplanation()
                    }
                }
                Spacer()
                if let report = model.spaceReview {
                    Button {
                        model.alert("复核范围", ([LocalSpaceReview.scope] + report.notes).joined(separator: "\n\n"))
                    } label: { Image(systemName: "info.circle") }.buttonStyle(.borderless)
                        .help("查看复核范围和限制").accessibilityLabel("查看复核范围和限制")
                }
                Button("重新复核") { model.reviewLocalSpace(focus: model.reviewScope) }.controlSize(.large).disabled(!model.canAct)
            }.padding(18)
            if let report = model.spaceReview {
                if let change = model.diskPulse.swapTrend {
                    Label(change + "。系统会随内存压力调整，暂存和临时目录不包含这部分。",systemImage:"memorychip")
                        .reviewNote().frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,18).padding(.bottom,12)
                }
                if let filter=model.evidenceFilter {
                    ReviewRow(Text(filter.label).font(.headline),
                        Button("查看全部分类") {model.evidenceFilter=nil;model.reviewSearch=""}.buttonStyle(.link)).padding(.horizontal,18).padding(.bottom,10)
                } else {
                Picker("复核分类",selection: $model.reviewScope) {
                    ForEach(ReviewScope.allCases,id:\.self) { item in
                        Text(item.rawValue + "  " + Fmt.bytes(item.bytes(report))).tag(item)
                    }
                }.pickerStyle(.segmented).labelsHidden().padding(.horizontal,18).padding(.bottom,12)
                if model.reviewScope == .priority,report.storedSharedBytes > 0 {
                    let shared=min(report.priority_bytes,report.storedSharedBytes)
                    let unverified=max(0,report.priority_bytes-shared)
                    Label("其中 \(Fmt.bytes(shared)) 与保留件共享磁盘块，单独删除可能省不下空间。" +
                          (unverified > 0 ? "其余 \(Fmt.bytes(unverified)) 仍需核对用途。" : ""),systemImage:"square.on.square")
                        .reviewExplanation()
                        .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,18).padding(.bottom,12)
                }
                }
                TextField("搜索文件名、路径或判断依据",text:$model.reviewSearch)
                    .textFieldStyle(.roundedBorder).padding(.horizontal,18).padding(.bottom,10)
                Divider()
                if model.evidenceFilter == nil && model.reviewScope == .temporary && !report.workFolders.isEmpty {
                    ReviewRow(Text("\(report.workFolders.count) 个工作目录占用\(report.workspaceLabel)"),
                        Text("其中 \(Fmt.bytes(report.temporary_bytes)) 可单独核对")).font(.callout).padding(.horizontal,18).padding(.vertical,10)
                    Divider()
                }
                if model.reviewScope.bytes(report) == 0 && !(model.reviewScope == .temporary && !report.workFolders.isEmpty) {
                    EmptyList(icon:"checkmark.shield",text: model.reviewScope == .keep ? "没有待保留的暂存记录" : "这次没有找到证据充分的项目")
                } else {
                    List {
                        ForEach(model.reviewScope.kinds, id:\.0) { kind,title,symbol in
                            if model.reviewScope == .temporary {
                                let subset = report.temporary.filter { $0.kind == kind && matches($0) }
                                if !subset.isEmpty {
                                    Section {
                                        ForEach(subset) { item in
                                            let url = URL(fileURLWithPath:item.path)
                                            let name = ["swift_modules","clang_modules","go_build"].contains(item.kind) ? url.deletingLastPathComponent().lastPathComponent + " · " + url.lastPathComponent : url.lastPathComponent
                                            EvidenceLine(name: name, path: item.path, reason: item.reason, reference: item.reference,
                                                         kind: kind, bytes: item.bytes, warning: false, judgment:item.judgment)
                                        }
                                    } header: { header(title,symbol,subset.count,subset.reduce(0) { $0 + $1.bytes }) }
                                }
                            } else {
                                let subset = report.stored.filter { $0.kind == kind && matches($0) }.prioritizingMissing
                                if !subset.isEmpty {
                                    Section {
                                        ForEach(subset) { item in
                                            EvidenceLine(name:item.title, path:item.path, reason:item.reason, reference:item.reference,
                                                         kind:kind, bytes:item.bytes, warning:item.changed, judgment:item.judgment, archive:item.archive, verdict:item.verdict,depth:item.depth, originalDish:model.stomach.first(where:{$0.id == item.entry_id})?.dish)
                                            if item.verdict?.kind == "missing" {
                                                Button("查看恢复位置…") {
                                                    model.onRecoveryPreview?(EvidenceFilter(items:[item]))
                                                }.buttonStyle(.link)
                                            }
                                            if let details = item.details { HeldChildren(children:details) }
                                        }
                                    } header: { header(title,symbol,subset.count,subset.reduce(0) { $0 + $1.bytes }) }
                                }
                            }
                        }
                        if model.evidenceFilter == nil && model.reviewScope == .temporary && !report.workFolders.isEmpty {
                            Section("工作目录 · 含上面已列出的子项") {
                                ForEach(report.workFolders.filter{ ReviewSearch.match(model.reviewSearch,[$0.path,$0.reason]) }) { folder in
                                    EvidenceLine(name:folder.name, path:folder.path, reason:folder.reason, reference:nil,
                                                 kind:"workspace", bytes:folder.bytes, warning:false, estimated:!folder.exact)
                                }
                            }
                        }
                    }.listStyle(.inset)
                    .id(model.evidenceFilter?.id)
                    .overlay {
                        if !hasResults(report) {
                            Button("没有匹配项，清除搜索") { model.reviewSearch="" }.buttonStyle(.link)
                        }
                    }
                }
            } else {
                Divider()
                if model.spaceChecking {
                    InspectionView(model:model)
                } else {
                    EmptyList(icon:"clock",text:model.spaceReviewError ?? "清单已有变化，请重新复核")
                }
            }
        }
        .onAppear { if let focus = model.reviewFocus { model.reviewScope = focus } }
        .onChange(of:model.evidenceFilter?.id) { _ in
            model.reviewSearch=""
            if let focus=model.reviewFocus { model.reviewScope=focus }
        }
        .onChange(of: model.reviewFocus) { focus in if let focus { model.reviewScope = focus } }
        .onChange(of: model.spaceReview?.scanned_at) { _ in
            if let r = model.spaceReview {
                model.reviewScope = model.reviewFocus ?? (r.priority_bytes > 0 ? .priority : (r.temporary_bytes > 0 || !r.workFolders.isEmpty ? .temporary : .keep))
            }
        }
        .frame(minWidth:720,idealWidth:846,minHeight:450,idealHeight:580)
    }

    private func matches(_ row:StoredAssessment)->Bool {
        (model.evidenceFilter?.ids.contains(row.id) ?? true) &&
        ReviewSearch.match(model.reviewSearch,[row.title,row.path,row.reference,row.depth?.note,row.verdict?.note,row.reason])
    }
    private func matches(_ row:TemporaryFinding)->Bool {
        (model.evidenceFilter?.ids.contains(row.path) ?? true) &&
        ReviewSearch.match(model.reviewSearch,[row.path,row.reference,row.reason])
    }
    private func hasResults(_ report:LocalSpaceReview)->Bool {
        if model.reviewScope == .temporary {
            return report.temporary.contains(where:matches) || (model.evidenceFilter==nil &&
                report.workFolders.contains { ReviewSearch.match(model.reviewSearch,[$0.path,$0.reason]) })
        }
        let kinds=Set(model.reviewScope.kinds.map{$0.0})
        return report.stored.contains {kinds.contains($0.kind) && matches($0)}
    }

    private func header(_ title:String,_ image:String,_ count:Int,_ bytes:Int64) -> some View {
        HStack {
            Label(title,systemImage:image).foregroundStyle(model.reviewScope == .keep ? Color.secondary : (appearance == .dark ? Color.teal : Color(red:0.03, green:0.42, blue:0.45)))
            Spacer()
            Text("\(count) 项 · " + Fmt.bytes(bytes)).monospacedDigit()
        }.font(.callout.weight(.semibold)).textCase(nil)
    }
}

private struct HeldChildren: View {
    let children: [TemporaryFinding]

    var body: some View {
        ForEach(children) { child in
            HStack {
                Image(systemName:"arrow.turn.down.right").foregroundStyle(.tertiary)
                let url = URL(fileURLWithPath:child.path)
                let shortName = url.deletingLastPathComponent().lastPathComponent + " / " + url.lastPathComponent
                let name = child.kind == "go_build" ? "Go 构建缓存" : shortName
                Button(name) { reveal([child.path]) }
                    .buttonStyle(.link).help(child.path).lineLimit(1).truncationMode(.middle)
                if let ref = child.reference {
                    Button("本机副本") { reveal([ref]) }.buttonStyle(.link).help(ref)
                }
                Spacer()
                Text(Fmt.bytes(child.bytes)).monospacedDigit().foregroundStyle(.secondary)
            }.font(.callout).padding(.leading,8).help(child.reason)
            if child.kind.hasPrefix("metal_") {
                Text(child.reason).reviewNote(.caption)
                    .fixedSize(horizontal:false,vertical:true).padding(.leading,26)
            }
        }
    }
}

private struct EvidenceLine: View {
    let name, path, reason: String
    let reference: String?
    let kind: String
    let bytes: Int64
    let warning: Bool
    var estimated = false
    var judgment: LocalJudgment?
    var archive: ArchiveAdvice?

    var verdict: StoredVerdict?
    var depth: ReviewDepth?
    var originalDish: WhaleDish?

    var role: String {
        switch kind {
        case "rebuilt_cache": return "新缓存"
        case "installed_version": return "本机应用"
        default: return "保留件"
        }
    }

    func referenceLabel(_ reference: String) -> String {
        let url = URL(fileURLWithPath: reference)
        switch kind {
        case "rebuilt_cache": return "系统缓存 / " + url.lastPathComponent
        case "verified_copy", "apk_copy":
            let parent = url.deletingLastPathComponent().lastPathComponent
            return parent + " / " + url.lastPathComponent
        default: return reference.compactPath
        }
    }

    var body: some View {
        HStack(spacing:12) {
            let dish = originalDish ?? WhaleDish.file(kind,path)
            FoodPlate(dish:dish,size:42)
            VStack(alignment:.leading,spacing:4) {
                DishTitle(dish:dish,title:name)
                if let a = archive {
                    Text(a.line).reviewExplanation()
                    Text(a.basis).reviewNote(.caption).fixedSize(horizontal:false,vertical:true)
                } else if let d=depth, d.kind=="duplicate" {
                    Text(d.note).font(.callout).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    Text("本次已确认内容相同。缺少早期指纹时，无法证明期间从未改动。")
                        .reviewExplanation()
                } else if let v = verdict {
                    Text(v.label + " · " + v.note).font(.callout).foregroundColor(warning || v.kind=="missing" ? .orange : .secondary)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    if let original = judgment?.note, !v.note.contains(original) {
                        DisclosureGroup("原始核对结果") {
                            Text(original).font(.callout).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                        }.font(.caption)
                    }
                } else if let j = judgment {
                    Text(j.label + " · " + j.note).font(.callout).foregroundColor(warning ? .orange : .secondary)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    if !j.note.contains(reason) && !reason.isEmpty && kind == "keep" {
                        DisclosureGroup("原始核对结果") {
                            Text(reason).font(.callout).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                        }.font(.caption)
                    }
                } else if !["verified_copy","swift_modules","apk_copy"].contains(kind) || reason.contains("旧记录") {
                    Text(reason).font(.callout).foregroundColor(warning ? .orange : .secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                if let reference = reference, !reference.isEmpty {
                    Button(role + "　" + referenceLabel(reference)) { reveal([reference]) }
                        .buttonStyle(.link).font(.caption).lineLimit(1).truncationMode(.middle).help(reference)
                } else if ["swift_modules","go_build","clang_modules"].contains(kind) {
                    Text(path.compactPath).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            Text((estimated ? "≥ " : "") + Fmt.bytes(bytes)).monospacedDigit().fontWeight(.medium).fixedSize()
            Button { reveal([path]) } label: { Image(systemName:"folder") }
                .buttonStyle(.borderless).disabled(path.isEmpty).help(path).accessibilityLabel("在访达中查看 " + name)
        }.padding(.vertical,6).help(reason)
    }
}
