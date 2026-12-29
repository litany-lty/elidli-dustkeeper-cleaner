import SwiftUI
import AppKit

extension LeaseEntry {
    func state(_ time:LeaseClock)->String{
        switch evidencedPhase {
        case .sent:return "已请求 · 等回执"
        case .verifying:return "复查中"
        case .pending:return observation == .present ? "报告与实测冲突":"结果未核实"
        case .reported:return "外部报告 · 待核实"
        case .closed:return "已核实原句柄关闭"
        case .returned:return "重新出现"
        case .requested:return "等管理端复核"
        case .watching:
            if held{return "用户保留"}
            if !fresh(time){return facts==nil ? "等待报告":"报告过期"}
            if automatic{return "已授权本次"}
            if ready(time){return "待确认归还"}
            if facts?.safe==true && temporary{return "复核中"}
            if facts?.finished==false || facts?.busy==true{return "运行中"}
            return "先保留"
        }
    }
    func explanation(_ time:LeaseClock)->String{
        switch evidencedPhase {
        case .requested:return "等待管理端锁定本次实例，重新检查使用者和工作状态。请求 20 秒内有效。"
        case .sent:return "已发出一次请求，尚未收到核验结果。不会重复请求。"
        case .verifying:return "首次核验通过。至少间隔 30 秒，再核实实例、其他使用者和计费状态。"
        case .pending:return observation == .present ? "原进程仍持有匿名文件。未确认归还，不重复请求。":"管理端尚未证实已归还、其他任务安全且计费结清。请到原服务核对。"
        case .reported:return "管理端报告已归还，缺少独立证据。请在原服务核对状态和结算。"
        case .returned:return "管理端报告复起或后续核验有变化。原授权已失效，不会再次归还。"
        case .closed:return "两次从系统核实原进程已不再持有这个文件。其他进程和磁盘实际变化需另行查看。"
        case .watching:
            if held{return "已撤回授权。恢复观察后仍需单独授权。"}
            guard let f=facts,fresh(time) else{return "未收到有效的新报告，继续保留。失联不能证明任务结束。"}
            if !temporary || f.protected{return "长期资源或已标记保护，继续保留。"}
            if !f.exclusive{return "无法证明本次独占。请在原服务核对所有使用者。"}
            if f.restarting{return "有自动重启迹象，先核对托管设置。"}
            if !f.canReturn || !f.canVerify{return "管理端无法安全归还或确认结果。"}
            if f.busy || f.queued || f.writing || f.users>0 || !f.finished{return "原任务仍在使用或尚未结束。只要还有使用者、队列或写入，就会继续保留。"}
            if ready(time){return "连续复核通过，管理端仍需在归还前做最后检查。"}
            return "等待至少 3 次一致报告，连续核实 30 秒。"
        }
    }
}

