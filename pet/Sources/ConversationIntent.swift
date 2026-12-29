import Foundation

/// Only one bounded follow-up survives a turn. Neither a target nor a
/// permission can be represented by this state.
private enum FollowUp:Equatable {
    case fresh,goal,observation,subject(CareQuestion),duration(Int),started
    var lifetime:TimeInterval{self == .started ? 20:120}
    var topic:CareQuestion?{
        if case .subject(let value)=self{return value}
        return nil
    }
    init(_ answer:CompanionRequest?,from input:PetIntent){
        switch answer{
        case .joint(let q) where !q.stopGuard:self = .goal
        case .focus(let n) where (1...180).contains(n):self = .started
        case .localInfo:
            if answer==PetIntent.clarifyObservation{self = .observation}
            else if input.local && !input.declined,let n=input.offeredDuration{self = .duration(n)}
            else{self = .fresh}
        case .storedDetails:self = .subject(.deeperStored)
        case .careQuestion(.oldUpdates):self = .subject(.updateProgress)
        case .careQuestion(.archiveKind(let kind)):self = .subject(.archiveKind(kind))
        case .careQuestion(let q) where [.updateProgress,.archives,.webPolicy,.deeperStored,.storedVerdict].contains(q):
            self = .subject(q)
        default:self = .fresh
        }
    }
}

struct ConversationIntent {
    private var previous=FollowUp.fresh
    private var lastTurn=Date.distantPast
    mutating func resolve(_ text:String,now:Date,status:PetStatus?=nil)->CompanionRequest?{
        resolve(PetIntent(text),now:now,status:status)
    }
    mutating func resolve(_ input:PetIntent,now:Date,status:PetStatus?=nil)->CompanionRequest?{
        let carry=(0..<previous.lifetime).contains(now.timeIntervalSince(lastTurn)) ? previous:.fresh
        var reply=input.answer(carry,status:status)
        // Recognize private information in a report, but never act on it.
        if input.origin == .reported,reply != nil || input.declined{reply = PetIntent.reported}
        previous=FollowUp(reply,from:input)
        lastTurn=now
        return reply
    }
}

extension CompanionRequest {
    static func parse(_ text:String)->Self?{PetIntent(text).answer(nil,status:nil)}
}

private extension PetIntent {
    // Stateless parsing does not inherit follow-up authority or a live approval.
    func answer(_ turn:FollowUp?,status:PetStatus?)->CompanionRequest?{
        guard local || (turn != nil && origin == .reported) else{return turn==nil ? nil:goalRequest}
        if turn != nil,let control=control{return control}
        if turn != nil || !declined,let goalRequest{return goalRequest}
        if turn != nil,has("保护","排除") && has("文件夹","目录","保护文件","保护一个文件") && !has("别","不","取消","解除") { return .protectFiles }
        if declined{
            if turn != nil,resources != nil{return .localInfo("好，这次不再启动新的检查。")}
            return Self.cleanupQuestion(command)
        }
        if turn==nil,let stop{return stop}
        if let turn,let answer=contextual(turn){return answer}
        if let creatorGoal{return creatorGoal}
        if let turn {
            if let inventoryRequest{return inventoryRequest}
            if let response=continuation(turn,status:status){return response}
        }
        if let q=CareQuestion.parse(command){return .careQuestion(q)}
        return companion ?? files ?? cleanupInfo ?? review ?? space
    }

