import Foundation

enum FoodFilter: String, CaseIterable {
    case all = "全部", recommended = "优先看", duplicates = "重复文件", downloads = "下载残留"
    case installers = "安装包", development = "开发产物", cache = "缓存"

    func relevantNote(_ notes: [String]?) -> String? {
        notes?.first { note in
            switch self {
            case .all, .recommended: return true
            case .downloads: return note.hasPrefix("下载残留")
            case .duplicates: return note.contains("查重") || note.contains("重复文件")
            case .installers: return note.contains("安装包")
            case .development: return note.contains("编译") || note.contains("构建") || note.contains("项目依赖")
            case .cache: return note.contains("缓存")
            }
        }
    }

    func includes(_ item: Candidate) -> Bool {
        switch self {
        case .all: return true
        case .recommended:
            guard item.size_exact, item.bytes > 0 else { return false }
            switch item.kind {
            case "cache": return item.tier == "snack"
            case "installer": return item.tier == "meal"
            case "duplicate": return item.keep_path != nil
            case "partial_download", "build_cache", "tool_cache": return true
            default: return false
            }
        case .duplicates: return item.kind == "duplicate"
        case .downloads: return item.kind == "partial_download"
        case .installers: return item.kind == "installer"
        case .development: return item.kind == "deps" || item.kind == "build_cache" || item.kind == "tool_cache"
        case .cache: return item.kind == "cache" || item.kind == "build_cache" || item.kind == "tool_cache"
        }
    }
}

/// A turn has one local interpretation. Keep the literal utterance for
/// references and punctuation, and the compact forms for matching only.
struct PetIntent {
    let text,command,s:String
    enum Origin { case direct,reported,external }
    static let reported = CompanionRequest.localInfo("这是转述，我没有启动任务或改动设置。")
    let origin:Origin
    let declined:Bool
    var local:Bool{origin == .direct}
    let phrase:String
    var keepsRunning:Bool{has("别停止","不要停止","不要暂停","不要取消","别取消","不用停止","先不要停","不要停下","不能停止")}
    var question:Bool{text.contains(where:{"?？﹖⁇⁈⁉".contains($0)})}
    init(_ text:String){
        self.text=text
        origin=Self.origin(text)
        command=Self.shortCommand(text)
        declined=Self.declinesInspection(command)
        var name=text.count<=40 ? command:""
        while let c=name.last,"吧呀啦啊哦～".contains(c){name.removeLast()}
        phrase=name.filter{!"，,".contains($0)}
        s=command.lowercased().filter{!"，,。？?！!、；;".contains($0)}
            .trimmingCharacters(in:CharacterSet(charactersIn:"啊呀吧哦啦嘛呢～"))
    }

    func matches(_ pattern:String)->Bool{s.range(of:pattern,options:.regularExpression) != nil}
    func has(_ words:String...)->Bool{words.contains(where:s.contains)}

    // Shared by chat and the inventory fallbacks. A quoted command, URL, path or
    // request about the clipboard must not be treated as a local disk request.
    static func isLocalCommand(_ text:String)->Bool{origin(text) == .direct}
    private static func origin(_ text:String)->Origin {
        guard (1...180).contains(text.count) else { return .external }
        let s = text.lowercased()
        guard s.rangeOfCharacter(from:quotes)==nil else { return .external }
        guard !["http", "www.", "/", "\\", "@", "剪贴板", "剪切板",
                 "刚复制", "复制的", "刚拷贝", "写一篇", "写一个", "写个脚本", "翻译", "教程"].contains(where:s.contains) else{return .external}
        return isReported(text) ? .reported:.direct
    }
    private static let quotes=CharacterSet(charactersIn:"‘’'『』《》〈〉＂＇\u{60}“”\"「」")
    static func isReported(_ text:String)->Bool{
        let compact=text.filter{!$0.isWhitespace}
        return compact.rangeOfCharacter(from:quotes) != nil ||
            ["朋友说","他说","她说","同事说","有人说","别人说","老师说","对方说","转述"].contains(where:compact.contains)
    }

