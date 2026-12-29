import AppKit
import SwiftUI

struct CleanupHome:View {
    let model:AppModel
    let guide:CleanupCoach
    let route:(CoachRoute)->Void
    var body:some View {
        CacheWorkspace(model:model,guide:guide,protection:model.objectives,route:route)
    }
}

/// One review surface, with a separate draft for each window. A home
/// recommendation never adopts CareState's broader set of eligible items.
struct CacheWorkspace:View {
    @ObservedObject var model:AppModel
    @ObservedObject var guide:CleanupCoach
    @ObservedObject var protection:GoalWorkspace
    let route:((CoachRoute)->Void)?
    @Environment(\.colorScheme) private var scheme
    @State var details=false
    @State var expanded=AgentBrowse()
    @State var showDepthPolicy=false
    @State var showPrograms=false
    @State private var notice:String?
    @State private var now=Date()
    @StateObject private var scan=TaskInspection()
    @State private var preparingArchive=false
    @State private var presentation:Presentation?
    @State private var afterInquiry:InquiryRoute?
    @State private var growthNext:GrowthAction?

    private enum Panel {
        case growth(Int), archive(ArchiveBridge), inquiry(CleanupInquiry), works(String?), holds
    }
    private struct Presentation:Identifiable{
        let id=UUID()
        let page:Panel
        var closing=false
    }
    private var sheet:Panel?{presentation?.page}
    private var displayed:Binding<Presentation?>{
        Binding(get:{presentation?.closing==false ? presentation:nil},set:{if $0==nil{dismiss()}})
    }
    private func dismiss(){presentation?.closing=true}
    var home:Bool {route != nil}
    var care:CareState {model.care}
    var ink:Color {scheme == .dark ? .mint:Color(red:0.015,green:0.365,blue:0.40)}
    var wash:Color {ink.opacity(scheme == .dark ? 0.10:0.065)}
    var active:Bool {guide.checking != nil || guide.running}
    var canRead:Bool {model.canAct && !protection.protectFiles && !active}
    private var origins:Bool {home && guide.originPage}
    private var canOpenWorks:Bool {
        canRead && !model.manualReviewOutsideCare && care.picks.isEmpty &&
            !protection.pausesUnattended && model.personal.selected.isEmpty
    }
    private var hasHolds:Bool {protection.pausesUnattended && !protection.protectFiles && !model.coachHolds.isEmpty}

    var body:some View {
        let room=min(646,max(375,(NSScreen.main?.visibleFrame.height ?? 767)-104))
        if home {
            workspace(room)
                .sheet(item:displayed,onDismiss:dismissed){panel($0.page)}
                .onAppear{
                    model.reviewingCoachChoices=details
                    if model.workspacePage==nil{guide.enter(model)}else{requested()}
                }
                .onChange(of:model.workspacePage){_ in requested()}
                .onChange(of:details){model.reviewingCoachChoices=$0}
                .onChange(of:guide.running){if $0{details=false}}
                .onDisappear{guide.leave(model)}
                .onChange(of:model.canAct){enabled in
                    if case .inquiry=sheet{return}
                    if enabled {guide.refreshIfNeeded(model)}
                }
                .onChange(of:model.safetyGeneration){_ in details=false;guide.refreshIfNeeded(model)}
                .onChange(of:guide.originPage){_ in notice=nil}
                .onChange(of:guide.checking){next in if next != nil{notice=nil;details=false};now=Date()}
                .onReceive(Timer.publish(every:10,on:.main,in:.common).autoconnect()){date in
                    guard NSApp.isActive else{return}
                    if case .inquiry=sheet{return}
                    if case .works=sheet{return}
                    now=date
                    guide.refreshIfNeeded(model)
                    if details && guide.plan?.valid(at:date) != true{details=false}
                }
        }else{workspace(room)}
    }
    private func workspace(_ room:CGFloat)->some View{
        VStack(spacing:0){
            header
            if !home {lastResult}
            Divider()
            if origins {sources}
            else if home {review(guide.plan,rows:guide.items(model,at:now))}
            else if let plan=care.plan,care.phase == .idle || care.phase == .confirming {
                review(plan,rows:care.listed)
            }else{progress}
            if home {
                Divider()
                HStack {
                    Button{route?(.policies)} label:{Label(model.coachAutoLine,systemImage:"clock.arrow.circlepath")}.buttonStyle(.link)
                    Spacer(minLength:4)
                    if model.coachResume != .goal || origins {Button("设定空间目标…"){route?(.goal)}.buttonStyle(.link)}
                    Button("智能扫描…"){route?(.overview)}.disabled(active).buttonStyle(.borderedProminent).help("只扫描，不会自动处理文件")
                }.padding(.horizontal,23).frame(height:55)
            }
        }.frame(minWidth:home ? 554:720,idealWidth:home ? 590:840,maxWidth:home ? 825:.infinity,
                minHeight:home ? min(room,420):480,idealHeight:home ? room:640,maxHeight:home ? 800:.infinity)
            .tint(ink)
    }

