import AppKit
import SwiftUI

struct CacheBreakdown:Decodable {
    let main:String
    let bytes,recent:Int64
    let files:Int
    var line:String {
        var parts=[String]()
        if !main.isEmpty && bytes>0 {parts.append(main + " " + Fmt.bytes(bytes))}
        if recent>0 {parts.append("近 30 天有活动 " + Fmt.bytes(recent))}
        if parts.isEmpty {parts.append("已核对 \(files.formatted()) 项的占用")}
        return parts.joined(separator:" · ")
    }
}

struct DiskItem: Decodable, Identifiable {
    let id, title, path: String
    let bytes: Int64
    let exact: Bool
    let reason: String
    let actionable: Bool
    let group: String
    var frames: RenderSequence?
    var origin:String? = nil
    var ref_count:Int? = nil
    var duplicate_group:Int? = nil
    var mentioned:Bool? = nil
    var file_count:Int? = nil
    var isModel:Bool { category=="AI 模型" || category=="模型数据块" || composition?.main=="模型权重" }
    var isCreative:Bool { origin != nil || isSequence }
    var isManagedAsset:Bool { group=="creator" || isModel }
    var isRenderCache:Bool { group=="render_cache" || (group=="cache" && (title.contains("Cycles") || title.contains("渲染"))) }
    var clone_group: String?
    var review_only: Bool? = nil
    var review_paths: [String]? = nil
    var evidence: [TemporaryFinding]? = nil
    var category:String? = nil
    var usage:String? = nil
    var activity:String? = nil
    var idle_days:Int? = nil

    var stage_id:String? = nil
    var composition:CacheBreakdown? = nil

    var canStage: Bool {
        guard !isManagedAsset, review_only != true, exact, bytes > 0, let token=stage_id, !token.contains(",") else { return false }
        if group == "render_cache" {return !actionable && token.hasPrefix("b.") && token.count>2}
        if group == "cache" { return actionable && token == "h." + id }
        return ["review","proof","render"].contains(group) && token.hasPrefix("f.") && token.count > 2
    }

    // Web rows identify a subset of indexed files. The enclosing directory
    // stays read-only even if this particular batch is eligible for cleaning.
    var careID:String? {
        guard !isManagedAsset, actionable, exact, bytes > 0, !id.isEmpty, !id.contains(",") else { return nil }
        if group == "web_cache", id.hasPrefix("w."), stage_id == nil { return id }
        return group == "cache" && canStage ? "h." + id : nil
    }

    var isFrame: Bool { group == "render" || group == "proof" }
    var isSequence: Bool { group == "sequence" && frames != nil }

