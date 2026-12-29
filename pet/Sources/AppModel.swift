import Combine
import AppKit
import SwiftUI

// Return keeps the current state. Every caller still compares its own
// selection, permissions and generation after the modal loop returns.
extension NSAlert {
    enum ReviewRisk { case review, warning, destructive }

    convenience init(review title:String, cancel:String="取消", action:String, risk:ReviewRisk = .review) {
        self.init()
        messageText=title
        if risk != .review { alertStyle = .warning }
        addButton(withTitle:cancel).keyEquivalent="\r"
        let proceed=addButton(withTitle:action)
        proceed.hasDestructiveAction = risk == .destructive
        proceed.keyEquivalent=""
    }

    func confirmed(activate:Bool=false)->Bool {
        if activate { NSApp.activate(ignoringOtherApps:true) }
        return runModal() == .alertSecondButtonReturn
    }

    func showOriginals(_ paths:[String], height:CGFloat) {
        let view=NSHostingView(rootView:ScrollView {
            Text(paths.joined(separator:"\n")).font(.callout)
                .frame(maxWidth:.infinity,alignment:.leading)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        }.frame(width:390,height:height))
        view.frame.size=view.fittingSize
        accessoryView=view
    }
}

enum Busy { case none, foraging, eating }

struct MenuTotals {
    var count = 0
    var bytes: Int64 = 0
    var allocated: Int64 = 0
    var shared = false
}

/// Shared state behind the menu bar item, the pet and the windows.
final class AppModel: ObservableObject {
    @Published var status: PetStatus? {
        didSet {
            if keeper.enabled && (status?.auto_renewable != true || status?.renewal_epoch != keeper.epoch){
                stopKeeper("闲置缓存授权已变化，自动守护已停止。")
            }
        }
    }
    let personal=PersonalDesk()
    let cleanupCoach=CleanupCoach()
    @Published var keeper=GoalKeeper()
    var guardChannel:GuardChannel?
    var guardSettingsOpen=false
    @Published private var volumeOwner:UUID?
    var volumeChecking:Bool { volumeOwner != nil }

