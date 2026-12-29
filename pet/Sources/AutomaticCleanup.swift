import AppKit

enum CleanupPolicy: String, CaseIterable {
    case sorting = "auto_sort"
    case daily = "auto_snacks"
    case pressure = "auto_relief"
    case renewable = "auto_renewable"
    case archives = "auto_archives"
    case web = "auto_web"
    case profiles = "auto_profile_scripts"

    var consentKey: String { rawValue + "_consent" }
    var title: String {
        switch self {
        case .sorting: return "允许自动移动下载包，满足条件后永久删除？"
        case .daily: return "允许自动暂存 Go 缓存并到期永久删除？"
        case .pressure: return "允许空间不足时直接永久删除缓存？"
        case .profiles: return "允许自动永久删除旧脚本编译缓存？"
        case .web: return "允许自动永久删除应用里的旧网页和代码缓存？"
        case .archives: return "允许为旧缓存逐组开启自动清理？"
        case .renewable: return "允许自动永久删除闲置的可再生缓存？"
        }
    }

    func details(hours: Int) -> String {
        let scope = "只处理至少 72 小时没变化、格式匹配且未发现占用的缓存。跳过受保护的路径。不会清理已有暂存、作品、下载文件或临时工作目录。"
        switch self {
        case .sorting:
            return "仅限「下载」顶层至少 128 MiB 的安装包或压缩包。打开、访问、改动记录都满 90 天，隔天复核后才移入胃里。每轮最多 3 项，仍占空间，可恢复原位。\n\n暂存满 30 天，原位置又出现内容完全相同、未被占用的独立副本，才会永久删除暂存件。无法确认就保留。不会自动移动渲染帧或成片。\n\n压缩包内可能有个人资料。需要离线留存的文件请先保护。到期删除前不再询问，无法撤销。"
        case .profiles:
            return "只处理应用缓存目录里能核实来源和格式的小型 JavaScript 编译缓存。保留网页内容、离线数据、账号和项目。再次使用时可能需要重新编译。\n\n闲置满 30 天后，再观察至少 7 天。至少 3 次核对通过、未发现占用，才会自动永久删除，每轮最多 128 MiB，不再另行询问。无法撤回。\n\n关闭即可停用，重新开启从头计时。"
        case .web:
            return "只检查本机应用数据目录内通过索引、文件格式和内容标识验证的网页与脚本缓存。保留登录数据、数据库、离线存储、下载和项目，跳过正在使用或受保护的应用。\n\n最近使用和改动都已满 30 天后，从本次授权起再观察至少 7 天，核实至少 3 次，每次相隔满 24 小时。通过复核后自动永久删除，不另行询问，无法恢复。下次使用可能需要联网重新加载或编译。\n\n运行期间约每 12 小时复查，可在空间管家保护单个应用。关闭后停止，重新开启会重新计时。"
        case .archives:
            return "打开这个开关不会处理任何一组。还需到「胃里」逐组同意。只处理通过验证的缓存部分，其他内容留在胃里。每组从同意当天重新计时，至少 3 次核验，每次相隔满 24 小时。浏览器缓存和有相同副本的 Gradle 缓存至少观察 7 天，Blender Metal 和 Go 编译缓存至少 14 天。\n\n到期仍符合条件的缓存文件会自动永久删除，不逐项询问，无法恢复。以后打开应用或编译可能变慢。仅观察时积累的记录不能抵扣等待期。\n\n跳过你曾略过、保护或恢复的项目。占用不明、内容改变或超过 4 天没复核会重新观察。可以随时关闭，已删除的文件无法撤回。"
        case .renewable:
            return "开启后，至少 7 天未发现改动或使用、间隔至少 24 小时两次核对一致的缓存，将自动永久删除，不再逐项询问，无法撤回。\n\n只检查指定的 Go、Python、Cycles 缓存和临时工作区里的 Swift、Clang、Go 编译缓存。不会删除整个工作目录、作品、安装包或原有暂存。缓存可能需要重新生成。\n\n运行期间每隔约 6 小时检查。占用不明、已保护或内容变化时跳过。可随时关闭，已执行的删除无法撤回。重新开启会重新计时，其他清理策略独立生效。"
        case .daily:
            return "只把通过内容核验的 Go 编译缓存自动放进胃里，\(hours) 小时内可以撤回。到期复核通过后会永久删除，不再询问。\n\n\(scope)\n\n同时开启其他策略时，主目录的 Go 缓存也会先暂存。关闭后新缓存按其他已开启的设置处理，旧批次不会自动恢复清理。"
        case .pressure:
            return "可用空间低于全盘的 5% 或 10 GiB 时，直接删除本轮核对的缓存，不再询问，无法撤回。如果现在空间不足，下次检查就可能触发。\n\n范围包含 Go、Python 和 Cycles 的指定缓存。若开启了 Go 缓存先暂存，本项跳过 Go。\(scope)\n\n可随时关闭。已经开始的单次删除无法中断。"
        }
    }
}