    var canRelease: Bool {
        careID != nil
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

    var web: WebSurvey? = nil
    var models_checked:Bool? = nil
    var workspace:URL? = nil

    func valid(at now:Date, for seconds:Double = 900) -> Bool {
        (0..<seconds).contains(now.timeIntervalSince(scanned_at))
    }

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
    var receipt: DiskReceipt? = nil

    var selected: [DiskItem] {
        report?.items.filter { $0.group != "stomach" && picks.contains($0.id) } ?? []
    }

    var selectedCaches: [DiskItem] {
        selected.filter(\.canRelease)
    }

    var canStageSelection: Bool {
        !selected.isEmpty && selected.count == picks.count && selected.allSatisfy(\.canStage)
    }

    var canCleanSelection: Bool {
        !selected.isEmpty && selected.count == picks.count && selectedCaches.count == selected.count
    }

    // Derive the count, bytes and allowed actions from one immutable list,
    // even on the first frame before SwiftUI dispatches the query change.
    func restricted(to rows:[DiskItem]) -> DiskInspection {
        var current = self
        current.picks = DiskQuery.visiblePicks(picks,in:rows)
        return current
    }

    mutating func applyQuery(_ query:DiskQuery,filter:DiskFilter) {
        guard let report, !picks.isEmpty else {return}
        if filter == .all && query.empty {picks.removeAll();return}
        picks=DiskQuery.visiblePicks(picks,in:query.rows(report,filter))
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
    func inspectDisk(force:Bool = false,workspace:URL? = nil) {
        let verify = diskFilter == .duplicates
        guard canAct else { return }
        if !force,workspace == nil, (!verify || disk.report?.models_checked == true), disk.receipt != nil || disk.report?.valid(at:Date(),for:300) == true { return }
        disk = DiskInspection(phase: .scanning)
        var options:[String] = verify ? ["--compare-models"] : []
        if let workspace { options += ["--workspace", workspace.path] }
        inspect("overview", budget:verify ? "110s" : "65s", options:options, as: DiskReport.self) { response in
            switch response {
            case .success(var report):
                report.workspace=workspace
                if let reading = DiskReading.current() { self.diskPulse.record(reading) }
                self.disk.accept(report)
                self.status?.disk = PetStatus.DiskInfo(free: report.free_bytes, total: report.total_bytes)
                self.onChange?()
            case .failure(let error):
                self.disk = DiskInspection(error: error.localizedDescription)
            }
        }
    }

    private func validDiskSelection() -> Bool {
        guard disk.report?.valid(at:Date()) == true else {
            disk.picks.removeAll()
            alert("请重新扫描", "结果已超过 15 分钟或系统时间有变化，旧选择已取消。")
            return false
        }
        return true
    }

    func confirmCacheRelease() {
        let items = disk.selectedCaches
        guard canAct, disk.canCleanSelection, items.count <= 256, items.count == disk.picks.count, validDiskSelection() else { return }
        let version = safetyGeneration
        let original=items.map(\.path)
        guard !objectives.denyFiles(original),let target=objectives.limit(0,session:goalMode.session,reading:DiskReading.current()) else{
            disk.picks=[];alert("未开始清理","已够用、存在本轮保留项或目标待核对。");return
        }
        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
        let warning = NSAlert(review: "永久删除 \(items.count) 项缓存，共 \(Fmt.bytes(total))？",
            action: "永久删除", risk: .destructive)
        let web = items.contains { $0.group == "web_cache" }
        warning.informativeText = (web ? "网页缓存只清理核验过的文件，保留目录、索引和登录数据。\n" : "") + "目录缓存按组处理，开始后会做完当前组。清理后无法撤回。下次使用时可能需要重新下载或编译。"
        if target>0{warning.informativeText+="\n可用空间达到 "+Fmt.bytes(target)+" 后停止。"}
        let paths = NSHostingView(rootView: ConfirmationPaths(items: items))
        paths.frame.size = NSSize(width: 410, height: min(230, 48 * items.count))
        warning.accessoryView = paths
        let ids=items.compactMap(\.careID)
        agent.execute(AgentSubject(.cleanup,.clear,ids),valid:{
            self.canAct && self.disk.canCleanSelection && version==self.safetyGeneration &&
                !self.objectives.denyFiles(original) &&
                self.objectives.limit(0,session:self.goalMode.session,reading:DiskReading.current())==target &&
                self.disk.selectedCaches.map(\.path)==original &&
                self.disk.selectedCaches.compactMap(\.careID)==ids && self.validDiskSelection()
        },confirm:{
            disk.phase = .confirming
            defer{disk.phase = .idle}
            return warning.confirmed()
        }){ work in
            disk.phase = .releasing
            applyCaches(ids,target:target,work:work) { response in
                self.disk = DiskInspection()
                self.refreshAll()
                self.inspectDisk()
                switch response {
                case .success(let result):
                    self.rememberSpace(result)
                    if result.deleted_count == items.count && result.skipped.isEmpty {
                        self.pet?.digestedDishes(items.prefix(3).map(\.dish))
                    }
                    let title = result.summary
                    let skipped = result.skipped.map { skip in
                        let name = items.first { $0.careID == skip.id }?.title ?? "缓存"
                        return "已跳过「\(name)」\n\(skip.why)"
                    }
                    let detail = skipped.isEmpty ? "正在重新检查磁盘可用空间。" : skipped.joined(separator: "\n\n")
                    self.alert(title, detail)
                case .failure(let error):
                    self.alert("清理中断，请核对扫描结果和暂存记录", error.localizedDescription)
                }
            }
        }
    }

    /// Inventory selections carry a snapshot ticket. Only an explicit drag uses raw paths.
    func stageDisk() {
        let items = disk.selected
        guard canAct, !items.isEmpty, items.count == disk.picks.count,
              items.allSatisfy(\.canStage), validDiskSelection() else { return }
        let ids=items.compactMap(\.stage_id)
        stage(.inventory(items),paths:items.map(\.path),dishes:items.prefix(3).map(\.dish),valid:{
            let current=self.disk.selected
            return current.count==ids.count && current.allSatisfy(\.canStage) &&
                current.compactMap(\.stage_id)==ids && current.map(\.path)==items.map(\.path) && self.validDiskSelection()
        }){done in
            ForageCLI.shared.run(["stage-disk","--confirm","--ids",ids.joined(separator:",")],as:EatResult.self,done:done)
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
                            DishArt(dish:item.dish,size:26)
                            Text(item.title).fontWeight(.medium)
                            Spacer()
                            Text(Fmt.bytes(item.bytes)).monospacedDigit()
                        }
                        if item.group == "web_cache" {
                            Text(item.reason).font(.callout)
                        }
                        Text(item.path.compactPath).reviewExplanation().textSelection(.enabled)
                    }
                }
            }
            .padding(.trailing, 12)
        }
    }
}

enum DiskFilter: String, CaseIterable {
    case models="AI 模型", duplicates="重复模型", creative="创作文件", videos="视频", renderCaches="渲染缓存"
    case all = "概览", cache = "可清理", large = "大文件", cold = "闲置", projects = "工程", frames = "渲染", recent = "变动", review = "其他"

