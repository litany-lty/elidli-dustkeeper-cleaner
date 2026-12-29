import Foundation

/// Parsing produces a preview only. Original utterances never enter the
/// advisor, its prompts, or its request context.
struct GoalQuestion:Equatable {
    var disk:Int?
    var memory:Int?
    var absolute:CareGoal?
    var wait=false
    var analyze=false
    var holdWork=false
    var protectUnknown=false
    var archiveOnly=false
    var resetService=false
    var readingOnly=false
    var wantGuard=false
    var stopGuard=false
    var hasAmounts:Bool{disk != nil || memory != nil || absolute != nil}

    static func resolve(_ text:String)->CompanionRequest?{PetIntent(text).goalRequest}
}

extension PetIntent {
    var goalRequest:CompanionRequest?{
        var s=text.lowercased().filter{!$0.isWhitespace}
            .replacingOccurrences(of:"％",with:"%")
            .replacingOccurrences(of:"一半",with:"50%")
        // Recognise common spoken reserves without treating bare "30" or
        // percentages of CPU/application usage as a free-space target.
        if s.contains("成") || s.contains("百分之"){
            for (i,c) in ["一","二","三","四","五","六","七","八","九"].enumerated(){
                let tens=(i==0 ? "":c)+"十"
                s=s.replacingOccurrences(of:"百分之"+tens+"(?![一二三四五六七八九点0-9])",with:"\((i+1)*10)%",options:.regularExpression)
                    .replacingOccurrences(of:"(?<![一二三四五六七八九十])"+c+"成(?![一二三四五六七八九0-9])",with:"\((i+1)*10)%",options:.regularExpression)
            }
        }
        s=s.replacingOccurrences(of:#"双([0-9]{1,3})(?:%|(?=目标|达标|可行|怎么|够|，|。|？|$))"#,
                                 with:"双目标$1%",options:.regularExpression)
        func has(_ words:String...)->Bool{words.contains(where:s.contains)}
        func matches(_ regex:String)->Bool{s.range(of:regex,options:.regularExpression) != nil}
        let disk=has("硬盘","磁盘","盘符","可用空间","磁碟","硬碟")
        let memory=has("内存") || matches(#"(?<![a-z])ram(?![a-z])"#)
        let both=has("双目标","两边","各留","都留","两个目标","两项都要") || disk && memory
        let watching=has("持续守护","自动守护","目标守护","守住目标","守住余量","边写边清","边生成边清","一边生成一边清","保持在目标","维持在目标","守住磁盘","守住双目标","守得住","能守住","守不住","能不能守住","守住这条线") ||
            matches(#"守住(?:至少)?[0-9]{1,3}%"#) ||
            ((disk || memory || both) && has("保持","维持","边清边","追不上","跟不上","守住","写入速度"))
        if watching,local,!question,
           matches(#"(?:先别删|别删文件|不要删除|先别动文件|不要动文件|不许删|先不要删|只看别删)"#){
            return .cleanupDeclined
        }
        if PetIntent.localOnly(text) {
            return .localInfo("这次仅用本机信息，未联网。打开「清理空间」可以看本机建议。")
        }
        if !disk && !memory && !watching && !has("清理","缓存","余量","腾出","进程","回收","双目标") &&
            (has("旅游","旅行","机票","酒店","买房","职业规划","股票","职业目标","人生目标","学习目标","销售目标","减肥目标","目标客户","目标价","盈利目标","目标用户","发展目标","目标学校","个人目标","目标分数","健身目标") ||
             matches(#"^(?:请|请你|帮我|你帮我|那|再)*(?:分析一下原因|帮忙分析下原因|分析原因)[？?。！!]*$"#)){return nil}
        let focus=watching || both || disk || memory || has("空间","目标","清理","交换区","换页","进程","编译服务","腾出","缓存","副本","模拟器","电脑又卡","gradle")
        let compare=has("你建议我先清哪个","建议先清哪","先清哪个","先清什么","先关哪个","两种选法","分析一下原因","为什么建议保留","分析取舍","比较方案","对比方案","先做哪个","先选哪个","哪个方案","怎么选更","两种方案","少打扰和少操作","怎么取舍","取舍建议","对比一下方案","比较一下方案","先做哪一步","两套方案","哪种方案","哪种更省事","哪种影响小","哪些值得清","怎么又反弹","先动哪一项","先处理哪一项","能同时达标")
        let ask=compare || watching && has("能守住","守不住","能不能","守得住","跟不上","追不上","怎么","如何","为什么","还能撑","来得及","可以吗") || focus && has("分析","比较","对比","为啥","为什么","原因","反弹","可行","能达到","能达标","达得到","优先","冲突","取舍","怎么选","选哪个","先清哪","该先","先关哪个","哪些该留","哪个最值","划算","利弊","代价","值不值","有什么影响","刚清完又","又少了","又满了","怎么又","能不能留","留得下","还有没有办法","可能吗","合适吗","怎么分配","推荐方案","风险大","怎么办","现实吗","够不够","能做到","能实现","怎么排","先处理","怎么安排","有希望吗","为何","划得来","建议怎么","更稳妥","怎么达到","怎么才能","怎样达到","怎样才能","如何才能","怎么去把","如何达到","怎么做才能","怎么留","怎么腾","怎么降","怎样降","如何降","怎么把","如何把","怎么做到","还要怎么","还有哪些办法")
        let number=s.contains("%")
        let veto=has("别分析","不要分析","不用分析","不许分析","别比较","不联网","不要联网","只在本机","本地分析","不要思考","先别打开")
        let restart=has("构建又开始","构建重启了","构建重新开始","还在测试","编译又开始了","测试还没结束","别关模拟器")
        if has("别动文件","别动原件","别动我的文件","不要动文件") && has("看看","能清多少","先扫","查一下") && !ask && !number{return nil}
        let protect=matches(#"(?:别打断|不要打断|不要动|别动|不准动|不能碰|保护好).+"#)
        let archive=has("愿意归档","只归档","可以归档") && has("不删","别删","保留","原件")
        let explicit=has("双目标","磁盘与内存","内存和磁盘","磁盘和内存")
        let askingPercent=number && (focus || has("留","余量","目标","达到"))
        if !watching && !explicit && !ask && !askingPercent && !restart && !archive && !protect &&
           !(memory && has("还差多少","还剩多少","余量有多少","余量多少","还有多少")){return nil}
        if origin == .reported{return Self.reported}
        if !local || veto || declined{
            if ask || explicit || askingPercent{return .localInfo("这次仅用本机信息，未联网。可以直接说「打开双目标」查看本机余量。")}
            return nil
        }
        if has("别乱跑","别动了","不要动了","别动一下","别动位置","别动来动去","别动啦","别动哦") && !focus{return nil}
        if has("别停","不要停止","不用停止","不要结束","不要取消","别取消") && !ask && !number{return nil}
        var q=GoalQuestion()
        q.analyze=ask
        q.wantGuard=watching
        q.wait=has("等收工","收工后","等工作结束","工作结束后","忙完再","等测试结束","等这批工作结束","任务结束后")
        q.resetService=restart
        q.holdWork=restart || protect && has("测试","构建","模拟器","编译","进程","服务","模型","工作")
        let fileVeto=s.split(whereSeparator:{"，。；,;".contains($0)}).contains{part in
            let a=String(part)
            let noTouch=["不要动","别动","不能碰","不准动","保护好"].contains(where:a.contains)
            return noTouch && (["文件","项目","原件","目录","作品"].contains(where:a.contains) ||
                !["测试","构建","模拟器","编译","进程","服务","运行"].contains(where:a.contains))
        }
        q.protectUnknown=protect && (!q.holdWork || fileVeto)
        q.archiveOnly=archive
        q.readingOnly=memory && !ask && !number && has("还差多少","还剩多少","余量多少","余量有多少","还有多少")
        // GB / GiB quantities always describe a disk goal. Do not silently
        // assign the other percentage to both resources on ambiguous input.
        let amountPattern = #"(?<![0-9.\-])[0-9]{1,7}(?:\.[0-9]{1,3})?(?:gib|gb|g|mib|mb)(?![a-z])"#
        if (ask || explicit || number || protect || restart) && matches(amountPattern){
            let reject=CompanionRequest.localInfo("请分别说「磁盘再腾 50 GB」或「磁盘留足 50 GB」，内存用百分比表示。未改目标。")
            let pieces=s.split(whereSeparator:{"，。；,;".contains($0)}).map(String.init)
            let amounts=pieces.filter{$0.range(of:amountPattern,options:.regularExpression) != nil}
            guard amounts.count==1,let clause=amounts.first,
                  let r=clause.range(of:amountPattern,options:.regularExpression),
                  clause[r.upperBound...].range(of:amountPattern,options:.regularExpression)==nil,
                  let n=CareRequest.quantity(String(clause[r])) else{return reject}
            let prefix=String(clause[..<r.lowerBound])
            let lastRAM=prefix.range(of:#"内存|ram"#,options:[.regularExpression,.backwards])?.lowerBound
            let lastDisk=prefix.range(of:#"硬盘|磁盘|盘符|可用空间|磁碟|硬碟|腾"#,options:[.regularExpression,.backwards])?.lowerBound
            if let lastRAM,lastDisk.map({lastRAM>$0}) ?? true{return reject}
            guard let verb=prefix.range(of:#"(?:再腾出?|腾出?|留足|预留|留|保留|空出)(?:至少|到|出)?$"#,options:.regularExpression) else {
                return number ? reject:.joint(q)
            }
            if !disk && memory && !prefix[verb].contains("腾") && !prefix[verb].contains("空"){return reject}
            if number && !memory{return reject}
            q.absolute=prefix[verb].contains("腾") || prefix[verb].contains("空") ? .gain(n):.floor(n)
        }
        if number{
            if has("cpu","gpu","电量","占用率","使用率","占用降","已用降","占用不超","占用保持") || (has("降到","降至") && !has("可用","空闲","剩余","还剩","预留","余量")){
                return .localInfo("目标按可用比例设置。请说「磁盘和内存各留 30%」这样的余量，原目标未改。")
            }
            let invalid=CompanionRequest.localInfo("请分别说想留的比例，例如「磁盘留 10%，内存留 30%」。每项可设 1% 到 100%。")
            let matcher=try! NSRegularExpression(pattern:#"(?<![.0-9-])([0-9]{1,3})%"#)
            let values=matcher.matches(in:s,range:NSRange(s.startIndex...,in:s)).compactMap{m in
                Range(m.range(at:1),in:s).flatMap{Int(s[$0])}
            }
            guard values.allSatisfy({(1...100).contains($0)}),values.count<=(q.absolute == nil ? 2:1),
                  values.count==s.filter({$0=="%"}).count else{return invalid}
            if values.count==2,disk && memory{
                let mem=s.range(of:#"内存|ram"#,options:.regularExpression)!.lowerBound
                let vol=s.range(of:#"硬盘|磁盘|盘符|可用空间|磁碟|硬碟"#,options:.regularExpression)!.lowerBound
                let between=s[min(mem,vol)..<max(mem,vol)]
                if values[0] != values[1] && !between.contains("%"){return invalid}
                q.memory=mem<vol ? values[0]:values[1];q.disk=mem<vol ? values[1]:values[0]
            }else if let pct=values.first,values.count==1{
                if q.absolute != nil{q.memory=pct}
                else if both{q.memory=pct;q.disk=pct}
                else if memory{q.memory=pct}
                else if disk || has("留","可用空间","守住"){q.disk=pct}
                else{return invalid}
            }else{return invalid}
        }
        return .joint(q)
    }
}

extension GoalWorkspace {
    func statusText(_ model:AppModel)->String{
        let r=DiskReading.current()
        if let r{model.diskPulse.record(r)}
        model.resources.record(MemoryReading.current(disk:r))
        if editing{return "按尚未确认的草稿，"+draftAnswer(model)}
        var parts=[String]()
        if let value=remaining(r,model.goalMode.session){parts.append(value>0 ? "磁盘还差 "+GoalMath.short(value)+"。":"磁盘读数已达标。")}
        if let reading=model.resources.current,let room=reading.reserve{
            parts.append("内存余量估计 "+GoalMath.gib(room.upper)+"。")
            if let goal{parts.append(goal.progress(model.resources.readings,at:Date()).label+"。")}
        }
        return parts.isEmpty ? "正在读取本机余量。":parts.joined()
    }
    func present(_ q:GoalQuestion,model:AppModel,reply:@escaping(String)->Void)->String{
        if q.stopGuard{
            let active=model.keeper.enabled || model.keeper.running
            model.stopKeeper()
            if model.keeper.running{return "已请求停手，已完成的部分会写进回执。其他清理规则独立运行。"}
            return active ? "已停止本轮自动守护，只监测余量。其他规则未改。":"本轮自动守护未开启。其他规则未改。"
        }
        page=0
        if q.resetService || q.holdWork || q.protectUnknown || q.archiveOnly{
            model.resources.cancel()
            if q.holdWork{model.resources.suspendServiceReview()}
            if q.protectUnknown || q.archiveOnly{model.clearCleanupSelections();model.stopGoalWork()}
            model.safetyGeneration += 1
            if q.holdWork{protectServices=true}
            if q.protectUnknown || q.archiveOnly{protectFiles=true}
            if q.holdWork{
                for task in services{keep(task,model)}
                explanation="已暂停本轮服务退出建议。测试和构建继续运行。"
            }
            if q.protectUnknown{
                explanation="已暂停本轮文件处理。名字可能重复，请在「长期保护」里选准文件或目录。"
            }
            if q.archiveOnly{explanation="已暂停本轮文件处理。归档须先确认备份，本轮不动原件。"}
        }
        if q.readingOnly{return (q.holdWork || q.protectUnknown ? (explanation ?? ""):"")+statusText(model)}
        let r=DiskReading.current()
        if let r{model.diskPulse.record(r)}
        model.resources.record(MemoryReading.current(disk:r))
        let newSession=model.goalMode.session==nil && goal==nil
        if q.hasAmounts || newSession{
            if !model.canAct{return "本轮正在进行。请先叫停或等回执，再调整目标。"}
            let warning=explanation
            let existingDraft=editing
            if !existingDraft{edit(model:model)}
            if newSession && !existingDraft && q.hasAmounts {
                if q.disk==nil && q.absolute==nil{draft.kind = .off}
                if q.memory==nil{draft.useMemory=false}
            }
            if let pct=q.disk{draft.kind = .percent;draft.diskPercent=pct}
            if let pct=q.memory{draft.useMemory=true;draft.memoryPercent=pct}
            if let absolute=q.absolute{
                switch absolute{
                case .floor(let n):draft.kind = .floor;draft.diskGB=NSDecimalNumber(decimal:Decimal(n)/1_000_000_000).stringValue
                case .gain(let n):draft.kind = .gain;draft.diskGB=NSDecimalNumber(decimal:Decimal(n)/1_000_000_000).stringValue
                default:break
                }
            }
            if q.wait || q.holdWork {draft.wait=true}
            explanation=warning
        }
        sample(r,model:model)
        model.onGoal?(nil,false)
        let message=explanation ?? (q.hasAmounts ? "余量已填好，请核对后点「设定并检查」或「开始观察」。还没清理文件或退出进程。":explain(model))
        var guide=""
        if q.wantGuard{
            let recent=model.waterline()
            let detail=editing ? "请先核对余量目标。":(recent.map{$0.balance+"。"+($0.trend ?? "")} ?? "请先设定磁盘余量目标。")
            guide=detail+(model.keeper.enabled ? "本轮自动守护已开启，可随时说「停止守护」。":"自动守护需要你在「持续守护」里单独确认。")
        }
        if q.analyze{
            analyze(model,reply:reply)
            return (editing ? draftAnswer(model):message)+guide+(thinking ? " 正在用 Flash 分析取舍。":" "+(advice ?? "仅本机建议。"))
        }
        return q.wantGuard ? (q.hasAmounts ? message:"")+guide:message
    }
    func draftAnswer(_ model:AppModel)->String{
        var parts=[String]()
        if let r=model.diskPulse.current,let target=draft.diskGoal(r){
            parts.append(target.gap(r.free)>0 ? "磁盘还差 "+GoalMath.short(target.gap(r.free))+"。":"磁盘读数已够用。")
        }
        if draft.useMemory,let ram=model.resources.current,let amount=ram.reserve?.upper,let goal=GoalMath.required(ram.memory,draft.memoryPercent){
            parts.append(amount<goal ? "内存估计还差 "+GoalMath.short(goal-amount)+"。":"内存还需观察是否稳定。")
        }
        if let r=model.diskPulse.current,let target=draft.diskGoal(r),target.gap(r.free) >= 1<<30{
            parts.append("先检查缓存和相同副本。若填不满缺口，再核对工作区占用，估算异盘归档能补多少。")
        }else{parts.append("未核实的候选不计收益。")}
        if draft.useMemory,let sample=model.resources.current,sample.elevated{
            parts.append("内存压力偏高，先保存工作，等大任务结束后再测。")
        }
        return parts.joined()
    }
}