    @ViewBuilder private func review(_ plan:CarePlan?,rows:[CareChoice])->some View{
        if !home,let plan {overview(plan)}
        ScrollView {
            VStack(alignment:.leading,spacing:14){
                if home{
                    lead(rows)
                    if !protection.protectFiles && !guide.running && !details {
                        let links=SpaceLaunchers(sources:{guide.showSources(model)},works:{openWorks()},
                            enabled:canRead,mayOpenWorks:canOpenWorks)
                        PersonalShelf(model:model,desk:model.personal,ink:ink,launchers:links)
                    }
                    if let note=notice ?? guide.failure,plan != nil {Text(note).reviewExplanation()}
                }
                if let plan,!home || details && !guide.folded && model.coachResume==nil && plan.valid(at:now){
                    if !home{context(plan)}
                    checklist(rows,in:plan)
                    if !home{additional(plan)}
                }
            }.padding(.horizontal,20).padding(.vertical,15)
        }
        if !home,let plan{
            Divider()
            confirmation(plan)
        }
    }
    private var header:some View{
        HStack(spacing:12){
            if home {
                if origins{
                    Button{guide.back(model)} label:{Label("返回",systemImage:"chevron.left")}.buttonStyle(.link)
                    Text("空间去哪了").font(.headline)
                }else if let disk=model.diskPulse.current ?? DiskReading.current(){
                    let free=Text("可用 "+Fmt.bytes(disk.free)).font(.headline).foregroundStyle(ink)
                    let total=Text("共 "+Fmt.bytes(disk.total)).foregroundStyle(.secondary)
                    ViewThatFits(in:.horizontal){
                        HStack{Image(systemName:"internaldrive.fill").foregroundStyle(ink);free;total}
                        ReviewLabel(free,total,spacing:2)
                    }.monospacedDigit().lineLimit(1)
                }else{Text("暂时读不到磁盘余量")}
                Spacer()
                Button("谁在占空间"){open(.growth(900))}.buttonStyle(.link).disabled(active)
                if !origins{
                    ProjectArchiveButton(action:openArchive)
                        .disabled(preparingArchive || !model.canAct || model.personal.presenting ||
                                  model.personal.thinking || !model.personal.selected.isEmpty || active)
                }
                Button(action:refresh){Image(systemName:"arrow.clockwise").frame(width:21,height:22)}
                    .buttonStyle(.plain).disabled(!canRead).accessibilityLabel("重新检查").help("重新检查")
                more
            }else{careHeader}
        }.padding(.horizontal,21).frame(height:home ? 57:72)
    }

    private var more:some View{
        Menu("更多"){
            if hasHolds{Button("查看本轮保留"){open(.holds)}}
            Button("检查可再生缓存…"){route?(.care)}.disabled(active)
            Button("帮我多找点…"){open(.inquiry(CleanupInquiry()))}.disabled(!canRead || !CleanupInquiry.canRead(model))
            if details{Button("返回概览"){details=false}}
            Button("查重与旧文件…"){route?(.files)}.disabled(!model.canAct)
            if !model.reviewItems.isEmpty{Button("待确认 \(model.reviewItems.count) 项…"){route?(.review)}.disabled(!model.canAct)}
            Divider()
            Button("资源体检…"){route?(.resources)}
            if model.coachResume == .goal && (hasHolds || guide.plan != nil || DiskRound.blocked(model)){
                Button("查看目标模式…"){route?(.goal)}.disabled(active)
            }
            Divider()
            Button("保护文件或文件夹…"){route?(.protection)}
            Button("胃里与恢复…"){route?(.stomach)}
        }.fixedSize().menuStyle(.borderlessButton)
    }