    // A summary card counts only the rows not assigned to another card.
    // Keep the same subset when the card opens. A direct tab shows all rows.
    func includesOnOverview(_ item:DiskItem) -> Bool {
        guard includes(item) else {return false}
        switch self {
        case .large: return !item.isModel && !item.isCreative
        case .creative: return !item.isModel && !item.isSequence
        case .frames: return item.category == nil
        case .review: return !item.isModel
        default: return true
        }
    }
    var overviewTitle:String {
        switch self {
        case .large: return "其余大文件"
        case .creative: return "创作文件（不含模型和渲染工程）"
        case .frames: return "渲染缓存与单帧"
        case .review: return "其他占用"
        default: return rawValue
        }
    }

    func includes(_ item: DiskItem) -> Bool {
        if item.group == "stomach" { return false }
        switch self {
        case .all: return true
        case .models: return item.isModel
        case .duplicates: return item.isModel && (item.duplicate_group ?? 0)>0
        case .creative: return item.isCreative
        case .videos: return item.category=="视频"
        case .renderCaches: return item.isRenderCache
        case .recent: return false
        case .cache: return item.canRelease
        case .projects: return item.isSequence
        case .frames: return item.isFrame || item.group == "render_cache"
        case .large: return item.category != nil
        case .cold: return item.activity == "cold" || item.activity == "quiet"
        case .review: return item.group != "render_cache" && item.category == nil && !item.canRelease && !item.isFrame && !item.isSequence
        }
    }
}

struct DiskQuery: Equatable {
    var text = ""
    var category: String?
    var activity: String?
    var overviewOnly = false
    var tokens: [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }
    var empty: Bool { tokens.isEmpty && category == nil && activity == nil }

    func rows(_ report: DiskReport, _ filter: DiskFilter) -> [DiskItem] {
        let terms = tokens
        return report.items.filter { item in
            guard (overviewOnly ? filter.includesOnOverview(item) : filter.includes(item)), category == nil || category == item.category,
                  activity == nil || activity == item.activity else {return false}
            if terms.isEmpty {return true}
            let fields:[String] = [item.title,item.origin ?? "",item.path, item.category ?? "", item.usage ?? "", item.reason, item.dish.name, item.composition?.main ?? ""]
            return terms.allSatisfy { word in fields.contains { $0.localizedStandardContains(word) } }
        }
    }

    func ordered(_ report: DiskReport,_ filter:DiskFilter)->[DiskItem] {
        let items=rows(report,filter)
        if filter == .duplicates {return items.sorted { ($0.duplicate_group ?? 0) < ($1.duplicate_group ?? 0) }}
        if filter == .videos {return items.sorted { $0.activity=="recent" && $1.activity != "recent" }}
        return items
    }

    static func visiblePicks(_ ids: Set<String>, in rows: [DiskItem]) -> Set<String> {
        ids.intersection(rows.filter { $0.canStage || $0.canRelease }.map(\.id))
    }
}

struct DiskReceipt {
    let batch: String
    let count: Int
    let bytes: Int64
    let dish: WhaleDish
    func entry(in entries:[StomachEntry]) -> StomachEntry? {
        guard !batch.isEmpty else {return nil}
        return entries.first { $0.batch_id == batch }
    }
}

extension DiskReport {
    // The overview and model receive the same aggregates. Native item IDs,
    // user labels and paths never become part of the chat tool response.
    struct Section:Identifiable {
        let id:DiskFilter
        let title,hint:String
        let dish:WhaleDish
        let count:Int
        let amount:String
        var fact:String{"\(title) \(count) 项 \(amount)"}
    }
    var sections:[Section]{
        let groups:[(DiskFilter,String,String,WhaleDish)]=[
            (.models,"AI 模型与数据块","查看本地模型、工作流引用与相同副本",.sushi),
            (.creative,"创作文件","查看项目、中间产物与导出文件",.popcorn),
            (.large,"其余大文件","",.sandwich),
            (.projects,"渲染工程","将序列帧与成片逐组对照",.popcorn),
            (.frames,"渲染缓存与单帧","区分可重建的编译缓存与工程素材",.brownie),
            (.review,"其他占用","查看临时目录、更新包与保留原因",.bento)
        ]
        return groups.compactMap{scope,title,hint,dish in
            let rows=items.filter(scope.includesOnOverview)
            guard !rows.isEmpty else{return nil}
            let age=scope == .large ? "近期有活动 \(rows.filter{$0.activity=="recent"}.count) 项 · 闲置 \(rows.filter(DiskFilter.cold.includes).count) 项 · 记录不足 \(rows.filter{$0.activity=="unknown"}.count) 项":hint
            let amount=(rows.contains{!$0.exact} ? "≥ ":"")+Fmt.bytes(Self.occupied(rows))
            return Section(id:scope,title:title,hint:age,dish:dish,count:rows.count,amount:amount)
        }
    }
    func facts(_ scope:DiskFilter,at now:Date)->String {
        guard valid(at:now) else{return "清单已过期，请在本机重新核对。"}
        guard scope == .all else {
            if scope == .duplicates && models_checked != true {return "尚未在本机核实模型内容。"}
            let rows=items.filter(scope.includes)
            return "\(scope.rawValue) \(rows.count) 项，\(rows.contains{!$0.exact} ? "至少":"")\(Fmt.bytes(Self.occupied(rows)))。占用量不等于可释放量。"
        }
        return "最近一次本机清单。"+(sections.map(\.fact)+["缓存候选 \(caches.count) 组"]).joined(separator:"、")+"。分项不可相加，未释放。"
    }
}

