import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

struct GoalModeView:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var meter:ResourceMonitor
    @Environment(\.colorScheme) private var scheme
    @State private var saveNote:String?
    @State private var historyOpen=false
    @State private var expand=false
    @State private var expandWork=false
    private var round:DiskRound{model.quickSpace}
    @State private var showInfo=false
    @State private var showCopyInfo=false
    @State private var showUsage=false
    private enum Inspection: Identifiable, Hashable {
        case keeper, plan(AgentWorkPlan.Source), tasks, volume
        var id: Self { self }
    }
    @State private var inspection:Inspection?
    @StateObject private var taskScan=TaskInspection()
    @StateObject private var volume=VolumeInspection()
    @State private var section=0
    @State private var recheck:GoalRecheck?
    @State private var comparisonResult:GoalRecheck.Result?
    @State private var showSmallStage=false
    @State private var showAdvice=false
    @State private var comparison:ReserveComparison?
    private enum Anchor:Hashable {case top,items}
    init(model:AppModel){self.model=model;state=model.objectives;meter=model.resources}
    var ink:Color{scheme == .dark ? .mint:Color(red:0.025,green:0.36,blue:0.39)}
    var tint:Color{ink.opacity(scheme == .dark ? 0.13:0.065)}
    private var active:Bool {model.goalMode.session != nil || state.goal != nil}
    private var editing:Bool{state.editing || (!active && state.page==0)}
    private var brief:SpaceGoal?{state.simple && state.page==0 && !editing ? model.goalMode.session:nil}
    private var disk:DiskReading?{model.diskPulse.current}
    private var memory:MemoryReading?{meter.current}
    private var busy:Bool{model.goalMode.phase != .idle || model.care.phase != .idle || state.scanningBoth}
    private var diskGap:Int64? {state.remaining(disk,model.goalMode.session)}
    private var pageVisible:Bool {NSApp.windows.contains{$0.isVisible && $0.title.contains("目标模式")}}
    private func update(force:Bool=false){
        let r=DiskReading.current()
        if let r{model.diskPulse.record(r)}
        let sample=MemoryReading.current(disk:r)
        meter.record(sample,force:recheck != nil && sample.uptime-(recheck?.firstRAM.uptime ?? sample.uptime)>=30)
        state.sample(r,model:model,force:force)
        if let recheck {
            let result=recheck.compare(disk:r,memory:sample)
            comparisonResult=result
            if case .sampling=result{}else{self.recheck=nil}
        }
    }
    private func compareLive(){
        guard let d=DiskReading.current(),d.volume != nil else{comparisonResult = .interrupted;return}
        let m=MemoryReading.current(disk:d)
        guard m.reserve != nil else{comparisonResult = .interrupted;return}
        model.diskPulse.record(d)
        meter.record(m,force:true)
        state.sample(d,model:model)
        meter.refresh()
        recheck=GoalRecheck(firstDisk:d,firstRAM:m)
        comparisonResult = .sampling(GoalRecheck.interval)
    }
    private func resetComparison(){
        recheck=nil
        comparisonResult=nil
    }
    var body:some View{
        let current=brief.flatMap{goal in disk.flatMap{goal.matches($0,at:$0.date) ? $0:nil}}
        let pick=busy ? DiskRound.Selection.none:current.map{round.selection(model,$0)} ?? .none
        return VStack(spacing:0){
            header
            Divider()
            if state.page==1 {WorkGoalView(model:model)}
            else {
                ScrollViewReader{proxy in
                    ScrollView{
                        VStack(alignment:.leading,spacing:16){
                            readings.id(Anchor.top)
                            if let goal=brief {
                                if let r=current {
                                    if busy{progress}else{overview(goal,r,pick)}
                                }else{Text("目标已到期，或暂时无法确认原磁盘。请重新核对目标。")}
                            }else{details(proxy)}
                            if !editing && !busy {
                                TrackRecoveryLine(model:model,state:state,ink:ink)
                                ObjectRecoveryLine(model:model,state:state,ink:ink)
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,24).padding(.vertical,18)
                    }
                    .onChange(of:busy){if $0 {proxy.scrollTo(Anchor.top,anchor:.top)}}
                    .onChange(of:editing){_ in resetComparison();showSmallStage=false;proxy.scrollTo(Anchor.top,anchor:.top)}
                    .onChange(of:state.simple){_ in proxy.scrollTo(Anchor.top,anchor:.top)}
                    .onChange(of:round.receipt?.at){_ in saveNote=nil}
                }
                Divider()
                if let goal=brief,let r=current {foot(goal,r,pick)}
                else if brief==nil {controls}
            }
        }.background(Color(nsColor:.windowBackgroundColor)).frame(minWidth:715,idealWidth:784,maxWidth:.infinity,minHeight:min(545,max(405,(NSScreen.main?.visibleFrame.height ?? 740)-108)),idealHeight:674,maxHeight:.infinity)
         .tint(ink)
         .onAppear{update()}
         .onReceive(NotificationCenter.default.publisher(for:NSWindow.willCloseNotification)){event in
            guard let win=event.object as? NSWindow,win.title=="鲸鱼娘 · 目标模式" else{return}
            state.editing=false
            state.draft=ReserveDraft.current(model.goalMode.session,state.goal)
            state.closePanel(model)
            resetComparison()
            showUsage=false
            inspection=nil
            taskScan.clear()
            volume.clear()
            model.guardSettingsOpen=false
            meter.cancel()
         }
         .onChange(of:model.care.plan?.expires_at){_ in update()}
         .onChange(of:model.goalMode.plan?.expires_at){_ in update()}
         .onChange(of:meter.latest){_ in if pageVisible{state.sample(DiskReading.current(),model:model)}}
         .task(id:state.page) {
            let copies=state.page==1
            while !Task.isCancelled {
                do{try await Task.sleep(nanoseconds:copies ? 2_000_000_000:5_000_000_000)}catch{return}
                guard !Task.isCancelled,pageVisible else{continue}
                if !copies {update()}
                else if let d=DiskReading.current(){model.diskPulse.record(d)}
                else{model.goalMode.selection=[];model.goalMode.selectionNote="读不到当前余量，已撤销勾选。"}
            }
         }
         .sheet(item:$inspection,onDismiss:{model.guardSettingsOpen=false}){page in
             Group {
                 switch page {
                 case .keeper: GoalWatchPanel(model:model,state:state,ink:ink){inspection=nil}
                 case .plan(let source): AgentWorkPlan(source:source,model:model,state:state,ink:ink){inspection=nil}
                 case .tasks: TaskReviewSheet(model:model,state:state,scan:taskScan,ink:ink){inspection=nil}
                 case .volume: VolumeMapSheet(model:model,state:state,scan:volume,goal:currentDisk,ink:ink){inspection=nil}
                 }
             }.onAppear{
                 model.guardSettingsOpen=true
                 if page == .volume {volume.refresh(model)}
             }.onDisappear{
                 if page == .tasks {taskScan.clear()}
                 if page == .volume && volume.busy {volume.clear()}
                 model.guardSettingsOpen=false
             }
         }
         .sheet(isPresented:$showUsage){
             GoalUsageSheet(model:model,state:state,meter:meter,ink:ink){showUsage=false}
         }
         .sheet(isPresented:$state.review){ReserveSheet(model:model,state:state,ink:ink)}
         .sheet(item:$comparison){preview in
             ComparisonSheet(preview:preview,ink:ink,cancel:{comparison=nil}){
                 comparison=nil
                 state.useStage(preview,model,reading:DiskReading.current())
             }
         }
    }

    @ViewBuilder private func details(_ proxy:ScrollViewProxy)->some View{
        if !editing,let line=model.waterline(){
            GoalWatchStrip(model:model,line:line,ink:ink,open:{inspection = .keeper})
        }
        if !editing,let message=model.diskPulse.goalAlert(at:Date())?.detail {
            Text(message).font(.callout.weight(.medium)).foregroundStyle(warningInk)
                .fixedSize(horizontal:false,vertical:true)
        }
        if !editing,!state.protectFiles,let measured=state.inventory(model),!state.recentWork.isEmpty {
            RecentWorkLine(rows:state.recentWork,at:measured.scanned_at,ink:ink)
        }
        if !editing,let result=state.workResult{
            WorkReceiptLine(result:result,ink:ink){state.workResult=nil}
        }
        if !editing,let result=state.renderReceipt{
            HStack(alignment:.firstTextBaseline){
                Label(result.summary,systemImage:"film").fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button{state.renderReceipt=nil}label:{Image(systemName:"xmark")}.buttonStyle(.plain).accessibilityLabel("收起渲染回执")
            }.font(.callout).padding(12).background(tint,in:RoundedRectangle(cornerRadius:12))
        }
        if let note=state.notice{
            HStack{
                Text(note).reviewExplanation()
                Spacer()
                Button{state.notice=nil}label:{Image(systemName:"xmark")}.buttonStyle(.plain).accessibilityLabel("收起目标提示")
            }
        }
        if state.protectServices || state.protectFiles{
            HStack{
                Image(systemName:"hand.raised")
                Text(state.protectServices && state.protectFiles ? "已暂停文件处理和退出建议":state.protectFiles ? "已暂停本轮文件处理":"已暂停本轮服务退出建议")
                Spacer()
                if state.protectFiles{Button("长期保护…"){model.onOpenProtection?()}.buttonStyle(.link)}
                Button("解除本轮暂停"){
                    state.protectServices=false;state.protectFiles=false
                    state.explanation=nil;state.invalidate();update(force:true)
                }.disabled(!model.canAct)
            }.font(.callout).foregroundStyle(ink)
        }
        if editing{editor}
        else{
            if busy{progress}
            if let failure=model.care.failure ?? model.goalMode.failure{
                Label(failure,systemImage:"exclamationmark.circle").foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
            if !busy {
                plan(proxy)
                ReserveRows(model:model,state:state,meter:meter,ink:ink,section:$section)
                    .id(Anchor.items)
                Button("回到目标与方案"){proxy.scrollTo(Anchor.top,anchor:.top)}.buttonStyle(.link)
            } else {
                Text(interruption == .inspection ? "核对结束后再显示预计空间。检查期间不会更改文件。":"完成后请查看实测回执。")
                    .reviewNote()
                if let measured=state.inventory(model),measured.work>0{
                    usageLine(measured)
                }
                if state.goal != nil {
                    Text(meter.advice).fixedSize(horizontal:false,vertical:true)
                }
            }
        }
    }

    private var header:some View{
        HStack(spacing:14){
            PetPortrait(pose:"glasses").frame(width:47,height:47)
            if editing{
                Text(active ? "调整目标":"设置余量目标").font(.title2.bold())
                Spacer()
                Label("保存不会清理文件或退出应用",systemImage:"shield").reviewNote()
            }else if brief != nil {
                Text(state.goal==nil ? "磁盘目标":"磁盘与内存").font(.title2.bold())
                Spacer()
                Button("调整目标"){state.edit(model:model)}.disabled(!model.canAct)
                Button("查看完整方案"){state.simple=false}.buttonStyle(.borderedProminent).disabled(busy)
                    .help("查看内存、守护、保留项及逐项清单")
            }else{
                if model.goalMode.session != nil {
                    Button("返回目标"){state.page=0;state.simple=true}.disabled(busy)
                }
                AgentTabs("目标模式页面",$state.page,["磁盘与内存","深查副本"]).frame(width:214).disabled(busy || state.editing)
                if state.page==1 {
                    Button {showCopyInfo.toggle()} label:{Image(systemName:"info.circle")}
                        .buttonStyle(.borderless).accessibilityLabel("查看目标模式说明")
                        .popover(isPresented:$showCopyInfo) {
                            VStack(alignment:.leading,spacing:10) {
                                Text("我会检查哪些文件？").font(.headline)
                                Text("深查本机 Codex 和 ChatGPT 项目的 work 文件夹，用同一项目的交付件或另一份工作副本逐份比对。自选目录、工程、模型和归档不参与替换。")
                                Text("只考虑至少 1 MiB、创建和修改均已满 72 小时的指定格式。遇到标签、特殊权限、同步目录、占用不明或文件变化就跳过。")
                                Text("共享后两份文件都能独立修改。改写时可能重新占用空间。其他程序写入和系统快照也会改变实测结果。")
                                Text("目标保存在本机 7 天。重新打开只显示进度，不会自动执行。").foregroundStyle(.secondary)
                            }.fixedSize(horizontal:false,vertical:true).frame(width:320).padding(18)
                        }
                }
                Spacer()
                Button("按作品整理"){inspection = .tasks}
                    .disabled(busy || !model.canAct || state.protectFiles)
                Button("查看全盘"){inspection = .volume}.disabled(busy || !model.canAct || state.protectFiles)
                Menu{
                    Button("资源体检…"){model.onResources?(0)}
                    Button("长期保护文件…"){model.onOpenProtection?()}
                    Button("查看磁盘变化…"){model.onResources?(1)}
                    Button("盘点旧版本…"){model.onResources?(2)}
                    Button("查其他工作目录…"){model.onResources?(3)}
                    Divider()
                    Button("结束目标"){model.finishReserveGoal()}.disabled(!active || !model.canAct || busy || !state.selected.isEmpty)
                }label:{Image(systemName:"ellipsis.circle").font(.title3)}.fixedSize().accessibilityLabel("目标管理")
            }
        }.padding(.horizontal,22).padding(.vertical,9)
    }

    private var currentDisk:SpaceGoal?{
        if editing,let disk{return state.draft.diskGoal(disk)}
        return model.goalMode.session
    }
    private var currentMemory:Int64?{
        guard let memory else{return nil}
        if editing{return state.draft.useMemory ? GoalMath.required(memory.memory,state.draft.memoryPercent):nil}
        return state.goal?.target
    }
    private var warningInk:Color{scheme == .dark ? Color(red:1,green:0.76,blue:0.41):Color(red:0.59,green:0.27,blue:0.03)}
    private var readings:some View{
        HStack(spacing:23){
            gauge("磁盘可用","internaldrive",disk?.free,disk?.total,currentDisk?.target,currentDisk?.percent,
                  hint:currentDisk?.incremental==true ? currentDisk!.request.label+" · 终点固定":"主目录所在卷",ram:false)
            Divider()
            gauge("内存余量估计","memorychip",memory?.reserve?.upper,memory?.memory,currentMemory,
                  editing ? (state.draft.useMemory ? state.draft.memoryPercent:nil):state.goal?.pct,
                  hint:"压力"+(memory?.pressureText ?? "待读取"),ram:true)
        }.padding(19).background(tint,in:RoundedRectangle(cornerRadius:17))
    }

    private func gauge(_ name:String,_ icon:String,_ free:Int64?,_ total:Int64?,_ target:Int64?,_ percent:Int?,hint:String,ram:Bool)->some View{
        let color=ram ? (scheme == .dark ? Color.cyan:Color(red:0.20,green:0.37,blue:0.64)):ink
        let progress=Double(free ?? 0)/Double(max(1,total ?? 0))
        let endpoint=Double(target ?? 0)/Double(max(1,total ?? 0))
        return VStack(alignment:.leading,spacing:10){
            HStack(spacing:6){
                Image(systemName:icon).foregroundStyle(color)
                Text(name).fontWeight(.medium)
                if ram{
                    Button{showInfo.toggle()}label:{Image(systemName:"info.circle")}.buttonStyle(.plain)
                    .accessibilityLabel("查看内存估算依据")
                    .popover(isPresented:$showInfo){
                        VStack(alignment:.leading,spacing:9){
                            Text("内存余量怎样算").font(.headline)
                            Text("从物理容量扣除联动页、匿名页和压缩器实际占页。可清除的匿名页可能回收，余量以区间估算。")
                            if let range=memory?.reserve{
                                let low=GoalMath.gib(range.lower),high=GoalMath.gib(range.upper)
                                Text("约 "+(low==high ? high:low+" 至 "+high)).bold()
                            }
                            Text("本页显示估计上限。系统统计口径和刷新时间可能不同，额外留出物理内存的 5%（最多 1 GiB）作判断缓冲。接近目标就停止建议退出。只有保守余量也超过缓冲、压力平稳且没有大量换出才累计稳定时间。")
                            Text("进程占用可能重叠，不计入预期收益。").foregroundStyle(.secondary)
                        }.frame(width:320).fixedSize(horizontal:false,vertical:true).padding(18)
                    }
                }
                Spacer()
                if !ram,let level=model.diskPulse.goalAlert(at:Date()){
                    Label(level.title,systemImage:"exclamationmark.triangle.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(warningInk).lineLimit(1)
                }else{
                    Text(hint).reviewNote().lineLimit(1)
                }
            }
            HStack(alignment:.firstTextBaseline,spacing:7){
                Text(free.map(GoalMath.gib) ?? "待读数").font(.system(size:24,weight:.semibold,design:.rounded)).foregroundStyle(color)
                if let free,let total{Text(GoalMath.share(free,total)).font(.title3.weight(.medium)).foregroundStyle(color)}
                Spacer()
            }.lineLimit(1).minimumScaleFactor(0.8).monospacedDigit()
            GeometryReader{g in
                ZStack(alignment:.leading){
                    Capsule().fill(color.opacity(0.14)).frame(height:7)
                    Capsule().fill(color).frame(width:max(0,min(1,progress))*g.size.width,height:7)
                    if target != nil{
                        Capsule().frame(width:3,height:15).offset(x:max(0,min(g.size.width-3,g.size.width*endpoint-1.5)))
                    }
                }.frame(height:16)
            }.frame(height:16).accessibilityHidden(true)
            if let target,let free{
                let gap=max(0,target-free)
                let sentence=(ram && !editing) ? state.status.label : gap>0 ? "还差 "+GoalMath.short(gap):"读数已达标"
                ReviewRow(Text("目标 "+(percent.map{"\($0)%"} ?? "")+"  "+GoalMath.gib(target)).foregroundStyle(.secondary),
                    Text(sentence).fontWeight(.medium), spacing: 4, gap: 3).font(.callout).lineLimit(1).minimumScaleFactor(0.78)
            }else{
                Text(target==nil ? "不设目标":"读数不足，暂不建议操作").reviewNote()
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var editor:some View {
        VStack(alignment:.leading,spacing:18){
            ReviewRow(Text("希望保留多少可用空间？").font(.title3.weight(.semibold))) {
                Button("都留 30%"){state.draft.both(30)}.buttonStyle(.link)
                Button("都留 50%"){state.draft.both(50)}.buttonStyle(.link)
            }
            series
            Divider()
            HStack(alignment:.center,spacing:14){
                Text("内存复测").fontWeight(.medium)
                AgentTabs("内存复测场景",$state.draft.wait,[(false,"按当前负载"),(true,"等工作结束")]).fixedSize()
                Spacer()
                Picker("持续时间",selection:$state.draft.duration){
                    Text("30 秒").tag(30)
                    Text("1 分钟").tag(60)
                    Text("5 分钟").tag(300)
                    Text("10 分钟").tag(600)
                }.fixedSize()
            }.disabled(!state.draft.useMemory)
            Text(state.draft.kind == .off || state.protectFiles
                 ? "观察期间只记录余量。"
                 : "选「保存并检查」会先在本机查找可重新生成的缓存。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if let text=state.explanation,!state.protectServices && !state.protectFiles{
                Label(text,systemImage:"hand.raised").foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)
            }
            if state.thinking || state.advice != nil{
                Text(state.draftAnswer(model)).fixedSize(horizontal:false,vertical:true)
            }
            advice
        }
    }

    private var series:some View{
        VStack(alignment:.leading,spacing:17){
            HStack(spacing:18){
                Text("磁盘").fontWeight(.medium)
                Picker("磁盘目标类型",selection:$state.draft.kind){
                    ForEach(ReserveDraft.DiskKind.allCases,id:\.self){k in Text(k.rawValue).tag(k)}
                }.labelsHidden().frame(width:125)
                if state.draft.kind == .percent{
                    slider($state.draft.diskPercent,"磁盘可用比例")
                }else if state.draft.kind != .off{
                    TextField("GB",text:$state.draft.diskGB).textFieldStyle(.roundedBorder).frame(width:102)
                    Text("GB")
                    Spacer()
                    if currentDisk==nil{Text("请核对容量和输入值").foregroundStyle(.orange)}
                }else{Text("保留现有文件").foregroundStyle(.secondary);Spacer()}
            }
            HStack(spacing:18){
                Text("内存").fontWeight(.medium)
                Picker("内存目标类型",selection:$state.draft.useMemory){
                    Text("留比例").tag(true);Text("不设").tag(false)
                }.labelsHidden().frame(width:125)
                if state.draft.useMemory{slider($state.draft.memoryPercent,"内存余量比例")}
                else{Text("不建议退出进程").foregroundStyle(.secondary);Spacer()}
            }
        }
    }
    private func slider(_ n:Binding<Int>,_ title:String)->some View{
        HStack(spacing:14){
            Slider(value:Binding(get:{Double(n.wrappedValue)},set:{n.wrappedValue=Int($0.rounded())}),in:1...100)
                .accessibilityLabel(title).accessibilityValue("\(n.wrappedValue)%")
            Text("\(n.wrappedValue)%").font(.title3.monospacedDigit()).fontWeight(.medium).frame(width:50,alignment:.trailing)
            Stepper(title,value:n,in:1...100).labelsHidden().accessibilityLabel(title)
        }
    }


    private var progress:some View{
        let cache=model.care.phase != .idle
        let step=model.inspection
        let joint=state.scanningBoth && state.usage != nil
        let label:String
        if state.sizing{label="1 / 3 · 查大户"}
        else if interruption == .execution {label=cache ? "逐项复核缓存":state.fileTool?.progress ?? "正在核对文件"}
        else if interruption == .followUp {label="复查可用空间"}
        else if cache {label=joint ? "2 / 3 · 核实缓存":"核实缓存"}
        else {label=joint ? "3 / 3 · 比对工作副本":"比对工作副本"}
        let info=state.fileTool?.restoring==true ? "只写回原位置，不覆盖新文件。":
            interruption == .execution ? "遇到变化就跳过，达到目标就停。":step.label
        return HStack(spacing:12){
            ProgressView(value:step.portion).progressViewStyle(.circular).controlSize(.small)
            AgentResult(title:label,detail:info,amount:step.count){
                if brief == nil {Button(interruption.title){stopRound()}}
                else if model.cacheTask != nil {StopCachesButton(model:model)}
                else if model.goalMode.canStop || model.inspectionTask != nil {
                    Button(interruption.title){if model.goalMode.canStop {model.stopGoalWork()}else{model.cancelInspection()}}
                }
            }
        }
    }
    private var interruption:GoalInterruption {
        GoalInterruption.resolve(model.care.phase,model.goalMode.phase,joint:state.scanningBoth,
                                 thinking:state.thinking,reviewing:meter.review != nil)
    }
    private func stopRound(){
        let action=interruption
        if action == .selection {
            // This is a draft in this panel only. Don't clear another window's work.
            state.stop()
            state.notice=action.message
            return
        }
        state.cancelScan()
        model.cancelInspection()
        model.stopGoalWork()
        model.clearCleanupSelections()
        model.safetyGeneration += 1
        state.notice=(model.goalMode.failure==action.message || model.care.failure?.hasSuffix(action.message)==true) ? nil:action.message
    }
    private func plan(_ proxy:ScrollViewProxy)->some View{
        let pair=state.offers(model)
        let distinct=pair.0.keys != pair.1.keys
        let offer=state.terms.preference == .gentle ? pair.0:pair.1
        return VStack(alignment:.leading,spacing:12){
            HStack(spacing:12){
                Text("离目标还有多远").font(.title3.bold())
                Button("查看明细"){proxy.scrollTo(Anchor.items,anchor:.top)}
                    .buttonStyle(.link).fixedSize().help("查看缓存、工作副本和内存明细")
                if offer.approximate{Text("当前找到的方案").reviewNote()}
                Spacer()
                if (diskGap ?? 0)>0 && !state.protectFiles{
                    Button(state.scanLabel(model)){resetComparison();state.examine(model)}
                        .disabled(!model.canAct)
                }
                if state.goal?.waitForWork==true{
                    Button("已收工，开始复测"){state.beginObservation(model)}.disabled(!model.canAct)
                }
                if offer.count>0 || state.scope==nil && state.services.contains(where:{state.held[$0.id]==nil}){
                    Button(state.scope==nil ? "试选建议":"只试选匹配项"){state.trySelection(model)}.disabled(!model.canAct)
                }
            }
            GoalRouteView(model:model,state:state,meter:meter,offer:offer,ink:ink,
                openMemory:{
                    section=2
                    DispatchQueue.main.async{proxy.scrollTo(Anchor.items,anchor:.top)}
                },openUsage:{showUsage=true},recheck:recheck != nil,comparison:comparisonResult,
                measure:compareLive,clear:resetComparison)
            if model.goalMode.session != nil,!state.protectFiles,(diskGap ?? 0)>0{
                WorkProofSummary(model:model,state:state,ink:ink){inspection = .plan(.files)}
                let manual=state.diskRows.filter{$0.copy?.requiresPick==true && state.held[$0.id]==nil}
                if !manual.isEmpty,state.currentCopies(model) {
                    AgentResult(title:"可共享的工作副本 · "+GoalMath.space(manual.reduce(0){GoalMath.add($0,$1.bytes)}),
                        detail:"需手动勾选，保留两份路径。已选项目不重复计算。",dish:.twins,size:36){
                        Button("看 \(manual.count) 份副本"){
                            section=1
                            DispatchQueue.main.async{proxy.scrollTo(Anchor.items,anchor:.top)}
                        }.disabled(!model.canAct)
                    }.padding(.horizontal,15).padding(.vertical,10).background(tint,in:RoundedRectangle(cornerRadius:13))
                }
            }
            if let report=state.inventory(model),let review=state.renderReview,review.valid(report,at:Date()),report.exclusive>0{
                RenderSummary(model:model,state:state,ink:ink,review:review){inspection = .plan(.frames)}
            }
            if state.currentCache(model),let web=model.care.plan?.web,web.limited && web.files>0{
                Text("缓存只列出这批已核实的文件。处理后可重新核实，下一批要另选。")
                    .reviewExplanation()
            }
            if offer.count>0 && distinct{
                HStack(spacing:12){
                    alternative(.gentle,pair.0)
                    alternative(.few,pair.1)
                }
            }
            if state.stage || state.protectServices || state.scope != nil || model.goalMode.session != nil && diskGap==nil {
                Text(state.explain(model,comparing:pair)).fixedSize(horizontal:false,vertical:true)
            }
            if !busy,let plan=model.goalMode.plan,plan.valid(at:Date()),plan.observationLabel != nil{
                CopyObservationLink(plan:plan)
            }
            if let gap=diskGap,gap>offer.bytes,!busy{reserves}
            if let n=state.milestone(model,offered:offer.bytes),let disk,let gap=diskGap,gap>offer.bytes,!state.stage{
                if GoalOutlook(disk,model.goalMode.session,ceiling:offer.bytes)?.minor==true && !showSmallStage{
                    Button("查看小额方案（最多 "+Fmt.bytes(offer.bytes)+"）"){showSmallStage=true}.buttonStyle(.link)
                }else{
                  HStack{
                    Text("可先试着多留 "+GoalMath.short(n-disk.free)+"，到 "+GoalMath.gib(n)+" 就停。")
                        .reviewNote()
                    Button("比较阶段方案"){
                        comparison=state.compareStage(model)
                        if comparison==nil {state.notice="当前无法达到这个阶段，请重新核实。"}
                    }.buttonStyle(.link).disabled(!model.canAct)
                  }
                }
            }else if state.stage,let n=state.stageTarget{
                HStack{
                    Text("本轮到 "+GoalMath.gib(n)+" 先停，完整目标不变。").fontWeight(.medium)
                    Button("切回完整目标"){state.restoreFullTarget(model)}.buttonStyle(.link).disabled(!model.canAct)
                }
            }
            advice
            if let note=model.care.last{
                Text(note).reviewExplanation()
            }
            if let result=model.goalMode.receipt {
                HStack{
                    Text(result.summary+(result.status.isEmpty ? "":"\n"+result.status)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Button("查看回执"){state.page=1}.buttonStyle(.link)
                }.font(.callout)
            }
            if let trace=meter.traces.first,trace.source != .policy,let started=model.goalMode.session?.began,
               trace.date>=started,let note=trace.allocationNote{
                Text(note).reviewExplanation()
            }
            if state.memoryRebounded || model.diskPulse.rapidDrop {
                Button("余量又下降了，查看复测…"){model.onResources?(1)}.buttonStyle(.link)
            }
        }
    }
    private func usageLine(_ usage:GoalUsageReport)->some View{
        HStack(spacing:10){
            Image(systemName:"folder").foregroundStyle(ink)
            Text(usage.work>0 ? "已查工作文件 "+GoalMath.space(usage.work)+" · 其中核实独占 "+GoalMath.space(usage.exclusive) : "已查范围内没有可列出的工作文件。")
                .font(.callout).fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:2)
            if !usage.rows.isEmpty {
                Button("看大户与迁移试算…"){showUsage=true}.buttonStyle(.link).fixedSize()
            }else{
                Button("选择其他工作目录…"){model.onResources?(3)}.buttonStyle(.link)
            }
        }
    }
    @ViewBuilder private var reserves:some View{
        let work=model.goalMode.plan
        let cache=model.care.plan
        let now=disk?.date ?? Date()
        let groups=work?.valid(at:now)==true ? work?.overview.filter{$0.bytes>0 && $0.kind != "可共享的工作副本" && $0.kind != "相同副本，暂时保留"}.sorted{$0.bytes>$1.bytes} ?? []:[]
        let held=cache?.valid(at:now)==true ? cache?.deferred ?? []:[]
        let partial=work?.limited==true || work?.overview_limited==true
        if !groups.isEmpty || !held.isEmpty || partial{
            DisclosureGroup(partial ? "本次只查了部分位置，看看哪些先保留":"哪些占用暂不算作收益"){
                VStack(alignment:.leading,spacing:10){
                    if !groups.isEmpty{
                        ForEach(groups.prefix(3)){g in
                            HStack(alignment:.firstTextBaseline){
                                Text(g.kind).fontWeight(.medium)
                                Text(g.reason).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                                Spacer()
                                Text(Fmt.bytes(g.bytes)).monospacedDigit().fixedSize()
                            }
                        }
                        Button("查看创作清单…"){state.page=1;state.showInventory=true}.buttonStyle(.link)
                    }
                    if !held.isEmpty{
                        Text("暂缓的缓存 · \(held.count) 组").fontWeight(.medium)
                        ForEach(held.indices.prefix(3),id:\.self){i in
                            HStack(alignment:.firstTextBaseline){
                                Text(held[i].title)
                                Text(held[i].reason).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                                Spacer()
                                Text(Fmt.bytes(held[i].bytes)).monospacedDigit().fixedSize()
                            }
                        }
                    }
                    if partial{
                        Button("查其他工作目录…"){model.onResources?(3)}.buttonStyle(.link)
                    }
                }.padding(.top,6)
            }.font(.callout)
        }
    }
    private func alternative(_ style:GoalPreference,_ offer:ReserveOffer)->some View{
        let isChosen=state.terms.preference==style
        return Button{
            state.terms.preference=style;state.terms.save();state.invalidate()
            state.notice=state.selected.isEmpty ? nil:"偏好已更新。已有勾选保持不变，点「试选建议」才替换。"
        }label:{
            VStack(alignment:.leading,spacing:6){
                HStack{
                    Image(systemName:isChosen ? "checkmark.circle.fill":"circle").foregroundStyle(isChosen ? ink:.secondary)
                    Text(style.rawValue).bold()
                    Spacer()
                    Text("最多 "+Fmt.bytes(offer.bytes)).monospacedDigit().fontWeight(.medium)
                }
                Text(offer.summary).lineLimit(1).foregroundStyle(.secondary)
                Text(style == .gentle ? "优先减少下载和编译":"优先减少要处理的项数").reviewNote()
            }.padding(12).background(isChosen ? tint:Color.clear,in:RoundedRectangle(cornerRadius:12))
              .overlay(RoundedRectangle(cornerRadius:12).stroke(isChosen ? ink.opacity(0.65):Color.secondary.opacity(0.22)))
        }.buttonStyle(.plain).disabled(!model.canAct)
    }
    private var advice:some View{
        HStack(spacing:10){
            Button{
                if state.thinking{state.invalidate();state.notice=GoalInterruption.analysis.message}
                else{state.analyze(model)}
            }label:{
                Label(state.thinking ? "停止分析":"分析取舍",systemImage:state.thinking ? "stop.circle":"sparkles")
            }.buttonStyle(.link).disabled(busy)
            if state.thinking{ProgressView().controlSize(.small)}
            Text(state.advice ?? (state.thinking ? "Flash 正在分析…":state.allowAdvice ? "按需开启思考":"仅本机建议"))
                .font(.callout).fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
            Spacer()
            Button(state.allowAdvice ? "分析设置":"联网分析…"){showAdvice.toggle()}.buttonStyle(.link)
                .popover(isPresented:$showAdvice){
                    VStack(alignment:.leading,spacing:13){
                        Text("按需使用 DeepSeek Flash").font(.headline)
                        Text("只在你请求分析时开启思考。仅发送是否有缺口、活动任务、可选方案和反弹，不发送路径、名称、具体数值或对话。")
                        Text("先在「设置 → 大脑」连接 DeepSeek。按用量计费，单次预估不超过 0.0013 美元。未收到用量回执时保留预估值。")
                        Toggle("允许联网分析目标",isOn:$state.allowAdvice).toggleStyle(.switch)
                        Text("模型只能提出问题。勾选、保护、停止和确认均在本机。").reviewNote()
                    }.frame(width:330).fixedSize(horizontal:false,vertical:true).padding(20)
                }
        }
    }

    private var controls:some View{
        HStack(spacing:12){
            if editing{
                Button("长期保护…"){model.onOpenProtection?()}.buttonStyle(.link)
                Spacer()
                if active{
                    Button("取消"){state.editing=false;state.notice=nil;state.explanation=nil;state.invalidate()}
                }else{
                    Button("先估算副本"){state.editing=false;state.page=1;model.inspectGoal()}
                        .disabled(!model.canAct)
                }
                let invalid = !model.canAct || (state.draft.kind == .off && !state.draft.useMemory) || (state.draft.kind != .off && currentDisk==nil)
                if state.draft.kind != .off && !state.protectFiles {
                    Button("仅保存目标"){state.commit(model)}.disabled(invalid)
                }
                Button(state.draft.kind == .off || state.protectFiles ? "开始观察":"保存并检查"){
                    if state.draft.kind != .off && !state.protectFiles{
                        state.simple=true;state.page=0
                        state.commit(model)
                        if !state.editing {model.readQuickSpace()}
                    }else{state.commit(model,check:true)}
                }.buttonStyle(.borderedProminent).disabled(invalid)
            }else{
                Button("调整目标"){state.edit(model:model)}.disabled(!model.canAct)
                Button("结束目标"){model.finishReserveGoal()}.buttonStyle(.link)
                    .disabled(busy || !model.canAct || state.thinking || !state.selected.isEmpty)
                Spacer()
                if model.keeper.running {
                    Button(model.keeper.enabled ? "停止守护":"正在停手…"){model.stopKeeper()}.disabled(!model.keeper.enabled)
                }else if !busy && !state.thinking && (!state.selected.isEmpty || meter.review != nil){
                    Button(interruption.title){stopRound()}.buttonStyle(.link)
                }
                let amount=state.summary.bytes
                if !busy && !state.selected.isEmpty{
                    VStack(alignment:.trailing,spacing:2){
                        Text("已选 \(state.selected.count) 项"+(state.held.isEmpty ? "":" · 保留 \(state.held.count) 项")+(amount>0 ? " · 最多 "+Fmt.bytes(amount):"")).fontWeight(.medium)
                        if let detail=state.selectionDetail(diskGap:diskGap,bytes:amount){
                            Text(detail).reviewNote(.caption)
                        }
                    }
                }else if !state.held.isEmpty{
                    Text("本轮保留 \(state.held.count) 项").foregroundStyle(.secondary)
                }
                Button(state.selected.isEmpty && !state.held.isEmpty ? "查看保留项…":"打开核对单…"){
                    update()
                    state.review=true
                }.buttonStyle(.borderedProminent).disabled(busy || !model.canAct || state.selected.isEmpty && state.held.isEmpty && state.changes.isEmpty)
            }
        }.controlSize(.large).padding(.vertical,14).padding(.horizontal,22)
    }
}


private struct ComparisonSheet:View {
    let preview:ReserveComparison
    let ink:Color
    let cancel,apply:()->Void
    private func choice(_ title:String,_ endpoint:Int64,_ gap:Int64,_ offer:ReserveOffer)->some View {
        VStack(alignment:.leading,spacing:7){
            Text(title).font(.headline)
            Text(GoalMath.gib(endpoint)).font(.title2.bold().monospacedDigit()).foregroundStyle(ink)
            Text("还差 "+GoalMath.short(gap))
            Text(offer.summary).fixedSize(horizontal:false,vertical:true)
            Text("预计上限 "+Fmt.bytes(offer.bytes)).fontWeight(.medium)
            Text(gap>offer.bytes ? "仍缺 "+GoalMath.short(gap-offer.bytes):"按上限估算有机会达到")
                .reviewNote()
        }.frame(maxWidth:.infinity,alignment:.leading).padding(16)
            .background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:14))
    }
    var body:some View{
        VStack(alignment:.leading,spacing:17){
            Text("这轮让磁盘留出多少？").font(.title2.bold())
            Text("比较时可用 "+GoalMath.gib(preview.reading.free)+"。关闭此页不会更改目标。").foregroundStyle(.secondary)
            HStack(alignment:.top,spacing:14){
                choice("完整目标",preview.goal.target,preview.fullGap,preview.full)
                choice("本轮先停在",preview.stop,preview.stageGap,preview.short)
            }
            Text("采用阶段终点只改变本轮停手位置，完整目标、内存目标和保留项不变。原文件勾选会清空。核对前不会执行。")
                .font(.callout).fixedSize(horizontal:false,vertical:true)
            ReviewRow(Button("保留完整目标",action:cancel).keyboardShortcut(.cancelAction),
                Button("采用阶段终点",action:apply)).controlSize(.large)
        }.padding(24).frame(width:530).tint(ink)
    }
}

extension GoalModeView {
    private func amount(_ n:Int64)->String {WorkStudy.space(n)}
    @ViewBuilder private func overview(_ goal:SpaceGoal,_ r:DiskReading,_ pick:DiskRound.Selection)->some View {
        if let note=showNote{
            Text(note).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
        if let receipt=round.receipt,!round.dismissReceipt,receipt.belongs(goal,r),Date().timeIntervalSince(receipt.at)<1800{
            receiptView(receipt,goal)
        }
        if goal.gap(r.free)>0 {
            if DiskRound.blocked(model){
                Label(blockReason,systemImage:"hand.raised").fixedSize(horizontal:false,vertical:true)
                Button("查看当前选择与保护",action:{state.simple=false})
            }else{
                actions(goal,r,pick)
            }
        }else{
            Label("已达到目标，停止追加清理。",systemImage:"checkmark.circle.fill")
                .font(.headline).foregroundStyle(ink)
        }
        if goal.gap(r.free)>0 && !state.protectFiles {
            Divider()
            PersonalShelf(model:model,desk:model.personal,ink:ink)
        }
        if let receipt=round.receipt,!round.dismissReceipt,receipt.belongs(goal,r),Date().timeIntervalSince(receipt.at)>=1800{
            DisclosureGroup("上次处理 · "+receipt.category,isExpanded:$historyOpen){
                receiptView(receipt,goal).padding(.top,6)
            }
        }else if (round.receipt==nil || round.dismissReceipt),let work=state.workResult{
            WorkReceiptLine(result:work,ink:ink){state.workResult=nil}
        }
    }
    private var showNote:String?{model.goalMode.failure ?? model.care.failure ?? state.notice ?? round.note}
    private func pairNote(_ r:DiskReading)->String?{
        guard let plan=model.goalMode.plan,plan.expires_at==round.copiesAt,
              round.copyVolume==r.volume,round.copyVersion==model.safetyGeneration,
              plan.valid(at:r.date) else{return nil}
        return plan.incompatibleNote
    }
    private func compare(){
        model.quickSpace.note=nil
        model.inspectGoal(refresh:true)
    }
    private var blockReason:String{
        if state.protectFiles{return "本轮已暂停处理文件。"}
        if model.goalMode.receipt?.pending==true{return "有一次共享尚未完成，先核对恢复目录。"}
        if state.stage{return "本轮设有阶段目标，请按原先的停止位置继续。"}
        return "你还有一份筛选或选择。先处理原来的清单，避免混入其他文件。"
    }
    private func receiptView(_ receipt:DiskOutcome,_ goal:SpaceGoal)->some View{
        VStack(alignment:.leading,spacing:9){
            HStack{
                Text(receipt.category+"结果").font(.headline)
                Text(receipt.at.formatted(date:Calendar.current.isDateInToday(receipt.at) ? .omitted:.numeric,time:.shortened)).foregroundStyle(.secondary)
                Text(receipt.status).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button("保存本页…"){savePage()}.buttonStyle(.link)
                Button{model.quickSpace.dismissReceipt=true;state.workResult=nil}label:{Image(systemName:"xmark")}.buttonStyle(.plain).accessibilityLabel("收起本次回执")
            }
            HStack{
                Text(receipt.amountLabel+amount(receipt.processed)).fontWeight(.medium)
                Spacer()
                if let change=receipt.net {
                    Text("整盘可用"+(change<0 ? "减少 ":change>0 ? "增加 ":"未变 ")+amount(abs(change))).fontWeight(.semibold)
                }else{Text("没有取得整盘复测值")}
            }
            if let note=SpaceSteps.netExplanation(receipt.processed,receipt.net){
                Label(note,systemImage:"info.circle").fixedSize(horizontal:false,vertical:true)
                    .font(.callout).foregroundStyle(ink)
            }
            if let after=receipt.after{
                Text("可用空间  "+amount(receipt.before)+" → "+amount(after)+"    含其他应用同期读写")
                    .foregroundStyle(.secondary)
            }
            if let detail=round.detail ?? receipt.protectionNote,!detail.isEmpty {
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if let older=round.previous,let r=model.diskPulse.current,older.belongs(goal,r),older.at<receipt.at {
                Text("上一条 · "+older.category+"  "+older.status+" · "+older.amountLabel+amount(older.processed))
                    .reviewNote()
            }
            if let saveNote{Text(saveNote).foregroundStyle(.secondary)}
        }.monospacedDigit().padding(15)
        .overlay(RoundedRectangle(cornerRadius:14).stroke(ink.opacity(0.28)))
    }
    @ViewBuilder private func actions(_ goal:SpaceGoal,_ r:DiskReading,_ pick:DiskRound.Selection)->some View{
        let cached=round.cacheAt != nil
        let compared=round.copiesAt != nil
        let gap=goal.gap(r.free)
        let waiting=model.care.plan?.coachDeferred(at:r.date) ?? []
        if !pick.empty {
            HStack(alignment:.firstTextBaseline){
                Text((round.attempted.isEmpty ? "本次最多可省 ":"下一批最多可省 ")+amount(pick.bytes)).font(.title3.bold()).foregroundStyle(ink)
                Spacer()
                Text(gap>pick.bytes ? "按上限算仍差 "+amount(gap-pick.bytes):"有机会达标，按实际余量停手").foregroundStyle(.secondary)
            }
            if !pick.cache.isEmpty {
                batch("可重建缓存",dish:pick.cache[0].dish,bytes:pick.cacheSize,
                      note:cacheNote(pick.cache),button:"复核缓存",ids:pick.cache.map(\.id),sharing:false)
                DisclosureGroup("查看或保留缓存 · \(pick.cache.count) 组",isExpanded:$expand){
                    ForEach(pick.cache){item in
                        ReviewRow(Text(item.title).lineLimit(1).help(item.path)) {
                            Text(amount(item.bytes))
                            Button("本轮保留"){omit(item.path,pick)}.buttonStyle(.link)
                        }
                    }
                }.font(.callout)
            }
            if !pick.copies.isEmpty {
                if !pick.cache.isEmpty {Divider()}
                batch("相同工作副本",dish:pick.copies[0].dish,bytes:pick.copySize,
                      note:"\(pick.copies.count) 份 · 两条路径都保留，副本的文件编号会变。",button:"复核共享",ids:pick.copies.map(\.id),sharing:true)
                DisclosureGroup("查看或保留副本",isExpanded:$expandWork){
                    ForEach(pick.copies){item in
                        ReviewRow(Text(item.name).lineLimit(1).help(item.path)) {
                            Text(amount(item.bytes))
                            Button("本轮保留"){omit(item.path,pick)}.buttonStyle(.link)
                        }
                    }
                }.font(.callout)
            }
        }else if cached || compared {
            ReviewLabel(Text(cached && compared ? "本轮检查结束":cached ? "继续查找相同副本":"还可以检查缓存").font(.title3.bold()),
                Text(emptyNote(r)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true), spacing: 6)
        }else{
            AgentResult(title:"先检查可再生缓存",detail:"这一步只检查，不删除文件。",dish:.sandwich,size:54){
                Button("检查缓存"){model.readQuickSpace()}.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canAct)
            }.padding(.horizontal,16).padding(.vertical,13)
                .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:14))
                .overlay(RoundedRectangle(cornerRadius:14).stroke(ink.opacity(0.12)))
        }
        WorkProofSummary(model:model,state:state,ink:ink,open:{inspection = .plan(.files)})
        if let why=pairNote(r) {
            Text(why).reviewExplanation()
        }
        if !waiting.isEmpty {
            DisclosureGroup("暂留 \(waiting.count) 处缓存 · 不计入预计可省"){
                ForEach(Array(waiting.prefix(12).enumerated()),id:\.offset){_,row in
                    ReviewLabel(Text(row.title+"  "+amount(row.bytes)),
                        Text(row.reason).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true), spacing: 3).frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
                }
            }.font(.callout)
        }
        if cached || compared {
            Divider()
            HStack(spacing:12){
                if !cached { Button("检查缓存"){model.readQuickSpace()} }
                if !compared {Button("查找相同副本",action:compare).buttonStyle(.borderedProminent).help("在本机逐字节比对工作副本，可能需要几分钟")}
                Button("按作品查看",action:{inspection = .tasks})
                Button("查看大项占用",action:{inspection = .volume})
                Spacer()
                if !round.omitted.isEmpty || !round.ownedHolds.isEmpty {Button("撤销本页保留"){model.undoQuickHolds()}.buttonStyle(.link)}
            }.disabled(!model.canAct)
        }
    }
    private func emptyNote(_ r:DiskReading)->String{
        if round.cacheAt != nil && model.care.plan?.valid(at:r.date)==false ||
            round.copiesAt != nil && model.goalMode.plan?.valid(at:r.date)==false{return "上次清单已过期，可按需重新检查。"}
        if !round.omitted.isEmpty || !round.ownedHolds.isEmpty{return "已保留你的选择，没有另外补选。"}
        if let plan=model.goalMode.plan,round.copiesAt==plan.expires_at {
            if plan.pending{return "上次共享还有待核实的文件，请到「查看完整方案」查看恢复目录。"}
            if let why=plan.blocked{return why}
            if plan.choices.contains(where:{$0.requiresPick}){return "有些副本需要手选。请在完整方案的「深查副本」里核对，未计入预计可省。"}
            if plan.limited{return "已查范围内没有新的安全选项。未核实的文件仍保留。"}
        }
        if round.receipt?.skipped ?? 0 > 0 && round.copiesAt != nil && !round.attempted.isEmpty {
            return "本轮未通过的副本仍在原处，不会自动重试。还可以按作品或大项占用查看其他内容。"
        }
        if round.copiesAt==nil{return "没有更多已核实的缓存。缺口较大时，可继续比对工作副本，两条路径都保留。"}
        if round.cacheAt==nil{return "没有更多已核实的副本。可以单独检查可重建的缓存。"}
        return "没有更多可以安全处理的文件。已停止清理。"
    }
    private func cacheNote(_ items:[CareChoice])->String{
        let effects=Set(items.map(\.effect)).sorted()
        return "\(items.count) 组 · "+effects.joined(separator:"，")+"。"
    }
    private func batch(_ title:String,dish:WhaleDish,bytes:Int64,note:String,button:String,ids:[String],sharing:Bool)->some View{
        AgentResult(title:title+"   "+amount(bytes),detail:note,dish:dish,size:44){
            Button(button){model.reviewQuickSpace(ids,sharing:sharing)}.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canAct)
        }
    }
    private func omit(_ path:String,_ visible:DiskRound.Selection){
        model.keepQuickSpace(path,shown:visible)
    }
    private func foot(_ goal:SpaceGoal,_ r:DiskReading,_ pick:DiskRound.Selection)->some View{
        HStack{
            if let memory=state.goal {
                Button("查看内存方案",action:{state.simple=false}).buttonStyle(.link).disabled(busy)
                Text("目标 \(memory.pct)% · 退出应用需另行确认").reviewNote()
            }else{Text("主目录所在卷  "+amount(r.total)).foregroundStyle(.secondary)}
            Spacer()
            if !busy && goal.gap(r.free)>0 && !DiskRound.blocked(model) &&
                (round.copiesAt==nil || round.cacheAt==nil || showNote != nil ||
                 model.goalMode.plan?.valid(at:r.date) != true || model.care.plan?.valid(at:r.date) != true ||
                 !pick.empty) {
                Menu("重新检查"){
                    Button("仅核对缓存"){model.readQuickSpace()}
                    Button("比对工作副本",action:compare)
                }.fixedSize().disabled(!model.canAct)
            }
        }.padding(.horizontal,24).frame(height:47)
    }
    private func savePage(){
        // A floating companion or its panel can be key. Export only the
        // unique, visible goal window. Never fall back to unrelated content.
        let candidates=NSApp.windows.filter{$0.title=="鲸鱼娘 · 目标模式" && $0.isVisible && !$0.isMiniaturized}
        guard candidates.count==1,let win=candidates.first,win.attachedSheet==nil,
              let v=win.contentView,v.window===win,!v.bounds.isEmpty,
              let image=v.bitmapImageRepForCachingDisplay(in:v.bounds) else{
            saveNote="请在目标窗口中重试。";return
        }
        v.cacheDisplay(in:v.bounds,to:image)
        let panel=NSSavePanel()
        panel.allowedContentTypes=[.png]
        panel.nameFieldStringValue="鲸鱼娘-磁盘回执-\(Int(Date().timeIntervalSince1970)).png"
        guard let data=image.representation(using:.png,properties:[:]) else{
            saveNote="未能生成图片，请重试。";return
        }
        win.makeKeyAndOrderFront(nil)
        panel.beginSheetModal(for:win){answer in
            guard answer == .OK,let url=panel.url else{return}
            do{try data.write(to:url,options:.withoutOverwriting);saveNote="图片已保存。"}
            catch{saveNote="保存未完成，请使用新文件名。"}
        }
    }
}