extension PetConfig {
    @discardableResult
    static func configure(_ policy:CleanupPolicy,enabled:Bool,at file:URL=PetConfig.url,
                          owner:AppModel?=nil,confirm:(Int)->Bool)throws->Bool{
        try changeSettings(file,grant:enabled ? policy.rawValue:nil,owner:owner,
                           valid:{owner==nil || owner?.status?.mayEnable(policy)==true},confirm:confirm){config in
            update(&config,policy:policy,enabled:enabled)
            return true
        }
    }

    // JSONSerialization silently collapses duplicate names, potentially
    // making a configuration the engine refused look valid after an edit.
    // Check key tokens in each object before any consent or settings write.
    static func unambiguous(_ data:Data)->Bool{
        guard data.count<=4*1024*1024,String(data:data,encoding:.utf8) != nil else{return false}
        let protectedNames=Set(["protect","project_roots","keep_entries","archive_approvals",
                                "snack_digest_hours","meal_digest_days","web_observation_epoch"] +
                               CleanupPolicy.allCases.flatMap{[$0.rawValue,$0.consentKey]})
        let bytes=Array(data)
        var stack=[Set<String>](),i=0
        while i<bytes.count{
            let start=i,c=bytes[i]
            i+=1
            switch c{
            case 123:
                guard stack.count<64 else{return false}
                stack.append([])
            case 125:
                guard stack.popLast() != nil else{return false}
            case 34:
                while i<bytes.count && bytes[i] != 34 {i += bytes[i]==92 ? 2:1}
                guard i<bytes.count else{return false}
                i+=1
                let end=i
                while i<bytes.count && [9,10,13,32].contains(bytes[i]){i+=1}
                guard i<bytes.count,bytes[i]==58 else{continue}
                guard !stack.isEmpty,let name=try? JSONDecoder().decode(String.self,from:Data(bytes[start..<end])),
                      stack[stack.count-1].insert(name).inserted else{return false}
                if stack.count==1,!protectedNames.contains(name),
                   protectedNames.contains(name.folding(options:.caseInsensitive,locale:Locale(identifier:"en_US_POSIX"))){return false}
            default: continue
            }
        }
        return stack.isEmpty
    }
    private static func changeSettings(_ file:URL,grant:String?=nil,owner:AppModel?=nil,
                                       valid:()->Bool={true},confirm:(Int)->Bool={_ in false},
                                       _ edit:(inout [String:Any])throws->Bool)throws->Bool{
        let document=try AgentDocumentStore(file,limit:4<<20)
        let original=document.bytes
        if let original,!unambiguous(original){
            throw CLIError(error:"清理设置有重复或无法核实的内容，未更改任何开关。请检查 config.json。")
        }
        guard var config = try JSONSerialization.jsonObject(with: original ?? Data("{}".utf8)) as? [String: Any] else {
            throw CLIError(error: "请检查 config.json 的内容。")
        }
        guard try edit(&config) else { return false }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        // A veto remains available even in a nested modal event loop.
        guard let grant else{try document.save(data,to:file);return true}
        let agent=owner?.agent ?? ResourceAgent()
        var applied:Result<Bool,Error> = .success(false)
        let hours=max(1,(config["snack_digest_hours"] as? Int) ?? 24)
        agent.execute(AgentSubject(.policies,.arm,grant),valid:{
            (owner?.canAct ?? true) && valid()
        },confirm:{confirm(hours)}){work in
            applied=Result{try document.save(data,to:file);return true}
            agent.record(work,(try? applied.get())==true ? .verified:.unknown)
        }
        return try applied.get()
    }
    private static func update(_ config:inout [String:Any],policy:CleanupPolicy,enabled:Bool){
        // No other switch can inherit a previously colliding token.
        for other in CleanupPolicy.allCases where other != policy {
            if let a = config[other.consentKey] as? String, let b = config[policy.consentKey] as? String,
               a.caseInsensitiveCompare(b) == .orderedSame {
                config[other.rawValue] = false
                config.removeValue(forKey: other.consentKey)
            }
        }
        // Break an observe-only web streak across opt-in/out, even between visits.
        if policy == .web || policy == .profiles { config["web_observation_epoch"] = UUID().uuidString }
        config[policy.rawValue] = enabled
        config[policy.consentKey] = enabled ? UUID().uuidString : nil
        if policy == .archives { config.removeValue(forKey: "archive_approvals") }
    }