struct DiskCleanupView: View {
    @ObservedObject var model: AppModel
    @State private var sequenceID: String?
    private var query: DiskQuery {
        get { model.diskCriteria }
        nonmutating set {
            // Update the selection in the input transaction, before the footer
            // is drawn. A later onChange can lag behind a timeline refresh.
            model.disk.applyQuery(newValue,filter:filter)
            model.diskCriteria = newValue
        }
    }
    @State private var detail = false
    @Environment(\.colorScheme) private var scheme
    private var ink: Color { scheme == .dark ? .mint : Color(red:0.015,green:0.39,blue:0.41) }
    private var filter: DiskFilter { model.diskFilter }
    private var overview: Bool { filter == .all && query.empty }

    var body: some View {
        if model.disk.phase == .scanning {
            InspectionView(model:model)
        } else if let report = model.disk.report {
            results(report)
        } else if let receipt = model.disk.receipt {
            receiptView(receipt)
        } else if let error = model.disk.error {
            VStack(spacing:16) {
                Image(systemName:error.hasPrefix("已停止") ? "pause.circle":"exclamationmark.triangle")
                    .font(.largeTitle).foregroundStyle(.secondary)
                Text(error).textSelection(.enabled)
                Button("重新检查") {model.inspectDisk(force:true)}.disabled(!model.canAct)
            }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            VStack(spacing:14) {
                ProgressView()
                Text("正在等上一项操作结束…").foregroundStyle(.secondary)
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .onAppear { startIfNeeded() }
            .onChange(of:model.canAct) { _ in startIfNeeded() }
        }
    }

    private func startIfNeeded() {
        if model.canAct && model.disk.error == nil && model.disk.report == nil && model.disk.receipt == nil {
            model.inspectDisk()
        }
    }

    private func receiptView(_ receipt:DiskReceipt) -> some View {
        VStack(spacing:14) {
            FoodPlate(dish:receipt.dish,size:80,selected:true)
            Text("已暂存 \(receipt.count) 项 · \(Fmt.bytes(receipt.bytes))").font(.title2.bold())
            Text("文件还在胃里，仍占用磁盘空间。自动消化已暂停。").foregroundStyle(.secondary)
            HStack(spacing:12) {
                if let entry = receipt.entry(in:model.stomach) {
                    Button("撤回本次暂存") {model.spit(entry,batch:true)}
                }
                Button("查看胃里") {model.onOpenStomach?()}
                Button("继续扫描") {model.inspectDisk(force:true)}.buttonStyle(.borderedProminent).tint(ink)
            }.controlSize(.large).disabled(!model.canAct)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private func go(_ value:DiskFilter,fromCard:Bool=false) {
        model.disk.picks.removeAll()
        model.diskFilter = value
        query = DiskQuery(overviewOnly:fromCard)
        if value == .duplicates && model.disk.report?.models_checked != true {
            model.inspectDisk(force:true,workspace:model.disk.report?.workspace)
        }
    }

    private func chooseWorkspace() {
        guard model.canAct else {return}
        let picker=NSOpenPanel()
        picker.canChooseDirectories=true
        picker.canChooseFiles=false
        picker.allowsMultipleSelection=false
        picker.resolvesAliases=false
        picker.message="只看这一次。请选择个人目录里的本地工作文件夹，保留原件，不加入自动清理。"
        picker.prompt="检查这个目录"
        guard picker.runModal() == .OK, let url=picker.url, model.canAct else {return}
        model.disk.picks=[]
        model.diskCriteria=DiskQuery()
        if filter != .duplicates && filter != .models { model.diskFilter = .creative }
        model.inspectDisk(force:true,workspace:url)
    }

    private func results(_ report:DiskReport) -> some View {
        let rows = query.ordered(report,filter)
        let selection = model.disk.restricted(to:overview ? [] : rows)
        return VStack(spacing:0) {
            header(report,rows:rows)
            toolbar(report)
            Divider()
            if [.creative,.models,.duplicates,.videos,.renderCaches].contains(filter) {
                creatorBar(report,rows:rows)
            }
            if filter == .recent {
                RecentWorkList(rows:report.recent_work ?? [])
            } else if overview {
                summary(report)
            } else if rows.isEmpty {
                VStack(spacing:14) {
                    Image(systemName:query.empty ? "checkmark.shield":"magnifyingglass").font(.largeTitle)
                    Text(filter == .duplicates ? (report.models_checked == true ? "这次没有核实到相同的模型内容" : "重新检查后才能确认是否重复") : query.empty ? (filter == .cache ? "暂时没有通过核验的闲置缓存" : "本次扫描没有这类文件") : "当前范围内没有匹配的文件")
                    if !query.empty {Button("清除筛选") {query = DiskQuery(overviewOnly:query.overviewOnly)}}
                }.foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if filter == .projects {
                RenderProjects(model:model,rows:rows,selection:$sequenceID)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:2) {
                        ForEach(rows) { item in
                            DiskRow(item:item, picks:$model.disk.picks) {
                                sequenceID = item.id
                                go(.projects)
                            }.disabled(model.disk.phase != .idle)
                        }
                    }.padding(.horizontal,16).padding(.vertical,8)
                }.id(filter)
            }
            if filter != .projects || rows.isEmpty {
                Divider()
                TimelineView(.periodic(from:.now,by:15)) { tick in
                    footer(report,rows,selection:selection,at:tick.date)
                }
            }
        }
        .onChange(of:filter) { _ in model.disk.picks.removeAll() }
        .onDisappear { if model.disk.phase == .idle { model.disk.picks.removeAll() } }
    }

    private var creatorScope:Bool { [.creative,.models,.duplicates,.videos,.renderCaches].contains(filter) }
    private func header(_ report: DiskReport,rows:[DiskItem]) -> some View {
        let ready = creatorScope ? rows : report.caches
        let title = creatorScope ? filter.rawValue+"占用 · "+String(rows.count)+" 项" :
            (ready.isEmpty ? "可清理缓存" : "已核验缓存 · \(ready.count) 组")
        let measured = (ready.contains { !$0.exact } ? "≥ " : "")+Fmt.bytes(DiskReport.occupied(ready))
        let value = ready.isEmpty ? (creatorScope ? "暂无匹配项" : "暂无可清理项") : measured
        let reading = model.diskPulse.current
        let free = max(0, reading?.free ?? report.free_bytes)
        let total = max(1, reading?.total ?? report.total_bytes)
        let remaining = min(1,Double(free)/Double(total))
        let low = remaining < 0.05 || model.diskPulse.pressure.needsAttention
        return HStack(spacing:14) {
            FoodPlate(dish:ready.first?.dish ?? .cookie,size:54,selected:false)
            VStack(alignment:.leading,spacing:3) {
                Text(title).foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size:ready.isEmpty ? 18:25,weight:.bold,design:.rounded))
                    .monospacedDigit().foregroundStyle(ink)
            }
            if !creatorScope && filter != .cache && !ready.isEmpty {
                Button("查看明细") { go(.cache) }.buttonStyle(.link).foregroundStyle(ink)
            }
            Spacer(minLength:10)
            VStack(alignment:.leading,spacing:8) {
                ReviewRow(Text("可用 \(Fmt.bytes(free))").fontWeight(.medium).foregroundStyle(low ? Color.orange:Color.primary),
                    Text(Fmt.diskUsage(remaining:remaining)).foregroundStyle(.secondary)).monospacedDigit()
                GeometryReader { proxy in
                    Capsule().fill(Color.secondary.opacity(0.16))
                        .overlay(alignment:.leading) {
                            Capsule().fill(low ? Color.orange:ink.opacity(0.78))
                                .frame(width:proxy.size.width*(1-remaining))
                        }
                }.frame(height:5).accessibilityHidden(true)
            }.frame(width:210)
            Button {detail.toggle()} label:{
                Image(systemName: report.notes.isEmpty ? "info.circle" : "info.circle.fill")
                    .font(.system(size:16)).foregroundStyle(ink)
            }.buttonStyle(.plain).help("查看扫描范围、跳过原因和系统占用")
                .accessibilityLabel("扫描详情").popover(isPresented:$detail) { coverage(report) }
        }
        .padding(.horizontal,22).padding(.vertical,12)
        .background(LinearGradient(colors:[ink.opacity(0.09),ink.opacity(0.015)],startPoint:.leading,endPoint:.trailing))
    }

