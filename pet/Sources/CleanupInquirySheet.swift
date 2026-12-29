import AppKit
import SwiftUI

enum InquiryRoute {case cache,open(CoachRoute)}

struct CleanupInquirySheet:View {
    @ObservedObject var model:AppModel
    @ObservedObject var coach:CleanupCoach
    let ink:Color
    let finish:(InquiryRoute?)->Void
    @StateObject private var state:CleanupInquiry
    let scope:String?
    init(model:AppModel,coach:CleanupCoach,ink:Color,state:CleanupInquiry?=nil,scope:String?=nil,finish:@escaping(InquiryRoute?)->Void) {
        self.scope=scope;self.model=model;self.coach=coach;self.ink=ink;self.finish=finish
        _state=StateObject(wrappedValue:state ?? CleanupInquiry())
    }
    @State private var offer:CleanupInquiry.Offer?
    @State private var draft:CleanupQuestion.Preference = .effort
    @State private var expandedTwins=Set<String>()
    @State private var note:String?
    @State private var holds=false
    @State private var samples=false
    @State private var selecting=false
    @Environment(\.colorScheme) private var scheme
    private var wash:Color {ink.opacity(scheme == .dark ? 0.115:0.064)}
    private var ready:Bool {!state.busy && !state.thinking && CleanupInquiry.canRead(model)}
    private var room:CGFloat {min(555,max(360,(NSScreen.main?.visibleFrame.height ?? 760)-134))}
    var body:some View {
        VStack(spacing:0) {
            header
            Divider()
            ScrollViewReader{proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:15){
                        Color.clear.frame(height:0).id("start")
                        if state.busy {activity}
                        if let message=state.receipt {
                            Label(message,systemImage:"doc.text").fixedSize(horizontal:false,vertical:true)
                            Button("查看胃里和恢复"){finish(.open(.stomach))}
                        }
                        if !state.applying {
                            if let lead=state.current {
                                mainCard(lead)
                            }else if !state.busy && state.receipt==nil{
                                resting
                            }
                            if let text=note ?? state.analysis {
                                Text(text).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
                            }
                            if let text=state.issue {
                                Text(text).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
                            }
                            if !state.busy {alternatives}
                            if state.hasHeld && !state.busy {retained}
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,23).padding(.bottom,20)
                }.clipped()
                .onChange(of:state.current?.id){_ in
                    samples=false;note=nil
                    proxy.scrollTo("start",anchor:.top)
                }
            }
            Divider()
            footer
        }
        .frame(width:600,height:room)
        .tint(ink)
        .interactiveDismissDisabled(state.applying)
        .onAppear{state.open(model,coach,folder:scope)}
        .onDisappear{state.leave()}
        .onReceive(Timer.publish(every:2,on:.main,in:.common).autoconnect()){_ in
            if !state.applying {state.refresh()}
        }
        .onChange(of:model.safetyGeneration){_ in if !state.applying {state.refresh()}}
    }
    private var header:some View {
        HStack(spacing:10){
            VStack(alignment:.leading,spacing:3) {
                Text(state.folder.map{($0 as NSString).lastPathComponent} ?? "帮我多找点")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Text(state.subtitle).reviewNote().lineLimit(2)
            }
            Spacer()
            if state.thinking {
                ProgressView().controlSize(.small)
                Button("停止判断"){state.localOnly()}
            }else if !state.busy && !state.visible.isEmpty {
                Button{draft=state.preference;offer=state.offer()}label:{
                    Label("请 DeepSeek 判断",systemImage:"sparkles")
                }.buttonStyle(.bordered).disabled(!ready || !state.selected.isEmpty)
                    .popover(item:$offer,arrowEdge:.bottom){consent($0)}
            }
        }.padding(.horizontal,23).frame(height:67)
    }
    private func consent(_ captured:CleanupInquiry.Offer)->some View {
        CleanupConsent(close:{offer=nil},draft:$draft,count:captured.ids.count,scope:"按占用从大到小",ready:ready,batches:captured.batches,
                       local:{state.localOnly($0)},connect:{
                           if let open=model.onCoachBrain {open()} else {finish(.open(.brain))}
                       },send:{note=nil;state.judge($0,approved:captured)})
    }
    @ViewBuilder private var activity:some View {
        HStack(spacing:16) {
            ProgressView().controlSize(.small)
            VStack(alignment:.leading,spacing:4){
                Text(progressTitle).fontWeight(.medium)
                if let count=state.progress.count {Text(count).reviewNote().monospacedDigit()}
                else if state.phase == .work {Text("可以随时停下，已核实的其他结果会留下。").reviewNote()}
            }
            Spacer()
            Button(state.stopping ? "正在停止…" : state.applying ? "停止后续处理":"停止检查"){state.stop()}.disabled(state.stopping)
        }.padding(.vertical,6)
    }
    private var progressTitle:String {
        switch state.phase {
        case .twins:return "核对暂存副本与原件"
        case .locations:return "寻找占用空间的工作目录"
        case .work:
            if state.progress.step==2{return "正在逐份核实内容"}
            if state.progress.step==3{return "复核使用迹象和保护设置"}
            return "查看工作文件和构建产物"
        case .applying:return "复核保留件，处理所选副本"
        case .idle:return ""
        }
    }
    private func mainCard(_ lead:CleanupLead)->some View {
        VStack(alignment:.leading,spacing:12){
            HStack(spacing:16){
                FoodPlate(dish:lead.dish,size:72)
                VStack(alignment:.leading,spacing:5){
                    ReviewRow(Text(state.calls[lead.id]?.title ?? lead.localAdvice).foregroundStyle(ink).fontWeight(.semibold),
                        Text(lead.amount).font(.callout).monospacedDigit().fontWeight(.medium))
                    Text(lead.title).font(.title3.bold()).lineLimit(2).truncationMode(.middle)
                    Text(lead.note).reviewExplanation()
                }
            }
            if let call=state.calls[lead.id] {
                HStack(alignment:.top,spacing:9) {
                    Image(systemName:"sparkles").foregroundStyle(ink)
                    Text(call.detail).fixedSize(horizontal:false,vertical:true)
                }
            }
            if !state.busy {
                detail(lead)
                if state.selected.isEmpty {
                    HStack(spacing:18){
                        action(lead)
                        if !state.visible.isEmpty {
                            Button("先跳过"){state.next()}.buttonStyle(.link)
                        }
                        Spacer()
                    }.disabled(!ready)
                }
            }
        }.padding(16).frame(maxWidth:.infinity,alignment:.leading)
            .background(wash,in:RoundedRectangle(cornerRadius:16))
    }
    @ViewBuilder private func detail(_ lead:CleanupLead)->some View{
        switch lead.destination {
        case .group(let row):
            // A remote ranking may not suppress known local hazards.
            if state.calls[lead.id]==nil || row.numbered>0 || row.kind == .package {
                Text(row.cost).fixedSize(horizontal:false,vertical:true)
            }
            Text(row.ageLine).reviewNote()
            DisclosureGroup("对照文件",isExpanded:$samples){
                VStack(alignment:.leading,spacing:9){
                    ForEach(row.examples.indices,id:\.self){i in
                        let example=row.examples[i]
                        sample(example.file,tag:example.peer==nil ? "文件":"一处")
                        if let peer=example.peer {sample(peer,tag:"另一处")}
                        if i+1<row.examples.count{Divider()}
                    }
                }.padding(.vertical,6)
            }.font(.callout)
        case .watch(let rows):
            ForEach(rows.indices,id:\.self){index in
                let item=rows[index]
                ReviewRow(Text(item.title).lineLimit(2), Text(Fmt.bytes(item.bytes)).monospacedDigit()).font(.callout)
            }
            Text(model.status?.auto_renewable==true ? "闲置规则已开启。只有通过格式、活动和保护检查，满足等待期才会处理。" :
                    "默认不动。开启后仅处理核验过的缓存，至少闲置 7 天、隔天再查，符合条件才会永久删除。")
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
        case .caches(let items):
            ForEach(Array(items.prefix(3))){item in
                HStack{Text(item.title).lineLimit(2);Spacer();Text(Fmt.bytes(item.bytes)).monospacedDigit()}.font(.callout)
            }
        case .source(let row):
            Text(row.cost).fixedSize(horizontal:false,vertical:true)
            DisclosureGroup("查看占用",isExpanded:$samples){
                VStack(alignment:.leading,spacing:6) {
                    Text(row.folder).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    if let main=row.mainFormats {Text(main)}
                    Text("\(row.files.formatted()) 个文件"+(row.limited ? "，只统计了部分内容":""))
                    if row.recent>0 {Text("近一天有改动  "+Fmt.bytes(row.recent))}
                    if row.cold>0 {Text("至少 14 天未见活动  "+Fmt.bytes(row.cold))}
                    Text(row.guidance).fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
            }.font(.callout)
        case .twins:
            if let plan=state.twins {duplicateReview(plan)}
        default:
            EmptyView()
        }
    }
    private func sample(_ path:String,tag:String)->some View {
        HStack(alignment:.firstTextBaseline) {
            Text(tag).foregroundStyle(.secondary).frame(width:42,alignment:.leading)
            Text(path).textSelection(.enabled).lineLimit(3).truncationMode(.middle).help(path)
            Spacer()
            Button("定位"){find(path,file:true)}.buttonStyle(.link)
        }
    }
    @ViewBuilder private func action(_ lead:CleanupLead)->some View {
        switch lead.destination {
        case .group(let row):
            Button("在访达中查看"){find(row.folder,file:false)}.buttonStyle(.borderedProminent)
            if row.kind == .copies,let peer=row.examples.first?.peer {
                Button("看另一处"){find(peer,file:true)}.buttonStyle(.link)
            }
        case .source(let row):
            Button("在访达中查看"){find(row.folder,file:false)}.buttonStyle(.borderedProminent)
        case .caches(let items):
            if model.coachResume==nil {
                Button("只核对这类缓存"){
                    if state.narrow(items){finish(.cache)}
                    else {note="清单已变化，请重新检查。"}
                }.buttonStyle(.borderedProminent)
            }else{Button("返回目标模式"){finish(.open(.goal))}}
        case .watch:
            if let s=model.status,s.auto_renewable != true,model.coachResume==nil {
                Button("了解并设置闲置清理…"){
                    guard state.refresh(),model.status?.auto_renewable != true,model.canAct,model.coachResume==nil else{return}
                    model.toggleCleanup(.renewable)
                    if model.status?.auto_renewable==true {finish(nil)}
                }.buttonStyle(.borderedProminent)
            }else{Button("查看闲置规则"){finish(.open(.policies))}.buttonStyle(.borderedProminent)}
        case .later: EmptyView()
        case .twins:
            Button("查看胃里"){finish(.open(.stomach))}.buttonStyle(.link)
        }
    }
    private func find(_ relative:String,file:Bool){
        guard state.refresh(),VolumeInventory.reveal(relative,area:"home",file:file) else{
            note="这处文件可能有变动。请重新核对。";return
        }
    }
    @ViewBuilder private func duplicateReview(_ plan:TwinPreview)->some View {
        if model.coachResume != nil || model.keeper.enabled || !model.stomachReady {
            Text("有目标、其他清单或状态待复核，本次只显示结果。").foregroundStyle(.secondary)
        }else{
            ReviewRow(Text("只选要处理的暂存副本").fontWeight(.semibold),
                Button(state.selected.count==plan.choices.count ? "取消全选":"全选暂存副本"){state.toggleAll()}.buttonStyle(.link).disabled(!ready))
            VStack(alignment:.leading,spacing:11){
                ForEach(plan.choices){group in
                    VStack(alignment:.leading,spacing:5) {
                        HStack(spacing:8){
                            Toggle(isOn:Binding(get:{state.selected.contains(group.id)},set:{state.mark(group,$0)})){
                                Text("\(group.originals.count) 份暂存副本 · "+Fmt.bytes(group.bytes)).fontWeight(.medium)
                            }.toggleStyle(.checkbox)
                            Spacer()
                            Button(expandedTwins.contains(group.id) ? "收起":"查看明细"){
                                if !expandedTwins.insert(group.id).inserted {expandedTwins.remove(group.id)}
                            }.buttonStyle(.link)
                        }
                        HStack(spacing:7){
                            Image(systemName:"checkmark.shield").foregroundStyle(ink)
                            Text("保留 "+group.keep).lineLimit(1).truncationMode(.middle).help(group.keep)
                            Spacer(minLength:3)
                            Button("看原件"){find(group.keep,file:true)}.buttonStyle(.link)
                        }.reviewNote().padding(.leading,20)
                        if expandedTwins.contains(group.id) {
                            Text("保留原件  "+group.keep).font(.callout).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                            ForEach(group.originals,id:\.self){path in
                                Text("暂存副本  "+path).font(.callout).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                            }
                        }
                    }
                }
            }.disabled(!ready)
            if plan.choices.contains(where:{$0.reverified}) {
                Text("部分旧记录已重新比对。只处理暂存副本，保留上面列出的原件。").reviewNote()
            }
        }
    }
    private var resting:some View {
        VStack(spacing:9) {
            PetPortrait(pose:"wave",animated:false).frame(width:90,height:90)
            Text(state.hidden.isEmpty ? (state.issue==nil && !state.limited ? "在检查范围内没有新的整理建议":"这次核对还不完整"):"先把这些都留着").font(.headline)
            Text(scope==nil ? "可以指定一个工作文件夹，核对其中的重复素材、编号画面和安装包。":"仅核对这处工作文件夹内支持的格式，原件留在原位。").foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity).padding(.vertical,12)
    }
    @ViewBuilder private var alternatives:some View {
        let choices=state.visible.filter{$0.id != state.current?.id}
        if !choices.isEmpty && state.selected.isEmpty {
            VStack(alignment:.leading,spacing:0){
                ForEach(Array(choices.prefix(state.expanded ? choices.count:2))){item in
                    Button{state.show(item)}label:{
                        HStack(spacing:12){
                            FoodPlate(dish:item.dish,size:36)
                            VStack(alignment:.leading,spacing:3) {
                                Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(item.subtitle(for:state.calls[item.id])).reviewNote().lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(item.amount).font(.callout).monospacedDigit().fixedSize()
                            Image(systemName:"chevron.right").foregroundStyle(.tertiary)
                        }.frame(minHeight:56).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(!ready)
                    Divider().padding(.leading,47)
                }
                if choices.count>2 {
                    Button(state.expanded ? "收起":"再看 \(choices.count-2) 组"){state.expanded.toggle()}
                        .buttonStyle(.link).padding(.top,11)
                }
            }
        }
    }
    @ViewBuilder private var retained:some View {
        if let plan=state.twins {
            DisclosureGroup("另外保留了 \(plan.held.reduce(0){$0+$1.count}) 组暂存副本",isExpanded:$holds){
                ForEach(plan.held,id:\.reason){hold in
                    HStack{Text(hold.text ?? "还不能确认");Spacer();Text("\(hold.count) 组")}.padding(.top,5)
                }
            }.reviewNote()
        }
    }
    private var footer:some View {
        HStack(spacing:15) {
            if !state.selected.isEmpty && !state.applying {
                let selection=state.twins?.choices.filter{state.selected.contains($0.id)} ?? []
                Text("已选 \(selection.reduce(0){$0+$1.originals.count}) 份 · "+Fmt.bytes(selection.reduce(0){$0+$1.bytes})).fontWeight(.medium)
                Button("永久删除所选暂存副本…",role:.destructive){state.confirm()}.disabled(!ready)
            } else if !state.busy {
                if scope==nil {Button("选工作文件夹…"){choose()}.buttonStyle(.link).disabled(!ready || selecting)}
                if !state.hidden.isEmpty {Button("撤回跳过"){state.undo()}.buttonStyle(.link).disabled(!ready)}
                Button(state.folder==nil || scope != nil ? "重新核对":"查常用位置"){note=nil;state.run(folder:scope)}.buttonStyle(.link).disabled(!ready)
            } else if !state.applying {
                Text("检查不会删除或移动文件").reviewNote()
            }
            Spacer()
            Button("返回"){finish(nil)}.keyboardShortcut(.cancelAction).disabled(state.applying)
        }.padding(.horizontal,23).frame(height:55)
    }
    private func choose(){
        guard ready else{return}
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.allowsMultipleSelection=false
        panel.resolvesAliases=false
        panel.prompt="只读比对"
        panel.message="选一个本机工作文件夹。只核对这一次，不会加入自动清理。"
        selecting=true;defer{selecting=false}
        guard panel.runModal() == .OK,let url=panel.url else{return}
        let home=NSHomeDirectory()+"/"
        guard url.path.hasPrefix(home),url.path.utf8.count>home.utf8.count else{
            note="请选择个人目录内具体的本机工作文件夹。";return
        }
        note=nil
        state.run(folder:String(url.path.dropFirst(home.count)))
    }
}


/// One foreground consent, reused by both entry points. No preference,
/// credential or authorization is persisted by this popover.
struct CleanupConsent:View {
    let close:()->Void
    @Binding var draft:CleanupQuestion.Preference
    let count:Int
    let scope:String
    let ready:Bool
    var batches:Int=1
    let local:(CleanupQuestion.Preference)->Void
    let connect:()->Void
    let send:(CleanupQuestion.Preference)->Void
    private var available:Bool {BrainConfig.enabled && BrainSession.live.ticket != nil}
    private var canAsk:Bool {
        available && BrainConfig.permits(BrainConfig.spendingLimit,spent:BrainConfig.spentToday,estimate:Double(batches)*GoalAdvisor.cleanupReserveUSD)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            Text("这次更在意什么？").font(.headline)
            AgentTabs("偏好",$draft,CleanupQuestion.Preference.allCases.map{($0,$0.title)})
            Text("\(scope)，本次比较 \(count) 组。只发送类别、数量和大小区间、活动和交付证据的类型、偏好、检查是否完整及有无目标缺口。文件名、内容、路径和对话留在本机。")
            Text("DeepSeek Flash 将自动分析 \(batches) 批，不勾选或处理文件。"+String(format:"本轮最多预留 $%.4f。",ceil(Double(batches)*GoalAdvisor.cleanupReserveUSD*10000)/10000))
                .reviewNote()
            if !canAsk {
                Text(available ? "今天的预算不足，当前只用本机建议。":"当前只用本机建议。连接 DeepSeek 后即可判断。")
                    .reviewNote()
            }
            HStack{
                Button("仅用本机"){close();local(draft)}.buttonStyle(.link)
                Spacer()
                if !available {
                    Button("连接大脑…"){
                        close()
                        connect()
                    }
                }else{
                    Button("本次发送并判断"){
                        close();send(draft)
                    }.buttonStyle(.borderedProminent).disabled(count<1 || !ready || !canAsk)
                }
            }
        }.fixedSize(horizontal:false,vertical:true).frame(width:335).padding(20)
    }
}