    static func pauseAll(at file: URL = PetConfig.url) throws {
        _ = try changeSettings(file) { config in
            guard CleanupPolicy.allCases.contains(where: { config[$0.rawValue] as? Bool == true || config[$0.consentKey] != nil }) || config["archive_approvals"] != nil else { return false }
            for policy in CleanupPolicy.allCases {
                config[policy.rawValue] = false
                config.removeValue(forKey: policy.consentKey)
            }
            config.removeValue(forKey: "archive_approvals")
            return true
        }
    }

    @discardableResult
    static func archiveChoice(_ id:String,retain:Bool,at file:URL=PetConfig.url,
                              owner:AppModel?=nil,valid:()->Bool={true},confirm:()->Bool)throws->Bool {
        try changeSettings(file,grant:retain ? nil:"archive-"+id,owner:owner,valid:valid,confirm:{_ in confirm()}){config in
            let invalid = CLIError(error:"请重新核对自动清理设置，原有保护未更改。")
            guard !id.isEmpty, !id.contains("/"),
                  var kept = (config["keep_entries"] ?? [String]()) as? [String],
                  var groups = (config["archive_approvals"] ?? [String:String]()) as? [String:String] else { throw invalid }
            if retain {
                if !kept.contains(id) { kept.append(id) }
                config["keep_entries"] = kept
                groups.removeValue(forKey:id)
            } else {
                guard !kept.contains(id), config["auto_archives"] as? Bool == true,
                      let grant = config["auto_archives_consent"] as? String,
                      UUID(uuidString:grant) != nil else { throw invalid }
                groups[id] = grant.lowercased() + "/" + UUID().uuidString
            }
            config["archive_approvals"] = groups
            return true
        }
    }

}

protocol ObservationReport:Decodable {var line:String{get}}

extension AppModel {
    /// Observation starts and stops are reversible. They never set a
    /// deletion flag or mint a consent for the observed files.
    func observe<T:ObservationReport>(_ kind:String,_ path:WritableKeyPath<PetStatus,T?>,stop:Bool,stopped:String) {
        let command=kind+(stop ? "-stop":"-observe")
        agent.execute(AgentSubject(.policies,.observe,command),valid:{canAct},confirm:{true}){work in
            working=true
            ForageCLI.shared.run([command,"--budget","65s"],as:T.self){[self] result in
                working=false
                let refresh=care.plan != nil && kind != "update"
                if kind=="web" {care.previewOnly();care.plan=nil}
                switch result{
                case .success(let value):
                    agent.record(work,.reported)
                    status?[keyPath:path]=stop ? nil:value
                    if kind=="archive" {clearArchiveForecasts()}
                    if kind=="update" {status?.update_observation_blocked=false}
                    pet?.mention(stop ? stopped:value.line+(kind=="archive" ? "。只观察，不删除。":""))
                case .failure(let error):
                    agent.record(work,.unknown)
                    alert("未能更改观察设置",error.localizedDescription)
                }
                refreshStatus()
                if refresh && canAct {startCare(care.request,refresh:true)}
            }
        }
    }
}

extension AppModel {
    func clearCleanupSelections() {
        cancelReview()
        cleanupInquiry?.interrupt()
        workJudgment?.reset()
        batchJudgment?.invalidate()
        stopKeeper()
        objectives.stop()
        goalMode.selection=[]
        goalMode.selectionNote=nil
        if goalMode.applying {stopGoalWork()}
        stopCaches()
        resources.cancel()
        care.previewOnly()
        selected = []
        disk.picks = []
        reviewPicks = []
    }

