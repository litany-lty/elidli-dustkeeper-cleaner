import Foundation

/// Decisions made locally, before consulting the clipboard, calendar or diary.
enum PetIntent {
    private static func asks(_ text: String, about words: [String]) -> Bool {
        guard !["别", "不要", "不用", "不许", "禁止", "如何", "怎么设置", "快捷键"].contains(where: text.contains) else { return false }
        return words.contains(where: text.contains)
    }

    // An explicit request opens local inventory. It never confirms a cleanup.
    static func diskReview(_ text: String) -> Bool {
        guard text.count <= 50, !text.lowercased().contains("http"),
              !["取消", "停止", "怎么", "教程", "什么是", "是什么", "为什么", "介绍", "写一", "脚本", "不想"].contains(where: text.contains)
        else { return false }
        return renderReview(text) || recentWork(text) || asks(text, about: ["磁盘急救", "清理磁盘", "清理一下磁盘", "清理硬盘", "腾出空间", "腾空间",
                                  "腾点空间", "清理缓存", "扫描磁盘", "磁盘快满了", "磁盘空间不足", "磁盘空间严重不足", "磁盘又危机了", "磁盘告急", "磁盘空间很紧张"])
    }

    static func recentWork(_ text: String) -> Bool {
        asks(text, about: ["谁占了磁盘", "谁占了空间", "空间去哪了", "磁盘又满了", "最近写入", "查看最近变动", "最近哪些文件占空间"])
    }

    static func renderReview(_ text: String) -> Bool {
        asks(text, about: ["渲染帧", "渲染工程", "渲染序列", "序列帧", "渲染中间文件"]) &&
        ["查", "扫", "看", "清理", "整理", "对照", "占用", "占了", "盘点", "打开"].contains(where: text.contains)
    }

    static func clipboardLink(_ text: String) -> Bool {
        guard !text.lowercased().contains("http"),
              asks(text, about: ["剪贴板", "剪切板", "刚复制", "复制的", "拷贝的", "刚拷贝"]),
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
        guard asks(text, about: ["日程", "日历", "安排", "几点有", "有事吗", "有空吗", "有会吗", "会议", "开会", "什么会", "行程"]),
              ["查", "看", "读", "告诉我", "提醒我今天有", "有什么", "有哪些", "几", "何时", "吗", "有没有", "下一个", "还有", "什么时间", "什么时候"].contains(where: text.contains),
              !["写一", "帮我安排", "记一个", "建一个", "添加", "新建", "创建"].contains(where: text.contains) else { return nil }
        if text.contains("后天") { return 2..<3 }
        if text.contains("明天") || text.contains("明早") || text.contains("明晚") { return 1..<2 }
        if ["今天", "今日", "今晚", "今早"].contains(where: text.contains) { return 0..<1 }
        return 0..<7
    }

    static func city(_ city: String, in text: String) -> Bool {
        guard (1...30).contains(city.count), text.localizedCaseInsensitiveContains(city) else { return false }
        return asks(text, about: ["我在", "我住", "我搬到", "我现在在", "我目前在", "我这里是", "常住", "城市改", "城市设", "天气改", "天气设", "换成"])
    }

    static func continuesYesterday(_ text: String) -> Bool {
        asks(text, about: ["昨天", "昨晚"]) && ["接着", "继续", "聊了", "说了", "还记得", "上次"].contains(where: text.contains)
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