    /// Only the original owner can release a foreground reservation. Dropping
    /// a hidden or obsolete panel cannot unlock a subsequent operation.
    private var revokeInspection:(()->Void)?
    func reserveInspection(cancel:(()->Void)?=nil)->AnyCancellable? {
        precondition(Thread.isMainThread)
        guard canAct else{return nil}
        let key=UUID()
        revokeInspection=cancel
        volumeOwner=key
        return AnyCancellable { [weak self] in
            let release={ [weak self] in if self?.volumeOwner==key {self?.revokeInspection=nil;self?.volumeOwner=nil} }
            if Thread.isMainThread {release()}else{DispatchQueue.main.async(execute:release)}
        }
    }
    @discardableResult
    func cancelReview()->Bool {
        let personalBusy=personal.thinking || personal.waiting || personal.reading || personal.applying
        let active=volumeChecking || personalBusy || personal.versions.running || resources.audit.busy || closeout.thinking || objectives.thinking
        let stop=revokeInspection
        revokeInspection=nil
        stop?()
        if personal.versions.running {personal.versions.stop()}
        if personalBusy {personal.cancel()}
        if resources.audit.busy {resources.audit.cancel()}
        if closeout.thinking {closeout.cancelAdvice()}
        if objectives.thinking {objectives.invalidate()}
        return active
    }
    @Published var menu: ForageMenu?
    @Published var safetyNotice: String?
    @Published var stomachError: String?
    @Published var stomachLoading = false
    @Published var diskCriteria = DiskQuery()
    weak var cleanupInquiry:CleanupInquiry?
    weak var workJudgment:WorkJudgment?
    weak var batchJudgment:BatchJudgment?
    @Published var workspacePage:WorkspaceRequest?
    var onCoachBrain:(()->Void)?
    var safetyGeneration = 0 {didSet{
        recommendation=nil
        cancelReview()
        workJudgment?.reset()
        batchJudgment?.invalidate()
        if let inquiry=cleanupInquiry,inquiry.applying {inquiry.stop()}
        if keeper.enabled || keeper.running {stopKeeper("本轮设置已变化，自动守护已停止。")}
        objectives.invalidate();resources.cancel();closeout.revoke()
    }}
    private var stomachLoad = 0
    private var statusLoad = 0
    var stomachReady: Bool { stomachError == nil && !stomachLoading && status?.stomach.unavailable != true }
    @Published var stomach: [StomachEntry] = []
    @Published private var pickedIDs = Set<String>()
    @Published private var duplicateEdits = [String: DuplicateChoice]()
    var selected: Set<String> {
        get { pickedIDs }
        set {
            pickedIDs = newValue
            duplicateEdits = duplicateEdits.filter { newValue.contains($0.key) }
        }
    }
    @Published var coachSource:CoachSource?
    @Published var reviewingCoachChoices=false
    @Published var foodFilter = FoodFilter.all {didSet{if oldValue != foodFilter{coachSource=nil}}}
    @Published var cleanupNotice: String?
    @Published var busy: Busy = .none
    @Published var working = false
    @Published var protectedPaths: [String] = []
    @Published var issue: String?
    @Published var lastDigest: DigestResult?
    @Published var pane: CleanerPane = .menu
    @Published var disk = DiskInspection()
    @Published var diskPulse = DiskPulse()
    let agent=ResourceAgent()
    weak var archiveDesk:ArchiveDesk?
    @Published var recommendation:AgentSuggestion? {
        willSet {
            if let old=recommendation,old.work !== newValue?.work {agent.discard(old.work)}
        }
    }
    lazy var resources=ResourceMonitor(agent:agent)
    let closeout:CloseoutDesk
    init(closeout:CloseoutDesk=CloseoutDesk()){
        self.closeout=closeout
        agent.safety={ [weak self] in self?.safetyGeneration ?? -1 }
    }
    var onCloseout:(()->Void)?
    var onResources:((Int)->Void)?
    @Published var reserveGB = AppModel.savedReserve
    @Published var spaceCheckpoint = SpaceCheckpoint.load()
    var diskFree: Int64? { diskPulse.current?.free ?? status?.disk.free }
    @Published var diskFilter = DiskFilter.all
    var onOpenProtection: (() -> Void)?
    var onOpenStomach: (() -> Void)?
    var onSpaceReview: (() -> Void)?
    var onCreatorInventory: ((DiskFilter) -> Void)?
    var onCare: ((CareRequest, Bool) -> Void)?
    var onShowReview: (() -> Void)?
    var onShowCare: (() -> Void)?
    var onCareDetail: ((ReviewScope,EvidenceFilter?) -> Void)?
    @Published var care = CareState()
    let growth=GrowthDesk()
    let objectives=GoalWorkspace()
    @Published var quickSpace=DiskRound()
    @Published var goalMode = GoalState() {
        didSet {
            guard oldValue.session != goalMode.session else{return}
            stopKeeper("磁盘目标已变，自动守护已停止。")
            if !keeper.running{keeper=GoalKeeper()}
            quickSpace=DiskRound()
            objectives.diskChanged(goalMode.session)
            resources.cancel()
        }
    }
    var onGoal: ((CareGoal?,Bool) -> Void)?
    var sharingTask: InspectionTask?
    var careSchedule = CareSchedule()
    @Published var spaceChecking = false
    @Published var inspection = InspectionStage()
    var inspectionTask: InspectionTask?
    var cacheTask: InspectionTask?
    @Published var cacheStopping=false
    var onBackgroundInspection: (() -> Void)?
    @Published var evidenceFilter: EvidenceFilter?
    @Published var recoveryFilter: EvidenceFilter?
    var onRecoveryPreview: ((EvidenceFilter) -> Void)?
    var nextReviewFocus: ReviewScope?
    @Published var reviewFocus: ReviewScope?
    @Published var reviewScope=ReviewScope.priority
    @Published var reviewSearch=""
    @Published var spaceReview: LocalSpaceReview?
    @Published var spaceReviewError: String?
    var onReviewNeeded: (() -> Void)?
    @Published var reviewPicks = Set<String>()
    @Published var reliefSummary: String?
    @Published var reliefRunning = false
    var reliefSchedule = ReliefSchedule()
    var reviewPending = false

    var canAct: Bool { !volumeChecking && !keeper.running && resources.review == nil && goalMode.phase == .idle && care.phase == .idle && !spaceChecking && !working && busy == .none && disk.phase == .idle }
    var newestEntry: StomachEntry? { guard stomachReady else {return nil}; return stomach.max { $0.eaten_at < $1.eaten_at } }
    var undoDetails: String {
        guard let last = newestEntry else { return "" }
        let group = SpaceSteps.restoreGroup(last,entries:stomach)
        let names = group.flatMap { $0.pendingBites }.map { ($0.orig as NSString).lastPathComponent }
        let summary = names.prefix(3).joined(separator: "、")
        return summary.isEmpty ? last.title : summary + (names.count > 3 ? " 等 \(names.count) 项" : "")
    }
    var undoLabel: String {
        guard let last = newestEntry else { return "撤回" }
        let count=SpaceSteps.restoreGroup(last,entries:stomach).reduce(0){$0+$1.pendingBites.count}
        return count>1 ? "撤回最近一批 · \(count) 项…":"撤回最近一项…"
    }
    var retention: String {
        "手动暂存可撤回，永久删除需要你确认"
    }

