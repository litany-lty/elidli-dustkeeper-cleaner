import Foundation

/// Short, explicit requests run identically from the keyboard, voice and pet menu.
enum CompanionRequest: Equatable {
    case pin(Bool), focus(Int), focusStatus, endFocus
    case play, hand(Hand), stopPlaying, encore
    case gesture(Gesture), status, appetite, freeSpace, musicQuestion, musicCorrection
    case pauseAllCleanup, protectFiles, findFiles(DiskFilter,String), packageSafety
    case cleanupDeclined, cleanupSafety, cleanupSettings, undoCleanup, stomach, spaceReview, scanSummary, focusHelp
    case care(CareRequest), careQuestion(CareQuestion), creatorGoal(CareGoal?)
    case localInfo(String), cleanupHistory(String), storedDetails(String), reviewAndUpdates
    case makeWay, returnHere, comfort, interactionHelp
    case quietMeeting(Bool)
    case inspectionStatus, stopInspection, endGoal, lastInspection, missingCopies
    case resources(Int), keepServices, joint(GoalQuestion)

    enum Gesture: String, CaseIterable {
        case hug = "抱抱", highFive = "击掌", dance = "跳舞", spin = "转圈", spout = "喷水", heart = "比心", cheer = "加油"

        var pose: String {
            switch self {
            case .hug: return "hug"
            case .highFive: return "clap"
            case .dance: return "dance"
            case .spin: return "spin"
            case .spout: return "spout"
            case .heart: return "love"
            case .cheer: return "cheer"
            }
        }

        func line(repeating: Bool) -> String {
            switch self {
            case .hug: return repeating ? "这回抱久一点。等你想松手了再松。" : "靠过来一点，尾巴也给你盖上。"
            case .highFive: return repeating ? "左手也来一下！" : "啪！这一掌，算咱们说定了。"
            case .dance: return repeating ? "安可！这回尾巴领舞。" : "一、二，转身。尾巴，跟上呀！"
            case .spin: return repeating ? "换个方向……转回来啦！" : "转一圈，看看谁先晕～"
            case .spout: return repeating ? "再送你一朵小浪花。" : "注意头顶，要下小雨啦！"
            case .heart: return repeating ? "再加一颗，凑一对。" : "接好，给你的！"
            case .cheer: return repeating ? "最后这一点，我跟你一起扛。" : "先搞定手边这一件，我给你加油！"
            }
        }
    }

    enum Hand: String, CaseIterable {
        case rock = "石头", scissors = "剪刀", paper = "布"

        func beats(_ other: Hand) -> Bool {
            switch (self, other) {
            case (.rock, .scissors), (.scissors, .paper), (.paper, .rock): return true
            default: return false
            }
        }
    }

    static func reviewFocus(_ text: String) -> ReviewScope? {
        if text.contains("临时") && !text.contains("胃") && !text.contains("暂存") { return .temporary }
        if text.contains("保留") || text.contains("剩下") { return .keep }
        return nil
    }

    static func duringFocus(_ text: String) -> Self? {
        guard PetIntent.isLocalCommand(text) else{return nil}
        switch PetIntent.shortCommand(text) {
        case "还剩多久", "还有多久", "还要多久", "还剩几分钟", "还有几分钟", "剩多长时间", "还剩多少时间", "到时间了吗": return .focusStatus
        case "我应该怎么关掉它", "怎么关掉它", "怎么取消", "怎么结束": return .focusHelp
        case "关掉它", "停下计时": return .endFocus
        default: return nil
        }
    }