    private func coverage(_ report:DiskReport) -> some View {
        VStack(alignment:.leading,spacing:11) {
            Text("本次扫描").font(.headline)
            Text("磁盘容量 \(Fmt.bytes(report.total_bytes))。同组完整克隆只计一次，实际释放量以系统读数为准。")
            if let pulse = model.diskPulse.trendText { Text(pulse) }
            if let swap = model.diskPulse.current?.swap { Text("系统管理的交换空间 \(Fmt.bytes(swap))，已包含在磁盘占用里。") }
            if let web=report.web {
                Divider()
                Text(web.busyLine)
                Text("近期使用 \(web.recent.formatted()) 项，未能核验 \(web.unverified.formatted()) 项。均已跳过。")
                if let held=web.observed, !held.isEmpty {
                    Text("另有 \(Fmt.bytes(held.reduce(0) {$0+$1.bytes})) 网页缓存正在观察，已排除。")
                }
            }
            ForEach(report.notes.indices,id:\.self) { i in Text(report.notes[i]) }
        }.fixedSize(horizontal:false,vertical:true).textSelection(.enabled).padding(18).frame(width:346)
    }


    @ViewBuilder private func toolbar(_ report:DiskReport) -> some View {
        HStack(spacing:12) {
            let core:[DiskFilter] = [.all,.cache,.large,.models,.creative]
            let more=DiskFilter.allCases.filter { !core.contains($0) }
            AgentTabs("范围",Binding(get:{core.contains(filter) ? filter:nil},set:{if let choice=$0 {go(choice)}}),
                      core.map{(Optional($0),$0.rawValue)}).fixedSize()
            Menu(more.contains(filter) ? filter.rawValue:"更多") {
                ForEach(more,id:\.self) { scope in Button(scope.rawValue) {go(scope)} }
            }.fixedSize()
            if !creatorScope {
                Button {chooseWorkspace()} label:{Image(systemName:"folder.badge.plus")}
                    .buttonStyle(.borderless).help("只读检查自选工作目录").accessibilityLabel("检查工作目录")
            }
            Spacer(minLength:0)
            if filter != .recent {
                AgentSearchField(query:Binding(get:{query.text},set:{query.text=$0}),prompt:"文件、应用或食物",find:"搜索清单")
                    .frame(minWidth:132,maxWidth:215)
            }
        }.padding(.horizontal,20).frame(height:48)
        if query.overviewOnly {
            ReviewRow(Text(filter.overviewTitle).fontWeight(.medium),
                Button("查看全部"+filter.rawValue) {go(filter)}.buttonStyle(.link), spacing: 10).font(.callout).foregroundStyle(ink).padding(.horizontal,20).padding(.bottom,9)
        }
        if filter == .large || filter == .cold {
            let list=DiskQuery(overviewOnly:query.overviewOnly).rows(report,filter)
            let categories = Dictionary(grouping:list,by:{$0.category ?? "其他"})
            HStack(spacing:12) {
                Menu(query.category ?? "全部类型") {
                    Button("全部类型") {query.category=nil}
                    Divider()
                    ForEach(categories.keys.sorted(),id:\.self) { kind in
                        let files=categories[kind] ?? []
                        Button("\(kind)　\(files.count) 项 · \(Fmt.bytes(DiskReport.occupied(files)))") {query.category=kind}
                    }
                }.fixedSize()
                Menu(activityTitle(query.activity)) {
                    Button("全部活动") {query.activity=nil}
                    ForEach(["recent","quiet","cold","unknown"],id:\.self) {key in
                        let count=list.filter{$0.activity == key && (query.category == nil || $0.category == query.category)}.count
                        if count>0 {Button("\(activityTitle(key))　\(count) 项") {query.activity=key}}
                    }
                }.fixedSize()
                if !query.empty {Button("重置筛选"){query=DiskQuery(overviewOnly:query.overviewOnly)}.buttonStyle(.link)}
                Spacer()
                Text("大文件按磁盘占用排序").reviewNote()
            }.padding(.horizontal,20).padding(.bottom,10)
        }
    }

