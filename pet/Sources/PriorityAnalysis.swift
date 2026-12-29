import Foundation

/// Sort by actual exclusive bytes before projecting into the anonymous vocabulary.
/// Indices belong to a single page. Never interpret a model index as a row index.
struct PriorityPlan {
    struct Unit {
        let key:String
        let bytes:Int64
        let fact:CleanupQuestion.Fact
        private(set) var project:String?
    }
    let units:[Unit]
    let projection:AgentAnalysisPages
    var patterns:[CleanupQuestion.Fact]{projection.patterns}
    var mapping:[[String]]{projection.mapping}
    var pages:[Range<Int>]{projection.pages}
    let partial:Bool
    let smaller,merging:Bool
    let preference:CleanupQuestion.Preference
    var maximum:Double{Double(pages.count)*GoalAdvisor.cleanupReserveUSD}
    var bytes:Int64{units.reduce(0){GoalMath.add($0,$1.bytes)}}
    var summary:String{
        (units.first?.project==nil ? "按独占空间从大到小，":"按项目独占总量从大到小，同项目先看大组。")+"\(units.count) 组 · "+WorkStudy.space(bytes)+"，自动分 \(pages.count) 批。"
        + (patterns.count<units.count ? "相同匿名特征合并分析。":"")
        + String(format:"本轮最多预留 $%.4f。",ceil(maximum*10000)/10000)
    }
    init?(_ input:[Unit],partial:Bool,merge:Bool=false,preference:CleanupQuestion.Preference = .space,smaller:Bool=false,preservingOrder:Bool=false){
        guard !input.isEmpty, input.count<=60000,
              input.allSatisfy({$0.bytes>0}) else{return nil}
        var projects=[String:(first:Int,bytes:Int64)]()
        for (index,entry) in input.enumerated(){
            guard let key=entry.project else{continue}
            let prior=projects[key]
            projects[key]=(prior?.first ?? index,GoalMath.add(prior?.bytes ?? 0,entry.bytes))
        }
        // Cache the project total and first ordinal before sorting. Neither
        // the folder nor the absolute ordinal is serialized into the prompt.
        var ordered=input.enumerated().map{index,unit in
            let project=unit.project.flatMap{projects[$0]}
            var fact=unit.fact
            if let project {
                fact.related=project.first
                fact.totalClass=CleanupQuestion.Size(project.bytes)
            }
            let key=(-(project?.bytes ?? unit.bytes),project?.first ?? index,-unit.bytes,index)
            return (key:key,unit:unit,fact:fact)
        }
        if !preservingOrder {ordered.sort{$0.key<$1.key}}
        let rows=ordered.map{($0.unit.key,$0.fact)}
        guard let projection=AgentAnalysisPages(rows,merge:merge,smaller:smaller) else{return nil}
        units=ordered.map(\.unit)
        self.projection=projection
        self.partial=partial;self.preference=preference;self.smaller=smaller;self.merging=merge
    }
    // Restrict the anonymous project totals as well as the group list. An empty
    // match must never silently fall back to all projects.
    func limited(to visible:Set<String>)->PriorityPlan?{
        let matched=units.filter{visible.contains($0.key)}
        if matched.isEmpty{return nil}
        if matched.count==units.count{return self}
        return PriorityPlan(matched,partial:true,merge:merging,preference:preference,smaller:smaller)
    }
    var reserveText:String{String(format:"最多预留 $%.4f",ceil(maximum*10000)/10000)}
    func confirmation(deep:Bool,connected:Bool)->String{
        let scope=deep ? "当前列表中的待分析组":"当前列表中的可评估组"
        let cost="\(pages.count) 批 · "+reserveText
        let detail=deep && units.count>1 ? "优先分析占用大的项目。":""
        let key=connected ? "":deep ? "\n使用本机加密保存的密钥。":"\n记住连接只用于主动分析。"
        return scope+" · "+WorkStudy.space(bytes)+"\n"+cost+"\n\n"+detail
            + "只发送匿名统计和核验标记，文件名、路径和内容留在本机。\n\n停止后，已发送的请求仍可能计费。"+key
    }
    func remaining(after picks:Set<String>,smaller:Bool=false)->PriorityPlan?{
        let rest=units.filter{!picks.contains($0.key)}
        return PriorityPlan(rest,partial:true,merge:merging,preference:preference,smaller:smaller)
    }
    func question(_ page:Int,gap:Bool)->CleanupQuestion{
        projection.question(page,preference,partial:partial,gap:gap)
    }
    func decode(page:Int,answer:[CleanupQuestion.Finding])->[PriorityChoice]?{
        projection.decode(page:page,answer:answer)
    }
}
struct PriorityChoice:Equatable{
    let id:String
    let page,rank:Int
    let call:CleanupQuestion.Call
}

extension PriorityAnalysis {
    var progress:String{
        "正在分析第 \(min(receipts.count+1,plan.pages.count)) / \(plan.pages.count) 批 · 已分析 \(picks.count) / \(plan.units.count) 组"
    }
    static func resumed(choices:Int,left:Int,history:[Evidence],problem:String)->String{
        let sent=history.filter(\.sent),known=sent.compactMap(\.usd)
        var s=problem+"DeepSeek 累计分析 \(choices) / \(choices+left) 组 · \(sent.count) 次请求"
        if !known.isEmpty{s+=String(format:" · 累计预估 $%.6f",known.reduce(0,+))}
        if known.count<sent.count{s+=" · \(sent.count-known.count) 次费用待核实"}
        if left>0{s+="。还有 \(left) 组使用本机建议。"}
        return s
    }
    var summary:String {
        let verified=receipts.filter{$0.accepted>0}.count
        let unknown=receipts.filter{$0.sent && $0.usd==nil}.count
        var cost=receipts.contains{$0.usd != nil} ? String(format:" · 预估 $%.6f",spent):""
        if unknown>0{cost+=" · \(unknown) 批费用待核实"}
        let uncovered=plan.units.count-picks.count
        let incomplete=uncovered>0 ? "。另 \(uncovered) 组仅用本机判断。":""
        let message=stopped ? "已停止。":(failure?.explanation ?? "")
        return message+"DeepSeek 已分析 \(picks.count) / \(plan.units.count) 组 · 采纳 \(verified) / \(plan.pages.count) 批"+cost+incomplete
    }
}