    weak var pet: PetController?
    var onChange: (() -> Void)?
    private let cli = ForageCLI.shared

    var candidates: [Candidate] { menu?.candidates ?? [] }
    func menuIncludes(_ candidate:Candidate)->Bool{
        foodFilter.includes(candidate) && (coachSource?.includes(candidate) ?? true)
    }
    var visibleCandidates: [Candidate] { candidates.filter(menuIncludes) }
    var visibleSelected: [Candidate] { visibleCandidates.filter { pickedIDs.contains($0.id) } }
    var selectedBytes: Int64 { totals(visibleSelected, selectedOnly: true).bytes }
    var hiddenSelectionCount: Int {
        let hidden = candidates.filter { pickedIDs.contains($0.id) && !menuIncludes($0) }
        return totals(hidden, selectedOnly: true).count
    }

    func duplicateChoice(for item: Candidate) -> DuplicateChoice? {
        guard let keep = item.keep_path, item.duplicateFiles != nil else { return nil }
        return duplicateEdits[item.id] ?? DuplicateChoice(keep_path: keep, paths: pickedIDs.contains(item.id) ? item.paths : [])
    }

    private func apply(_ choice: DuplicateChoice, to item: Candidate) {
        duplicateEdits[item.id] = choice
        if choice.paths.isEmpty { pickedIDs.remove(item.id) }
        else { pickedIDs.insert(item.id) }
    }

    func keep(_ path: String, in item: Candidate) {
        guard item.keep_locked != true, let files = item.duplicateFiles,
              files.contains(where: { $0.path == path }), var choice = duplicateChoice(for: item) else { return }
        choice.keep_path = path
        // Never select the old original implicitly when changing the keeper.
        choice.paths.removeAll { $0 == path }
        apply(choice, to: item)
    }

    func stageCopy(_ path: String, in item: Candidate, selected: Bool) {
        guard let files = item.duplicateFiles, files.contains(where: { $0.path == path }),
              var choice = duplicateChoice(for: item), path != choice.keep_path else { return }
        choice.paths.removeAll { $0 == path }
        if selected { choice.paths.append(path) }
        apply(choice, to: item)
    }

    func pick(_ item: Candidate, selected: Bool) {
        if var choice = duplicateChoice(for: item), let files = item.duplicateFiles {
            choice.paths = selected ? files.map(\.path).filter { $0 != choice.keep_path } : []
            apply(choice, to: item)
        } else if selected {
            pickedIDs.insert(item.id)
        } else {
            pickedIDs.remove(item.id)
        }
    }

    func resetDuplicate(_ item: Candidate) {
        pickedIDs.remove(item.id)
        duplicateEdits[item.id] = nil
    }

    /// Ignore and protect operate on the original candidate's complete paths.
    func canIgnore(_ item: Candidate) -> Bool {
        guard let choice = duplicateChoice(for: item) else { return true }
        return choice.keep_path == item.keep_path && (choice.paths.isEmpty || Set(choice.paths) == Set(item.paths))
    }

    func totals(_ items: [Candidate], selectedOnly: Bool = false) -> MenuTotals {
        var result = MenuTotals()
        for item in items {
            if selectedOnly && !pickedIDs.contains(item.id) { continue }
            if var choice = duplicateChoice(for: item), let files = item.duplicateFiles {
                if !selectedOnly { choice.paths = files.map(\.path).filter { $0 != choice.keep_path } }
                let paths = Set(choice.paths)
                result.count += paths.count
                result.bytes += choice.estimatedBytes(in: files)
                for file in files where paths.contains(file.path) {
                    result.allocated += file.bytes
                    result.shared = result.shared || file.shared
                }
            } else {
                result.count += item.paths.count
                result.bytes += item.bytes
                result.allocated += item.bytes
            }
        }
        return result
    }

    var visibleDuplicateChoices: [String: DuplicateChoice] {
        var choices = [String: DuplicateChoice]()
        for item in visibleSelected { choices[item.id] = duplicateChoice(for: item) }
        return choices
    }

    private func changed() { onChange?() }

    // MARK: loading

    func refreshAll(_ then: (() -> Void)? = nil) {
        if disk.phase == .idle {disk = DiskInspection()}
        refreshStatus(then)
        loadMenu()
        loadStomach()
        loadProtected()
    }