struct CloseoutView:View {
    @ObservedObject var model:AppModel
    @ObservedObject var desk:CloseoutDesk
    @Environment(\.colorScheme) var scheme
    init(model:AppModel){self.model=model;desk=model.closeout}
    private var ocean:Color {scheme == .dark ? .mint:Color(red:0.02,green:0.37,blue:0.39)}
    private var wash:Color{ocean.opacity(scheme == .dark ? 0.14:0.08)}
    private var live:[HostedResource]{desk.hosted.filter{!$0.checked}}
    private var receipts:[HostedResource]{desk.hosted.filter{$0.checked}}
    private var current:[LeaseEntry]{desk.leases.filter{$0.evidencedPhase != .closed}.sorted{$0.lastUpdate>$1.lastUpdate}}
    private var closed:[LeaseEntry]{desk.leases.filter{$0.evidencedPhase == .closed}.sorted{$0.lastUpdate>$1.lastUpdate}}
    private var legacy:[LegacyItem]{
        desk.rows.filter{item in
            let matches=desk.search.isEmpty || [item.name,item.detail,item.ai,item.folder,item.pid.map{String($0)} ?? "",item.ports.map{String($0)}.joined(separator:" ")].contains{$0.localizedCaseInsensitiveContains(desk.search)}
            return matches && (!desk.onlyRelated || !item.ai.isEmpty || item.kind != .process || item.role?.service==true ||
                               !item.ports.isEmpty || desk.watches.contains{$0.id==item.id})
        }
    }
    private var ids:[String]{
        if desk.tab==0{return legacy.map(\.id)}
        if desk.tab==1{return live.map{$0.id}+current.map{$0.id.uuidString}}
        return receipts.map{$0.id}+desk.watches.map(\.id)+closed.map{$0.id.uuidString}
    }
    private var selected:String?{
        if let id=desk.selection {return ids.contains(id) ? id:nil}
        return ids.first
    }
    var body:some View{
        VStack(spacing:0){
            header
            Divider()
            HStack(spacing:0){
                sidebar.frame(minWidth:280,idealWidth:340,maxWidth:370)
                Divider()
                detail.frame(minWidth:370,maxWidth:.infinity,maxHeight:.infinity)
            }
            if let message=desk.problem{
                Divider()
                HStack{
                    Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)
                    Text(message);Spacer()
                    Button("知道了"){desk.problem=nil}
                }.padding(12)
            }
            Divider()
            footer
        }.frame(minWidth:730,idealWidth:920,maxWidth:.infinity,minHeight:490,idealHeight:650,maxHeight:.infinity)
            .tint(ocean)
            .onChange(of:desk.tab){_ in desk.cancelAdvice();desk.search=""}
            .onChange(of:selected){_ in desk.cancelAdvice()}
    }
    private var header:some View{
        HStack(spacing:12){
            PetPortrait(pose:"glasses").frame(width:55,height:55)
            VStack(alignment:.leading,spacing:4){
                Text("任务收尾").font(.title2.bold())
                Text(desk.pending>0 ? "\(desk.pending) 项待核对":"内存压力"+(model.resources.current?.pressureText ?? "待读取"))
                    .reviewNote()
            }
            Spacer(minLength:2)
            AgentTabs("查看",Binding(get:{desk.tab},set:{desk.selection=nil;desk.tab=$0}),
                ["查遗留","受管资源 \(current.count+live.count)","跟进与回执 \(desk.watches.count+closed.count+receipts.count)"]).frame(maxWidth:365)
            Spacer(minLength:2)
            Button(desk.paused ? "恢复收尾":"暂停归还"){desk.setPause(!desk.paused)}
                .help("暂停会撤销所有尚未发出的归还授权。恢复后需重新授权。")
            Button{desk.scan()}label:{Image(systemName:"arrow.clockwise")}.disabled(desk.scanning)
                .accessibilityLabel("重新检查本机")
        }.padding(.horizontal,20).padding(.vertical,12)
    }
    private var footer:some View {
        HStack(spacing:12){
            Image(systemName:desk.paused ? "pause.circle":"shield.lefthalf.filled").foregroundStyle(ocean)
            if desk.scanning{Text("正在本机核对…")}
            else if desk.paused{Text("归还已暂停，原授权不会自动恢复。")}
            else if desk.tab==0 {
                Text(desk.partial ? "部分读数不完整，未登记的资源只观察。":"未登记的资源只观察。")
            }else{Text(desk.permitted ? "仅处理已授权的临时实例。":"本轮有保护或其他操作，暂缓归还。")}
            Spacer(minLength:4)
            if let latest=desk.latest {Text(latest.formatted(date:.omitted,time:.standard)).monospacedDigit()}
            Button("资源体检…"){model.onResources?(0)}
            Menu("磁盘核对"){
                Button("复测磁盘变化"){model.onResources?(1)}
                Button("核对旧版本"){model.onResources?(2)}
                Button("检查工作目录"){model.onResources?(3)}
            }.fixedSize()
        }.reviewNote().padding(.horizontal,20).frame(height:50)
    }

    private var sidebar:some View{
        let choice=selected
        return VStack(spacing:0){
            if desk.tab==0 {
                VStack(spacing:9){
                    TextField("进程、端口、目录或 AI 线索",text:$desk.search).textFieldStyle(.roundedBorder)
                        .onChange(of:desk.search){_ in desk.selection=nil}
                    ReviewRow(Toggle("服务与线索",isOn:$desk.onlyRelated).onChange(of:desk.onlyRelated){_ in desk.selection=nil},
                        Button("检查本机 Docker"){desk.selection=nil;desk.scan(docker:true)}.disabled(desk.scanning))
                    Toggle("后台发现可能闲置的服务",isOn:Binding(get:{desk.discovery},set:{desk.setDiscovery($0)}))
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .help("每分钟只读检查本机。连续两分钟低活动且占用至少 256 MiB 才提示，不访问 Docker。关闭会移除尚未接手的提示。")
                    if desk.dockerStatus != "未检查 Docker"{
                        Text(desk.dockerStatus).reviewNote(.caption).frame(maxWidth:.infinity,alignment:.leading)
                    }
                }.padding(14)
                Divider()
            }
            if desk.tab==1 {hostControls;Divider()}
            AgentPreview(spacing:3,side:8,vertical:8,alignment:.center){
                if desk.tab==0 {
                    ForEach(legacy){item in
                        let status=desk.watches.first{$0.id==item.id}?.title ?? item.status
                        label(item.id,item.icon,item.name,status,item.bytes>0 ? Fmt.bytes(item.bytes):(item.kind == .container ? "Docker":""),choice)
                    }
                }else if desk.tab==1{
                    ForEach(live){r in
                        label(r.id,r.symbol,r.name,r.status,r.last.alias,choice)
                    }
                    ForEach(current){r in
                        label(r.id.uuidString,"square.stack.3d.up",r.name,r.state(desk.now),r.task,choice)
                    }
                }else{
                    ForEach(receipts){r in
                        label(r.id,"checkmark.circle",r.name,r.status,smallTime(Double(r.changed)),choice)
                    }
                    ForEach(desk.watches){w in
                        let name=desk.rows.first{$0.id==w.id}?.name ?? watchTitle(w)
                        label(w.id,"clock.arrow.circlepath",name,w.title,smallTime(w.began),choice)
                    }
                    ForEach(closed){r in
                        label(r.id.uuidString,"checkmark.circle",r.name,r.state(desk.now),smallTime(r.proofAt),choice)
                    }
                }
            }.id(desk.tab)
        }.background(Color.primary.opacity(0.022))
    }
    private func smallTime(_ t:Double)->String{
        let d=Date(timeIntervalSince1970:t)
        return Calendar.current.isDateInToday(d) ? d.formatted(date:.omitted,time:.shortened):d.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
    }
    private func short(_ time:Double)->String{Date(timeIntervalSince1970:time).formatted(date:.abbreviated,time:.shortened)}
    private func watchTitle(_ w:LegacyWatch)->String{
        let title=w.kind == .process ? "本机进程":w.kind == .file ? "文件句柄":"本机容器"
        return title+" · "+String(w.id.prefix(8))
    }
    private func label(_ id:String,_ icon:String,_ title:String,_ status:String,_ amount:String,_ choice:String?)->some View{
        Button{desk.selection=id}label:{
            HStack(spacing:10){
                Image(systemName:icon).font(.system(size:17)).frame(width:26).foregroundStyle(ocean)
                ReviewLabel(Text(title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle),
                    Text(status).reviewNote().lineLimit(1), spacing: 5)
                Spacer(minLength:3)
                Text(amount).font(.callout).monospacedDigit().lineLimit(1).foregroundStyle(.secondary).frame(maxWidth:105,alignment:.trailing)
            }.padding(.horizontal,11).frame(height:58)
                .background(choice==id ? wash:Color.clear,in:RoundedRectangle(cornerRadius:10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    @ViewBuilder private var detail:some View {
        if let id=selected {
            ScrollView{
                VStack(alignment:.leading,spacing:18){
                    if desk.tab==0,let item=desk.rows.first(where:{$0.id==id}){
                        legacyDetail(item)
                    }else if let hosted=desk.hosted.first(where:{$0.id==id}){
                        hostDetail(hosted)
                    }else if let row=desk.leases.first(where:{$0.id.uuidString==id}){
                        leaseDetail(row)
                    }else if let watch=desk.watches.first(where:{$0.id==id}) {
                        followDetail(watch)
                    }
                    if let context=desk.context(id) {suggest(context)}
                }.frame(maxWidth:.infinity,alignment:.leading).padding(25)
            }.id(id)
        }else{
            VStack(spacing:14){
                PetPortrait(pose:"search").frame(width:102,height:102)
                if !ids.isEmpty{
                    Text("原记录有变化，请重新选择").font(.headline)
                    Button("查看第一项"){desk.selection=nil}
                }else if desk.tab==1{
                    Text("还没有待归还的登记").font(.headline)
                    Text("接入任务后，可以逐项授权自动归还。").foregroundStyle(.secondary)
                    Button("查看接入说明…"){openGuide()}
                }else if desk.tab==2{
                    Text("接手观察和归还结果会保留在这里").font(.headline)
                    Button("检查遗留资源"){desk.selection=nil;desk.tab=0}
                }else{
                    Text(desk.scanning ? "正在检查本机…":"没有匹配的读数").font(.headline)
                }
            }
        }
    }
    private var hostControls:some View{
        VStack(alignment:.leading,spacing:11){
            ReviewRow(Toggle("本机任务托管",isOn:Binding(get:{desk.hosting},set:{desk.setHosting($0)})).toggleStyle(.switch),
                Button("接入说明…"){openGuide()}.buttonStyle(.link))
            if desk.hosting{
                Toggle("自动归还本轮新建的临时资源",isOn:Binding(get:{desk.autoNew},set:{desk.setAutomatic($0)}))
                    .disabled(!desk.connected || !desk.permitted)
                if let text=desk.hostProblem{Text(text).foregroundStyle(.orange).font(.callout)}
                else if !desk.connected{Text("正在连接托管服务…").reviewNote()}
                else{
                    Button("复制任务工具路径"){
                        if let bin=Bundle.main.url(forResource:"whale-task",withExtension:nil){
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(bin.path,forType:.string)
                        }
                    }.buttonStyle(.link)
                }
            }
        }.padding(15).frame(maxWidth:.infinity,alignment:.leading)
    }
    @ViewBuilder private func hostDetail(_ r:HostedResource)->some View{
        heading(r.name,r.category+" · "+String(r.id.prefix(10)))
        VStack(alignment:.leading,spacing:10){
            fact("发起任务",r.origin.display+(r.origin.source.isEmpty ? "":" · 父进程链含 "+r.origin.source))
            if r.transfers>0 {fact("最近接手",r.last.display+" · 共 \(r.transfers) 次")}
            fact("正在借用",r.owners.isEmpty ? "暂无":r.owners.map(\.display).joined(separator:"、"))
            if r.pending>0 {fact("交接中","还有 \(r.pending) 份邀请有效")}
            if r.size>0 {fact("分配容量",Fmt.bytes(Int64(r.size)))}
            if r.port>0 {fact("本机端口",String(r.port))}
            fact("启动时间",short(Double(r.created))+" · PID \(r.pid)")
            if r.due>Int64(desk.now.wall){fact("稍后提醒",short(Double(r.due)))}
        }
        reason(r.status,r.evidence)
        if desk.connected {
            if r.isLive {
                HStack{
                    if !r.auto {
                        Button("允许结束后归还…"){desk.hostAction(r,"arm")}.buttonStyle(.borderedProminent).disabled(!desk.permitted)
                    }
                    if !r.held {Button(r.auto ? "撤回并保留":"保留"){desk.hostAction(r,"keep")}}
                    if !r.auto && !r.held {Button("稍后提醒"){desk.hostAction(r,"later")}}
                }
            }else if r.checked || r.state=="conflict"{
                Button("移除记录"){desk.hostAction(r,"forget")}
            }else if r.state=="unknown"{
                HStack{Button("稍后提醒"){desk.hostAction(r,"later")};Button("移除已结束记录"){desk.hostAction(r,"forget")}}
            }
        }
        if r.kind=="scratch"{Button("核对实际磁盘变化…"){model.onResources?(1)}}
    }
    private func openGuide(){
        if let url=Bundle.main.url(forResource:"RESOURCES",withExtension:"md"){NSWorkspace.shared.open(url)}
        else{desk.problem="未找到随包接入说明。"}
    }
    private func fact(_ title:String,_ detail:String)->some View{
        HStack(alignment:.firstTextBaseline,spacing:16){
            Text(title).foregroundStyle(.secondary).frame(width:78,alignment:.leading)
            Text(detail).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
        }
    }
    private func heading(_ title:String,_ sub:String)->some View{
        ReviewLabel(Text(title).font(.system(size:22,weight:.semibold)).lineLimit(2).truncationMode(.middle),
            Text(sub).foregroundStyle(.secondary).font(.callout).textSelection(.enabled), spacing: 6)
    }
    private func reason(_ status:String,_ detail:String)->some View{
        ReviewLabel(Label(status,systemImage:"shield").font(.headline).foregroundStyle(ocean),
            Text(detail).lineSpacing(3).fixedSize(horizontal:false,vertical:true), spacing: 8).padding(15).frame(maxWidth:.infinity,alignment:.leading).background(wash,in:RoundedRectangle(cornerRadius:12))
    }
    @ViewBuilder private func legacyDetail(_ item:LegacyItem)->some View{
        let pid=item.pid.map{" · PID "+String($0)} ?? ""
        let w=desk.watches.first{$0.id==item.id}
        heading(item.name,item.detail+pid+" · "+String(item.id.prefix(8)))
        VStack(alignment:.leading,spacing:10){
            if item.bytes>0 {fact(item.kind == .file ? "逻辑长度":"内存占用",Fmt.bytes(item.bytes))}
            if item.kind == .process {
                fact("来源",item.ai.isEmpty ? "启动者未核实":(item.pastSource ? "此前父进程链含 ":"父进程链含 ")+item.ai+"，具体会话未核实")
                if !item.folder.isEmpty {fact("所在目录",item.folder)}
                if !item.ports.isEmpty {fact("监听端口",item.ports.prefix(10).map{String($0)}.joined(separator:"、"))}
                if item.complete || item.connected>0 || item.children>0 {
                    fact("活动线索","\(item.connected) 个连接 · \(item.children) 个子进程")
                }
                let rate=item.rate.map{String(format:"CPU %.1f%%",$0)} ?? "等下次采样"
                fact("近期变化",rate+(item.seconds>0 ? " · 低活动 \(item.seconds) 秒":""))
            }else if !item.folder.isEmpty{fact("项目",item.folder)}
        }
        reason(item.status,item.summary)
        HStack{
            if w==nil || w?.state == .kept || w?.suggested==true {
                Button("接手观察"){desk.watch(item,.observing)}.buttonStyle(.borderedProminent)
            }else{
                Button("查看跟进"){desk.selection=item.id;desk.tab=2}.buttonStyle(.borderedProminent)
                Button("30 分钟后提醒"){desk.deferWatch(item.id)}
            }
            if w?.state != .kept {Button("保留本次"){desk.watch(item,.kept)}}
        }
        if let due=w?.due,due>desk.now.wall{Text("已推迟到 "+short(due)).foregroundStyle(.secondary)}
        if item.kind == .file{Button("查看磁盘变化…"){model.onResources?(1)}}
        if item.role == .gradle,let id=item.identity,w?.state != .kept {
            Button("到资源体检核对该实例…"){
                model.resources.focus=id;model.resources.filter=1;model.resources.query=String(id.pid)
                model.onResources?(0)
            }
        }
    }

    @ViewBuilder private func leaseDetail(_ r:LeaseEntry)->some View{
        let t=desk.now
        heading(r.name,r.kind.title+" · "+(r.adopted ? "原有实例":"新登记")+" · "+String(r.instance.prefix(10)))
        VStack(alignment:.leading,spacing:10){
            fact("登记任务",r.task+"（管理端自报）")
            fact("最后更新",short(r.lastUpdate))
            if let f=r.facts,r.phase == .watching || r.phase == .requested {
                fact("使用情况","\(f.users) 名使用者 · "+(f.finished ? "任务已结束":"任务未结束"))
                let flags=[f.busy ? "忙碌":"",f.queued ? "排队":"",f.writing ? "写入":"",f.protected ? "保护中":"",f.restarting ? "重启中":""].filter{!$0.isEmpty}
                if !flags.isEmpty {fact("活动线索",flags.joined(separator:" · "))}
            }
            if let receipt=r.receipt{fact("请求编号",String(receipt.uuidString.prefix(12)))}
            if r.laterUntil>t.wall{fact("稍后提醒",short(r.laterUntil))}
        }
        reason(r.state(t),r.explanation(t))
        leaseActions(r)
        if r.kind == .storage {Button("核对实际磁盘变化…"){model.onResources?(1)}}
    }
    @ViewBuilder private func leaseActions(_ r:LeaseEntry)->some View{
        let t=desk.now
        if r.phase == .watching || r.phase == .requested {
            if r.held {
                HStack{
                    Button("恢复观察"){desk.act(r,.resume)}
                    Button("移除登记"){desk.act(r,.forget)}
                }
            }else{
                HStack{
                    if r.automatic || r.phase == .requested {
                        Button("撤回授权"){desk.act(r,.pause)}.buttonStyle(.borderedProminent)
                    }else if r.ready(t) {
                        Button("归还这一项…"){desk.act(r,.once)}.buttonStyle(.borderedProminent).disabled(!desk.permitted)
                    }else if !r.adopted,r.temporary,r.fresh(t),let f=r.facts,f.exclusive,f.canReturn,f.canVerify,!f.protected,!f.restarting {
                        Button("结束后自动归还…"){desk.act(r,.arm)}.buttonStyle(.borderedProminent).disabled(!desk.permitted)
                    }
                    Button("保留"){desk.act(r,.keep)}
                    Button("稍后提醒"){desk.act(r,.later)}
                }
            }
        }else if r.phase == .closed || r.phase == .reported || r.phase == .returned {
            Button("移除这条回执"){desk.act(r,.forget)}
        }else{Button("30 分钟后提醒"){desk.act(r,.later)}}
    }
    @ViewBuilder private func followDetail(_ w:LegacyWatch)->some View{
        let item=desk.rows.first{$0.id==w.id}
        heading(item?.name ?? watchTitle(w),"接手于 "+short(w.began))
        let note=followNote(w,item)
        reason(w.title,note)
        if w.suggested,let item {
            HStack{
                Button("接手观察"){desk.watch(item,.observing)}.buttonStyle(.borderedProminent)
                Button("保留本次"){desk.watch(item,.kept)}
            }
        }
        if w.due>desk.now.wall {fact("稍后提醒",short(w.due))}
        HStack{
            if item != nil {Button("查看本轮读数"){desk.onlyRelated=false;desk.selection=w.id;desk.tab=0}}
            if w.state != .kept && !w.terminal {Button("稍后提醒"){desk.deferWatch(w.id)}}
            Button("移除记录"){desk.forget(w.id);desk.selection=nil}
        }
        if w.kind == .container {Button("重新检查本机 Docker"){desk.scan(docker:true)}.disabled(desk.scanning)}
        if w.kind == .file {Button("复测磁盘变化…"){model.onResources?(1)}}
    }
    private func followNote(_ w:LegacyWatch,_ item:LegacyItem?)->String{
        switch w.state {
        case .observing:return item?.summary ?? "等待下一次本机检查。"
        case .kept:return "本次不再提醒。这项记录没有停止资源的权限。"
        case .awaiting:return "已请求正常退出，继续观察是否有相似实例出现。"
        case .missing:return "本轮没有看到原记录。不能据此断定已释放空间或停止计费。"
        case .ended:return "多次检查未见原进程。继续留意相似实例，实际内存变化请查看资源体检。"
        case .similar:return "观察到同组的另一实例，可能已复起，也可能有新任务。不会沿用原授权。"
        case .unknown:return "未能核实原实例去向，需重新检查。不会补发操作。"
        }
    }
    private func suggest(_ c:CloseoutDesk.Context)->some View{
        VStack(alignment:.leading,spacing:10){
            Divider()
            HStack{
                Text("下一步核对").font(.headline)
                Spacer()
                if desk.thinking{Button("停止询问"){desk.cancelAdvice()}}
                else{Button("询问 DeepSeek…"){desk.ask(c)}.buttonStyle(.link)}
            }
            Text(desk.advice ?? ResourceAdvice.local(c.facts)).lineSpacing(3).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}