    // Only the home window owns local scans and the sheet stack.
    private func open(_ panel:Panel){
        guard sheet==nil,!preparingArchive else{return}
        presentation=Presentation(page:panel)
    }
    private func requested(){
        guard let request=model.workspacePage else{return}
        model.workspacePage=nil
        guard request.allowed(model),!active,sheet==nil,!preparingArchive else{return}
        switch request.topic{
        case .growth:open(.growth(Int(request.seconds)))
        case .works:openWorks()
        case .archive:openArchive()
        default:break
        }
    }
    private func openWorks(_ query:String?=nil){
        guard sheet==nil,!preparingArchive else{return}
        scan.refresh(model)
        open(.works(query))
    }
    @ViewBuilder private func panel(_ page:Panel)->some View {
        switch page{
        case .growth(let seconds):
            GrowthView(desk:model.growth,rules:GrowthRules.snapshot(model),ink:ink,
                finish:{next in growthNext=next;dismiss()},seconds:seconds)
        case .archive(let gate):ProjectArchivePage(model:model,bridge:gate,ink:ink){dismiss()}
        case .inquiry(let owner):
            CleanupInquirySheet(model:model,coach:guide,ink:ink,state:owner){next in afterInquiry=next;dismiss()}
        case .works(let query):
            TaskReviewSheet(model:model,state:protection,scan:scan,ink:ink,initialQuery:query,fromHome:true){dismiss()}
        case .holds:heldItems
        }
    }
    private func dismissed(){
        let previous=sheet
        presentation=nil
        switch previous{
        case .archive:
            model.archiveDesk=nil
            model.personal.presenting=false
            model.personal.appear(model)
            guide.refreshIfNeeded(model)
        case .works:
            if scan.busy && !scan.storing {scan.clear()}
            scan.refresh(model)
        case .inquiry(let owner):
            if model.cleanupInquiry===owner,!owner.applying{owner.leave()}
            if model.cleanupInquiry==nil{model.reviewingCoachChoices=details}
            guide.refreshIfNeeded(model)
        case .holds:guide.refreshIfNeeded(model)
        default:break
        }
        let growth=growthNext,next=afterInquiry
        growthNext=nil
        afterInquiry=nil
        DispatchQueue.main.async{
            switch growth {
            case .goal:
                if model.goalMode.session==nil && model.canAct && !protection.editing && protection.selected.isEmpty && !protection.stage{
                    protection.edit(model:model)
                    protection.draft.kind = .percent
                    protection.draft.diskPercent=model.growth.history.targetPercent
                }
                route?(.goal)
            case .care:route?(.care)
            case .policy:route?(.policies)
            case .memory:route?(.resources)
            case .workspace:
                if canOpenWorks{openWorks()}else{notice="请先完成当前检查或选择。"}
            case nil:
                if case .open(let target)=next {route?(target)}
                if case .cache=next{
                    guide.folded=false
                    details=true
                    if guide.plan?.valid(at:Date()) != true{refresh()}
                }
            }
        }
    }

    private func refresh(){
        notice=nil
        guide.check(origins ? .sources:.caches,model,deep:origins && guide.thorough)
    }
    private func openArchive(){
        let desk=model.personal
        guard !preparingArchive,!desk.presenting,desk.selected.isEmpty,model.canAct,!active else{return}
        _=desk.pauseQuickForAnalysis()
        guard desk.canEdit else{return}
        desk.presenting=true;preparingArchive=true
        let generation=model.safetyGeneration
        let stamps=ArchiveBridge.stamps()
        ForageCLI.shared.run(["project-guards"],as:ProtectedResult.self){answer in
            preparingArchive=false
            guard case .success(let protected)=answer,generation==model.safetyGeneration,stamps==ArchiveBridge.stamps(),
                  let held=try? PersonalHolds(home:URL(fileURLWithPath:NSHomeDirectory())).read() else{
                desk.presenting=false;model.alert("请稍后重试","暂时不能核实保护记录，未处理项目。");return
            }
            var scope=ArchiveScope.live
            scope.forbidden=protected.paths;scope.held=held
            let items=ArchiveBridge.projects(home:scope.home,tasks:scan.report,desk:desk)
            let gate=ArchiveBridge(agent:model.agent,scope:scope,projects:items,begin:{desk.beginHistory(model)},
                end:{changed in desk.endHistory(model,changed:changed)},
                allowed:{path in
                    generation==model.safetyGeneration && !model.objectives.denyFiles([path]) &&
                    !model.protectedPaths.contains(where:{ArchiveFS.intersects(path,$0)}) &&
                    stamps==ArchiveBridge.stamps()
                },diskTarget:model.objectives.target(model))
            open(.archive(gate))
        }
    }

