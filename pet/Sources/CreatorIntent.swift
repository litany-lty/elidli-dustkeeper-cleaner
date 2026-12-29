import Foundation

/// Local disk requests only. Match the complete sentence before deciding what
/// to show. Never pass a verb, a claim of disuse, or an inferred origin to search.
extension PetIntent {
    private func full(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "^(?:" + pattern + ")$", options:.regularExpression) != nil
    }

    // Only a direct, unqualified stop changes the automation settings. Keep
    // punctuation until questions and quotations have been ruled out.
    var pausesCleanup:Bool {
        guard command.count<=48,!question else{return false}
        let s = command.filter { !"，,".contains($0) }.trimmingCharacters(in: CharacterSet(charactersIn:"啊呀吧哦啦～"))
        if full(s, #"(?:先别删(?:东西|文件|除)?|先不删|不要删(?:除|文件)?|别删|别动我的文件|不要动我的文件)(?:我?只想(?:看看|看一下|看一看|看下))?"#) {
            return true
        }
        let prefix = #"(?:我想要?|我要|我希望|麻烦你?)?(?:帮我|替我|给我)?(?:先)?"#
        let policy = #"(?:(?:全部|所有)的?)?自动(?:清理|删除)(?:功能)?"#
        let verb = #"(?:暂停|关闭|关掉|停掉|取消|停止|停用|关停)"#
        let all = "(?:都|全部|统统|全)?"
        return full(s, prefix + verb + policy + "(?:全部)?")
            || full(s, prefix + "(?:把|将)?" + policy + all + verb)
            || full(s, prefix + "(?:把|将)" + policy + all + "(?:关了|停了)")
            || full(s, #"(?:先)?(?:别|不要)(?:再)?自动(?:清理|删除)(?:文件)?了?"#)
    }

    var inspectionOnly:Bool {
        let s = command.filter { !"，,".contains($0) }
        return full(s, #"(?:我)?(?:有点)?(?:怕|担心)误删(?:文件)?(?:先)?(?:帮我|给我)?(?:先|只)?(?:看看|看一下|看下|看一看|检查一下|扫描一下)吧?"#)
            || full(s, #"只看(?:看)?(?:先)?(?:不|别|不要)删除?"#)
            || full(s, #"(?:先别|不要)删除?(?:先)?(?:帮我|给我)(?:看看|看一下|看下)"#)
    }

    // A quoted size describes the inventory. Only a distinct space request
    // after “目标模式” can set a new goal. No files or permissions are selected.
    var creatorGoal:CompanionRequest? {
        guard command.count <= 80,
              ["目标模式", "创作", "工作目录", "工作区", "工作文件夹"].contains(where: command.contains),
              !declined,
              command.range(of: #"[0-9][,，][0-9]"#, options: .regularExpression) == nil else { return nil }
        var s = command.lowercased().filter { !"，,".contains($0) }
        let preview = #"(?:先)?(?:别|不要|不)删除?(?:文件)?"#
        s = s.replacingOccurrences(of: "^" + preview + "|" + preview + "$", with: "", options: .regularExpression)
        let lead = #"(?:我想要?|我要|我希望|麻烦你?|请|可以|能不能|能否)?(?:先)?(?:帮我|给我|替我)?(?:只|先)?"#
        let savings = #"(?:看看|看下)?能(?:省|腾出?|释放)多少(?:空间)?"#
        let end = #"(?:吗|吧|呢)?"#
        let mode = #"(?:进入|切换到|打开|开启|启动|开始|用|继续|回到|查看|看看)?(?:创作|空间)?目标模式[:：]?"#
        if let prefix = s.range(of: "^" + lead + mode + "(?:\(preview))?", options: .regularExpression) {
            s.removeSubrange(prefix)
            if full(s, "(?:还差多少(?:空间)?|进度(?:怎么样了?)?)" + end) {return .careQuestion(.gap)}
            if full(s, "(?:\(savings))?" + end) {
                return .creatorGoal(nil)
            }
            if let plan = CareRequest.parse(s), plan.goal != .explore {
                return .creatorGoal(plan.goal)
            }
        }

        let amount = #"(?:大?约|共|一共)?[0-9]{1,7}(?:\.[0-9]{1,3})?个?[kmgt]i?b?多?的?"#
        let scope = #"(?:ai)?(?:创作(?:相关的?|的)?(?:文件|工作区|工作目录|素材|项目)|创作相关|工作目录|工作区|工作文件夹)"#
        let subject = #"(?:这批|那批|这些|那些|这|那|我的|剩下的?)?"#
            + "(?:\(amount)\(scope)|\(scope)(?:(?:占用?了?|有|这|的)?\(amount))?)"
        let view = #"(?:找出|找找|找一下|查找|搜索|看看|看一下|看下|查看|查一下|查查|列出|找|查)?"#
        let depth = #"(?:再|继续)?(?:深入|仔细|进一步|深度)?(?:判断|复核|检查|分析|核对)(?:一下|一遍|下)?"#
        let which = #"(?:还?有)?哪些(?:文件|副本)?(?:是?真的?|是|确实)?(?:没用|没有用|用不到|无用|多余|重复|(?:可以|能)(?:安全)?(?:删除?|删掉|清理|清掉))(?:了|的)?"#
        let duplicates = #"(?:的|有没有|有哪些|有)?重复的?(?:副本|文件)"#
        let within = #"(?:里面|里|中|下)?"#
        let ask = #"(?:还)?(?:能否|能不能|可以|能)?"# + depth
        let question = "(?:\(which)|\(duplicates)|\(savings))"
        if full(s, lead + view + subject + within + "(?:\(question)|\(ask)(?:\(which))?)" + end)
            || full(s, lead + depth + subject + within + question + "?" + end)
            || full(s, lead + "(?:把|将)" + subject + within + duplicates + "(?:找出来|列出来)" + end) {
            return .creatorGoal(nil)
        }
        return nil
    }

    var creatorInventory:CompanionRequest? {
        guard command.count <= 80, ["模型", "视频", "渲染缓存", "工作区", "comfyui"].contains(where:command.lowercased().contains) else { return nil }
        var s = command.lowercased().filter { !"，,".contains($0) }
        // A no-delete qualifier on a particular search applies to that search.
        for phrase in ["先别删除", "先别删", "不要删除", "不删除"] {
            if s.hasPrefix(phrase) { s.removeFirst(phrase.count) }
            if s.hasSuffix(phrase) { s.removeLast(phrase.count) }
        }
        let lead = #"^(?:我想|麻烦|请|可以|能不能)?(?:先)?(?:帮我|给我|替我)?(?:只|先)?"#
        let view = #"(?:找一下|找一找|找出|找找|查找|搜索|查看|看一下|看一看|看看|看下|查一下|查查|检查一下|检查|盘点|整理一下|整理|列出来?|列一下|显示|打开|找|看|查)?"#
        let subject = #"(?:把|将)?(?:我的?)?(?:本机的?|电脑[里上]的?)?(?:哪些|有哪些|有没有|有|那些|所有的?|全部的?)?"#
        s = s.replacingOccurrences(of:lead + view + subject, with:"", options:.regularExpression)

        let amount = #"占(?:用|据)?了?(?:多少|多大)(?:(?:磁盘|硬盘|存储)?空间)?|有多大|有多少(?:个)?"#
        let list = #"在哪(?:里|儿)?|列出来?|列一下|列给我|有哪些|都有哪些"#
        let duplicate = #"里?(?:有哪些|哪些|有没有|有)?(?:是)?(?:下载)?重复(?:的|了)?"#
        let cleanup = #"里?(?:有哪些|哪些)?(?:能|可以)(?:安全)?(?:删除?|删掉|清理|清掉)"#
        var suffix = amount + "|" + list
        if s.contains("模型") { suffix += "|" + duplicate }
        if s.contains("渲染缓存") { suffix += "|" + cleanup }
        let tail = "(?:一共|总共|分别|目前|现在)?(?:" + suffix + ")?(?:吧|吗|呢)?$"
        s = s.replacingOccurrences(of:tail, with:"", options:.regularExpression)

        let source = #"(?:comfyui|blender|ollama)(?:里|中)?的?"#
        let app = s.contains("comfyui") ? "ComfyUI" : s.contains("blender") ? "Blender" : s.contains("ollama") ? "Ollama" : ""
        let when = #"(?:(?:最近|刚刚|刚才|刚|最新|今天|之前)的?)?"#
        let model = #"(?:ai)?大?模型(?:文件|副本)?"#
        let downloads = #"(?:重复(?:下载)?的?|下载重复的?|下载了多次的|相同的|下载的|本地的?)?"#
        if full(s, "(?:\(source))?(?:哪些)?" + when + downloads + model) ||
            full(s, downloads + source + model) {
            let repeated = command.contains("重复") || command.contains("相同的") || command.contains("下载了多次")
            return .findFiles(repeated ? .duplicates : .models, app)
        }

        // Require the relative clause “生成的”. A bare “生成视频” asks to
        // create a video and must not start a disk inspection.
        let video = #"(?:(?:ai)?(?:生成|渲染|导出|输出|制作|下载)(?:出来)?的)?(?:ai)?视频(?:文件|成片)?"#
        if full(s, "(?:\(source))?" + when + video) || full(s, when + "(?:用)?" + source + video) {
            return .findFiles(.videos, app)
        }
        if full(s, "(?:\(source))?(?:哪些)?(?:能删的|可以删的|可清理的|没用的|用不到的)?渲染缓存(?:文件)?") {
            return .findFiles(.renderCaches, app)
        }
        let unused = #"(?:没用的|用不到的|不用的|没用到的|用不上的|不再使用的|旧的?)?"#
        let workspace = #"(?:临时文件夹?|临时(?:工作)?目录|工作区|工作目录|缓存|缓存文件|输出目录|目录)"#
        if full(s, unused + "comfyui(?:里|中)?的?" + unused + workspace) {
            return .findFiles(.creative, "ComfyUI")
        }
        if full(s, "(?:ai)?创作工作区") { return .findFiles(.creative, "") }
        return nil
    }
}