    var control:CompanionRequest?{
        if matches(#"^(?:先|立即|马上|现在)?(?:停止|关闭|暂停|结束|取消|停掉|关掉|别再|不要再|别|不要)(?:本轮|这轮|本次)?(?:磁盘|目标)?(?:持续|自动)?守护(?:了)?$"#){
            if question{return .localInfo("要停止本轮自动守护，直接说「停止守护」。")}
            return .joint(GoalQuestion(readingOnly:true,stopGuard:true))
        }
        if let stop {
            guard !question else{return .localInfo("要叫停本轮，请直接说「停止后续处理」。长期策略可说「暂停自动清理」。")}
            return stop
        }
        if pausesCleanup { return .pauseAllCleanup }
        return nil
    }
    func contextual(_ turn:FollowUp)->CompanionRequest?{
        if turn == .goal{
            if matches(#"^(?:那|现在|所以|这样|那现在)?(?:还差多少|剩多少|差多少|还缺多少|现在够了吗)$"#){
                return .joint(GoalQuestion(readingOnly:true))
            }
            if matches(#"^(?:那|现在|所以|这样|那现在)?(?:为什么|怎么选|可行吗|能达标吗|有希望吗|够不够|先做什么|先清哪项|该怎么选|哪个更好|怎么取舍|怎么又反弹了|帮我分析一下|分析一下|帮我分析一下原因|分析一下原因|怎么又涨了|哪种最合适)$"#){
                return .joint(GoalQuestion(analyze:true))
            }
        }
        if let local=resources{return local}
        if inspectionOnly { return .care(CareRequest(goal:.explore, readOnly:true)) }
        if has("安装包","下载包","压缩包") && has("自动删","自动清","会删","误删","会被删") {return .packageSafety}
        if !has("找回","恢复","撤销","撤回","不见了","还原") && has("误删","自动删","自动清理") && (has("安全吗","误删","作品","重要","个人","照片","视频","文稿","会被自动删","会自动删什么") || turn.topic == nil && has("会自动删") && !has("更新包","胃里","应用缓存","网页缓存","旧暂存")) {return .cleanupSafety}
        if matches(#"^(?:我|我现在|现在|你|目前)?(?:开了哪些|开启了哪些|启用了哪些|有哪些|哪些|查看|看看)自动清理(?:设置|功能|开着|开了)?$"#) {return .cleanupSettings}
        if has("文件怎么不见了","文件不见了","文件去哪了","把刚才的文件恢复","找回刚才的文件","刚刚的文件呢") {return .stomach}
        if has("都留着","全部保留","都不要删","都别删") {return .localInfo("可以。手动暂存会保留，已授权的组可在「胃里与恢复」点「一直保留」。想全部停下来，就说「暂停自动清理」。")}
        if has("暂存","胃里") && has("占空间","占用空间","占磁盘") {return .localInfo("还占空间。暂存是把文件移到胃里，随时可以恢复原位。永久删除才可能腾出空间，删后无法撤回。")}
        if ["先查占用","查占用","先看看占用","为下次生成预留空间","查看预留空间"].contains(command) {return .care(CareRequest(goal:.explore,readOnly:true))}
        return nil
    }
    func continuation(_ turn:FollowUp,status:PetStatus?)->CompanionRequest?{
        guard !keepsRunning else {return .localInfo("好，继续当前的安排。")}
        if turn == .started && ["不用了","不计了","计时算了","不需要了"].contains(s) {return .endFocus}
        if case .duration(let minutes)=turn {
            if ["计时","那就计时","计时吧","好那就计时","帮我计时","开始计时","开计时","启动计时"].contains(s) {
                return .focus(minutes)
            }
            if ["不要了","算了","不用了","不计时","不用计时","陪我聊聊","聊天","不了"].contains(s) {
                return .localInfo("好，没开计时。我在这里陪你。")
            }
        }
        if turn == .observation,let choice=watchChoice{return choice}
        if let result=byAmount(status){return result}
        return reference(turn.topic)
    }

    static let clarifyObservation = CompanionRequest.localInfo("你想看旧更新包、应用缓存，还是旧暂存缓存的观察进度？")
    static let clarifyStored = CompanionRequest.localInfo("还没对上是哪批文件。请加上「胃里的暂存」或「旧更新包」再问一次。")
    static let count = #"[零一二两三四五六七八九十百千万几\d]+(?:组|个|份|件|项|条)"#
    static let size = #"\d{1,7}(?:\.\d{1,3})?个?[kmgt]i?b?"#

    var stop:CompanionRequest? {
        let text=s
        if ["结束目标","结束这个目标","取消目标","结束空间目标","取消空间目标","退出目标模式"].contains(text){return .endGoal}
        if ["别再删了","别再删除了","不要再删了","不许再删了","不许再删除了","别再清理了","不要再清理了","不许再清理了"].contains(text){return .pauseAllCleanup}
        if ["停止后续处理","停止共享","不再共享","暂停共享","先停下","停手","快停下","马上停下","别继续删了","停止本轮","这轮别删了","这轮先别删","停止处理","暂停处理"].contains(text) ||
            text.range(of:#"^(?:现在|马上|立即|赶紧|先)?(?:停止|暂停|结束|取消|中止|终止)(?:一下|这次|这轮|本轮|当前的?)?(?:清理|删除|共享|共享副本|处理缓存|清理缓存|缓存清理|后续处理)(?:吧|了|一下)?$"#,options:.regularExpression) != nil {return .stopInspection}
        if text.range(of:#"^(?:帮我|请|麻烦)?(?:先)?(?:停下|停掉|停止|结束|暂停|取消|中止|终止)(?:一下|这次|本次|当前的?)?(?:扫描|检查|复核|这轮检查)(?:一下)?$"#,options:.regularExpression) != nil ||
            ["别扫描了先什么都别动","别扫了","不用再扫了","别再检查了","不扫了"].contains(text) {return .stopInspection}
        return nil
    }

    var files:CompanionRequest? {
        guard s.count<=80 else {return nil}
        if matches(#"^(?:这次|你|现在|已经|还|大概|目前|刚才|本次|查到|检查|扫描|复核)*(?:扫到哪了|查到哪了|查完了?吗|检查完了?吗|扫完了?吗|到哪一步了|进度怎么样了?|还要多久(?:能|才能)?(?:扫完|查完|完成)|扫了多少了?|扫描进度|检查进度|复核进度)$"#) {return .inspectionStatus}
        if matches(#"^(?:想|让我|我想|我要)?(?:看看|看一下|看下|打开|查看|回到|刚才|上次|上轮|那次|上一个|刚刚的?|上一次的?)*(?:扫描|检查|复核|扫出来|查出来|查到|空间检查)(?:的)?(?:结果|报告|清单)(?:在哪|在哪里|呢|在哪儿)?$"#) {return .lastInspection}
        if ["查看副本","查看重复副本","看看独立副本","查看副本依据"].contains(s) {return .storedDetails(text)}
        if has("不要恢复","先别恢复","不恢复了","不要还原","先别还原") {return .localInfo("好，文件留在原处。我没有执行恢复。")}
        if has("最后副本","最后的副本","找不到原件","原件丢了","原件不见","原件缺失","原保留件缺失","保留件丢失","只剩一份") && has("哪","看","有几","怎么找","打开","找出") {return .missingCopies}
        if has("恢复到哪","恢复位置","放回哪","恢复预览","还原到哪") && has("哪里","哪儿","看","预览","原来","查看","检查") {return .localInfo("在「胃里」找到那一组，点「恢复预览」就能核对每个原路径。确认前不会放回，重名也不会覆盖。")}
        if has("自动清","自动删") && has("误删","作品","误伤","个人文件","工作文件","文稿","照片","视频","安全吗") {
            return .cleanupSafety
        }
        if has("自动","直接") && has("为什么不能","为啥不能","为何不能") && has("全部","都删","都清","清掉") {
            return .localInfo("长期没改动也可能还在用。共享数据块的副本删了可能不省空间，安装包可能要回退，原件缺失时还得保留最后的副本。是否自动处理要看你开启的具体设置。")
        }
        if has("不出空间","省不下","腾不了","共享数据块","不腾空间","没腾出","不省空间") && has("副本","共享","重复","文件") {return .careQuestion(.shared)}
        if has("胃里","暂存") && has("占的是实际空间","还占空间","还占磁盘","占用空间吗","占空间吗","释放空间了吗") {
            return .localInfo("暂存只是把文件移到胃里，仍会占用磁盘。共享数据块时，单独删除一份也可能几乎腾不出空间。")
        }
        if has("原件","原片","视频","副本") && has("看看","看一下","给我看","看下","在哪里") && has("那两","这两","那几","这几","重复","暂存","的原件") && !has("删","清理") {return .storedDetails(text)}
        if has("能安全腾","可以腾出多少","能腾出多少","能腾多少","能清多少","能省多少","能释放多少","能放心清","先清哪个","先清哪些","先清什么","优先清什么","能清出多少","只看可以重新生成","只看能重新生成","只看可再生") && !has("胃里","暂存","上次","自动","昨天","刚才","历史") {
            return .care(CareRequest(goal:.explore,readOnly:true,question:.recommendations))
        }
        if has("看看","先看","有哪些","哪些") && has("垃圾","暂存","胃里") && has("占空间","放心删","放心清","安全删","还在用") && !has("更新包","旧更新","观察","临时","自动") {
            if has("胃里","暂存","剩下"){return .careQuestion(.deeperStored)}
            return .care(CareRequest(goal:.explore,readOnly:true,question:.recommendations))
        }
        if matches(#"^(?:我想|我希望|希望|怎样能|可以|能不能)?(?:把可用空间留到|可用空间留到|让可用空间保持在|能多腾出|多腾出|腾出至少|再多腾出)\d+(?:\.\d{1,3})?个?[gm]i?b?(?:先别删|先看看|不删除|先别动)?$"#),
           let range=s.range(of:#"\d+(?:\.\d{1,3})?个?[gm]i?b?"#,options:.regularExpression),
           let amount=CareRequest.quantity(String(s[range])) {
            return .care(CareRequest(goal:has("可用空间") ? .floor(amount) : .gain(amount),readOnly:true))
        }
        if has("缓存") && has("到期","得等几天","等多久","等几天","观察几天") && !has("应用缓存","网页缓存","旧暂存","旧缓存","编译","gradle","浏览器") {return Self.clarifyObservation}
        return nil
    }

    var space:CompanionRequest?{
        guard command.count<=48 else{return CareRequest.parse(self).map(CompanionRequest.care)}
        if matches(#"^(?:现在|目前|我的|电脑|这台|硬盘|磁盘|系统盘|里|上|的)*(?:还剩|剩下|还有|剩余|可用空间还剩|可用空间有)(?:下|余)?多少(?:可用|剩余|空闲)?(?:空间|容量|硬盘空间|磁盘空间|[gm]b?)了?$"#) {
            return .freeSpace
        }
        if matches(#"^(?:我想|想|能不能|能|可以|麻烦|让我)?(?:先)?(?:帮我|给我)?(?:看一下|看看|看下|看|打开|查看|查一下)(?:你|你的)?(?:胃里|肚子里|暂存区)(?:的|都|有|还有)*(?:文件|东西|什么|哪些文件|暂存文件|什么文件)?吗?$"#) {
            return .stomach
        }
        if matches(#"^(?:先别删|别删|不要删除|只看)?(?:能不能|能|可以|可不可以|麻烦|我想|想)?(?:你)?(?:先)?(?:帮我|给我)?(?:先|只)?(?:扫一下|扫下|扫一扫|扫描一下|扫描|扫一遍|扫一眼)(?:电脑|磁盘|硬盘|垃圾|电脑垃圾)?吗?(?:先别删除?|不删除?|先不删除?|别删除?|不要删除?|不要清理|不清理|只看(?:看)?)?$"#)
            || (has("垃圾", "能删", "可以删", "能清理", "可以清理") &&
                matches(#"^(?:能不能|能|可以|麻烦|我想|想)?(?:你)?(?:先)?(?:帮我|给我)?(?:看看|查查|看一下|看下|检查一下)?(?:我的)?(?:电脑|磁盘|硬盘|系统盘)(?:里|上|里头)?(?:快满了|空间不够了|满了|空间不足了)?(?:有|还有)?(?:什么|哪些)(?:是|能删|可以删|能清理|可以清理)?的?(?:垃圾|文件)?吗?(?:先别删|不删除)?$"#)) {
            return .care(CareRequest(goal:.explore, readOnly:true))
        }
        let s=phrase
        switch s{
        case "先别删","先不删","不要删","先别删东西","先别删除","别删","先不动文件","不删了","这一轮先不删","不要动我的文件","别动我的文件","不要删除","不要删文件","先别动文件": return .cleanupDeclined
        case "磁盘还剩多少", "磁盘剩余空间", "剩余空间", "查一下剩余空间": return .freeSpace
        case "撤回刚才的清理", "撤销刚才的清理", "撤销上次清理", "撤回上次清理", "撤回最近一批", "撤回上一批", "撤回清理", "撤销清理",
             "恢复刚才的文件", "我要恢复刚才的文件", "把刚才的文件放回去", "恢复刚才清理的文件", "恢复上一批", "还原刚才的文件": return .undoCleanup
        case "空间不足", "空间不足了", "现在空间不足了", "我现在空间不足了", "空间不够了", "空间不够了先别删", "空间不足先别删", "磁盘快满了先别删", "为什么要保留", "为什么建议保留", "看看建议保留的", "哪些需要保留", "剩下的哪些没用了", "看看临时工作目录", "临时目录占了多少", "临时目录为什么不能删": return .spaceReview
        case "智能复核", "打开智能复核", "复核胃里", "查查胃里", "看看胃里哪些可以清理", "胃里哪些能删", "胃里哪些可以删", "胃里有多少能清理", "胃里哪些可以清理", "暂存里哪些能删", "胃里哪些没用了", "胃里哪些有副本", "临时目录哪些能删", "临时目录哪些没用了", "哪些临时目录可以清理", "检查临时工作目录", "复核临时目录", "复核暂存和临时目录", "看看哪些是多余的暂存": return .spaceReview
        case "胃里有什么", "你胃里有什么", "查看暂存", "暂存了什么", "恢复文件", "清理记录", "查看清理记录": return .stomach
        case "能清理多少", "能清理多少垃圾", "最大的是什么", "哪个最大", "哪个最占空间": return .scanSummary
        default: break
        }
        if let care=CareRequest.parse(self){return .care(care)}
        if s.range(of: #"^(你|你的)?(胃里|肚子里|暂存区)(的)?([0-9]+([.][0-9]+)?[gG]([bB])?)?(都)?(是什么|有啥|有哪些|有什么|是些什么|装了什么|哪个最大|什么最多|什么最占空间)(东西|文件|了|呢)?$"#, options: .regularExpression) != nil { return .stomach }
        if s.range(of: #"^(你|你的)?(胃里|肚子里|暂存区|临时工作目录|临时目录)(的)?([0-9]+([.][0-9]+)?[gGmM]([bB])?)?(里|中|有)?(哪些|有多少|多少)(是真的|是|真的)?(没用|没用了|可以清理|可以删|能删|有副本|能清理)(的|东西|文件|了|呢)?$"#,options:.regularExpression) != nil { return .spaceReview }
        if s.range(of: #"^(剩下的|建议保留的|临时工作目录|临时目录)([0-9]+([.][0-9]+)?[gGmM]([bB])?多?)?(的|里)?(哪些|哪些文件)(是真的|真的|是)?(没用|可以清理|能删)(的|了)?(先别删)?$"#, options:.regularExpression) != nil { return .spaceReview }
        if let reply = PetIntent.cleanupQuestion(s) { return reply }
        return nil
    }

    var cleanupInfo: CompanionRequest? {
        if matches(#"^(?:我第一次(?:用|使用)(?:你|鲸鱼娘)?)?(?:我)?(?:该|要|应该)?(?:怎么|如何|怎样)(?:才能|开始|用你|安全)?(?:清理|清除|清扫|清)(?:一下)?(?:电脑|磁盘|硬盘|系统)?(?:里?的)?垃圾[呢吗]?$"#) {
            return .localInfo("先说「只扫描不删除」，看看各类文件占多少空间。想逐项核对就打开「智能扫描」。先核实原件，再决定要不要暂存。")
        }
        if has("撤销", "撤回", "找回", "还原", "恢复", "误删")
            && has("清理", "文件", "误删", "删除", "暂存", "胃里")
            && (has("怎么", "如何", "能不能", "想找回", "误删", "找回", "可以", "吗") || text.contains("?") || text.contains("？")) {
            return .localInfo("先在「胃里」核对暂存的文件和原位置，选对后再确认放回。永久删除的文件无法从这里恢复，可以再查废纸篓或备份。我没有移动文件。")
        }
        // A receipt describes a completed action. Never substitute an enabled
        // switch, a forecast, or the last manual operation for a requested period.
        let past = has("了多少", "过去", "这几", "昨天", "今天", "前天", "昨晚", "昨日", "今日", "周", "月", "最近", "累计", "总共", "总计", "一共", "过", "上次", "刚才", "已经")
            || matches(#"(?:近|这)[一二两三四五六七八九十百\d]+天"#)
        if past, !has("将", "打算", "计划", "预计", "会清", "能清", "能删", "能腾", "可以清", "最多"),
           matches(#"(?:清理?|删除?|释放|腾)(?:出|掉|过)?(?:了|过)?(?:多大|多少|几个|几组|几次|几[gm]b?)(?:的|个|组|份|次|文件|缓存|垃圾|数据|空间|东西|了|吗)*$"#) {
            return .cleanupHistory(text)
        }
        if matches(#"^(?:你|现在|目前|接下来|还|将|会|可以|能|都会|平时)*(?:自动|自己)(?:清理|清|删除|删)(?:掉)?(?:什么|哪些|哪几类|哪些东西)(?:文件|东西|垃圾|缓存)?$"#) {
            return .careQuestion(.renewable)
        }
        if has("自动清理", "自动删除"), !has("多少", "什么", "哪些"),
           (has("开", "关", "启用", "停用", "停止", "取消", "设置", "状态") || s == "自动清理") {
            return .cleanupSettings
        }
        return nil
    }

    private static let scopes:[(topic:CareQuestion,choices:[String],mentions:[String])] = [
        (.updateProgress,["旧更新","更新包","旧升级包","旧更新包"],["旧版安装包"]),
        (.webPolicy,["应用缓存","应用网页缓存","网页缓存","软件缓存"],["应用的缓存","软件的缓存"]),
        (.archives,["旧缓存","旧暂存缓存","暂存缓存"],["旧的缓存"])
    ]
    var asksObservation:Bool{
        has("观察","进度","到期","还要多久","还要几天","什么时候清","什么时候删","会自动删","会不会自动","保留","要留","用留","得留","该留","必要留","还留","还得等","可以不留")
    }
    var watchChoice:CompanionRequest?{
        Self.scopes.first{$0.choices.contains(s)}.map{.careQuestion($0.topic)} ?? kind(s)
    }
    func kind(_ name:String)->CompanionRequest?{
        for suffix in ["观察进度","缓存观察进度","编译缓存观察进度"]{
            if case .archiveKind(let kind)=CareQuestion.parse(name+suffix){return .careQuestion(.archiveKind(kind))}
        }
        return nil
    }
    func byAmount(_ status:PetStatus?) -> CompanionRequest? {
        guard let status,s.count<=44,
              matches(#"^(?:那|这|还有|上次的?)?"# + Self.size + #"(?:的)?(?:缓存)?(?:现在怎么样了?|观察进度|观察得?怎么?样了?|还要等?多久|还要等?几天|什么时候到期|什么时候清理?|会不会自动删)$"#),
              let amount=QuotedSize(s) else {return nil}
        var answers=[CareQuestion]()
        if let watch=status.web_observation,amount.matches(watch.trackedBytes) || amount.matches(watch.observed_bytes) {answers.append(.webPolicy)}
        if let old=status.archives,amount.matches(old.observed_bytes) {answers.append(.archives)}
        if !has("缓存"),let update=status.update_observation,amount.matches(update.bytes) {answers.append(.updateProgress)}
        guard answers.count==1,let answer=answers.first else {return Self.clarifyObservation}
        return .careQuestion(answer)
    }

    var review:CompanionRequest? {
        let remaining=has("剩下","剩余","余下","其余") && (has("暂存") ||
            matches(#"组(?:\d|里|中|的?文件|哪些|还|有多少|鲸鱼娘|能不能|能清|能删|可以|复核|再判断|深入)"#))
        let stored=remaining || (has("暂存") && has("深入","再判断","逐组"))
        let depth=stored && !has("临时") && has("没用","无用","没必要","重复","能删","可以删","可以清","能清","深入","逐组","复核","再判断")
        if asksObservation{
            let subjects=Self.scopes.compactMap{($0.choices+$0.mentions).contains(where:s.contains) ? $0.topic:nil}
            if depth && subjects.contains(.updateProgress) && has("暂存","深入","重复","复核"){return .reviewAndUpdates}
            if subjects.count>1{return Self.clarifyObservation}
            if let subject=subjects.first,subject != .archives{return .careQuestion(subject)}
            if let boundary=s.range(of:#"观察|还要|还需|什么时候|会不会|会自动|到期"#,options:.regularExpression),
               let answer=kind(String(s[..<boundary.lowerBound])){return answer}
            if !subjects.isEmpty{return .careQuestion(.archives)}
            if matches(#"^(?:现在|目前|这次|还有|有|几组|多少组?|多少个|哪些|在|正在|查看|看看|查一下|那|这|的|缓存|"# + Self.size + #")*(?:观察(?:进度|情况|状态|结果|得?怎么?样了?|得?怎样了?|了多久|多久了|几天)?|进度怎么样了?)$"#) {
                return Self.clarifyObservation
            }
        }
        if depth { return .careQuestion(.deeperStored) }
        if has("原件", "保留件", "原文件", "原版", "原片") && has("视频", "重复", "副本", "暂存", "胃里")
            && has("看", "哪", "找", "列出", "显示") { return .storedDetails(text) }
        return nil
    }

    /// A reference may retain a topic, never a selected item or operation.
    func reference(_ previous:CareQuestion?)->CompanionRequest?{
        guard s.count<=48 else{return nil}
        if s.count<=45,!has("不想","不用再查","不用查","不要","禁止","先别看","别去","别查"){
            if has("观察","到期","清吗","等几天","多久","时间"){
                if let name=["gradle","浏览器","blender","go编译"].first(where:s.contains){
                    return .careQuestion(.archiveKind(["浏览器":"browser","blender":"metal","go编译":"go"][name] ?? name))
                }
            }
            if has("缓存") && has("还要等","之前说的","那批","观察一共") && !has("网页","应用","旧缓存","旧暂存","更新包"){return Self.clarifyObservation}
            if previous == .updateProgress,!has("缓存","暂存","视频","作品","原件"),has("啥时候","还要等","另一个","过了观察期","直接删吗","分别还","哪一个","哪些还","什么时候","到期后","更新包还要"){return .careQuestion(.updateProgress)}
            if previous == .deeperStored || previous == .storedVerdict,
               has("哪些","这几","这两","那两","那几"),has("自动删","能重建","重新生成","能自动清","可以删吗","会删吗","能再生"){return .careQuestion(.deeperStored)}
        }
        let lead = #"^(?:刚才说的|刚才|那|这|它们|它|还有|现在|目前|还|剩下的?)?"#
        let ref = "(?:" + Self.count + "|" + Self.size + ")?(?:的)?"
        if has("那", "这", "刚才", "它", "还有", "剩下"), matches(lead + ref + #"(?:包|旧包|更新|安装包)(?:怎么样了?|还要留吗|还需要保留吗|观察进度)?$"#) {
            return previous == .updateProgress ? .careQuestion(.updateProgress) : Self.clarifyObservation
        }
        let detail=(has("那","这","刚才","它","具体","分别") && matches(lead+ref + #"(?:里|中)?(?:具体|分别|到底)?(?:是|有)?(?:哪"# + Self.count + #"|哪些文件|什么文件|哪些)$"#))
            || (previous != nil && matches(#"^(?:为啥|为什么|怎么)(?:还)?(?:要|需要|得)?(?:保留|留着|留)[\p{L}\d._-]{1,32}$"#))
        let assess=(previous != nil || has("没用","重复","那","这","它","刚才")) &&
            matches(lead+ref + #"(?:里|中)?还?(?:有多少|哪些)(?:是真的|真的|是)?(?:没用了?|重复的?|能删|可以删|能清|可以清理)(?:的|文件)?$"#)
        if detail || assess{
            switch previous{
            case .updateProgress:return .careQuestion(.updateProgress)
            case .deeperStored,.storedVerdict:return detail ? .storedDetails(text):.careQuestion(.deeperStored)
            default:return Self.clarifyStored
            }
        }
        if matches(lead + ref + #"(?:缓存)?(?:还|现在|目前|已|已经|要|需要|有|在|正在|再|继续|等|多少组|几组)*(?:观察(?:得?怎么?样了?|得?怎样了?|进度|情况|结果|了|多久了?|几天了?)?|多久|几天|多长时间|什么时候到期|何时到期|到期了吗|到哪天|会(?:不会)?自动(?:清理?|删除?)吗?|要留吗|留着吗|保留吗|进度怎么样了?)$"#) {
            switch previous {
            case .archives, .archiveKind, .webPolicy: return previous.map(CompanionRequest.careQuestion)
            case .updateProgress where !has("缓存"): return .careQuestion(.updateProgress)
            default: return has("观察", "缓存", "自动删", "自动清") || matches(Self.size) ? Self.clarifyObservation : nil
            }
        }
        return nil
    }

    // Resource phrases only open a view. They never choose a process.
    var resources:CompanionRequest? {
        if ["别关进程","先别关","别关了","不要关进程","撤回退出请求","取消退出","取消退出请求","不要结束进程","先别关进程","保留所有进程","停止回收内存","暂停自动收尾","停止自动收尾","别自动收尾"].contains(s){return .keepServices}
        if matches(#"^(?:现在|目前|这次|目标|离目标|距离目标)?(?:到底|一共|总共)?还差多少(?:空间|可用空间|个?g(?:b)?)?(?:啊|了|呢)?$"#){return .careQuestion(.gap)}
        let decline=has("不用","别查","不要检查","不要查","先不查","别看","不要看","不想","不许","别开","不要打开","怎么关闭")
        if decline{return nil}
        if matches(#"^(?:帮我|请|打开|看看|查看|检查|接手|核对|查查|查一下)*(?:任务收尾|遗留资源|资源收尾|闲置资源|遗留进程|收尾回执|有哪些遗留资源|还有哪些资源没关)[呢吗]?$"#){return .resources(4)}
        if matches(#"^(?:帮我|给我|我想|现在|请|打开|检查|看看|查查|查一下|看下|查看|看一下)*(?:资源体检|资源占用|内存|内存占用|内存压力|内存情况|内存管理|内存不足|内存不够|内存快满|内存满|内存又满|内存爆|内存吃紧|内存怎么又满|谁在吃内存|谁吃内存|谁最吃内存|谁占内存|谁在占用内存|哪个进程占用内存最多|哪个应用最占内存|有什么进程占内存|交换区|交换空间|swap|ram)(?:了|吗|呢|呀|怎么办|够用吗|多大|怎么样|占用|的情况|排行|最多|多少|还有多少|为什么这么高|过高|很高|怎么这么高)*$"#){return .resources(0)}
        if has("内存","交换区","交换空间","进程","gradle","llama","kotlin","编译服务","模型服务","swap") &&
            has("谁占","谁在","为什么","还剩","卡顿","占了","怎么又","占用","压力","释放","清理","杀掉","关掉","关闭","结束进程","停止进程","回收","能关","帮我查","哪个","哪些","太高","不够","不足","爆了","紧张","误关","空闲","闲置","内存满"){
            return .resources(0)
        }
        if ["磁盘变化","空间变化","看磁盘变化","查看磁盘变化","刚才的清理效果","复测空间","清理后空间又少了","清理后空间怎么又少了","空间又不够了","为什么刚清理完又满了"].contains(s){return .resources(1)}
        if matches(#"^(?:查|查找|看看|看下|复核|查看|检查|找找|找出|检查一下|查一下|有没有)?(?:旧运行包|历史运行包|旧版插件|旧插件|旧开发产物|旧版本|旧版开发插件|旧jar包|开发工具旧版本)(?:还有多少|占用|占多少空间|能清吗|有哪些)?$"#){return .resources(2)}
        if ["换个目录","换目录","自选目录","查工作目录","深查工作目录","选择工作目录","换目录继续查","查别的文件夹","继续检查其他目录","查自己的项目","查一下工作目录"].contains(s){return .resources(3)}
        return nil
    }
}