    static func focusRequest(_ s: String) -> Self? {
        var duration = s
        if let prefix = ["专注", "开始专注", "陪我专注", "安静", "计时专注", "番茄钟", "开启专注", "我要专注", "陪我学习", "陪我工作", "陪我计时"].first(where: s.hasPrefix) {
            duration.removeFirst(prefix.count)
        } else if s.hasSuffix("番茄钟") {
            duration.removeLast(3)
            if duration.hasSuffix("的") { duration.removeLast() }
            if let verb = ["开一个", "定一个", "设一个", "设定一个", "设置一个", "开个", "定个", "设个", "设定", "设置", "定", "开"].first(where: duration.hasPrefix) {
                duration.removeFirst(verb.count)
            }
        } else { return nil }
        if duration == "半小时" || duration == "半个小时" { return .focus(30) }
        if duration == "一刻钟" { return .focus(15) }
        guard let unit = ["分钟", "分", "个半小时", "个小时", "小时"].first(where: duration.hasSuffix) else { return nil }
        let number = String(duration.dropLast(unit.count)).replacingOccurrences(of: "两", with: "二")
        guard !number.isEmpty, number.allSatisfy({ $0.isNumber || "一二三四五六七八九十百零".contains($0) }) else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .spellOut
        // Reject a partial parse such as “二十十” or a duration large enough to overflow.
        guard let value = Int(number) ?? formatter.number(from: number)?.intValue, (0...180).contains(value),
              Int(number) != nil || formatter.string(from: NSNumber(value: value)) == number else { return .focusHelp }
        return .focus(unit.hasSuffix("小时") ? value * 60 + (unit == "个半小时" ? 30 : 0) : value)
    }
}

