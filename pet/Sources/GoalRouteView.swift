import SwiftUI

struct GoalRouteView:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var meter:ResourceMonitor
    let offer:ReserveOffer
    let ink:Color
    let openMemory,openUsage:()->Void
    let recheck:Bool
    let comparison:GoalRecheck.Result?
    let measure,clear:()->Void
    private var disk:DiskReading?{model.diskPulse.current}
    private var needsRecheck:Bool {
        if case .done?=comparison{return false}
        return state.memoryRebounded
    }
    private var firstCheck:ResourceGuidance.GoalHint? {
        guard !state.protectServices,!state.held.keys.contains(where:{$0.hasPrefix("task:")}),
              state.services.isEmpty,!needsRecheck else{return nil}
        return meter.goalHint
    }

    var body:some View {
        VStack(alignment:.leading,spacing:11){
            if let outlook=GoalOutlook(disk,model.goalMode.session,ceiling:offer.bytes){
                diskLine(outlook)
            }else if model.goalMode.session != nil{
                Text("磁盘读数或目标已失效，请重新核实。")
            }
            if let g=state.goal {
                if model.goalMode.session != nil{Divider()}
                memoryLine(g)
            }
            if let comparison{
                ReviewRow(Text(comparison.label).monospacedDigit().fixedSize(horizontal:false,vertical:true),
                    Button(recheck ? "停止复测":"收起",action:clear).buttonStyle(.link), alignment: .firstTextBaseline).font(.callout)
                if case .done=comparison {
                    Text("这是同一时段整机的变化。其他任务也会影响读数，持续达标另行计时。")
                        .reviewNote(.caption)
                }
            }
        }.padding(.vertical,3)
    }

    @ViewBuilder private func diskLine(_ outlook:GoalOutlook)->some View{
        let cache=state.currentCache(model),work=state.currentCopies(model)
        let limited=state.scope != nil || state.protectFiles || state.stage
        VStack(alignment:.leading,spacing:5){
            HStack(alignment:.firstTextBaseline){
                if outlook.gap==0 {
                    Label("磁盘已到目标，停止追加处理",systemImage:"checkmark.circle")
                }else if state.protectFiles{
                    Label("文件处理已暂停",systemImage:"hand.raised")
                }else if !cache && !work{
                    Label("需要检查可选项目",systemImage:"magnifyingglass")
                }else if state.stage{
                    Label("正在查看阶段方案",systemImage:"flag")
                }else if outlook.uncovered>0{
                    Label(limited ? "当前筛选仍有缺口":"仅靠缓存和副本达不到目标",systemImage:"internaldrive")
                }else{
                    Label("有机会达到磁盘目标",systemImage:"internaldrive")
                }
                Spacer(minLength:6)
                if outlook.gap>0,offer.bytes>0,!state.stage{
                    Text("覆盖缺口 "+outlook.coverage).foregroundStyle(ink).monospacedDigit()
                }
            }.fontWeight(.semibold)
            if outlook.gap>0 && !state.protectFiles && !state.stage{
                if cache || work{
                    let benefit=offer.bytes>0 ? offer.summary+"，最多 "+Fmt.bytes(offer.bytes)+"。":""
                    Text(benefit+outlook.conclusion+(cache && work ? "":cache ? " 工作副本待核实。":" 缓存待核实。"))
                        .monospacedDigit().fixedSize(horizontal:false,vertical:true)
                }else{
                    Text("尚无有效清单。检查时只读取占用和使用情况，文件处理需单独确认。").foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
            if outlook.gap>0,!state.protectFiles,!state.stage {
                if let report=state.inventory(model){
                    archiveLine(report,outlook)
                }else if let message=state.usageNote {
                    Text(message).reviewNote()
                }
            }
        }
    }

    @ViewBuilder private func archiveLine(_ report:GoalUsageReport,_ outlook:GoalOutlook)->some View{
        let summary=report.archiveSummary(excluding:{state.denyFiles([$0.url.path])})
        let short=outlook.uncovered>0 && outlook.gap>summary.bytes && outlook.needsInventory
        HStack(alignment:.firstTextBaseline,spacing:12){
            Label(summary.label,systemImage:"folder")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:2)
            if !report.rows.isEmpty {
                Button("看大户与迁移试算…",action:openUsage).buttonStyle(.link).fixedSize()
            }
            if !state.pausesUnattended && (short || report.rows.isEmpty) {
                Button("查其他目录…"){model.onResources?(3)}.buttonStyle(.link).fixedSize()
            }
        }.font(.callout).padding(.top,3)
        if short && state.scope==nil && !state.pausesUnattended && state.renderChoices(model).isEmpty {
            Text(summary.bytes>0 ? "仅迁移这些目录也不够。可继续检查其他大项目，归档前先核对依赖和备份。" : "建议另选一个占用大的工作目录，检查大文件和相同副本。")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func memoryTitle(_ g:MemoryGoal)->String{
        switch state.status{
        case .waiting:return "等工作结束再复测"
        case .unavailable:return "内存读数待核实"
        case .short:
            if state.protectServices{return "已保留运行中的服务"}
            if meter.partial{return "进程未读全，先保留"}
            if !state.services.isEmpty && state.services.contains(where:{state.held[$0.id]==nil}){return "仅复核一个空闲服务，再看余量"}
            if needsRecheck{return "内存余量又下降了，先复测"}
            return firstCheck?.title ?? (meter.current?.elevated==true ? "让高负载任务错峰运行":"让大任务逐个完成，再看余量")
        case .border:return "接近目标，暂停退出建议"
        case .observing:return "已达到读数，正在确认能否保持"
        case .stable:return "内存已持续达到目标"
        }
    }
    private func memoryLine(_ g:MemoryGoal)->some View{
        VStack(alignment:.leading,spacing:6){
            HStack(alignment:.firstTextBaseline){
                Label(memoryTitle(g),systemImage:"memorychip").fontWeight(.semibold).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:6)
                Button("看内存负载",action:openMemory).buttonStyle(.link).fixedSize()
                if !g.waitForWork{
                    Button(recheck ? "复测中…":"复测 30 秒",action:measure)
                        .disabled(recheck || !model.canAct || meter.current?.reserve==nil).fixedSize()
                }
            }
            if state.status != .unavailable,let range=g.recentRange(meter.readings,at:Date()){
                Text(range).font(.callout).foregroundStyle(ink).monospacedDigit().fixedSize(horizontal:false,vertical:true)
            }
            if case .short=state.status{
                Text(firstCheck?.detail ?? meter.advice).fixedSize(horizontal:false,vertical:true)
                    .reviewNote()
            }else if state.status == .border,let m=meter.current,let target=g.target,let r=m.reserve{
                Text(border(m,r,target)).reviewExplanation()
            }else if case .observing(let t)=state.status{
                ProgressView(value:Double(t),total:Double(g.duration))
                    .accessibilityLabel("稳定时间 \(t) 秒，共需 \(g.duration) 秒")
                Text("还需连续保持 \(max(0,g.duration-t)) 秒，压力升高或大量换出会重新计时。").reviewNote()
            }
        }
    }
    private func border(_ m:MemoryReading,_ range:MemoryReserve,_ target:Int64)->String{
        if range.upper<target{return "估计还差 "+GoalMath.short(target-range.upper)+"，已在测量缓冲范围内。"}
        if m.elevated{return "读数已接近或超过设定值，内存压力还没有回落。"}
        if range.lower<target{return "可回收量有波动，保守估计仍低于目标。"}
        return "读数已到目标。为避免短时波动，保守估计达到 "+GoalMath.gib(GoalMath.add(target,m.reserveBand))+" 后开始稳定计时。"
    }
}
