import SwiftUI

struct SpaceCareView:View {
    let model:AppModel
    var body:some View{
        CacheWorkspace(model:model,guide:model.cleanupCoach,protection:model.objectives,route:nil)
    }
}

extension CacheWorkspace {
    private var question:Bool {
        switch care.request.question{
        case .deeperStored,.lostKeeper,.storedVerdict,.oldUpdates:return true
        default:return false
        }
    }
    @ViewBuilder var careHeader:some View{
        VStack(alignment:.leading,spacing:4){
            Text("空间管家").font(.title2.bold())
            if let p=care.plan{
                let time=p.report.scanned_at.formatted(date:.omitted,time:.shortened)
                Text("\(time) · "+(p.coverageHint ?? "本机检查")+(care.request.readOnly ? " · 只查看":"")).foregroundStyle(.secondary)
            }
        }
        Spacer()
        Button("资源体检…"){model.onResources?(0)}.buttonStyle(.link)
        if let p=care.plan {
            Button{
                let scope="本机复核暂存、临时目录、常用缓存和指定网页与代码缓存。文稿只查本机索引命中的同大小视频。仅确认通过复核的可再生缓存。"
                model.alert("检查范围",([scope]+[p.coverageHint].compactMap{$0}+p.report.notes).joined(separator:"\n\n"))
            } label:{Image(systemName:"info.circle")}.buttonStyle(.borderless).accessibilityLabel("检查范围")
        }
        if care.phase == .idle{
            Button("目标模式…"){model.onGoal?(nil,false)}.disabled(!model.canAct).help("查看可用空间目标，深查创作工作副本")
            Button("重新检查"){model.refreshCareDraft()}.controlSize(.large).disabled(!model.canAct)
        }
    }
    @ViewBuilder var lastResult:some View{
        if let last=care.last{
            ReviewRow(Text(last).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)){
                if !care.lastDetails.isEmpty{
                    Button("未完成的项目"){model.alert("保留原因",care.lastDetails.joined(separator:"\n\n"))}.buttonStyle(.link)
                }
            }.padding(.horizontal,20).padding(.vertical,9).background(wash)
        }
        if let failure=care.failure{
            Text(failure).foregroundStyle(.orange).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.bottom,12)
        }
    }
    @ViewBuilder var progress:some View{
        switch care.phase{
        case .idle:EmptyList(icon:"clock",text:care.failure==nil ? "清单需要更新，请重新检查":"可随时重新检查")
        case .checking:InspectionView(model:model)
        default:
            VStack(spacing:15){
                ProgressView()
                Text(care.phase == .applying ? "正在逐项复核，处理已确认的缓存…" :
                    care.phase == .checkingAgain ? "正在复查可用空间和剩余项目…" : "正在核对缓存、文件副本和进程占用…")
                if care.phase == .applying{StopCachesButton(model:model)}
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    @ViewBuilder func overview(_ plan:CarePlan)->some View{
        if question{
            let report=plan.report
            VStack(alignment:.leading,spacing:8){
                if care.request.question == .deeperStored {
                    let copies=report.matchingCopies("")
                    ReviewRow(Text(report.depthHeading).font(.title3.bold()).foregroundStyle(ink)){
                        if !copies.isEmpty{
                            Button("看副本依据"){model.onCareDetail?(.priority,EvidenceFilter(items:copies))}.buttonStyle(.link).disabled(!model.canAct)
                        }
                    }
                    DepthStrip(report:report,ink:ink)
                    if !report.depthItems.isEmpty{
                        let due=report.depthAutoCandidates.prefix(2).map{
                            ($0.earliest?.formatted(.dateTime.month().day()) ?? "待定")+"  "+$0.label
                        }
                        HStack{
                            if !due.isEmpty{Label("最早复核 "+due.joined(separator:"　"),systemImage:"calendar").lineLimit(1)}
                            Spacer()
                            Button("判断说明"){showDepthPolicy.toggle()}.buttonStyle(.link)
                                .popover(isPresented:$showDepthPolicy){
                                    ReviewLabel(Text("复核依据与计划").font(.headline),
                                        Text(report.depthBreakdown+"\n\n"+report.depthAutomation),spacing:10)
                                        .textSelection(.enabled).frame(width:330).fixedSize(horizontal:false,vertical:true).padding(18)
                                }
                        }.font(.callout)
                    }
                }else if let q=care.request.question{Text(report.verdictAnswer(q)).font(.headline)}
                if care.request.includeUpdates{Text(model.status?.update_observation?.line ?? "旧更新观察情况可在设置中查看。").reviewExplanation()}
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.vertical,12)
        }else{
            let visible=care.webOnly30 ? CarePlan(report:plan.report,choices:care.olderWeb,deferred:[],
                free_bytes:plan.free_bytes,expires_at:plan.expires_at):plan
            target(visible)
        }
        Divider()
    }
    private func target(_ plan: CarePlan) -> some View {
        let choices: [CareGoal] = [.explore,.gain(1_000_000_000),.gain(5_000_000_000),.floor(20_000_000_000)]
        let presets = choices.contains(care.request.goal) ? choices : choices + [care.request.goal]
        return VStack(alignment:.leading,spacing:12) {
            HStack(alignment:.center,spacing:14) {
                PetPortrait(pose:"search").frame(width:62,height:62)
                ReviewLabel(Text("检查时可用").reviewNote(),
                    Text(Fmt.bytes(plan.free_bytes)).font(.system(size:26,weight:.semibold,design:.rounded))
                        .monospacedDigit().foregroundStyle(ink)).frame(minWidth:130,alignment:.leading)
                Divider().frame(height:40)
                let limit=care.target>0 ? "可用空间达到 \(Fmt.bytes(care.target)) 即停止":"实际释放量可能更少。"
                ReviewLabel(Text(plan.headline(target:care.target)).font(.headline),
                    Text((care.webOnly30 ? "仅满 30 天的网页缓存。":"")+limit).reviewNote(),spacing:5)
                    .fixedSize(horizontal:false,vertical:true)
                Spacer()
                Picker("空间目标",selection:Binding(get:{care.request.goal},set:{model.care.select($0)})) {
                    ForEach(presets,id:\.self) { goal in Text(goal.label).tag(goal) }
                }.labelsHidden().frame(width:156).accessibilityLabel("空间目标").disabled(!model.canAct)
            }
            if care.target > plan.free_bytes {
                let gap = care.target-plan.free_bytes
                ProgressView(value:Double(min(gap,plan.suggestedBytes)),total:Double(gap))
                    .tint(ink).accessibilityLabel("建议范围能覆盖的差额")
                if gap>plan.suggestedBytes {
                    ReviewRow(Text("缓存不足以达标，继续查占用").reviewNote()) {
                        Button("AI 模型") {model.onCreatorInventory?(.models)}
                        Button("创作文件") {model.onCreatorInventory?(.creative)}
                        Button("大文件") {model.onCreatorInventory?(.large)}
                    }.buttonStyle(.link).disabled(!model.canAct)
                }
            }
        }.padding(15)
            .background(RoundedRectangle(cornerRadius:14,style:.continuous)
                .fill(LinearGradient(colors:[ink.opacity(0.105),ink.opacity(0.038)],startPoint:.leading,endPoint:.trailing)))
            .padding(.horizontal,20).padding(.bottom,16)
    }

    private func renewalLine(_ plan: CarePlan) -> some View {
        let enabled = model.status?.auto_renewable == true
        let total = plan.renewable.reduce(Int64(0)) { $0 + $1.bytes }
        let hint = total > 0 ? "本轮有 \(Fmt.bytes(total)) 可纳入观察" : "本轮没有符合观察条件的缓存"
        return AgentResult(title:enabled ? "闲置自动清理已开" : "闲置自动清理",
                           detail:enabled ? (model.status?.renewal?.summary ?? "等待首次自动检查") : hint + " · 闲置满 7 天并复核后删除"){
            if !care.request.readOnly {
                Button(enabled ? "停用闲置自动清理" : "设置…") { model.toggleCleanup(.renewable) }
                    .disabled(model.status == nil || (!enabled && !model.canAct))
            } else {
                Text(model.status == nil ? "状态未知" : (enabled ? "在设置中管理" : "未开启")).foregroundStyle(.secondary)
            }
        }
    }

    private func stored(_ plan:CarePlan)->some View{
        let depth=care.request.question == .deeperStored
        return StoredReviewLine(model:model,report:plan.report,focusDepth:depth).id(depth)
    }
    @ViewBuilder func context(_ plan:CarePlan)->some View{
        if question{stored(plan);Divider()}
        if let trend=model.diskPulse.swapTrend{
            Label(trend+"。交换空间由系统管理，已从清理估算里排除。",systemImage:"memorychip").reviewNote()
        }
        if !question{
            CreatorReserveLine(model:model,plan:plan)
            if let point=model.spaceCheckpoint,point.valid(at:Date()){
                SpaceCheckpointView(point:point,latest:model.diskPulse.current)
            }
            Divider()
        }
    }
    @ViewBuilder func additional(_ plan:CarePlan)->some View{
        if !question{stored(plan)}
        DisclosureGroup(isExpanded:$showPrograms){
            VStack(alignment:.leading,spacing:16){
                let readOnly=care.request.readOnly
                if let survey=plan.web,survey.files>0 || survey.busy>0 || survey.limited || model.status?.auto_web==true || model.status?.web_observation != nil {
                    WebCacheLine(model:model,survey:survey,readOnly:readOnly)
                }
                renewalLine(plan)
                UpdateObservationLine(model:model,eligible:plan.report.stored.contains{$0.verdict?.kind=="superseded"},readOnly:readOnly)
                ArchiveSection(model:model,plan:plan,readOnly:readOnly)
            }.padding(.top,10)
        }label:{Label("观察计划与自动清理",systemImage:"clock.arrow.circlepath").font(.headline)}
        Divider()
        evidence(plan)
    }
    private func evidence(_ plan: CarePlan) -> some View {
        let report = plan.report
        let held = ReviewScope.keep.bytes(report)
        let copies = report.stored.filter { $0.kind == "verified_copy" && !["shared","copy_stable"].contains($0.judgment?.kind ?? "") }
        let shared = report.stored.filter { $0.kind == "verified_copy" && $0.judgment?.kind == "shared" }
        let installed = report.stored.filter { $0.kind == "installed_version" }
        let manual = report.temporary.filter { ["apk_copy","gradle_copy"].contains($0.kind) }
        return VStack(alignment:.leading,spacing:12) {
            Label("这次保留",systemImage:"lock").font(.headline).foregroundStyle(.secondary)
            if !shared.isEmpty {
                detail("与保留件共享全部数据块",sub:"单删这 \(shared.count) 组预计无法释放标示空间",bytes:shared.reduce(0){$0+$1.bytes},scope:.priority,filter:EvidenceFilter(items:shared))
            }
            if !plan.stableCopies.isEmpty {
                detail("同目录内的相同副本",sub:"\(plan.stableCopies.count) 组至少 7 天无变化，保留原路径",bytes:plan.stableCopies.reduce(0){$0+$1.bytes},scope:.priority,filter:EvidenceFilter(items:plan.stableCopies))
            }
            if !copies.isEmpty {
                detail("已有相同副本的暂存文件",sub:"\(copies.count) 组，仍可能依赖原路径",bytes:copies.reduce(0){$0+$1.bytes},scope:.priority,filter:EvidenceFilter(items:copies))
            }
            if !installed.isEmpty {
                detail("已安装同版本的安装包",sub:"可能要离线重装或回退",bytes:installed.reduce(0){$0+$1.bytes},scope:.priority,filter:EvidenceFilter(items:installed))
            }
            if !manual.isEmpty {
                detail("临时目录中的相同副本",sub:"\(manual.count) 项，保留整套工作文件",bytes:manual.reduce(0){$0+$1.bytes},scope:.temporary,filter:EvidenceFilter(temporary:manual))
            }
            if held > 0 {
                detail("其余建议保留的暂存",sub:report.keepReason,bytes:held,scope:.keep)
            }
            if !report.workFolders.isEmpty {
                Button("查看 \(report.workFolders.count) 个临时工作目录的组成与判断依据") { model.onCareDetail?(.temporary,nil) }.buttonStyle(.link)
            }
            if report.stored.isEmpty && plan.deferred.isEmpty && report.workFolders.isEmpty {
                Text("没有其他可供核对的记录。").foregroundStyle(.secondary)
            }
        }
    }

    private func detail(_ label: String, sub: String, bytes: Int64, scope: ReviewScope, filter:EvidenceFilter? = nil) -> some View {
        AgentResult(title:label,detail:sub,amount:Fmt.bytes(bytes)){
            Button("看依据") { model.onCareDetail?(scope,filter) }.buttonStyle(.link).accessibilityLabel("看依据 · " + label).disabled(!model.canAct)
        }
    }

    // Use one visible selection for the total and the handoff. Every path
    // keeps its own native confirmation and revalidates the same evidence.
    @ViewBuilder func approval(_ rows:[CareChoice])->some View{
        let selected=home ? rows.filter(guide.draft.includes):care.selected
        let bytes=selected.reduce(Int64(0)){$0+$1.bytes}
        if home{
            let network=selected.contains{$0.impact=="network"}
            let impact=network ? "下次可能要联网加载或重新编译。":"首次打开或编译可能较慢。"
            HStack(alignment:.firstTextBaseline){
                Text(selected.isEmpty ? "全部保留":Fmt.bytes(bytes)).font(.system(size:27,weight:.bold,design:.rounded)).monospacedDigit()
                if !selected.isEmpty {Text("已选 \(selected.count) 项可再生缓存").font(.headline)}
            }.accessibilityElement(children:.combine)
            Text(selected.isEmpty ? "仍可修改选择。":impact+"确认后永久删除。").reviewExplanation()
        }
        HStack(spacing:12){
            if home{
                if !selected.isEmpty{
                    Button("核对后清理…"){guide.confirm(model,shown:Set(selected.map(\.id)))}
                        .buttonStyle(.borderedProminent).disabled(!canRead).help("确认前会列出具体位置，永久删除无法撤回")
                }
                let show=selected.count==rows.count ? "查看清单":"查看全部 \(rows.count) 项"
                Button(details ? "收起明细":show){details.toggle()}.buttonStyle(.link).fixedSize()
                Button("先跳过"){details=false;guide.folded=true}.buttonStyle(.link).disabled(active)
            }else{
                ReviewLabel(Text("已选 \(care.picks.count) 项 · "+Fmt.bytes(bytes)).fontWeight(.medium),
                    Text("实际增加的可用空间可能更少。确认后永久删除。").reviewNote(),spacing:3)
                Spacer()
                Button("核对所选缓存…"){model.confirmCare()}.buttonStyle(.borderedProminent)
                    .disabled(!model.canAct || care.pending(at:Date()).isEmpty)
            }
        }.controlSize(.large)
    }
    func confirmation(_ plan:CarePlan)->some View{
        TimelineView(.periodic(from:.now,by:5)){tick in
            HStack{
                if !plan.valid(at:tick.date){
                    Label("方案已过期，请重新检查",systemImage:"clock")
                }else if care.request.readOnly{
                    Label("只读检查完成，文件留在原位",systemImage:"lock")
                    Spacer()
                    if plan.eligible.isEmpty{Button("查看大文件"){model.onCreatorInventory?(.large)}}
                    else{
                        Button("制定清理方案"){model.care.prepareForReview(at:Date())}
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .help("沿用当前空间目标，查看缓存建议。仍需你核对并确认。")
                    }
                }else{approval(care.listed)}
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.vertical,13)
        }
    }

    @ViewBuilder func checklist(_ rows:[CareChoice],in plan:CarePlan)->some View{
        if !rows.isEmpty{
            if !home{
                ReviewRow(Label("可再生缓存",systemImage:"arrow.clockwise.circle").font(.headline).foregroundStyle(ink)){
                    if !care.request.readOnly{
                        if rows.contains(where:\.isWeb){
                            Button(care.webOnly30 ? "取消天数筛选":"只选满 30 天的网页缓存"){
                                if care.webOnly30{
                                    model.care.webOnly30=false
                                    model.care.picks=[]
                                    model.care.changes=nil
                                }else{model.care.chooseOlderWeb()}
                            }.disabled(!model.canAct)
                        }
                        Button("采用建议"){model.care.select(care.request.goal)}
                            .disabled(!model.canAct || care.webOnly30 && care.olderWeb.isEmpty || plan.options(target:care.target).isEmpty)
                        Button("取消勾选"){model.care.picks=[];model.care.changes=nil}.disabled(care.picks.isEmpty)
                    }
                }.buttonStyle(.link)
                if let changes=care.changes{Text(changes).reviewNote()}
            }
            VStack(spacing:0){
                ForEach(rows){item in
                    if item.id != rows.first?.id{Divider()}
                    row(item,in:rows)
                }
            }
        }
        let deferred=home ? plan.coachDeferred(at:Date()):plan.deferred
        if !deferred.isEmpty{
            let cold=deferred.compactMap(\.cold_bytes).reduce(Int64(0)){total,n in n>0 && n<=Int64.max-total ? total+n:total}
            let title="暂时保留的缓存（\(deferred.count)）"+(cold>0 ? " · 其中 \(Fmt.bytes(cold)) 已 30 天无变动":"")
            let items=ForEach(deferred.indices,id:\.self){i in
                let item=deferred[i]
                AgentResult(title:item.title,detail:item.reason,dish:.file("cache",item.title),size:33,amount:Fmt.bytes(item.bytes)){}
                if let old=item.cold_bytes,old>0,let count=item.cold_files{
                    Text("同组仍有活动，暂不拆分 · \(count) 个文件 · \(Fmt.bytes(old))").font(.callout).foregroundStyle(ink)
                }
            }
            if home{
                VStack(alignment:.leading,spacing:8){
                    Label(title,systemImage:"clock").font(.headline)
                    items
                }.padding(12).background(wash,in:RoundedRectangle(cornerRadius:13))
            }
            else{DisclosureGroup(title){items}}
        }
    }
    private func row(_ item:CareChoice,in rows:[CareChoice])->some View{
        let chosen=Binding(get:{home ? guide.draft.includes(item):care.picks.contains(item.id)},set:{value in
            if home {guide.draft.set(item,on:value,in:rows)}
            else{
                model.care.changes=nil
                if value{model.care.picks.insert(item.id)}else{model.care.picks.remove(item.id)}
            }
        })
        let locked = !care.allowed(item) || care.target>0 && care.target<=(care.plan?.free_bytes ?? 0)
        let label=HStack(spacing:12){
            if !home && !care.request.readOnly{
                Toggle("选择 "+item.title,isOn:chosen).toggleStyle(.checkbox).labelsHidden().disabled(!model.canAct || locked)
            }
            FoodPlate(dish:item.dish,size:42,selected:chosen.wrappedValue)
            VStack(alignment:.leading,spacing:4){
                DishTitle(dish:item.dish,title:item.title)
                Text(verbatim:item.path.compactPath).reviewNote(.caption).lineLimit(home ? nil:1).truncationMode(.middle)
                    .help(item.path).textSelection(.enabled)
                Text(item.effect).font(.callout).foregroundStyle(item.cost>2 ? Color.primary:ink)
                if expanded[open:item.id] {Text(item.reason).font(.callout).fixedSize(horizontal:false,vertical:true)}
                if let f=item.forecast{
                    Text(f.message(enabled:model.status?.auto_renewable==true,now:Date())).font(.caption).foregroundStyle(ink)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            Text(Fmt.bytes(item.bytes)).monospacedDigit().fixedSize().fontWeight(.medium)
        }
        return HStack(spacing:12){
            if home{Toggle(isOn:chosen){label}.toggleStyle(.checkbox).disabled(active)}
            else{label}
            if !item.reason.isEmpty{
                Button(expanded[open:item.id] ? "收起":"看依据"){expanded[open:item.id].toggle()}.buttonStyle(.link)
            }
            if !home && item.isWeb && !care.request.readOnly{
                Button{model.protectWebApp(item)}label:{Image(systemName:"shield")}
                    .buttonStyle(.borderless).disabled(!model.canAct || care.plan?.valid(at:Date()) != true)
                    .accessibilityLabel("保护应用 "+(item.webApp ?? item.title)).help("以后跳过这款应用的全部网页和代码缓存")
            }
            Button{reveal([item.path])}label:{Image(systemName:"folder")}
                .buttonStyle(.borderless).accessibilityLabel("在访达中查看 "+item.title).help(item.path)
        }.padding(.vertical,home ? 6:10)
    }
}

/// Fractions refer to verified bytes inside the selected groups only. Never
/// paint entire mixed groups as redundant or imply a disk-space saving.
private struct DepthStrip:View {
    let report:LocalSpaceReview
    let ink:Color
    var body:some View {
        let items=report.depthItems
        let total=items.reduce(Int64(0)){$0+$1.bytes}
        if total > 0 {
            let duplicate=items.filter{$0.depth?.kind=="duplicate"}.reduce(Int64(0)){$0+max(0,min($1.bytes,$1.depth?.bytes ?? 0))}
            let renewed=items.filter{$0.depth?.kind=="renewed"}.reduce(Int64(0)){$0+max(0,min($1.bytes,$1.depth?.bytes ?? 0))}
            let rest=total-duplicate-renewed
            let colors=[ink,Color.indigo,Color.secondary.opacity(0.32)]
            let names=["独立副本","可再生","其余保留"]
            let amounts=[duplicate,renewed,rest]
            VStack(alignment:.leading,spacing:9) {
                GeometryReader { area in
                    HStack(spacing:0) {
                        ForEach(0..<3,id:\.self) { i in
                            Rectangle().fill(colors[i]).frame(width:area.size.width*CGFloat(amounts[i])/CGFloat(total))
                        }
                    }.clipShape(Capsule())
                }.frame(height:7).accessibilityHidden(true)
                HStack(spacing:16) {
                    ForEach(0..<3,id:\.self) { i in
                        if amounts[i]>0 {
                            HStack(spacing:5) {
                                Circle().fill(colors[i]).frame(width:7,height:7)
                                Text(names[i]+" "+Fmt.bytes(amounts[i])).monospacedDigit()
                            }
                        }
                    }
                }.font(.callout)
            }.padding(.vertical,5)
        }
    }
}

struct StopCachesButton:View {
    @ObservedObject var model:AppModel
    var body:some View {
        Button(model.cacheStopping ? "收好当前结果后停止" : "停止后续处理"){model.stopCaches()}
            .disabled(model.cacheStopping || model.cacheTask == nil)
    }
}