    func refreshStatus(_ then: (() -> Void)? = nil) {
        statusLoad += 1
        let requested = statusLoad, version = safetyGeneration
        cli.status { r in
            guard version == self.safetyGeneration, requested == self.statusLoad else { then?(); return }
            switch r {
            case .success(let status): self.status = status
            case .failure(let error): self.status = nil; self.issue = error.localizedDescription
            }
            self.changed()
            then?()
        }
    }

    func loadMenu(announceGrowth: Bool = false) {
        let version=safetyGeneration
        cli.menu { r in
            guard version==self.safetyGeneration else{return}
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
        let version=safetyGeneration
        cli.protectedPaths { result in
            guard version==self.safetyGeneration else{return}
            switch result {
            case .success(let response): self.protectedPaths = response.paths
            case .failure(let error): self.issue = error.localizedDescription
            }
        }
    }

    func ignore(ids:[String],always:Bool=false) {
        let requested=Set(ids)
        let selection=candidates.filter{requested.contains($0.id)}
        guard canAct,!ids.isEmpty,requested.count==ids.count,selection.count==ids.count,
              Set(selection.map(\.id))==requested,!ids.contains(where:{$0.isEmpty || $0.contains(",")}) else{return}
        guard selection.allSatisfy(canIgnore) else{
            alert("请先核对副本","跳过或始终保护会应用到整组默认副本。先还原这组的保留件和勾选，再决定是否继续。")
            return
        }
        changeProtection(.skip(ids,always),valid:{candidates.filter{requested.contains($0.id)}==selection && selection.allSatisfy(canIgnore)}){[self] in
            pickedIDs.subtract(requested)
            duplicateEdits=duplicateEdits.filter{!requested.contains($0.key)}
            menu?.candidates?.removeAll{requested.contains($0.id)}
            refreshAll()
        }
    }

    func protectWebApp(_ choice:CareChoice) {
        guard let name=choice.webApp,let plan=care.plan,let app=plan.webTarget(choice) else{return}
        let dialog=NSAlert(review:"一直保留 \(name) 的应用缓存？",action:"保留这个应用")
        dialog.informativeText="以后会跳过这款应用的网页和代码缓存。在「永远保留」中可解除保护。"
        changeProtection(.web(app),valid:{
            guard let current=care.plan,current.expires_at==plan.expires_at,current.valid(at:Date()) else{return false}
            return current.webTarget(choice)==app
        },dialog:dialog){[self] in
            pet?.mention("以后会跳过 \(name) 的应用缓存。")
            refreshStatus()
            startCare(care.request,refresh:true)
        }
    }

    func chooseProtection() {
        guard canAct else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = "始终保护"
        panel.message = "选择个人主目录里的文件或文件夹。鲸鱼娘将跳过这个位置。"
        guard panel.runModal() == .OK, let path = panel.url?.path, canAct else { return }
        protectLocation(path)
    }

    func protectLocation(_ path:String,done:(()->Void)?=nil) {
        changeProtection(.location(path,true),valid:{true},done:done)
    }

    func unprotect(_ path:String){
        let dialog=NSAlert(review:"解除这个位置的保护？",cancel:"继续保护",action:"解除保护",risk:.warning)
        dialog.informativeText=path.compactPath+"\n\n以后扫描会重新评估这个位置。符合已开启的自动清理规则时，文件可能被移动或永久删除。"
        changeProtection(.location(path,false),valid:{protectedPaths.contains{$0.utf8.elementsEqual(path.utf8)}},dialog:dialog)
    }

    private func changeProtection(_ request:Protection,valid:()->Bool,dialog:NSAlert?=nil,done:(()->Void)?=nil) {
        let subject=AgentSubject(.policies,request.effect,request)
        agent.execute(subject,valid:{canAct && valid()},confirm:{dialog?.confirmed() ?? true}){work in
            working=true
            cli.run(request.args,as:ProtectionReply.self){[self] result in
                working=false
                guard case .success(let response)=result,response.matches(request) else{
                    agent.record(work,.unknown)
                    refreshAll()
                    if case .failure(let error)=result {alert("未能更改保护设置",error.localizedDescription)}
                    else{alert("暂时无法核实保护设置","请重新查看「永远保留」。")}
                    return
                }
                agent.record(work,.reported)
                if case .skip(_,false)=request {done?();return}
                safetyGeneration+=1
                disk=DiskInspection()
                loadProtected()
                if request.effect == .keep {
                    clearCleanupSelections()
                    goalMode.plan=nil;spaceReview=nil;care.plan=nil;menu=nil
                    loadStomach()
                }
                done?()
            }
        }
    }

    /// A reload keeps your picks that are still on it.
    private func keepPicks(_ m: ForageMenu) {
        let current = Set((m.candidates ?? []).map(\.id))
        pickedIDs.formIntersection(current)
        duplicateEdits = duplicateEdits.filter { current.contains($0.key) }
    }

    func loadStomach(_ then: (() -> Void)? = nil) {
        stomachLoad += 1
        let requested = stomachLoad, version = safetyGeneration
        stomachLoading = true
        cli.stomach { r in
            guard requested == self.stomachLoad else { then?(); return }
            self.stomachLoading = false
            guard version == self.safetyGeneration else { self.loadStomach(then); return }
            switch r {
            case .success(let entries):
                self.stomachError = nil
                self.status?.stomach.unavailable = false
                if let review = self.spaceReview, !review.covers(entries) { self.spaceReview = nil }
                if let plan = self.care.plan, !plan.report.covers(entries) {
                    self.care.plan = nil
                    self.care.picks = []
                }
                self.stomach = entries.sorted { $0.digest_at < $1.digest_at }
            case .failure(let error):
                self.stomachError = error.localizedDescription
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
        guard !holdBackgroundFiles, canAct else { return }
        working = true
        let version = safetyGeneration
        let availableBefore=DiskReading.current()?.free
        cli.tick { r in
            self.working = false
            switch r {
            case .success(let t):
                if version == self.safetyGeneration { self.status = t.status } else { self.refreshStatus() }
                let errors = (t.errors ?? []) + (t.digested?.errors?.map(\.why) ?? [])
                if let first = errors.first { self.issue = first }
                let removed = t.digested?.bytes ?? 0
                if removed > 0 { self.lastDigest = t.digested }
                let appBytes=(t.web_watch?.deleted_bytes ?? 0)+(t.profile_scripts_watch?.deleted_bytes ?? 0)
                let cacheBytes=(t.renewal?.deleted_bytes ?? 0)+(t.archives?.deleted_bytes ?? 0)+appBytes
                let amount=removed+cacheBytes+(t.sorting?.deleted_bytes ?? 0)
                if amount>0{self.resources.trace(.policy,amount:amount,before:availableBefore,after:DiskReading.current()?.free)}
                if let sort=t.sorting, sort.staged>0 || sort.cleared>0 {
                    self.disk=DiskInspection()
                    self.spaceReview=nil
                    self.care.plan=nil
                    self.care.picks=[]
                    self.reviewPicks=[]
                    let moved=sort.staged>0 ? "暂存了 \(sort.staged) 项，可以去胃里恢复。":""
                    let removed=sort.cleared>0 ? "复核后删除了 \(sort.cleared) 项，共 \(Fmt.bytes(sort.deleted_bytes))。":""
                    let caches = cacheBytes
                    self.care.last=moved+removed+(caches>0 ? "另清理了 \(Fmt.bytes(caches)) 缓存。" : "")
                    let dishes = (sort.samples ?? []).map { WhaleDish.file("fed","item"+$0) }
                    self.pet?.digestedDishes(dishes)
                    self.care.lastDetails=[]
                    self.pet?.mention(self.care.last ?? "")
                } else if appBytes > 0 {
                    self.pet?.digestedDishes([.jelly])
                    self.care.plan = nil
                    self.care.picks = []
                    self.spaceReview = nil
                    self.reviewPicks = []
                    let other = (t.renewal?.deleted_bytes ?? 0) + (t.archives?.deleted_bytes ?? 0)
                    self.care.last = "已处理 \(Fmt.bytes(appBytes)) 应用缓存。" + (other > 0 ? "另清理了 \(Fmt.bytes(other)) 闲置缓存。" : "")
                    self.care.lastDetails = []
                    self.pet?.mention(self.care.last ?? "")
                } else if let a = t.archives, a.deleted_bytes > 0 {
                    self.pet?.digestedDishes([.cookie])
                    self.care.plan = nil
                    self.care.picks = []
                    self.spaceReview = nil
                    self.reviewPicks = []
                    self.care.last = "复核后删除了 \(Fmt.bytes(a.deleted_bytes)) 旧暂存缓存。" + ((t.renewal?.deleted_bytes ?? 0) > 0 ? (t.renewal?.summary ?? "") : "")
                    self.care.lastDetails = []
                    self.pet?.mention(self.care.last ?? "")
                } else if let r = t.renewal, r.deleted_bytes > 0 {
                    self.pet?.digestedDishes([.cookie])
                    self.care.plan = nil
                    self.care.picks = []
                    self.care.last = r.summary + Fmt.diskChange(r.free_change)
                    self.care.lastDetails = []
                    self.pet?.mention("我复核后清理了 \(Fmt.bytes(r.deleted_bytes)) 闲置缓存。")
                } else if let a = t.ate, let eaten = a.eaten, !eaten.isEmpty {
                    self.pet?.ate(a, snacks: true)
                } else if removed > 0 {
                    self.pet?.digestedDishes((t.digested?.digested ?? []).prefix(3).map(\.dish))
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

    func scan(review: FoodFilter? = nil) {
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
                self.cleanupNotice = nil
                if let review {
                    self.refreshStatus()
                    if self.coachSource==nil{self.pet?.reviewed(m, filter: review)}
                } else {
                    self.mentionGrowth(m)
                    self.refreshStatus { self.reactToFoundFood(self.status) }
                }
            case .failure(let e):
                if review != nil { self.issue = "扫描失败，当前显示上次的结果。" + e.localizedDescription }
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

    func eatSelected() {
        let items=visibleSelected,choices=visibleDuplicateChoices
        let ids=items.map(\.id)
        guard !ids.isEmpty,Set(ids).isSubset(of:candidates.map(\.id)) else{return}
        let partial=items.contains { item in
            guard let choice=choices[item.id] else{return false}
            return choice.paths.count<item.paths.count
        }
        let paths=items.flatMap{choices[$0.id]?.paths ?? $0.paths}
        stage(.menu(partial),paths:paths,dishes:items.prefix(3).map(\.dish),
              valid:{items==self.visibleSelected && choices==self.visibleDuplicateChoices},
              send:{self.cli.eat(ids:ids,duplicates:choices,$0)})
    }

    func feed(_ urls:[URL]){
        guard canAct else{pet?.say("等我吃完这口……",seconds:2);return}
        guard let snapshot=DroppedFile.capture(urls) else{
            pet?.refused("无法完整核对拖入的文件，已留在原处。")
            return
        }
        let stop=BlockOperation()
        guard let hold=reserveInspection(cancel:{stop.cancel()}) else{return}
        let safety=safetyGeneration,revision=objectives.revision
        cli.prepareFeed(snapshot){[self] response in
            hold.cancel()
            guard !stop.isCancelled else{return}
            guard safety==safetyGeneration,revision==objectives.revision,canAct,
                  case .success(let items)=response,DroppedFile.binds(items,to:snapshot) else {
                pet?.refused("目录、内容或保护设置未能核实，已留在原处。")
                return
            }
            stage(.drop,paths:items.map(\.path),dishes:WhaleDish.preview(urls),
                  valid:{DroppedFile.capture(urls)==snapshot},send:{self.cli.feed(items,$0)})
        }
    }

    enum Intake {case menu(Bool),drop,inventory([DiskItem]),frames(NSAlert,String,Int)}
    func stage(_ source:Intake,paths:[String],dishes:[WhaleDish],valid:()->Bool,
               send:(@escaping(Result<EatResult,Error>)->Void)->Void){
        let dropped:Bool
        if case .drop=source {dropped=true}else{dropped=false}
        let version=safetyGeneration
        let began=agent.execute(AgentSubject(.inventory,.store,paths),valid:{
            self.canAct && version==self.safetyGeneration && valid()
        },confirm:{
            if case .frames(let box,_,_)=source {return box.confirmed()}
            return confirmStaging(paths:paths,dropped:dropped)
        }){work in
            switch source {case .inventory,.frames:disk.phase = .staging;default:break}
            busy = .eating
            pet?.startEating(dishes:dishes)
            changed()
            send{[self] result in
                busy = .none
                var response=try? result.get()
                if case .frames(_,let ticket,_)=source,let entries=response?.eaten,!entries.isEmpty,
                   entries.count != 1 || entries.first?.candidate_id != ticket ||
                    entries.first?.pendingBites.map(\.orig) != paths || entries.first?.digest_paused != true {response=nil}
                let moved=response?.eaten ?? [],skipped=response?.skipped ?? []
                agent.record(work,response==nil ? .unknown:moved.isEmpty ? .preserved:skipped.isEmpty ? .reported:.partial)
                if let response,!moved.isEmpty {pet?.ate(response)}
                else{pet?.stopEating()}
                var receipt:DiskReceipt?
                switch source {
                case .menu(let partial):
                    let accepted=Set(moved.map(\.candidate_id))
                    menu?.candidates?.removeAll{accepted.contains($0.id)}
                    selected.subtract(accepted)
                    let n=moved.reduce(0){$0+max(1,$1.pendingBites.count)}
                    cleanupNotice=response==nil ? "暂存结果未确认，请到「胃里与恢复」核对。":
                        SpaceSteps.storageNotice(n,skips:skipped.count,more:partial)
                case .drop:
                    if !moved.isEmpty {
                        cleanupNotice=SpaceSteps.storageNotice(moved.count,skips:0,more:false)
                        onOpenStomach?()
                        if let first=skipped.first {DispatchQueue.main.asyncAfter(deadline:.now()+5){
                            self.pet?.say("有 \(skipped.count) 样没吃：\(first.why)",seconds:4)
                        }}
                    }else if let first=skipped.first{
                        pet?.refused((skipped.count==1 ? "这个不能吃：":"这些都不能吃：")+first.why)
                    }
                case .frames(_,_,let count):
                    disk=DiskInspection()
                    refreshAll()
                    inspectDisk(force:true)
                    if let skip=skipped.first {alert("已保留这组帧",skip.why)}
                    else if !moved.isEmpty {alert("已把 \(count) 帧放进胃里","自动消化已暂停。在「胃里」可以恢复这组帧，或手动消化以释放空间。")}
                    else{alert("暂存结果未确认","请核对胃里的记录。")}
                    return
                case .inventory:
                    disk=DiskInspection()
                    if let first=moved.first,let batch=first.batch_id,!batch.isEmpty,let response {
                        receipt=DiskReceipt(batch:batch,count:moved.count,bytes:response.bytes,dish:first.dish)
                    }
                }
                refreshAll()
                if case .inventory=source {
                    if let receipt {disk=DiskInspection(receipt:receipt)}else{inspectDisk(force:true)}
                }
                if case .failure(let error)=result {
                    if dropped {pet?.oops(error.localizedDescription)}
                    else{alert("暂存未完成",error.localizedDescription)}
                }else if !dropped,!skipped.isEmpty{
                    let lines=skipped.prefix(12).map{item -> String in
                        var name=item.path.map{($0 as NSString).lastPathComponent}
                        if case .inventory(let entries)=source,item.title=="已选项目",
                           let row=entries.first(where:{$0.stage_id==item.id}) {name=row.title}
                        return "· "+item.title+(name.map{"（"+$0+"）"} ?? "")+"："+item.why
                    }
                    alert("有 \(skipped.count) 样没吃",lines.joined(separator:"\n"))
                }
            }
        }
        if !began,dropped {pet?.stopEating()}
    }

    /// Showing a file to the companion must never silently relocate it.
    func confirmStaging(paths: [String], dropped: Bool = false) -> Bool {
        guard !paths.isEmpty, canAct else { return false }
        guard !objectives.denyFiles(paths) else{alert("继续保留","有文件在本轮保留范围内，未移动。");return false}
        let version = safetyGeneration
        let box = NSAlert()
        box.messageText = "把 \(paths.count) 项移到鲸鱼娘的胃里？"
        box.informativeText = "文件会离开原位置，仍占用磁盘空间。手动暂存不会到期删除。可在右键菜单的「胃里与恢复」放回原位。"
        let area = NSScrollView(frame:NSRect(x:0,y:0,width:395,height:min(184,48 * paths.count)))
        area.hasVerticalScroller = true
        let list = NSTextView(frame:area.bounds)
        list.isEditable = false
        list.isVerticallyResizable = true
        list.isHorizontallyResizable = false
        list.textContainer?.widthTracksTextView = true
        list.textContainerInset = NSSize(width:6,height:5)
        list.font = NSFont.systemFont(ofSize:12)
        list.string = paths.map { $0.compactPath }.joined(separator:"\n\n")
        area.documentView = list
        box.accessoryView = area
        box.addButton(withTitle:"留在原位").keyEquivalent = "\r"
        box.addButton(withTitle:"移入暂存").keyEquivalent = ""
        if dropped { box.addButton(withTitle:"只查看文件") }
        NSApp.activate(ignoringOtherApps:true)
        let answer = box.runModal()
        if dropped && answer == .alertThirdButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting(paths.map {URL(fileURLWithPath:$0)})
        }
        return answer == .alertSecondButtonReturn && version == safetyGeneration && canAct && !objectives.denyFiles(paths)
    }

    func spit(_ entry:StomachEntry,batch:Bool=false,rename:Bool=false,proposal:AgentWork?=nil){
        func group()->[StomachEntry]{
            batch ? SpaceSteps.restoreGroup(entry,entries:stomach) : stomach.contains(entry) ? [entry]:[]
        }
        let selected=group(),origins=selected.flatMap(\.pendingBites).map(\.orig)
        guard !origins.isEmpty,proposal==nil || batch && !rename else{return}
        let target=AgentSubject(.restore,.restore,selected)
        agent.execute(target,proposal:proposal,valid:{
            self.canAct && self.stomachReady && selected==group() && !self.objectives.denyFiles(origins)
        },confirm:{
            guard batch || rename else{return true} // already confirmed in RecoveryPreview
            let title=origins.count==1 ? "将这个文件放回原处？":"将这一批 \(origins.count) 项放回原处？"
            let a=NSAlert(review:rename ? "重名时另存一份？":title,action:rename ? "改名恢复":"恢复到原处")
            a.informativeText=rename ? "如遇同名文件，在原位置旁另存一份，不覆盖已有内容。":"如遇同名文件会先跳过，不会覆盖。"
            a.showOriginals(origins,height:min(195,CGFloat(origins.count)*48+24))
            return a.confirmed(activate:true)
        }){work in
            working=true
            restore(entry,batch:batch,rename:rename,group:selected,work:work,alreadyRestored:0)
        }
    }

    private func restore(_ entry:StomachEntry,batch:Bool,rename:Bool,group:[StomachEntry],work:AgentWork,alreadyRestored:Int) {
        cli.spit(entry,batch:batch,rename:rename){result in
            switch result {
            case .success(let response) where response.matches(group,rename:rename):
                let skipped = response.skipped ?? []
                let paths = response.restored_paths ?? []
                let restored = alreadyRestored + paths.count
                let summary = skipped.isEmpty ? "已恢复 \(restored) 项" : "已恢复 \(restored) 项，待恢复 \(skipped.count) 项"
                let protection = "内容未变的已恢复文件，后续扫描会自动跳过。"
                self.cleanupNotice = summary + (restored > 0 ? "。\(protection)" : "，自动删除已暂停。")
                if !skipped.isEmpty || rename {
                    let alert = NSAlert()
                    alert.messageText = summary
                    var lines = skipped.prefix(5).map { "\(($0.path ?? $0.title).compactPath) · \($0.why)" }
                    if skipped.count > 5 { lines.append("其余 \(skipped.count - 5) 项可在胃里查看。") }
                    if rename, !paths.isEmpty { lines += ["已恢复到"] + paths.prefix(5).map(\.compactPath) }
                    if restored > 0 { lines.append(protection) }
                    let retry = !rename && response.hasNameConflict ? response.retryEntry : nil
                    if retry != nil { lines.append("改名恢复会在同名文件旁另存一份，文件名加上「（已恢复）」。") }
                    alert.informativeText = lines.joined(separator: "\n")
                    if skipped.isEmpty {
                        alert.addButton(withTitle: "完成")
                    } else {
                        alert.addButton(withTitle: "查看胃里")
                        if retry != nil { alert.addButton(withTitle: "改名恢复") }
                        alert.addButton(withTitle: "稍后处理").keyEquivalent = "\u{1b}"
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    let answer = alert.runModal()
                    if answer == .alertSecondButtonReturn,let retry {
                        let remaining=response.returned.filter{!$0.pendingBites.isEmpty}
                        self.loadStomach {
                            let live=batch ? SpaceSteps.restoreGroup(retry,entries:self.stomach):self.stomach.filter{$0.id==retry.id}
                            guard self.stomachReady,self.agent.current(work),!remaining.isEmpty,Set(live)==Set(remaining),
                                  !self.objectives.denyFiles(remaining.flatMap(\.pendingBites).map(\.orig)) else{
                                self.agent.record(work,restored>0 ? .partial:.preserved)
                                self.working=false
                                self.refreshAll()
                                return self.alert("已停止改名恢复","暂存或保护状态已变化，请重新核对。")
                            }
                            self.restore(retry,batch:batch,rename:true,group:remaining,work:work,alreadyRestored:restored)
                        }
                        return
                    }
                    if answer == .alertFirstButtonReturn && !skipped.isEmpty { self.onOpenStomach?() }
                } else {
                    self.pet?.say("已放回 \(restored) 项。\(protection)")
                }
                self.agent.record(work,skipped.isEmpty ? .reported:restored>0 ? .partial:.preserved)
            case .success:
                self.agent.record(work,.unknown)
                self.alert("恢复结果未确认","清单与回执不一致，请核对原位置和暂存记录。")
            case .failure(let err):
                self.agent.record(work,.unknown)
                self.alert("恢复失败",err.localizedDescription)
            }
            self.refreshStatus()
            self.loadMenu()
            self.loadProtected()
            self.disk = DiskInspection()
            self.loadStomach { self.working = false }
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
