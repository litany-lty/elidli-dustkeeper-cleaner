import AppKit
import SwiftUI
import Combine

struct WorkGoalView:View {
    @ObservedObject var model:AppModel
    @Environment(\.colorScheme) private var scheme
    private var reading:DiskReading? {
        guard let reading=model.diskPulse.current,(0...5).contains(Date().timeIntervalSince(reading.date)) else{return nil}
        return reading
    }
    @State private var custom="10"
    @State private var increment=true
    @State private var estimateOnly=false
    @State private var editing=false
    @State private var list:Page = .copies
    @State private var evidence:GoalBucket?
    @State private var details:SharedWorkCopy?
    @State private var filter=""
    @State private var category="全部"
    @State private var onlySelected=false
    @State private var showReceipt=false
    enum Page {case copies,overview}
    private var s:GoalState {model.goalMode}
    private var session:SpaceGoal? {s.session}
    private var accent:Color {scheme == .dark ? .mint : Color(red:0.02,green:0.35,blue:0.41)}
    private var soft:Color {accent.opacity(scheme == .dark ? 0.12:0.065)}
    private var gap:Int64? {if let reading{return session?.gap(reading.free)};return nil}
    private var met:Bool {gap==0}
    private var request:CareGoal? {
        let raw=custom.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let n=CareRequest.quantity(raw+"gb") else{return nil}
        return increment ? .gain(n):.floor(n)
    }
    private var available:Bool {model.canAct && !editing}
    private var welcome:Bool {s.plan==nil && s.receipt==nil && session==nil && s.phase == .idle}
    private func sample(){
        if let d=DiskReading.current(){model.diskPulse.record(d)}
        clearIfReached()
    }
    private func clearIfReached(){
        if (met || reading==nil) && s.phase == .idle && !s.selection.isEmpty {
            model.goalMode.selection=[]
            model.goalMode.selectionNote=met ? "当前已达标，已清空勾选。":"读不到当前余量，已撤销勾选。"
        }
    }
    private func updateSelection(){
        guard !s.selection.isEmpty,let plan=s.plan else{return}
        model.goalMode.restrictSelection(to:plan.choices.filter{
            (category=="全部" || $0.kind==category) && $0.matches(filter)
        })
    }
    private func clearFilters(){category="全部";filter="";onlySelected=false}
    private func scan(){
        clearFilters()
        list = .copies
        model.inspectGoal(refresh:true)
    }
    private func go(){
        guard let request,model.setGoal(request,restart:editing) else{return}
        sample()
        editing=false
        list = .copies
        clearFilters()
        if !met {model.inspectGoal(request)}
    }

    var body:some View {
        VStack(spacing:0) {
            top
            if let note=s.failure{warning(note)}
            if let hint=s.selectionNote,s.phase == .idle {
                ReviewRow(Text(hint).font(.callout),
                    Button{model.goalMode.selectionNote=nil}label:{Image(systemName:"xmark")}.buttonStyle(.plain).accessibilityLabel("收起勾选提示")).padding(.horizontal,22).padding(.vertical,6).background(soft)
            }
            if s.canStop || s.applying {
                progress
            } else {
                if let receipt=s.receipt {result(receipt)}
                if let plan=s.plan {
                    analysis(plan)
                } else {start}
            }
            Divider()
            controls
        }
        .frame(minWidth:680,idealWidth:762,maxWidth:.infinity,minHeight:525,idealHeight:646,maxHeight:.infinity)
        .onAppear{
            sample()
            if model.objectives.showInventory{
                list = .overview
                model.objectives.showInventory=false
            }
        }
        .onChange(of:filter){_ in updateSelection()}
        .onChange(of:category){_ in updateSelection()}
        .onChange(of:session){_ in editing=false;sample()}
        .onChange(of:s.phase){phase in
            if phase == .checking {clearFilters();list = .copies;editing=false}
            sample()
        }
        .onChange(of:reading?.date){_ in clearIfReached()}
        .sheet(item:$evidence){row in GoalEvidenceView(bucket:row)}
        .sheet(item:$details,content:copyDetail)
        .sheet(isPresented:$showReceipt){if let r=s.receipt{receipt(r)}}
    }