    @discardableResult
    func pauseAllCleanup() -> String {
        clearCleanupSelections()
        safetyGeneration += 1
        do {
            try PetConfig.pauseAll()
            for policy in CleanupPolicy.allCases {status?.update(policy,false)}
            clearArchiveForecasts()
            for i in stomach.indices {
                stomach[i].archive_active = false
                stomach[i].sort_active = false
                stomach[i].digest_paused = true
            }
            let line = "已关闭自动清理并撤销逐组授权，清空了勾选。只读提醒和观察可继续。"
                + (canAct ? "" : "已经开始的单次操作可能完成。")
            safetyNotice = line
            refreshAll()
            return line
        } catch {
            safetyNotice = "暂停失败，请检查设置。已有授权可能仍然生效。"
            refreshStatus()
            alert("未能暂停自动清理", error.localizedDescription)
            return safetyNotice ?? "暂停失败，请检查设置。"
        }
    }

    func changeRetention(_ item: StomachEntry, keep: Bool) {
        guard stomachReady, stomach.contains(item), keep || (canAct && item.archive_kind != nil && status?.auto_archives == true) else { return }
        do {
            let saved=try PetConfig.archiveChoice(item.id,retain:keep,owner:self,valid:{
                self.stomachReady && self.stomach.contains(item) && self.status?.auto_archives==true &&
                    !self.objectives.denyFiles(item.pendingBites.map(\.orig))
            }){
                let box = NSAlert(review: "允许永久删除这组里核实过的旧缓存？",
                    action: "同意观察后永久删除", risk: .destructive)
                let days = ["metal","go"].contains(item.archive_kind ?? "") ? 14 : 7
                let path = item.pendingBites.first?.orig.compactPath ?? item.title
                box.informativeText = "\(path)\n\n从现在起至少观察 \(days) 天，分 3 次以上复核。到期只永久删除通过核验的缓存部分，不再询问，无法撤回。其余文件继续保留。可随时点「一直保留」停止。"
                return box.confirmed()
            }
            guard saved else { return }
            safetyGeneration += 1
            status?.stomach.archive_approved = nil // Recount grants from the refreshed ledger.
            cleanupNotice = keep ? "已设为一直保留。文件仍占空间，可随时恢复原位。" : "已允许这组旧缓存单独观察。复核通过后才会永久删除。"
            spaceReview = nil
            care.plan = nil
            status?.archives = nil
            refreshAll()
        } catch { alert("未能更改暂存设置", error.localizedDescription) }
    }

    func toggleCleanup(_ policy: CleanupPolicy) {
        guard let current = status else { return }
        let enabled = !current.isEnabled(policy)
        guard !enabled || canAct else{return}
        guard !enabled || current.mayEnable(policy) else{
            alert("当前仅观察","请先停止仅观察。之后开启自动清理会从头计时。")
            return
        }
        do {
            let saved=try PetConfig.configure(policy,enabled:enabled,owner:self){hours in
                let dialog = NSAlert(review: policy.title,
                    action: policy == .archives ? "开启逐组确认" : (policy == .pressure ? "同意直接永久删除" : "同意复核后永久删除"), risk: .destructive)
                dialog.informativeText = policy.details(hours: hours)
                return dialog.confirmed(activate:true)
            }
            guard saved else { return }
            safetyGeneration += 1
            safetyNotice = nil
            status?.update(policy,enabled)
            switch policy{
            case .sorting:
                for i in stomach.indices where stomach[i].sort_active==true {stomach[i].sort_active=false}
            case .archives:clearArchiveForecasts()
            case .renewable where enabled:care.plan=care.plan?.resetObservations()
            default:break
            }
            if !enabled {pet?.mention("已停用"+policy.shortTitle+"，其他策略保持原设置。")}
            refreshAll()
        } catch {
            refreshStatus()
            alert("没能更改自动清理", error.localizedDescription)
        }
    }
}

extension PetStatus{
    func mayEnable(_ policy:CleanupPolicy)->Bool{
        guard !isEnabled(policy) else{return false}
        switch policy{
        case .profiles,.web:return web_observation==nil && web_observation_blocked != true
        case .archives:return archives?.until==nil
        default:return true
        }
    }
    mutating func update(_ policy:CleanupPolicy,_ enabled:Bool){
        switch policy{
        case .daily:auto_snacks=enabled
        case .pressure:auto_relief=enabled
        case .sorting:auto_sort=enabled;sorting=nil
        case .web:auto_web=enabled;web_watch=nil
        case .profiles:auto_profile_scripts=enabled;profile_scripts_watch=nil
        case .archives:
            auto_archives=enabled;stomach.archive_approved=0
            if enabled || archives?.until==nil {archives=nil}
        case .renewable:auto_renewable=enabled;renewal=nil
        }
    }
}