    private func creatorBar(_ report:DiskReport,rows:[DiskItem]) -> some View {
        HStack(spacing:14) {
            VStack(alignment:.leading,spacing:4) {
                Text(creatorCaption(rows)).fontWeight(.medium).foregroundStyle(ink)
                Text(creatorSubtitle).foregroundStyle(.secondary).font(.callout)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:4)
            if filter == .creative && report.workspace==nil {
                Button("深查工作副本…"){model.onGoal?(nil,true)}.help("只读比对本机 Codex 和 ChatGPT 项目，检查哪些工作文件能共享占用。")
            }
            if filter == .models {
                Button("核对重复模型") {go(.duplicates)}.help("在本机读取同大小的模型，核对完整内容。结果只供查看。")
            }
            if let path=report.workspace {
                Button("移除自选目录") {model.inspectDisk(force:true)}.help("仅从本次检查中移除 "+path.lastPathComponent+"，文件不变")
            } else { Button("选工作目录…"){ chooseWorkspace() } }
        }.padding(.horizontal,20).padding(.vertical,10).background(ink.opacity(0.07)).disabled(!model.canAct)
    }

    private var creatorSubtitle:String {
        switch filter {
        case .duplicates:return "只列完整内容相同的模型。项目仍可能依赖原路径，共享副本不计入可释放空间。"
        case .models:return "查重只在本机读取同大小文件，不移动或删除。"
        case .videos:return "近期有活动的排在前面。文件类型无法证明由 AI 生成。"
        case .renderCaches:return "只处理通过核验的缓存，保留原始帧与成片。"
        default:return "仅查看创作目录。前往访达核对原件。"
        }
    }
    private func creatorCaption(_ rows:[DiskItem])->String {
        if filter == .duplicates {return "核实相同内容 " + String(Set(rows.compactMap(\.duplicate_group)).count) + " 组 · " + String(rows.count) + " 份"}
        let count=rows.filter{$0.activity=="recent"}.count
        let label:String
        switch filter {
        case .models: label="模型只读"
        case .renderCaches: label="先核对用途"
        case .videos: label="视频文件"
        default: label="创作目录"
        }
        let sources=Set(rows.compactMap(\.origin))
        let summary=sources.isEmpty ? label : (label+" · "+String(sources.count)+" 个来源")
        return summary+(count>0 ? "　近期有活动 "+String(count)+" 项" : "")
    }