    // A veto belongs to this message. Never relay it to the chat model
    // when another resource intent cannot be parsed.
    static func localOnly(_ text:String)->Bool{
        let s=text.lowercased().filter{!$0.isWhitespace}
        let veto=#"(?:别|不准|禁止|无需|勿|不用|不想|不希望|不要|不许|不允许|不再|拒绝|不能|不必|不)(?:你|再|给我|帮我|去|擅自|自动|向|给|通过){0,3}(?:[把将][^，。！？，,]{0,28})?(?:联网|连网|上网|上云|外传|外发|上传|发送|发给|传给|发到|传到|交给|转给|用(?:大脑|模型|deepseek|ai|云端)|使用(?:大脑|模型|deepseek|ai|云端)|调用(?:大脑|模型|deepseek|ai|云端)|让deepseek)"#
        if s.range(of:veto,options:.regularExpression) != nil {return true}
        if s.range(of:#"(?:不要|别|禁止|拒绝|不准|不允许|不许)[^，。！？,]{0,18}(?:deepseek|联网|连网|外传|云端|发送|上传)"#,options:.regularExpression) != nil {return true}
        if s.range(of:#"(?:don['’]?t|donot|never|no)(?:use|send|upload|share|call|access|goonline|network|cloud|deepseek)|offlineonly|localonly"#,options:.regularExpression) != nil {return true}
        return s.range(of:#"(?:(?:只|仅|限)(?:在|用|限|使用)?(?:本地|本机|离线)|(?:离线|本地|本机)(?:模式|分析|判断|处理|回答|运行|检查|核对)|^离线[，,。！!？?])"#,options:.regularExpression) != nil
    }
    static func declinesInspection(_ text: String) -> Bool {
        let veto = #"(?:取消|停止|暂停|拒绝|禁止|勿|别|无需|不(?:要|许|用|想|希望|愿意|允许|同意|打算|必|需要)?)"#
        let modifiers = #"(?:让你|叫你|你|再|先|去|帮我|给我|替我|继续|自动|重新|打开|智能|深入|仔细|自己|偷偷|擅自|私自|后台|在后台)*"#
        let inspection = #"(?:扫|查|看|读|检查|复核|核实|核对|检测|判断|观察|分析|打开|访问|找|盘点|处理|腾|清理磁盘)"#
        return text.range(of: veto + modifiers + inspection, options: .regularExpression) != nil
    }

    private var permitsLookup:Bool{
        !declined && !Self.isReported(text) && !["别","不要","不用","不许","禁止","如何","怎么设置","快捷键"].contains(where:text.contains)
    }

    static func shortCommand(_ text: String) -> String {
        var s = text.filter { !$0.isWhitespace }.trimmingCharacters(in: .punctuationCharacters)
        for prefix in ["鲸鱼娘", "小鲸鱼", "请你", "请", "帮我", "给我"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .punctuationCharacters)
        }
        return s
    }

    // Expose the same navigation choices to chat, dictation and local controls.
    static func foodReview(_ text:String)->FoodFilter?{PetIntent(text).menu}
    static func diskShortcut(_ text:String)->DiskFilter?{PetIntent(text).shortcut}
    static func diskReview(_ text:String)->Bool{PetIntent(text).disk != nil}
    static func moreSpace(_ text:String)->Bool{PetIntent(text).coach}

    var menu:FoodFilter?{
        guard local,!declined,text.count<=40,Self.cleanupQuestion(text)==nil else{return nil}
        var s=command
        if let last = s.last, "吧呀啦啊哦吗".contains(last) { s.removeLast() }
        switch s {
        case "清一下垃圾", "清下垃圾", "清垃圾", "清理垃圾", "清理一下垃圾", "清理下垃圾", "清理电脑垃圾", "打扫一下电脑", "智能清理", "智能扫描",
             "看看哪些文件可以删", "哪些文件可以删", "哪些文件可以删除", "看看哪些文件可以删除", "看看哪些文件可以清理", "哪些文件可以清理",
             "垃圾清理", "扫描垃圾", "找垃圾", "看看有什么可以清理", "有什么可以清理", "有哪些可以清理的",
             "清理建议", "哪些能删", "优先清理什么", "有什么垃圾", "电脑里有什么垃圾": return .recommended
        case "文件查重", "查重", "重复文件有多少", "找出重复的文件", "有重复文件", "有重复的文件", "查一下重", "重复文件": return .duplicates
        case "清理缓存", "清理一下缓存": return nil  // Disk review can also check immediate release.
        default: break
        }
        guard let verb = ["只看看", "只看", "看看有没有", "看看", "查看", "看一下", "查找", "查一下", "查查", "找出", "找找", "找一下", "找",
                          "打开", "检查", "扫描", "清理一下", "清理", "有没有", "有哪些", "看", "查"].first(where: s.hasPrefix)
        else { return nil }
        switch String(s.dropFirst(verb.count)) {
        case "重复文件", "重复的文件", "重复副本", "重复的大文件", "重复大文件": return .duplicates
        case "下载残留", "未完成的下载", "下载碎片", "中断的下载": return .downloads
        case "安装包", "旧安装包", "过期安装包": return .installers
        case "开发缓存", "编译缓存", "构建缓存", "开发产物", "项目依赖": return .development
        case "缓存", "可清理的缓存": return .cache
        case "垃圾", "电脑垃圾", "能清理的垃圾": return .recommended
        case "候选文件", "全部候选", "清理菜单": return .all
        default: return nil
        }
    }

    static func cleanupQuestion(_ text: String) -> CompanionRequest? {
        guard text.count <= 60, !text.lowercased().contains("http"),
              ["清理", "扫描", "查重", "找垃圾", "删文件", "清空", "腾空间", "磁盘急救", "查找重复", "删除缓存", "删照片"].contains(where: text.contains)
        else { return nil }
        if ["会删", "会不会", "会把", "误删", "安全吗", "安全么", "能恢复", "有风险", "能撤回", "能撤销", "会动", "会影响", "能找回"].contains(where: text.contains) { return .cleanupSafety }
        if ["取消", "停止", "别", "不要", "不用", "不许", "先不", "不想", "不需要", "暂不", "不清理", "禁止", "算了"].contains(where: text.contains) { return .cleanupDeclined }
        return nil
    }

    var coach:Bool{
        guard local,!declined,text.count<48 else{return false}
        if command.lowercased().range(of:#"^(?:用deepseek(?:判断(?:清理(?:哪些)?)?|做清理判断|分析清理建议)|(?:(?:让|请)?deepseek)(?:判断|帮我判断哪些能清理)|deepseek(?:帮我判断|分析清理建议))$"#,options:.regularExpression) != nil{return true}
        return ["多找点","再找点空间","多腾点空间","多找点垃圾","空间还是不够","磁盘空间还是不够","还有什么能清理",
                "还有哪些能清理","还有什么能删","判断清理哪些","判断哪些能清理","判断哪些可以清理","分析清理建议",
"检查工作文件和暂存副本","深度清理建议"].contains(command.lowercased())
    }

    var shortcut:DiskFilter?{
        guard local,!declined,text.count<=48 else{return nil}
        var s=command
        if let last=s.last, "吧呀啦啊哦".contains(last) { s.removeLast() }
        if let prefix=["只看看","只看","看看","查看","看一下","查一下","找一找","找找","找出","打开","看","找"].first(where:s.hasPrefix){
            s.removeFirst(prefix.count)
        }
        switch s {
        case "智能扫描","扫描概览","磁盘概览","磁盘盘点":return .all
        case "大文件","最大的文件","电脑里的大文件","哪些文件最大","哪些文件占空间","哪些大文件最占空间":return .large
        case "闲置文件","闲置的大文件","闲置大文件","好久没用的大文件","很久没用的文件","很久没打开的大文件","哪些大文件很久没用","哪些大文件很久没打开":return .cold
        case "可清理缓存","能清理的缓存","可以清理的缓存","哪些缓存能清理","哪些缓存可以清理","已核验缓存":return .cache
        case "渲染缓存","渲染缓存和单帧","编译和渲染缓存":return .frames
        default:return nil
        }
    }

    // Neither keyword fallback may turn reported speech or a request for
    // permission, movement or execution into an affirmative inventory request.
    private static let excludedReview = [
        "删","移动","清空","清除","暂存","送进","移到","开启","关闭","恢复","停用","暂停","归档","清掉","废纸篓",
        "授权","执行","确认","批准","同意","不要","别动","不用","不想","取消","禁止","教我","转发","然后",
        "我说","自动处理","帮我处理","直接处理","后台运行","自动运行"
    ]

    var disk:DiskFilter?{
        guard local,text.count<=50,!Self.excludedReview.contains(where:text.contains),
              Self.cleanupQuestion(text)==nil,!has("取消","停止","怎么","教程","什么是","是什么","为什么","介绍","写一","脚本","不想") else{return nil}
        return reviewScope
    }

    static func recentWork(_ text:String)->Bool{PetIntent(text).reviewScope == .recent}
    static func renderReview(_ text:String)->Bool{PetIntent(text).reviewScope == .projects}

    private var reviewScope:DiskFilter?{
        guard permitsLookup else{return nil}
        func mentions(_ phrases:String...)->Bool{phrases.contains(where:text.contains)}
        if mentions("渲染帧","渲染工程","渲染序列","序列帧","渲染中间文件"),
           mentions("查","扫","看","清理","整理","对照","占用","占了","盘点","打开"){return .projects}
        if mentions("谁占了磁盘","谁占了空间","空间去哪了","磁盘又满了","最近写入","查看最近变动","最近哪些文件占空间"){return .recent}
        if mentions("磁盘急救","清理磁盘","清理一下磁盘","清理硬盘","腾出空间","腾空间","腾点空间","清理缓存",
               "清理一下缓存","扫描磁盘","磁盘快满了","磁盘空间不足","磁盘空间严重不足","磁盘又危机了","磁盘告急","磁盘空间很紧张"){return .all}
        return nil
    }

    static func clipboardLink(_ text: String) -> Bool {
        guard !text.lowercased().contains("http"),
              PetIntent(text).permitsLookup && ["剪贴板", "剪切板", "刚复制", "复制的", "拷贝的", "刚拷贝"].contains(where:text.contains),
              ["链接", "网页", "网址", "文章", "URL", "url"].contains(where: text.contains) else { return false }
        return ["看", "读", "总结", "概括", "分析", "讲了", "讲的", "翻译", "打开"].contains(where: text.contains)
    }

    static func shareableLink(_ url: URL) -> Bool {
        let text = url.absoluteString
        guard text.count <= 600, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), host.contains("."), !host.contains(":"),
              host.last?.isLetter == true, !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              !host.hasSuffix(".internal"), !host.hasSuffix(".lan"), !host.hasSuffix(".home") else { return false }
        let value = text.removingPercentEncoding ?? text
        return value.range(of: #"(?:password|passwd|token|secret|密码|api[_-]?key|signature|[?&#](?:auth|code|key|sig|session|ticket|pwd)=)"#,
                           options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Local calendar days relative to today. A single-day question gets one day.
    static func agendaDays(_ text: String) -> Range<Int>? {
        guard isLocalCommand(text),PetIntent(text).permitsLookup && ["日程", "日历", "安排", "几点有", "有事吗", "有空吗", "有会吗", "会议", "开会", "什么会", "行程"].contains(where:text.contains),
              ["查", "看", "读", "告诉我", "提醒我今天有", "有什么", "有哪些", "几", "何时", "吗", "有没有", "下一个", "还有", "什么时间", "什么时候"].contains(where: text.contains),
              !["写一", "帮我安排", "记一个", "建一个", "添加", "新建", "创建"].contains(where: text.contains) else { return nil }
        if text.contains("后天") { return 2..<3 }
        if text.contains("明天") || text.contains("明早") || text.contains("明晚") { return 1..<2 }
        if ["今天", "今日", "今晚", "今早"].contains(where: text.contains) { return 0..<1 }
        return 0..<7
    }

    static func city(_ city: String, in text: String) -> Bool {
        guard (1...30).contains(city.count), text.localizedCaseInsensitiveContains(city) else { return false }
        return isLocalCommand(text) && PetIntent(text).permitsLookup && ["我在", "我住", "我搬到", "我现在在", "我目前在", "我这里是", "常住", "城市改", "城市设", "天气改", "天气设", "换成"].contains(where:text.contains)
    }

    static func continuesYesterday(_ text: String) -> Bool {
        isLocalCommand(text) && PetIntent(text).permitsLookup && ["昨天", "昨晚"].contains(where:text.contains) && ["接着", "继续", "聊了", "说了", "还记得", "上次"].contains(where: text.contains)
    }

    static func snooze(start: Date, now: Date) -> Date? {
        guard start > now else { return nil }
        // Leave at least two 20-second timer ticks, or remind at the start.
        return start.timeIntervalSince(now) > 90 ? min(now.addingTimeInterval(300), start.addingTimeInterval(-60)) : start
    }
}

struct FocusTime {
    private(set) var seconds: TimeInterval = 0
    mutating func sample(gap: TimeInterval, idle: TimeInterval, working: Bool) {
        if idle >= 300 || gap > 90 || gap < 0 {
            seconds = 0
        } else if working && idle < 60 {
            seconds += gap
        }
    }
}

extension PetIntent {
    // Open a local filtered inventory with no selection. A query cannot carry
    // authority to move a file, enable a policy or confirm an operation.
    // Mirror the fixed names and Chinese prompts in forage.AssistScopes.
    private static let reviewScopes: [(key:String, label:String, filter:DiskFilter)] = [
        ("all","全部",.all), ("cache","可清缓存",.cache), ("large","大文件",.large),
        ("frames","渲染帧",.frames), ("cold","闲置文件",.cold), ("projects","工程",.projects),
        ("review","其他文件",.review), ("models","AI 模型",.models), ("duplicates","重复模型",.duplicates),
        ("creative","创作工作区",.creative), ("videos","视频",.videos), ("renderCaches","渲染缓存",.renderCaches)
    ]

    static func aiScope(_ input:String) -> DiskFilter? {
        reviewScopes.first { $0.key == input }?.filter
    }

    static func assistedReview(_ text:String)->CompanionRequest?{PetIntent(text).inventoryRequest}
    var inventoryRequest:CompanionRequest? {
        guard local,text.count<=125,!declined else{return nil}
        var words=text.trimmingCharacters(in:.whitespacesAndNewlines)
        for prefix in ["鲸鱼娘","请你","请","帮我","给我"] where words.hasPrefix(prefix) {
            words=String(words.dropFirst(prefix.count)).trimmingCharacters(in:.whitespaces.union(.punctuationCharacters))
        }
        guard let verb=["整理一下","整理","查找","核对清单"].first(where:words.hasPrefix) else {
            return creatorInventory
        }
        words=String(words.dropFirst(verb.count)).trimmingCharacters(in:.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。！？!?")))
        // A named MCP view takes precedence over any apparent subject in its
        // keywords. “整理 视频 重复模型” must remain a search for videos.
        let named = Self.reviewScopes.first { words == $0.label || words.hasPrefix($0.label + " ") }
        if (verb != "整理" || named == nil), let intent = creatorInventory {return intent}
        guard !words.isEmpty, !words.contains("清理"), !Self.excludedReview.contains(where:words.contains) else {return nil}
        if let named {
            words=String(words.dropFirst(named.label.count)).trimmingCharacters(in:.whitespaces)
        }
        let normalized = words.precomposedStringWithCompatibilityMapping
        let tokens = normalized.split(whereSeparator:\.isWhitespace)
        guard normalized.count <= 96, tokens.count <= 8,
              normalized.range(of:#"^[\p{L}\p{M}\p{Nd} ._+#()\-]*$"#, options:.regularExpression) != nil,
              tokens.allSatisfy({ !$0.hasPrefix("-") && !$0.contains("..") && $0.contains(where: { $0.isLetter || $0.isNumber }) })
        else {return nil}
        return .findFiles(named?.filter ?? .all,words)
    }
}