    @ViewBuilder private var top:some View {
        if let session,!editing {
            let progress=reading.map{session.progress($0.free)} ?? 0
            VStack(spacing:9){
                HStack(alignment:.firstTextBaseline,spacing:12){
                    let title=gap.map{$0==0 ? "已达标":"还差 "+Fmt.bytes($0)} ?? "正在读取空间"
                    Text(title).font(.system(size:23,weight:.bold,design:.rounded)).foregroundStyle(accent)
                    Text((session.incremental ? session.request.label+" · ":"")+"目标可用 "+Fmt.bytes(session.target)).foregroundStyle(.secondary)
                    Spacer()
                    Button("更改目标…",action:edit).disabled(!model.canAct)
                    if s.plan != nil {Button("重新深查",action:scan).disabled(!available)}
                }
                ProgressView(value:progress).tint(accent).accessibilityLabel("空间目标进度")
                HStack{
                    Text("开始时 "+Fmt.bytes(session.baseline))
                    Spacer()
                    if let reading,let motion=session.movement(reading.free) {
                        Text(motion).foregroundStyle(reading.free>=session.baseline ? accent:Color.secondary)
                            .help("磁盘净变化包含同期其他应用和系统的读写。")
                        Spacer()
                    }
                    Text(reading.map{"当前可用 "+Fmt.bytes($0.free)} ?? "当前空间未知")
                }.reviewNote()
            }.monospacedDigit().padding(.horizontal,22).padding(.vertical,14).background(soft)
        }else if !welcome && s.phase == .idle{
            input.padding(.horizontal,22).padding(.vertical,14).background(soft)
        }
    }