    private func activityTitle(_ key:String?) -> String {
        switch key {
        case "recent": return "近 30 天有活动"
        case "quiet": return "闲置 30–89 天"
        case "cold": return "闲置 90 天以上"
        case "unknown": return "记录不足"
        default: return "全部活动"
        }
    }

    private func summary(_ report:DiskReport) -> some View {
        let groups=report.sections
        return ScrollView {
            VStack(alignment:.leading,spacing:2) {
                ForEach(groups){group in
                    Button{go(group.id,fromCard:![.models,.projects].contains(group.id))} label:{
                        AgentResult(title:group.title,detail:group.hint,dish:group.dish,size:40,
                                    amount:"\(group.count) 项  ·  "+group.amount,compact:true){
                            Image(systemName:"chevron.right").reviewNote(.caption)
                        }.padding(.horizontal,12).frame(height:60).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if groups.isEmpty {
                    EmptyList(icon:"checkmark.shield",text:report.caches.isEmpty ? "本次没有找到可处理的文件":"已核验的缓存可以逐组查看")
                        .padding(.top,36)
                }
            }.padding(.horizontal,10).padding(.vertical,8)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    @ViewBuilder private func footer(_ report:DiskReport,_ rows:[DiskItem],selection:DiskInspection,at now:Date) -> some View {
        let selected = selection.selected
        let visible = selection.picks
        let caches = rows.filter(\.canRelease)
        let ids = Set(caches.prefix(256).map(\.id))
        let all = !ids.isEmpty && ids == visible
        HStack(spacing:12) {
            if model.disk.phase == .releasing || model.disk.phase == .staging {
                ProgressView().controlSize(.small)
                Text(model.disk.phase == .releasing ? "正在复核并清理所选缓存…" : "正在按原文件身份复核并暂存…")
                if model.disk.phase == .releasing { StopCachesButton(model:model) }
                Spacer()
            } else if !report.valid(at:now) {
                Label("结果已过期，请重新扫描后再处理",systemImage:"clock")
                Spacer()
                Button("重新检查") {model.inspectDisk(force:true)}
            } else if overview {
                if let item=report.items.first(where:{$0.group=="stomach"}) {
                    Button {model.onOpenStomach?()} label:{Label("胃里 \(Fmt.bytes(item.bytes))",systemImage:"tray.full")}
                        .help("查看暂存和恢复")
                }
                if report.items.contains(where:{$0.group == "temporary"}) {
                    Button("复查临时目录") {model.nextReviewFocus = .temporary;model.onSpaceReview?()}
                }
                Spacer()
                if let web=report.web,web.busy>0 || !report.notes.isEmpty {
                    Button("已跳过部分项目") {detail=true}.buttonStyle(.link)
                }
                if !caches.isEmpty {
                    Button(caches.count>256 ? "核对前 256 组…" : "核对 \(caches.count) 组缓存…") {
                        model.disk.picks = ids
                        model.confirmCacheRelease()
                        if model.disk.phase == .idle { model.disk.picks.removeAll() }
                    }.buttonStyle(.borderedProminent).tint(ink).controlSize(.large)
                } else {
                    Button("深入分析") {model.onCare?(CareRequest(goal:.explore,readOnly:true),true)}
                }
            } else if filter == .recent {
                Text("近 24 小时有变动的工作目录 · \(report.recent_work?.count ?? 0) 个").foregroundStyle(.secondary)
                Spacer()
                Button("返回概览") {go(.all)}
            } else {
                if !caches.isEmpty {
                    Button(all ? "取消全选" : (caches.count>256 ? "选前 256 组缓存" : "全选当前缓存")) {
                        model.disk.picks = all ? [] : ids
                    }.disabled(!selected.isEmpty && !selection.canCleanSelection)
                }
                if selected.isEmpty {
                    Text("\(rows.count) 项" + (rows.isEmpty ? "" : " · 占用 " + (rows.contains { !$0.exact } ? "至少 " : "") + Fmt.bytes(DiskReport.occupied(rows))))
                        .foregroundStyle(.secondary).monospacedDigit()
                } else {
                    Text("已选 \(selected.count) 项 · \(Fmt.bytes(DiskReport.occupied(selected)))").monospacedDigit()
                    Button("清空") {model.disk.picks.removeAll()}.buttonStyle(.link)
                }
                Spacer()
                if selected.count>256 && selection.canCleanSelection {
                    Text("一次最多核对 256 组").foregroundStyle(.secondary)
                } else if !selected.isEmpty && !selection.canCleanSelection && !selection.canStageSelection {
                    Text("请将网页缓存与暂存项分开选择").foregroundStyle(.secondary)
                }
                if selection.canStageSelection {
                    Button("移入暂存…") {if visible == model.disk.picks {model.stageDisk()}}.controlSize(.large)
                        .help("暂存后仍占空间，可在胃里放回。自动消化已暂停。")
                }
                if selection.canCleanSelection && !caches.isEmpty {
                    Button("核对并清理…") {if visible == model.disk.picks {model.confirmCacheRelease()}}
                        .buttonStyle(.borderedProminent).tint(ink).controlSize(.large)
                        .disabled(selected.count>256)
                }
                if selected.isEmpty && caches.isEmpty && rows.contains(where:\.canStage) {
                    Text("勾选后可暂存，随时能放回").foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size:13)).padding(.horizontal,20).frame(height:55)
        .disabled(!model.canAct && model.disk.phase != .releasing)
    }
}

private struct DiskRow: View {
    let item: DiskItem
    @Binding var picks: Set<String>
    let compare: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if !item.canStage && !item.canRelease {
                Image(systemName: "lock").foregroundStyle(.secondary)
                    .frame(width: 18).accessibilityLabel("仅查看占用")
                    .help("仅查看占用，已排除清理和暂存")
            } else {
                Toggle(item.title, isOn: Binding(get: { picks.contains(item.id) }, set: { checked in
                    if checked { picks.insert(item.id) } else { picks.remove(item.id) }
                })).toggleStyle(.checkbox).labelsHidden().frame(width: 18)
                    .help(item.group == "web_cache" ? "只核对并清理本组已验证的网页缓存文件" : "勾选后可放进胃里")
            }
            FoodPlate(dish:item.dish,size:44,selected:picks.contains(item.id))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    DishTitle(dish:item.dish,title:item.title)
                    if let frames = item.frames {
                        Text("\(frames.count) 帧").foregroundStyle(.secondary).fixedSize()
                    } else if item.clone_group != nil {
                        Label("已共享", systemImage: "square.on.square").reviewNote().fixedSize()
                    }
                    if item.canRelease {
                        Label("可清理", systemImage: "checkmark.shield.fill")
                            .font(.callout).foregroundStyle(.green).fixedSize()
                    }
                }
                if let detail=item.composition {
                    Text(detail.line).reviewNote().lineLimit(2)
                        .help("按目录结构与文件类型统计，同一文件可能也有近期活动。")
                }
                if let category=item.category,let usage=item.usage {
                    let days = item.idle_days ?? 0
                    let location = item.origin.map { $0 + " · " } ?? ""
                    let detail = days > 0 && item.activity != "unknown" && item.activity != "recent" ? " · 最近可查活动在 \(days) 天前" : ""
                    Text("\(location)\(category) · \(usage)\(detail)")
                        .reviewNote().lineLimit(2)
                }
                Text(item.reason).foregroundStyle(.secondary).font(.callout).lineLimit(2).help(item.reason)
                Text(item.path.compactPath).reviewNote(.caption)
                    .lineLimit(1).truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if let paths = item.review_paths, !paths.isEmpty, item.group == "temporary" {
                Button("查看子目录") { reveal(paths) }.buttonStyle(.link).help(paths.joined(separator: "\n"))
            }
            if item.isSequence {
                Button("对照画面", action: compare).buttonStyle(.link)
            }
            Text((item.exact ? "" : "≥ ") + Fmt.bytes(item.bytes))
                .monospacedDigit().fontWeight(.medium).fixedSize()
            Button { reveal([item.path]) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示 \(item.title)")
        }.padding(.vertical,8).padding(.horizontal,8)
        .background(Color.accentColor.opacity(picks.contains(item.id) ? 0.09:0),in:RoundedRectangle(cornerRadius:10))
    }


}
