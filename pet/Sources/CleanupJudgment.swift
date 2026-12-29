import Foundation

/// A stateless, advisory pass. Only the values expressible in this type can
/// enter the request. In particular, neither a path nor a cleanup capability
/// can be carried in a question, reply or follow-up.
struct CleanupQuestion: Equatable {
    // An answer belongs to this one scan and connection only. Navigating
    // inside an unchanged report may reuse it without another network call.
    // The report owner separately enforces its expiry and volume identity.
    struct Context: Equatable {
        let ticket: UUID?
        let safety, protection: Int
        let gap: Bool
        static func current(_ model: AppModel) -> Self {
            Self(ticket: BrainConfig.enabled ? BrainSession.live.ticket : nil,
                 safety: model.safetyGeneration, protection: model.objectives.revision,
                 gap: CleanupInquiry.goalGap(model))
        }
    }

    enum Preference: String, CaseIterable {
        case space, effort, projects
        var title: String {
            switch self {
            case .space: return "多腾空间"
            case .effort: return "少操心"
            case .projects: return "留好工程"
            }
        }
    }
    enum Kind: String { case cache, network, compile, renewable, deferred, staged, copies, series, package, workspace, build, dependencies, workMatch, workTrack, workTrial, workDraft, workExperiment, workHint, workLinked, workArchive, workUnknown }
    enum Size: String {
        case small, medium, large, huge
        init(_ n: Int64) {
            self = n < 64<<20 ? .small : n < 1024<<20 ? .medium : n < 10<<30 ? .large : .huge
        }
    }
    enum Age: String {
        case unknown, day, week, month, older
        init(_ days: Int?) {
            guard let days, days >= 0 else { self = .unknown; return }
            self = days < 1 ? .day : days < 7 ? .week : days < 30 ? .month : .older
        }
    }
    enum Amount: String { case one, few, many }
    // Finite vocabulary. No inventory text, hashes, byte counts or identities.
    enum Signal:String,CaseIterable {
        case delivery, linked, web, source, master, trial, build, packagePart, track, recovery, resumed, incomplete, uncertain, interrupted, sequence, output
    }
    struct Fact: Hashable {
        let kind: Kind
        let size: Size
        let count: Amount
        let stable, quiet: Age
        let numbered, recent: Bool
        let signals:[Signal]
        let proof:DeepProof?
        // A local ordinal, never an inode or a path. Re-number within each page.
        var related:Int?
        var totalClass:Size?
        init(_ kind: Kind, bytes: Int64, files: Int, unchanged: Int? = nil, quiet: Int? = nil,
             numbered: Bool = false, recent: Bool = false, signals:[Signal] = [],proof:DeepProof?=nil) {
            self.proof=proof
            self.signals=Signal.allCases.filter{signals.contains($0)}
            self.kind = kind
            self.size = Size(bytes)
            self.count = files <= 1 ? .one : files < 16 ? .few : .many
            self.stable = Age(unchanged)
            self.quiet = Age(quiet)
            self.numbered = numbered
            self.recent = recent
        }
        // These are the admissible checks, not priorities. DeepSeek ranks
        // them. Recent activity or missing proof can only narrow the set.
        var options: [Call] {
            if let proof { return proof.choices }
            let active = recent || stable == .day || quiet == .day
            var keep: [Call] = numbered ? [.keepProject,.keepFrames] : [.keepProject]
            let check: Call
            switch kind {
            case .cache, .compile: return [.checkCache,.waitCost]
            case .network: return [.checkLoad,.keepOffline]
            case .renewable: return [.checkRules,.waitEvidence]
            case .deferred: return [.waitEvidence,.keepOffline]
            case .staged: return [.checkOriginal,.keepRestore]
            case .workLinked, .workArchive, .workUnknown:
                if active { keep.append(.waitActivity) }
                else if kind != .workLinked && !signals.contains(.resumed) && !signals.contains(.interrupted) {
                    if signals.contains(.trial) { keep.append(.checkTrial) }
                    if signals.contains(.build) { keep.append(.checkRebuild) }
                    if signals.contains(.packagePart) { keep.append(.checkHandoff) }
                    if signals.contains(.track) { keep.append(.checkTrack) }
                }
                keep.append(kind == .workLinked ? .checkLinks : kind == .workArchive ? .checkSource : .checkPurpose)
                return keep
            case .workMatch: check = .checkHandoff
            case .workTrack: check = .checkTrack
            case .workTrial: check = .checkTrial
            case .workDraft: check = .checkOutput
            case .workExperiment: check = .checkReuse
            case .workHint: check = .waitEvidence
            case .series, .copies, .package, .workspace, .build, .dependencies:
                var choices: [Call] = active ? [.waitActivity] : []
                if numbered || kind == .series { choices.append(.keepFrames) }
                if kind == .package { choices.append(.keepRelease) }
                choices.append(.keepProject)
                guard !active else { return choices }
                switch kind {
                case .copies: if !numbered { choices.append(.checkPaths) }
                case .series: choices.append(.checkEdit)
                case .package: choices.append(.checkVersion)
                case .workspace: choices.append(.checkOutput)
                case .build, .dependencies: choices.append(.checkRebuild)
                default: break
                }
                return choices
            }
            return active ? [.waitActivity,.keepProject] : keep + [check]
        }
        var anonymous: [String: Any] {
            var data:[String:Any]=["class": kind.rawValue, "size": size.rawValue, "count": count.rawValue,
             "unchanged": stable.rawValue, "quiet": quiet.rawValue, "numbered": numbered, "recent": recent,
             "allowed": options.map(\.rawValue)]
            if let proof {data["localProof"]=proof.rawValue}
            if !signals.isEmpty {data["evidence"]=signals.map(\.rawValue)}
            return data
        }
    }
    // The model prioritizes all supplied groups and chooses the most useful
    // disposition and reason for each. Consequences and actions remain local.
    enum Call: String, CaseIterable {
        case checkCache, checkLoad, checkRules, checkOriginal, checkPaths, checkEdit, checkVersion, checkOutput, checkRebuild, checkHandoff, checkTrack, checkTrial, checkReuse, checkLinks, checkSource, checkPurpose
        case waitCost, waitEvidence, waitActivity
        case keepOffline, keepRestore, keepFrames, keepRelease, keepProject
        var title:String { wording.title }
        var detail:String { wording.detail }
        private var wording:(title:String, detail:String){
            switch self {
            case .waitCost: return ("等工作做完", "马上要继续工作时，重建缓存会花时间。等这轮工作做完再看。")
            case .waitEvidence: return ("先观察", "本机仍缺少可以动手的证据。保留到下一轮核查。")
            case .waitActivity: return ("近期有活动", "近期有变动或读取迹象，先留到工作停下来。读取也可能来自检查本身。")
            case .keepOffline: return ("留作离线使用", "还不能确定能否重新获取。需要离线使用时建议保留。")
            case .keepRestore: return ("保留恢复机会", "暂存件仍可用于恢复。需要旧路径或多一份保障时，先留着。")
            case .keepFrames: return ("留好原帧", "编号画面可能组成完整序列。即便某几帧相同，少一帧也可能影响播放。")
            case .keepRelease: return ("保留旧版本", "安装包可能是唯一能装回旧版本的文件，先保留。")
            case .keepProject: return ("保留工程", "还不能排除工程引用。先保留，以免重新打开时丢失素材或依赖。")
            case .checkHandoff: return ("核对交付包", "先确认交付物可以独立使用，再看哪些工作副本确实包含在里面。")
            case .checkTrack: return ("核对还原条件", "视频整轨相同，仍可能无法还原中间文件。先确认是否能逐字节还原。")
            case .checkLinks: return ("先查引用", "网页或交付链接可能还在读取这里。先保留路径，只对照里面的副本。")
            case .checkSource: return ("留好源文件", "先留好母版、素材和可编辑工程。可以单独看试片、重复附件和编号画面。")
            case .checkPurpose: return ("先确认用途", "工作记录不足以判断是否完成。先看里面的文件，确认以后是否还要改。")
            case .checkTrial: return ("只看试稿", "保留工程和最后一版，先看旧试稿或中间文件是否还有对照用途。")
            case .checkReuse: return ("确认还会不会复用", "像一次性试验。先确认工作目录和成果都不再需要，今后还要复用就整组保留。")
            case .checkRules: return ("看自动规则", "这类缓存有闲置复核规则。先看适用范围和等待时间，是否开启由你决定。")
            case .checkCache: return ("复核缓存", "从可重建的缓存开始。复核清单后再决定，下次使用可能要重新加载。")
            case .checkLoad: return ("确认可重新下载", "能再次联网时再核对这批缓存。清理后可能需要重新加载数据。")
            case .checkOriginal: return ("核对原件", "先试着打开保留的那份。暂存副本一旦永久删除，就不能从胃里恢复了。")
            case .checkPaths: return ("对照两处路径", "内容相同，可能仍有程序分别使用两条路径。请先对照文件和所在目录，无法确认用途就一起保留。")
            case .checkEdit: return ("对照剪辑", "先查剪辑表和交付记录，找出仍在使用的画面。")
            case .checkVersion: return ("核对版本", "先对照设备上的版本，确认旧版还有没有其他获取途径。")
            case .checkOutput: return ("对照交付物", "先比对交付物。即使已经交付，源文件和可编辑工程仍有价值。")
            case .checkRebuild: return ("确认能否重建", "先确认有源码、依赖清单和可用的重建环境，再考虑整理。")
            }
        }
    }
    struct Finding: Equatable { let index: Int; let call: Call }
    let facts: [Fact]
    let preference: Preference
    let limited: Bool
    let gap: Bool
    static let countLimit = 8
    static let maxInput = 4096
    // Includes reasoning. The validated answer itself is still at most 1 KiB.
    static let maxOutput = 8192
    var valid: Bool { (1...Self.countLimit).contains(facts.count) }
    func message() -> [[String:String]]? {
        guard valid else {return nil}
        let batch = facts.contains{!$0.signals.isEmpty}
        let prompt = facts.contains(where:{$0.proof != nil}) ? """
        你是只读空间顾问。项目按独占空间总量从大到小排列，项目内大组优先。project 是本批内的临时编号，total 是该项目的量级。各批独立。按真实可恢复性、回退需要、近期写入和重建成本选择每组最有用的下一步。优先指出有充分证据的节省机会，也允许全部保留。仅按这一组的 allowed 选一词，不要建议删除或执行。
        localProof 是本机证据。sameAPK 或 same 已核实内容相同，仍须 checkPaths 核对路径。volatileCopy 的同内容参照可能被覆盖，先保留版本。priorAPK 是同包较早版本，checkVersion 核对是否需要回退，同版本不保证相同。restorable 已从视频逐字节还原，checkTrack 确认保留视频和依赖。rust 有构建清单和锁文件，checkRebuild 复核重建成本。buildExtra 是构建目录内可能独有的文件，优先保留。test 或 preview 是试作线索，checkTrial 需确认定稿。master、sequence、anchor、资产及未核实项优先保留。近期变动先观察。quiet 含读取，可能是扫描。unchanged 只看修改与创建，day 不足一天，week 不足一周，month 不足一个月，older 更久。大不等于无用。
        只返回 JSON 对象，例如 {"plan":[[0,"keepProject"]]}。只能用各自 allowed 中的词，下标从0开始，每项恰好一次，按核对优先级排序，不加其他字段。
        """ : batch ? """
        你是只读作品整理顾问。逐组综合证据，给每组选择风险最低且最有帮助的下一步，再按价值排序。space重收益，effort重省心，projects重工程。gap表示空间不足，partial表示清单有局限。组间独立。
        evidence里的delivery为同轮交付，output仅发现成果，linked有直接引用，web可能依赖，source有可编辑文件，master疑似母版，trial是试稿线索，build含构建产物，packagePart部分与包一致，track视频轨匹配不保证还原，recovery为恢复依赖，resumed后续活动，interrupted中断，incomplete覆盖不全，uncertain关联存疑，sequence是编号帧。缺少标记不等于不存在。交付过不代表可以清。
        quiet含读取，unchanged只看变动。day不足一天，week不足七天，month不足三十天，older更久。size仅占用。优先保护依赖、源文件、原帧和未完工作。check只建议复核，wait先等，keep保留。不得建议删除或执行。
        仅返回JSON对象 {"plan":[[0,"本组allowed中的词"]]}，下标从0开始，每组恰好一次，按优先级排序，无额外字段。
        """ : """
        你是只读磁盘整理顾问。按用户偏好权衡收益、重建代价、近期活动、回退与丢失风险，独立排列每组优先级并各选一个有证据的判断。
        space重收益，effort重省心和可自动维护，projects重工程与回滚。gap表示未达目标；partial表示仅看到部分，禁止假设其余内容。
        cache可本地重建，network需重新下载，compile重编成本高，renewable可看闲置规则但现在不处理，deferred证据不足，staged为保留原件的已暂存副本。其余仅占用线索。size从small到huge是量级，quiet含访问，unchanged仅写入和创建。day不足一天，week不足一周，month不足一月，older更久。unknown未知。numbered有编号，可能是必需帧。
        workTrack视频整轨匹配但未证实可还原，workMatch有副本已逐字节对上交付物，workTrial只核对试稿或中间件，workDraft有独立成果线索，workExperiment是独立试验但用途未知，workHint只有部分线索。大作品只找核对方向，workLinked有链接或网页依赖，workArchive有源文件或母版，workUnknown用途未明。作品大小仅代表占用，交付不代表停用。
        选项含义按英文词义。check仅建议核查对应条件，checkRules看规则；wait先观察，keep建议保留。优先给出最值得做的一步，允许全部保留。任何时候都不能建议删除、执行或编造证据。
        只返回JSON对象 {"plan":[[下标,"选项"]]}。从0开始，每个下标恰好一次，只能用该组allowed中原样的词，按优先级排序，禁止其他字段。
        """
        var aliases=[Int:Int]()
        let groups=facts.map{f -> [String:Any] in
            var value=f.anonymous
            if let project=f.related,let total=f.totalClass {
                if aliases[project]==nil{aliases[project]=aliases.count}
                value["project"]=aliases[project]
                value["total"]=total.rawValue
            }
            return value
        }
        let input: [String:Any] = ["preference":preference.rawValue, "partial":limited,"gap":gap,"groups":groups]
        return GoalAdvisor.messages(prompt,input)
    }
    func parse(_ answer:String)->[Finding]? {
        guard valid else{return nil}
        return GoalAdvisor.rows(answer,key:"plan",count:facts.count){i,tokens in
            guard tokens.count==1,let call=Call(rawValue:tokens[0]),facts[i].options.contains(call) else{return nil}
            return Finding(index:i,call:call)
        }
    }
}