extension PetIntent {
    var offeredDuration: Int? {
        guard let range=s.range(of:"陪我"),
              matches(#"^(?:可以|能不能)?陪我[零一二两三四五六七八九十百半个\d]+(?:分钟?|小时|刻钟)吗?$"#) else {return nil}
        var t=String(s[range.upperBound...])
        if t.hasSuffix("吗") {t.removeLast()}
        if case .focus(let n)=CompanionRequest.focusRequest("专注"+t),(1...180).contains(n){return n}
        return nil
    }

    // Social gestures, games, meetings and timers cannot grant disk authority.
    var companion:CompanionRequest?{
        guard s.count<=80 else{return nil}
        if matches(#"^(?:(?:你|麻烦|能不能|请|先|往边上|稍微|往旁边|向旁边|可以|往边儿上)){0,4}(?:别挡着我|别挡住我|让开|挪开|挪|躲开|让一让|让让|让一下|往旁边站)(?:一下|一点|点|行吗|可以吗|了)?$"#) ||
           matches(#"^(?:你)?挡(?:着|住)我(?:要|想)?(?:点|点击|按)(?:左|右|上|下|中间|角|这个|那个|的|后面)*(?:按钮|图标|菜单|关闭键|链接)了?$"#) {return .makeWay}
        if matches(#"^(?:你|先|乖乖|就)*(?:待在这里|待在这儿|站在这里|待在那|待在这)?(?:先)?(?:别|不要)(?:再)?(?:乱跑|乱动|跑来跑去|到处跑)了?$"#){return .pin(true)}
        if ["好啦可以回来","好了可以回来","可以回来","回来一下","好了回来","回来陪我","好可以回来"].contains(s) {return .returnHere}
        if ["我想让你待在屏幕边上","怎么贴边","怎么固定在边上","你能挂在上面吗","怎么挂在上面"].contains(s) {
            return .localInfo("放在两侧会探头，放到顶部能挂住。拖到窗口上沿可以坐下，拖住停一下再松手能在原地留下。")
        }
        if ["你叫什么名字","你是谁","你叫什么"].contains(s){return .localInfo("我叫鲸鱼娘。可以陪你玩、陪你专注，也能帮你核对占空间的文件。")}
        if ["我刚来怎么跟你玩","你能陪我做什么","你还能做什么","教我怎么玩","有什么好玩的","怎么跟你聊天"].contains(s){return .interactionHelp}
        if matches(#"^(?:我们|咱们|和我|跟我|陪我|一起|再|来){0,3}(?:来一把|来一局|玩一局|玩|来)?(?:猜拳|石头剪刀布|划拳)(?:吗|好不好|游戏)?$"#) || ["再来一把","再玩一局","来陪我玩一会儿","陪我玩一会儿","再来一盘"].contains(s){return .play}
        if matches(#"^(?:你|再|来|给我|能不能|想要|可以)*抱(?:抱)?(?:我)?(?:一下|紧一点|久一点|紧点|一下嘛|一抱|好不好|可以吗)$"#){return .gesture(.hug)}
        if ["我不想抱抱","别抱我","不抱了"].contains(s){return .localInfo("好，那我坐在旁边陪你。")}
        if ["加加油","给我加油","为我加油","加油打气","给我打打气"].contains(s) {return .gesture(.cheer)}
        if ["你真的能听到我电脑里的音乐吗","你听得见我放的歌吗","能听见我放的音乐吗","你能听到我放的歌吗"].contains(s) {return .musicQuestion}
        if ["计时还剩多久","计时还有多久","专注到几点","计时到几点","还要专注几分钟"].contains(s){return .focusStatus}
        if ["结束这一轮专注","这轮专注结束","不计时了","停止计时","取消这一轮专注"].contains(s){return .endFocus}
        for lead in ["我想专注","我想学习","陪我工作","我要专注","开始专注","专心工作"] where s.hasPrefix(lead) {
            if let r=CompanionRequest.focusRequest("专注"+s.dropFirst(lead.count)){return r}
        }
        if let n=offeredDuration {
            return .localInfo("要我陪你聊一会儿，还是计时 \(n) 分钟？说「计时」就开始。")
        }
        if ["我在开会先安静一下","我在开会你先安静一下","我在开会","先安静一下","我在开会请安静"].contains(s) {return .quietMeeting(true)}
        if ["会开完了","开完会了","会议结束","会议结束了","取消安静","结束安静"].contains(s){return .quietMeeting(false)}
        guard command.count<=48 else{return nil}
        if matches(#"^(?:你)?(?:先)?(?:挡住|挡着|挡到)(?:了)?(?:我(?:的)?|后面的)?(?:按钮|按键|鼠标|光标|图标|屏幕|菜单)?(?:了)?(?:(?:请|麻烦)?(?:让|挪|躲)(?:开|一让)?(?:一下|一点|下)?)?$"#)
            || matches(#"^(?:你)?(?:先)?(?:躲|让|挪)(?:开)?(?:一下|下|一点)(?:我(?:想|要|得)?点(?:一下)?(?:后面|下面|那边)的?(?:按钮|图标|菜单)?)?$"#) {
            return .makeWay
        }
        if matches(#"^(?:你)?(?:先)?(?:别|不要)(?:再)?(?:乱|到处)?(?:跑|走动|跑来跑去)了?$"#) { return .pin(true) }
        if matches(#"^(?:你)?(?:过来(?:一下|下)?|来我这儿?|到我这边来|回到我身边)$"#) { return .returnHere }
        if matches(#"^(?:我想要|来|给我来)?(?:一个|个)?(?:抱抱|拥抱)(?:我|好不好|可以吗)?$"#) { return .gesture(.hug) }
        if matches(#"^(?:亲亲我?|亲我一下|给个亲亲|来个飞吻|一个亲亲)$"#) { return .gesture(.heart) }
        if matches(#"^(?:可以|能不能)?陪我(?:[零一二两三四五六七八九十百半\d]+(?:分钟?|个?半?小时)|一会儿?)吗?$"#) {
            return .localInfo("想让我陪你聊会儿，还是帮你计时？要计时就说「陪我专注」，再说多久就好。")
        }
        let s=phrase
        guard !s.isEmpty else{return nil}
        if let action = CompanionRequest.Gesture(rawValue: s) { return .gesture(action) }
        switch s {
        case "回来", "可以回来了", "回到原位": return .returnHere
        case "我好累", "我累了", "好累", "我有点累", "我今天好累", "有点难过", "我好难过", "我不开心", "我有点难过", "安慰我", "我今天不开心": return .comfort
        case "你会什么", "你会做什么", "你能做什么", "怎么玩", "怎么和你玩", "怎么跟你玩", "怎么和你互动": return .interactionHelp
        case "就待在这", "就待在这里", "就待在这别动", "就待在这里别动", "就待在这儿别动", "别动了", "待在这", "乖乖待在这里", "待在这别动": return .pin(true)
        case "别动", "不要动", "固定位置", "固定在这里", "固定在这", "待在这里", "乖乖待着", "就待在这儿": return .pin(true)
        case "解除固定", "取消固定", "可以动了", "自由活动", "去玩吧", "去玩", "可以走了", "恢复走动": return .pin(false)
        case "剪刀石头布", "陪我玩", "陪我玩一会", "玩一会", "玩个游戏", "来一局", "再来一局": return .play
        case "结束猜拳", "不玩了", "不猜了", "先不玩了", "停下来", "停一下": return .stopPlaying
        case "再来一次", "再来一个", "再来一遍", "再来": return .encore
        case "再抱一次", "想要抱抱", "求抱抱", "我想抱抱": return .gesture(.hug)
        case "拍个手", "击个掌", "来击掌": return .gesture(.highFive)
        case "跳个舞", "跳支舞", "跳一支舞": return .gesture(.dance)
        case "转个圈", "转一圈": return .gesture(.spin)
        case "喷个水", "喷点水": return .gesture(.spout)
        case "比个心": return .gesture(.heart)
        case "打打气", "鼓励我", "鼓励我一下": return .gesture(.cheer)
        case "你现在怎么样", "你怎么样了", "你心情怎么样", "我们认识多久了": return .status
        case "你饿了吗", "饿不饿", "你饿不饿", "怎么喂你", "怎么给你喂饭", "你吃饱了吗": return .appetite
        case "现在放的什么歌", "你听到音乐了吗", "你听见音乐了吗", "你听到歌了吗", "你听见歌了吗", "我在听什么歌", "我在放歌吗", "我在听歌吗",
             "你听到什么歌了", "你听见什么歌了", "有音乐吗", "你听见歌曲了吗", "你能听到音乐吗", "我在播放歌曲吗": return .musicQuestion
        case "专注还剩多久", "专注还有多久", "还要专注多久", "查看专注时间", "番茄钟还有多久", "专注中还有多久", "专注倒计时", "专注还剩几分钟": return .focusStatus
        case "结束专注", "取消专注", "停止专注", "退出专注", "专注结束", "可以说话了", "取消计时", "结束计时", "结束番茄钟", "关闭番茄钟", "取消番茄钟", "不专注了": return .endFocus
        case "开始专注", "陪我专注", "开个番茄钟", "番茄钟", "开始番茄钟", "安静一会", "安静一会儿": return .focus(25)
        case "怎么取消专注", "怎么关闭专注", "怎么结束专注", "怎么关掉番茄钟": return .focusHelp
        default:break
        }
        let music = s.replacingOccurrences(of: "现在", with: "")
        if music.range(of: #"^(我|电脑)?(并|根本)?没(有)?(在|正在)?(放|播放|听)?(歌|歌曲|音乐)(呢|了)?$"#, options: .regularExpression) != nil { return .musicCorrection }
        if music.range(of: #"^(我|电脑)?(有|有没有)?(在|正在)?(播放|放|听)(歌|歌曲|音乐)(吗|呢|了吗)?$"#, options: .regularExpression) != nil,
           music.hasSuffix("吗") || music.contains("有没有") || text.contains("？") || text.contains("?") { return .musicQuestion }
        let hand = s.hasPrefix("我出") ? String(s.dropFirst(2)) : s
        if let choice = CompanionRequest.Hand(rawValue: hand) { return .hand(choice) }
        return CompanionRequest.focusRequest(s)
    }
}

struct HandGame {
    typealias Hand = CompanionRequest.Hand
    private var choice: Hand?
    private(set) var expires = Date.distantPast
    private(set) var wins = 0
    private(set) var losses = 0

    func waiting(at now: Date) -> Bool { choice != nil && now < expires }

    mutating func endTurn() { choice = nil }

    mutating func start(now: Date, choice: Hand = Hand.allCases.randomElement()!) {
        if now >= expires { self = HandGame() }
        self.choice = choice
        expires = now.addingTimeInterval(30)
    }

    mutating func play(_ hand: Hand, now: Date) -> (text: String, pose: String)? {
        guard waiting(at: now), let opponent = choice else { return nil }
        choice = nil
        expires = now.addingTimeInterval(90)
        if hand.beats(opponent) { wins += 1 }
        if opponent.beats(hand) { losses += 1 }
        let result = hand == opponent ? "平手" : hand.beats(opponent) ? "你赢啦" : "我赢啦"
        let pose = hand == opponent ? "scratch" : hand.beats(opponent) ? "clap" : "proud"
        return ("你出\(hand.rawValue)，我出\(opponent.rawValue)，\(result)！\n你赢 \(wins) 局，我赢 \(losses) 局。再来一局？", pose)
    }
}