    private func lead(_ rows:[CareChoice])->some View{
        let resume=model.coachResume
        let offering = !rows.isEmpty && !guide.folded && !guide.running && resume==nil
        return HStack(spacing:17){
            if offering {FoodPlate(dish:rows.first?.dish ?? .cookie,size:86)}
            else{PetPortrait(pose:active ? "sweep":"wave",animated:true).frame(width:86,height:86)}
            VStack(alignment:.leading,spacing:9){
                if guide.running{
                    heading("正在复核所选缓存","文件有变化就跳过。")
                    StopCachesButton(model:model).disabled(care.phase != .applying)
                }else if guide.checking != nil {checking}
                else if let text=guide.receipt{
                    heading("本次结果",text)
                    Button("再检查一次",action:refresh).disabled(!canRead)
                }else if let resume{resumeChoice(resume)}
                else if let plan=guide.plan,plan.valid(at:now){
                    if guide.folded{
                        heading("本次已跳过","没有处理这份清单。原有自动清理设置不变。")
                        Button("再看看"){guide.folded=false}.buttonStyle(.link)
                    }else if !rows.isEmpty {approval(rows)}
                    else{
                        let waiting=plan.coachDeferred(at:now)
                        heading("暂时不用清缓存",plan.report.limited || plan.web?.limited==true ? "部分位置未查完。":"没有适合直接清理的缓存。")
                        if waiting.isEmpty{Button("看看空间去哪了"){guide.showSources(model)}.disabled(!canRead)}
                        else{Button(details ? "收起原因":"为什么先保留这 \(waiting.count) 处？"){details.toggle()}.buttonStyle(.link)}
                    }
                }else if !model.canAct && guide.plan==nil && guide.failure==nil{
                    heading("还有一项检查在进行","等检查完成后再看缓存。")
                    if model.disk.phase == .scanning {Button("查看进度"){route?(.overview)}}
                }else{
                    let fresh=guide.plan==nil && guide.failure==nil
                    heading(fresh ? "先看看缓存":"需要重新检查",guide.failure ?? (fresh ? "只检查文件，清理前会请你确认。":"上次检查已过期，文件留在原处。"))
                    Button(fresh ? "开始检查":"重新检查",action:refresh).disabled(!canRead)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.padding(18).background(LinearGradient(colors:[wash,ink.opacity(0.023)],
            startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:18))
    }
    private func heading(_ title:String,_ note:String)->some View{
        ReviewLabel(Text(title).font(.system(size:21,weight:.semibold)),
            Text(note).reviewExplanation().textSelection(.enabled),spacing:7)
    }
    @ViewBuilder private func resumeChoice(_ destination:CoachRoute)->some View{
        if destination == .goal && hasHolds{
            heading("本轮已保留文件","后台清理已暂停。退出鲸鱼娘后，本轮保留会失效。")
            Button("查看本轮保留"){open(.holds)}.buttonStyle(.borderedProminent)
        }else if destination == .goal,let goal=model.goalMode.session,let r=model.diskPulse.current,
                 goal.matches(r,at:r.date),!DiskRound.blocked(model){
            let gap=goal.gap(r.free)
            let target=goal.percent.map{"目标是留出 \($0)% 磁盘空间"} ?? "目标可用 "+GoalMath.gib(goal.target)
            ReviewRow(heading(gap==0 ? "磁盘余量已达标":target,gap==0 ? "已停止追加清理。":"可用 "+GoalMath.share(r.free,r.total)+"，还差 "+GoalMath.short(gap))){
                Button("查看目标"){route?(.goal)}.buttonStyle(.borderedProminent).accessibilityHint("查看磁盘和内存余量，不会开始清理")
            }
            SpaceRule(ink:ink,free:r.free,total:r.total,target:goal.target)
        }else{
            let step=destination == .goal ? "目标模式":destination == .overview ? "智能扫描":
                destination == .files ? "菜单":destination == .review ? "待确认清单":"空间管家"
            heading("继续上次的选择",protection.protectFiles && destination == .goal ? "本轮已暂停处理文件，可在目标模式调整。":step+"里有你选好的项目。")
            Button(destination == .goal ? "打开目标模式":"查看清单"){route?(destination)}.buttonStyle(.borderedProminent)
        }
    }
    private var checking:some View{
        let title=guide.deeper ? "深入查看空间来源":guide.checking == .sources ? "查看空间来源":"核对闲置缓存"
        return VStack(alignment:.leading,spacing:8){
            HStack{ProgressView().controlSize(.small);Text("正在"+title).font(.headline)}
            Text(guide.progress.count ?? (guide.deeper ? "大约需要 30 秒，可随时停止。":"只在本机查看，不移动或删除文件。")).reviewNote()
            Button("停止检查"){guide.cancel(model)}
        }
    }

    @ViewBuilder private var sources:some View{
        if guide.checking != nil {checking.frame(maxWidth:.infinity,maxHeight:.infinity)}
        else if let report=guide.sources,report.valid(now){
            let rows=guide.rows(in:model,at:now)
            let chosen=rows.first{$0.id==guide.sourceID} ?? rows.first
            VStack(alignment:.leading,spacing:12){
                HStack{
                    let order=Binding(get:{guide.order},set:{guide.choose($0);notice=nil})
                    AgentTabs("按什么看",order,[CoachOrder.suggested,.size,.recent,.idle].map{($0,$0.rawValue)}).frame(maxWidth:366)
                    Spacer()
                    if guide.hasHidden{Button("还原"){guide.undoLater()}.buttonStyle(.link).help("显示所有暂时收起的目录")}
                    if report.limited && !guide.thorough{
                        Button("深入查看"){guide.check(.sources,model,deep:true)}.disabled(!canRead).help("约 30 秒，只检查文件")
                    }
                }
                if let failure=guide.failure{Text(failure+" 下方是上次的结果。").reviewNote()}
                AgentPreview(spacing:11,trailing:5,bottom:6){
                    if let chosen{
                        focused(chosen)
                        if let notice{Text(notice).reviewNote()}
                        ForEach(rows.filter{$0.id != chosen.id}){row in
                            Button{guide.sourceID=row.id;notice=nil}label:{
                                AgentResult(title:row.label,detail:"",dish:row.dish,size:31,amount:amount(row),compact:true){
                                    Image(systemName:"chevron.right").reviewNote(.caption)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).help(row.folder)
                        }
                    }else{Text(guide.hasHidden ? "已暂时收起这些目录。":"本次检查没有符合条件的目录。").reviewNote()}
                }.id(chosen?.id)
                Text(scope(report)).reviewExplanation()
            }.padding(.horizontal,23).padding(.vertical,16)
        }else{
            VStack{
                Text(guide.failure ?? "上次结果已过期。").foregroundStyle(.secondary)
                Button("重新查看",action:refresh).disabled(!canRead)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }
    private func amount(_ row:CoachSource)->String {
        (row.limited ? "至少 ":"")+Fmt.bytes(guide.order.amount(row))
    }
    private func scope(_ report:CoachReport)->String{
        let suffix=report.limited ? "只列出这次看到的部分目录。":""
        switch guide.order{
        case .idle:return "14 天未见读写的文件仍可能有用。"+suffix
        case .recent:return "过去 24 小时写过的文件占用，包括改写的旧文件。"+suffix
        case .suggested:return "优先看较久没动的缓存和构建文件。这里显示的是占用量。"+suffix
        case .size:return "占用量不一定都能清理。"+suffix
        }
    }
    private func focused(_ row:CoachSource)->some View{
        VStack(alignment:.leading,spacing:9){
            HStack(spacing:11){
                FoodPlate(dish:row.dish,size:43)
                ReviewLabel(Text(row.label).font(.headline).lineLimit(2).truncationMode(.middle),
                    Text(row.mainFormats ?? row.category).reviewNote().lineLimit(1).truncationMode(.tail), spacing: 3)
                Spacer()
                Text(amount(row)).font(.system(size:18,weight:.semibold,design:.rounded)).monospacedDigit().fixedSize()
            }
            if let delta=guide.trend.rising[row.id]{
                Text("连续两次增长，上次检查后增加了 "+Fmt.bytes(delta)+"。").foregroundStyle(ink)
            }else if (guide.order == .size || guide.order == .suggested) && (row.cold>0 || row.recent>0) {
                Text([row.cold>0 ? "14 天未见读写 "+Fmt.bytes(row.cold):nil,row.recent>0 ? "24 小时内写过 "+Fmt.bytes(row.recent):nil].compactMap{$0}.joined(separator:"　")).foregroundStyle(ink)
            }
            Text(row.guidance).fixedSize(horizontal:false,vertical:true).help(row.reason+row.cost)
            Text("~/"+row.folder).reviewNote()
                .lineLimit(2).truncationMode(.middle).help("~/"+row.folder).textSelection(.enabled)
            HStack(spacing:13){
                if model.coachResume==nil && !row.changing{
                    if let query=row.workQuery{
                        Button("核对这份作品"){openWorks(query)}.disabled(!canRead)
                    }else if row.priority>0 && ["build","deps","cache"].contains(row.kind){
                        Button("核对可暂存项"){
                            guard guide.rows(in:model,at:Date()).contains(row) else{notice="结果已过期，请重新查看。";return}
                            route?(.source(row))
                        }.disabled(!canRead)
                    }
                }
                Button("访达定位"){
                    guard guide.rows(in:model,at:Date()).contains(row),VolumeInventory.reveal(row.folder,area:"home",file:false) else{
                        notice="目录位置或保护已变化，请重新查看。";return
                    }
                }
                Button("暂时收起"){guide.later(row);notice=nil}.buttonStyle(.link)
                Spacer(minLength:1)
                Button("保护此目录…"){guide.protect(row,model)}.buttonStyle(.link).disabled(!canRead || model.coachResume != nil)
            }.padding(.top,3)
        }.padding(15).background(wash,in:RoundedRectangle(cornerRadius:14))
    }

    @State private var holdNotice:String?
    private var heldItems:some View{
        AgentPanel("本轮保留",width:518,height:340,close:{dismiss()}){
            Text(protection.pausesUnattended ? "后台清理已暂停。想一直保留，请在「更多」中添加长期保护。":"本轮没有保留的文件。").reviewExplanation()
            if let holdNotice {Text(holdNotice).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)}
            Divider()
            AgentPreview(spacing:12,trailing:7){
                ForEach(model.coachHolds){row in
                    ReviewRow(ReviewLabel(Text(row.title).fontWeight(.medium),Text(row.location).reviewNote().textSelection(.enabled))){
                        Button("取消保留…"){remove(row)}.buttonStyle(.link).fixedSize()
                            .disabled(!model.canAct || protection.protectFiles || protection.review)
                    }
                    Divider()
                }
            }
        }.tint(ink).onDisappear{holdNotice=nil}
    }
    private func remove(_ row:CoachHold){
        var confirmed=false
        let ok=model.cancelCoachHold(row){
            let alert = NSAlert(review: "取消这个位置的本轮保留？",
                cancel: "继续保留", action: "取消保留")
            alert.informativeText=row.location+"\n\n这次操作只解除保留，不会勾选文件。若这是最后一项保留，之前已授权的后台清理可能恢复。长期保护不变。"
            confirmed=alert.confirmed()
            return confirmed
        }
        if ok {
            holdNotice=protection.pausesUnattended ? "已取消这项保留，其余保留不变。":"已取消这项保留，原有的自动清理授权仍有效。"
        }else if confirmed{holdNotice="清单已变化，请重新查看。"}
    }
}