    private var input:some View{
        let estimate=welcome && estimateOnly
        let mode=Binding(get:{estimate ? 2:increment ? 0:1},set:{v in estimateOnly=v==2;if v != 2{increment=v==0}})
        return VStack(spacing:10){
            HStack(spacing:12){
                AgentTabs("空间目标",mode,welcome ? ["再腾出","留足","先估算"]:["再腾出","留足"]).fixedSize()
                if !estimate{
                    TextField("自定",text:$custom).multilineTextAlignment(.trailing).frame(width:76)
                        .accessibilityLabel("自定空间大小，单位 GB").onSubmit{if model.canAct{go()}}
                    Menu("GB"){ForEach([1,5,10,20,30,50,100],id:\.self){n in Button("\(n) GB"){custom=String(n)}}}
                        .fixedSize().accessibilityLabel("常用目标")
                }
                if editing {Button("取消"){editing=false}}
                Button(estimate ? "估算能省多少":s.plan==nil ? "按目标检查":"设置目标"){
                    if estimate{scan()}else{go()}
                }.buttonStyle(.borderedProminent).tint(accent).disabled(!estimate && request==nil || reading==nil)
                if !welcome,s.plan != nil {Button("重新深查",action:scan).disabled(!available)}
            }.controlSize(.large).disabled(!model.canAct)
            HStack{
                Text(reading.map{"当前可用 "+Fmt.bytes($0.free)} ?? "空间未知")
                if !estimate && request==nil {Text("请输入大于零的数值，最多三位小数。").foregroundStyle(.orange)}
                else if welcome {Text("只在本机检查，处理前等你确认。")}
            }.reviewNote()
        }.frame(maxWidth:.infinity)
    }
    private func edit(){
        if let session {
            let amount=session.incremental ? session.target-session.baseline : session.target
            increment=session.incremental
            custom=String(format:"%.3f",Double(amount)/1e9)
                .replacingOccurrences(of:#"\.?0+$"#,with:"",options:.regularExpression)
        }
        editing=true
    }
    private var welcomePanel:some View {
        VStack(spacing:19) {
            Spacer(minLength:4)
            ZStack {
                LinearGradient(colors:scheme == .dark ? [Color(red:0.07,green:0.2,blue:0.26),Color(red:0.08,green:0.32,blue:0.36)] :
                    [Color(red:0.88,green:0.97,blue:0.98),Color(red:0.72,green:0.9,blue:0.94)],startPoint:.topLeading,endPoint:.bottomTrailing)
                Tide()
                HStack(spacing:20) {
                    VStack(alignment:.leading,spacing:12){
                        Text("这次想腾多少空间？").font(.system(size:23,weight:.bold,design:.rounded))
                        Text("我先找内容相同的工作副本。\n两份都留着，也能单独编辑。")
                            .lineSpacing(4).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                    Spacer(minLength:0)
                    ZStack(alignment:.bottomLeading) {
                        PetPortrait(pose:"glasses",animated:true).frame(width:154,height:131)
                        FoodPlate(dish:.twins,size:57,selected:true).offset(x:-16,y:8)
                    }
                }.padding(.horizontal,32)
            }.frame(maxWidth:580,minHeight:142,idealHeight:163,maxHeight:186).clipShape(RoundedRectangle(cornerRadius:20))
            input
            Spacer(minLength:4)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    @ViewBuilder private var start:some View {
        if welcome {welcomePanel}
        else {continuation}
    }
    private var continuation:some View {
        VStack(spacing:14) {
            Spacer(minLength:6)
            HStack(spacing:8) {
                DishArt(dish:.sandwich,size:48).rotationEffect(.degrees(-9))
                FoodPlate(dish:.twins,size:88,selected:met)
                DishArt(dish:.popcorn,size:48).rotationEffect(.degrees(9))
            }.accessibilityHidden(true)
            Text(met ? "够用了，剩下的先留着" : s.receipt == nil ? "先找出占了两份空间的工作副本" : "接着找，还是先留着？")
                .font(.title3.bold()).multilineTextAlignment(.center)
            Text(met ? "重新打开能看到空间变化。除非再次确认，我不会继续处理。" :
                    "我会逐份核对内容。共享后，两个文件都留在原处，都能单独编辑。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
            if !met && s.receipt?.pending != true {
                Button(session == nil ? "先查能省多少" : "重新核实工作副本"){scan()}
                    .controlSize(.large).disabled(!available)
            }
            Spacer(minLength:8)
        }.frame(maxWidth:.infinity,maxHeight:.infinity).padding(.horizontal,22)
    }

    private var progress:some View {
        let step=model.inspection
        let began=(s.applying ? model.sharingTask:model.inspectionTask)?.began ?? Date()
        return VStack(spacing:14){
            Spacer()
            FoodPlate(dish:.twins,size:76,selected:true)
            Text(s.phase == .stopping ? "正在核实最后一份副本" : step.label).font(.title3.bold())
            HStack {
                if let value=step.portion{ProgressView(value:value).tint(accent)}
                else{ProgressView().progressViewStyle(.linear).tint(accent)}
            }.frame(maxWidth:385)
            HStack(spacing:8) {
                if let count=step.count{Text(count)}
                Text(began,style:.timer).monospacedDigit().fixedSize()
            }.reviewNote()
            Text(s.applying ? "只处理你已确认的副本。停止后会给出实测结果。" : "只在本机比对，未更改文件。可以随时停止。")
                .foregroundStyle(.secondary)
            Spacer()
        }.frame(maxWidth:.infinity,maxHeight:.infinity).padding(.vertical,8)
    }

    private func warning(_ message:String)->some View {
        Label(message,systemImage:"exclamationmark.circle").foregroundStyle(.orange)
            .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,22).padding(.vertical,8)
    }
    private func result(_ receipt:GoalReceipt)->some View {
        AgentResult(title:receipt.summary,detail:receipt.status,dish:.twins,size:30){
            Button("本轮明细"){showReceipt=true}
        }.monospacedDigit().padding(.horizontal,22).padding(.vertical,10).background(soft)
    }


    private func analysis(_ plan:GoalAnalysis)->some View {
        VStack(spacing:0) {
            HStack(spacing:14) {
                AgentTabs("查看清单",$list,[(.copies,"工作副本  \(plan.choices.count)"),
                    (.overview,"创作清单  \(Fmt.bytes(plan.overview_bytes))")]).frame(maxWidth:340)
                Spacer()
                Button("范围与续查…"){model.onResources?(3)}.buttonStyle(.link)
                Text("已全文比对 \(plan.compared.formatted()) 份").reviewNote()
            }.padding(.horizontal,22).padding(.vertical,12)
            if let blocked=plan.blocked {warning(blocked)}
            else if !plan.valid(at:Date()) {warning("上次清单已过期，请重新深查。")}
            else if plan.limited || plan.overview_limited {
                Text(plan.scope?.first?.reason ?? "部分目录未查完，可在「范围与续查」选择具体的工作目录。")
                    .reviewNote().lineLimit(2).padding(.horizontal,18)
            }
            if plan.valid(at:Date()),plan.observationLabel != nil {
                CopyObservationLink(plan:plan).padding(.horizontal,22).padding(.bottom,6)
            }
            if list == .overview {
                inventory(plan)
            }else{
                copies(plan)
            }
        }
    }

    private func inventory(_ plan:GoalAnalysis)->some View {
        VStack(alignment:.leading,spacing:8){
            Text((plan.overview_savings>0 ? "其中 "+Fmt.bytes(plan.overview_savings)+" 已列入工作副本，两边的容量不能相加。" : "这里按占用分类，保留的文件不计入可省空间。") +
                 (plan.overview_limited ? " 部分目录只统计到可见内容。" : ""))
                .reviewExplanation().padding(.horizontal,22)
            Divider()
            if plan.overview.isEmpty {
                Text("没有可展开的创作条目。").foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                AgentPreview{
                    ForEach(plan.overview){bucket in
                        Button {evidence=bucket} label:{
                            HStack(spacing:13) {
                                DishArt(dish:bucket.kind.contains("共享") ? .twins : bucket.kind.contains("逐帧") ? .popcorn : bucket.kind.contains("模型") ? .sushi : .bento,size:34)
                                VStack(alignment:.leading,spacing:5) {
                                    HStack {Text(bucket.kind).fontWeight(.semibold);Text("\(bucket.count) 项").foregroundStyle(.secondary)}
                                    Text(bucket.detail).reviewExplanation().multilineTextAlignment(.leading)
                                }
                                Spacer(minLength:10)
                                Text(Fmt.bytes(bucket.bytes)).monospacedDigit().fontWeight(.medium)
                                Image(systemName:"chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }.padding(.vertical,10).padding(.horizontal,22).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider().padding(.leading,69)
                    }
                }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
    }

    private func copies(_ plan:GoalAnalysis)->some View {
        let rows=plan.choices.filter{
            (category=="全部" || $0.kind==category) && (!onlySelected || s.selection.contains($0.id)) && $0.matches(filter)
        }
        let eligible=plan.valid(at:Date()) && available && !met && reading != nil
        let projection=GoalProjection(rows:rows,selection:s.selection,plan:plan,gap:gap,filtered:category != "全部" || !filter.isEmpty || onlySelected)
        return VStack(spacing:0){
            HStack(alignment:.center,spacing:10){
                VStack(alignment:.leading,spacing:4){
                    Text(projection.title)
                        .font(.title3.bold()).foregroundStyle(accent)
                    Text(projection.hint).reviewExplanation()
                }
                Spacer()
                if !plan.choices.isEmpty {
                    Button("按目标选取"){
                        sample()
                        guard let gap else{return}
                        model.goalMode.selectionNote=nil
                        model.goalMode.selection=GoalState.recommend(rows,gap:gap)
                        onlySelected=false
                    }.disabled(!eligible || session==nil || !rows.contains(where:{!$0.requiresPick}) || onlySelected)
                        .help("按筛选重新选取，最多 768 份。成品报告和数值副本需手动勾选。")
                }
            }.padding(.horizontal,22).padding(.vertical,8)
            if !plan.choices.isEmpty {
                HStack(spacing:12) {
                    TextField("搜索项目、文件名或路径",text:$filter).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("查找工作副本")
                    Picker("类别",selection:$category){
                        Text("全部类别").tag("全部")
                        ForEach(Array(Set(plan.choices.map(\.kind))).sorted(),id:\.self){Text($0).tag($0)}
                    }.labelsHidden().frame(width:121)
                    Toggle("只看已选",isOn:$onlySelected).toggleStyle(.checkbox)
                    Text("\(rows.count) 份").reviewNote().monospacedDigit().frame(minWidth:52,alignment:.trailing)
                }.padding(.horizontal,22).padding(.vertical,9)
            }
            Divider()
            if rows.isEmpty {
                VStack(spacing:11){
                    DishArt(dish:.twins,size:52)
                    if plan.choices.isEmpty{
                        Button("看看哪些需要保留"){list = .overview}.disabled(plan.overview.isEmpty)
                    } else {
                        Text(onlySelected && s.selection.isEmpty ? "还没有选中副本" : "试试文件名、目录名或食物名称").foregroundStyle(.secondary)
                        Button("清除筛选"){clearFilters()}
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }else {
                AgentPreview(alignment:.center){
                    ForEach(rows){item in
                        let picked=s.selection.contains(item.id)
                        HStack(spacing:12){
                            Toggle("选取 "+item.name,isOn:Binding(get:{model.goalMode.selection.contains(item.id)},set:{on in
                                model.goalMode.selectionNote=nil
                                if on && model.goalMode.selection.count<GoalState.maxBatch {model.goalMode.selection.insert(item.id)}
                                else {model.goalMode.selection.remove(item.id)}
                            })).labelsHidden().toggleStyle(.checkbox).disabled(!eligible || (!picked && s.selection.count>=GoalState.maxBatch))
                            DishArt(dish:item.dish,size:34)
                            Button {details=item} label:{
                                VStack(alignment:.leading,spacing:4) {
                                    Text(verbatim:item.label).lineLimit(1).truncationMode(.middle).fontWeight(.medium).help(item.path)
                                    Text(verbatim:(item.requiresPick ? "手动勾选" : item.project)+" · "+(item.delivered ? "与交付件一致":"与另一份工作文件一致")+" · \(item.days) 天未改")
                                        .lineLimit(1).truncationMode(.middle).reviewNote()
                                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(item.path)
                            Text(Fmt.bytes(item.bytes)).fontWeight(.medium).monospacedDigit()
                            Button("对照"){details=item}.buttonStyle(.link).accessibilityLabel("对照 "+item.label)
                        }.padding(.horizontal,22).padding(.vertical,9)
                            .background(picked ? soft:Color.clear)
                        Divider().padding(.leading,92)
                    }
                }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private var controls:some View {
        HStack(spacing:12) {
            if s.canStop || s.applying {
                Text(s.applying ? "关闭窗口不会中止已确认的操作。" : "关闭窗口后还会继续检查。")
                    .foregroundStyle(.secondary)
                Spacer()
                Button(s.applying ? "停止后续处理" : "停止检查"){model.stopGoalWork()}.disabled(!s.canStop)
            } else if s.plan?.pending==true || s.receipt?.pending==true && s.plan==nil {
                Button("查看恢复目录"){NSWorkspace.shared.open(URL(fileURLWithPath:NSHomeDirectory()+"/.dustkeeper-pet/goal-pending",isDirectory:true))}
                Spacer()
                Button("重新核实"){scan()}.disabled(!available)
            } else {
                if !met {
                    Button("核对缓存…"){model.goalCaches()}.disabled(!available)
                }
                Button("查找大文件"){model.onCreatorInventory?(.large)}.disabled(!available)
                Spacer(minLength:3)
                if met {
                    Button("结束目标"){if model.finishReserveGoal(){clearFilters()}}.disabled(!available)
                } else if list == .overview {
                    Button("查看工作副本"){list = .copies}
                } else if let plan=s.plan,!plan.choices.isEmpty {
                    if !s.selection.isEmpty{
                        Button("清空"){model.goalMode.selection=[];model.goalMode.selectionNote=nil;onlySelected=false}.buttonStyle(.link).disabled(!available)
                    }
                    Text("已选 \(s.selection.count) 份").foregroundStyle(.secondary)
                        .lineLimit(1).monospacedDigit()
                    Button("核对并共享…"){model.confirmGoalSharing()}.buttonStyle(.borderedProminent).tint(accent)
                        .disabled(!available || s.candidates(at:Date(),reading:reading).isEmpty)
                } else {
                    if let session,session.gap(reading?.free ?? 0)>0 {Text("目标保留 7 天").foregroundStyle(.secondary)}
                }
            }
        }.controlSize(.large).padding(.horizontal,22).padding(.vertical,13)
    }
}


private struct GoalPath:View {
    let name:String
    let path:String
    var body:some View{
        HStack(alignment:.top,spacing:12){
            ReviewLabel(Text(name).font(.callout.weight(.medium)).foregroundStyle(.secondary),
                Text(verbatim:path.compactPath).textSelection(.enabled).fixedSize(horizontal:false,vertical:true), spacing: 5)
            Spacer()
            Button {reveal([path])} label:{Image(systemName:"folder")}
                .buttonStyle(.borderless).accessibilityLabel("在访达中查看"+name).help("在访达中显示")
        }.padding(.vertical,8)
    }
}

private extension WorkGoalView {
    func copyDetail(_ copy:SharedWorkCopy)->some View{
        VStack(alignment:.leading,spacing:12){
            HStack {
                DishArt(dish:copy.dish,size:45)
                Text("完整内容一致").font(.title2.bold())
                Spacer()
                Text(Fmt.bytes(copy.bytes)).monospacedDigit().fontWeight(.medium)
            }
            GoalPath(name:"工作副本 · 共享时更新文件标识",path:copy.path)
            Divider()
            GoalPath(name:copy.delivered ? "保留现有交付件":"保留这份工作文件",path:copy.keep)
            Text("两份文件属于同一项目，已比对全部内容。确认后会逐字节复核，遇到变动或占用就跳过。共享不需要联网，也不会把两个路径变成同一个文件。")
                .fixedSize(horizontal:false,vertical:true).reviewNote()
            HStack{Spacer();Button("完成"){details=nil}.keyboardShortcut(.defaultAction)}
        }.padding(22).frame(width:550)
    }
}

struct GoalConfirmList:View {
    let items:[SharedWorkCopy]
    var body:some View {
        AgentPreview(spacing:10,vertical:6){
            ForEach(items){item in
                Text("工作副本　\(item.path.compactPath)").textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                Text("保留原样　\(item.keep.compactPath)").foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                Divider()
            }
        }.font(.callout)
    }
}

private struct GoalEvidenceView:View {
    let bucket:GoalBucket
    @Environment(\.dismiss) private var dismiss
    @State private var search=""
    var body:some View{
        let rows=bucket.files.filter{row in
            search.isEmpty || row.path.localizedCaseInsensitiveContains(search) || row.counterpart?.localizedCaseInsensitiveContains(search)==true ||
                row.usage?.localizedCaseInsensitiveContains(search)==true || row.frames?.note?.localizedCaseInsensitiveContains(search)==true
        }
        AgentPanel(bucket.kind,width:615,height:480,close:{dismiss()},shortcut:.defaultAction,tools:{
            Text(Fmt.bytes(bucket.bytes)).fontWeight(.medium)
        }){
            Text(bucket.detail).fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
            TextField("查找 \(bucket.count) 项中的文件、类别或目录",text:$search).textFieldStyle(.roundedBorder)
            if rows.isEmpty {Text("没有符合条件的条目").foregroundStyle(.secondary)}
            AgentPreview(spacing:4){
                ForEach(rows.indices,id:\.self){i in
                    let row=rows[i]
                    GoalPath(name:[Fmt.bytes(row.bytes),row.frames?.line,row.usage,row.idle_days>0 ? "最近活动证据在 \(row.idle_days) 天前":nil].compactMap{$0}.joined(separator:" · "),path:row.path)
                    if let frames=row.frames,let note=frames.note,!note.isEmpty {
                        Text(verbatim:note).reviewExplanation()
                    }
                    if let peer=row.counterpart{GoalPath(name:"比对依据",path:peer)}
                    Divider()
                }
            }
        }
    }
}
private extension WorkGoalView {
    func receipt(_ result:GoalReceipt)->some View {
        let completed=Set(result.done)
        let skipped=Dictionary(result.skipped.map{($0.id,$0.why)},uniquingKeysWith:{first,_ in first})
        let untouched=result.reason=="复核时已达到目标，已停止共享" || result.reason=="开始时已达标，没有处理文件"
        return AgentPanel("本轮明细",width:615,height:480,close:{showReceipt=false},shortcut:.defaultAction){
            Text(result.summary).fontWeight(.medium)
            Text("开始时 "+Fmt.bytes(result.before_bytes)+"   →   结束后复测 "+(result.after_bytes.map(Fmt.bytes) ?? "未知")+"。全盘变化也包含其他程序的读写。")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
            if !result.status.isEmpty{Text(result.status).fixedSize(horizontal:false,vertical:true)}
            AgentPreview(spacing:4){
                ForEach(s.processed){item in
                    let status=item.id==result.pending_id ? "中断待核实" : completed.contains(item.id) ? "已共享" : skipped[item.id] ?? (untouched ? "达标保留":"未完成")
                    GoalPath(name:status+" · "+Fmt.bytes(item.bytes),path:item.path)
                    Divider()
                }
            }
        }
    }
}

