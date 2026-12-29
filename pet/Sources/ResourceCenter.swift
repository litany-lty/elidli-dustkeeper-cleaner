import SwiftUI
import AppKit

// Group only processes inside the same application bundle. Model and build
// services remain separate even when two of them have the same visible name.
struct ResourceGroup:Identifiable {
    let id:String
    var members:[ServiceDecision]
    var main:ServiceDecision {members[0]}
    var amount:Int64 {members.reduce(Int64(0)){sum,item in sum+min(Int64.max-sum,max(0,item.sample.rank))}}
    static func make(_ rows:[ServiceDecision])->[Self]{
        var groups=[String:[ServiceDecision]]()
        for item in rows {
            let path=item.id.executable
            let key:String
            if !item.sample.role.service,let app=path.range(of:".app/Contents/"){
                key=String(path[..<app.lowerBound])
            }else{
                key="\(item.id.pid)-\(item.id.start)-\(item.id.generation)"
            }
            groups[key,default:[]].append(item)
        }
        return groups.map{Self(id:$0.key,members:$0.value)}.sorted{
            if $0.amount==$1.amount{return $0.id<$1.id}
            return $0.amount>$1.amount
        }
    }
}

struct ResourceCenter:View {
    @ObservedObject var model:AppModel
    @ObservedObject var monitor:ResourceMonitor
    @ObservedObject var audit:ResourceAudit
    @Environment(\.colorScheme) private var scheme
    @State private var expanded:String?
    private var search:String{monitor.query}
    @State private var showAll=false
    init(model:AppModel) {
        self.model=model
        monitor=model.resources
        audit=model.resources.audit
    }
    var ink:Color {scheme == .dark ? .mint:Color(red:0.02,green:0.38,blue:0.39)}
    var tint:Color {ink.opacity(scheme == .dark ? 0.14:0.075)}
    var latest:MemoryReading?{monitor.current}
    var labels:[String]{["内存","磁盘变化","旧版本","工作目录"]}
    var body:some View {
        VStack(spacing:0){
            HStack(spacing:12){
                PetPortrait(pose:monitor.review == nil ? "glasses":"search").frame(width:50,height:50)
                Text("资源体检").font(.title2.bold())
                Spacer()
                AgentTabs("查看资源",$monitor.tab,labels).frame(maxWidth:370)
                Button("任务收尾…"){model.onCloseout?()}
                Button{refresh()}label:{Image(systemName:"arrow.clockwise")}.controlSize(.large)
                    .accessibilityLabel("刷新本页").disabled(audit.busy || monitor.running || monitor.review != nil)
            }.padding(.horizontal,22).padding(.vertical,10)
            Divider()
            switch monitor.tab {
            case 1:disk
            case 2,3:ResourceFiles(model:model,monitor:monitor,audit:audit,ink:ink)
            default:memory
            }
            Divider()
            footer
        }.frame(minWidth:710,idealWidth:836,maxWidth:.infinity,minHeight:530,idealHeight:660,maxHeight:.infinity)
         .tint(ink)
         .onChange(of:monitor.tab){n in
            if n != 0 {monitor.cancel(reason:"已切换页面，退出请求已撤回。")}
            if audit.busy{audit.cancel()}
            audit.problem=nil
            monitor.refresh()
         }
    }

    private func refresh(){
        switch monitor.tab {
        case 2:audit.inspectLegacy()
        case 3:if let folder=audit.folder?.folder{audit.inspectFolder(folder)}else{audit.chooseFolder()}
        default:monitor.refresh()
        }
    }
    @ViewBuilder private var footer:some View {
        HStack(spacing:12){
            if let r=monitor.review {
                TimelineView(.periodic(from:.now,by:1)){ _ in
                    let left=max(0,Int(ceil(10+Double(r.confirmed)-ProcessInfo.processInfo.systemUptime)))
                    Label("正在复核 \(r.selected.sample.title) · \(left) 秒",systemImage:"clock")
                }
                Spacer()
                Button("撤回退出请求"){monitor.cancel()}.keyboardShortcut(.cancelAction).buttonStyle(.borderedProminent)
            }else{
                Label(footerText,systemImage:monitor.tab==0 ? "checkmark.shield":"lock")
                    .reviewNote().lineLimit(2).fixedSize(horizontal:false,vertical:true)
                Spacer()
                if monitor.tab==0{Button("查看磁盘变化"){monitor.tab=1}}
                else{Button("目标模式…"){model.onGoal?(nil,false)}}
            }
        }.padding(.horizontal,23).frame(minHeight:50)
    }
    private var footerText:String{
        switch monitor.tab {
        case 1:return "交换空间由系统管理。不同任务可能同时读写磁盘。"
        case 2:return "这里只列历史版本，不计入可清理量。"
        case 3:return "只读取所选目录，不移动、不共享、不删除。"
        default:return "只观察本机。模型和应用保留，已核实的空闲 Gradle 服务需逐个确认。"
        }
    }
    private func metric(_ label:String,_ value:String,_ note:String,highlight:Bool=false)->some View{
        VStack(alignment:.leading,spacing:5){
            Text(label).reviewNote()
            Text(value).font(.system(size:23,weight:.semibold,design:.rounded)).monospacedDigit()
                .foregroundStyle(highlight ? Color.orange:ink).lineLimit(1).minimumScaleFactor(0.75)
            Text(note).reviewNote().lineLimit(1).minimumScaleFactor(0.85)
        }.frame(maxWidth:.infinity,alignment:.leading).accessibilityElement(children:.combine)
    }
    private func bytes(_ b:Int64?)->String{guard let b,b>=0 else{return "未读到"};return Fmt.bytes(b)}
    private var memory:some View{
        VStack(alignment:.leading,spacing:0){
            HStack(spacing:20){
                metric("内存压力",latest?.pressureText ?? "读取中","物理内存 "+(latest.map{GoalMath.gib($0.memory)} ?? "未读到"),highlight:latest?.elevated==true)
                metric("系统压缩占用",bytes(latest?.compressed),"已占用的物理内存")
                metric("交换已用",bytes(latest?.swapUsed),"系统已分配 "+bytes(latest?.swapCapacity))
                metric("磁盘可用",model.diskPulse.current.map{GoalMath.gib($0.free)} ?? "待读数",model.diskPulse.trendText ?? "本机数据卷")
            }.padding(.horizontal,24).padding(.vertical,16).background(tint)
            HStack(spacing:9){
                Image(systemName:"waveform.path.ecg").foregroundStyle(ink)
                Text(monitor.advice).fontWeight(.medium).fixedSize(horizontal:false,vertical:true)
                Spacer()
                if let io=monitor.paging{
                    Text(io).foregroundStyle(.secondary).font(.callout)
                        .multilineTextAlignment(.trailing).fixedSize(horizontal:false,vertical:true)
                        .frame(width:164,alignment:.trailing)
                }
            }.padding(.horizontal,24).padding(.vertical,12)
            if let text=monitor.notice{
                ReviewRow(Text(text).fixedSize(horizontal:false,vertical:true)) {
                    if monitor.review==nil{Button{monitor.notice=nil}label:{Image(systemName:"xmark")}.buttonStyle(.plain).accessibilityLabel("收起提示")}
                }.padding(.horizontal,24).padding(.bottom,8).foregroundStyle(ink)
            }
            if !monitor.exitResult.isEmpty{
                DisclosureGroup("退出后的复测 · "+(monitor.exitResult.last ?? "")){
                    ForEach(monitor.exitResult,id:\.self){Text($0).frame(maxWidth:.infinity,alignment:.leading)}
                }.padding(.horizontal,24).padding(.bottom,10)
            }
            HStack(spacing:14){
                AgentTabs("显示进程",$monitor.filter,["占用排行","模型和编译 \(monitor.serviceRows.count)",
                    "可复核 \(monitor.candidates.count)"]).fixedSize()
                Spacer()
                TextField("查应用或进程号",text:$monitor.query).textFieldStyle(.roundedBorder).frame(maxWidth:172)
                if let at=monitor.latest{Text(at.formatted(date:.omitted,time:.standard)).reviewNote(.caption).monospacedDigit()}
            }.padding(.horizontal,22).padding(.bottom,11)
            Divider()
            if monitor.focus != nil {
                ReviewRow(Text("只复核本轮所选实例。重新启动的服务不会替补。").font(.callout),
                    Button("查看所有进程"){monitor.focus=nil;monitor.filter=0}.buttonStyle(.link)).padding(.horizontal,22).padding(.bottom,8)
            }
            let groups=filteredGroups
            if groups.isEmpty {
                empty
            }else{
                AgentPreview(side:22,alignment:.center){
                    ForEach(groups.prefix(showAll ? groups.count:24)){item in
                        process(item,peak:max(1,groups.first?.amount ?? 1))
                        Divider().padding(.leading,46)
                    }
                    if groups.count>24 && !showAll {
                        Button("再看 \(groups.count-24) 项"){monitor.scopeChanged();showAll=true}.buttonStyle(.link).padding()
                    }
                    Text("按系统报告的内存占用排序，缺少读数时标注驻留量。应用合并同一程序包的进程，不能将各项直接相加估算可释放量。")
                        .reviewExplanation().padding(.vertical,14)
                }
            }
        }
    }
    private var filteredGroups:[ResourceGroup] {
        let rows=monitor.filter==1 ? monitor.serviceRows:monitor.filter==2 ? monitor.candidates:monitor.rows
        return ResourceGroup.make(rows.filter{item in
            if let only=monitor.focus,monitor.filter != 0 {return only==item.id}
            return search.isEmpty || [item.sample.title,item.sample.scope,item.sample.id.name,String(item.id.pid),item.sample.parentName].contains{$0.localizedCaseInsensitiveContains(search)}
        })
    }
    private var empty:some View{
        VStack(spacing:10){
            if monitor.running{ ProgressView() }
            else{PetPortrait(pose:"glasses").frame(width:72,height:72)}
            Text(monitor.running ? "正在读取本机占用…" : monitor.filter==2 && search.isEmpty ? "暂时没有可安全复核的服务" : "没有匹配的进程").font(.headline)
            if monitor.filter==2{Text("有连接、正在编译或证据不完整时，都会继续保留。").foregroundStyle(.secondary)}
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private func process(_ group:ResourceGroup,peak:Int64)->some View{
        let row=group.main
        let item=row.sample
        let icon=item.role == .model ? "cpu" : item.role.service ? "hammer" : item.role == .editor ? "pencil.and.ruler" : "app"
        let info=item.role.service ? item.scope : (group.members.count>1 ? "\(group.members.count) 个进程 · \(item.role.rawValue)" : "\(item.role.rawValue) · PID \(item.id.pid)")
        let isOpen=expanded==group.id
        return VStack(alignment:.leading,spacing:8){
            HStack(spacing:12){
                AgentDisclosure(item.title,info,amount:(item.footprintKnown ? "" : "驻留 ")+Fmt.bytes(group.amount),
                    open:isOpen,icon:icon,ink:ink,extra:{
                        AgentBar(value:group.amount,peak:peak,ink:ink).frame(width:112,height:4)
                    }){expanded=isOpen ? nil:group.id}
                    .accessibilityLabel(item.title+"，"+info+"，"+Fmt.bytes(group.amount)+"，查看依据")
                if monitor.canReview(row) && (monitor.focus == nil || monitor.focus==row.id){
                    Button("复核退出…"){monitor.confirm(row)}.disabled(monitor.review != nil || !model.canAct)
                }
            }
            if item.role.service || isOpen {
                Text(row.eligible && !monitor.canReview(row) ? "已保留。目标、当前选择或读数不允许退出。":row.explanation).font(.callout).foregroundStyle(monitor.canReview(row) ? ink:Color.secondary)
                    .fixedSize(horizontal:false,vertical:true).padding(.leading,46)
            }
            if isOpen{
                VStack(alignment:.leading,spacing:6){
                    if item.role.service {
                        let sockets=item.consumers.map{"\($0) 个活动连接"} ?? "部分连接状态未知"
                        Text("驻留 \(Fmt.bytes(item.rss)) · \(item.listeners) 个本机监听 · \(sockets) · \(row.count) 次采样")
                        if !item.proof.isEmpty {Text(item.proof)}
                        if !item.parentName.isEmpty{Text("上级进程 \(item.parentName) · PID \(item.id.parent)")}
                        if !item.id.cwd.isEmpty {Text(item.id.cwd.compactPath).textSelection(.enabled).lineLimit(2)}
                        if item.managed && item.role == .gradle{Button("保留这次启动的服务"){monitor.keep(row)}.buttonStyle(.link)}
                    }else{
                        ForEach(group.members.prefix(10)){member in
                            ReviewRow(Text(member.id.name+" · PID \(member.id.pid)").lineLimit(1).truncationMode(.middle),
                                Text("驻留 "+Fmt.bytes(member.sample.rss)).monospacedDigit())
                        }
                        if group.members.count>10 {Text("另有 \(group.members.count-10) 个进程，可按进程号查找。")}
                    }
                }.font(.callout).padding(12).frame(maxWidth:.infinity,alignment:.leading)
                    .background(tint,in:RoundedRectangle(cornerRadius:10)).padding(.leading,46)
            }
        }.padding(.vertical,12)
    }


    private func signed(_ n:Int64?)->String{
        guard let n else{return "未核实"}
        return (n>0 ? "+":n<0 ? "−":"")+Fmt.bytes(abs(n))
    }
    private var disk:some View {
        ScrollView{
            VStack(alignment:.leading,spacing:20){
                HStack(alignment:.firstTextBaseline){
                    Text("可用空间").font(.title3.bold())
                    Text(model.diskPulse.current.map{GoalMath.gib($0.free)} ?? "待读数").font(.title3.monospacedDigit()).foregroundStyle(ink)
                    Spacer()
                    Button("查找可清缓存…"){model.onCare?(CareRequest(goal:.explore,readOnly:true),true)}.disabled(!model.canAct)
                }
                VolumePlot(rows:model.diskPulse.timeline,ink:ink)
                if let trend=model.diskPulse.swapTrend ?? model.diskPulse.swapUsageTrend {
                    Text((model.diskPulse.trendText ?? "")+"，"+trend+"。两者可能同时变化，不能直接推断原因。")
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                Divider()
                HStack{
                    Text("近 7 天").font(.headline)
                    if monitor.week?.incomplete==true{Text("仅统计能核实的记录").foregroundStyle(.secondary)}
                    Spacer()
                    Button("胃里与恢复…"){model.onOpenStomach?()}.buttonStyle(.link)
                }
                HStack(spacing:14){
                    metric("手动处理",bytes(monitor.week?.manual),"已处理文件大小")
                    metric("自动清理",bytes(monitor.week?.automatic),"根据已开启的策略")
                    metric("共享前独占",bytes(monitor.week?.shared),"保留两个路径")
                    metric("当前暂存",bytes(model.status?.stomach.unavailable==true ? nil:model.status?.stomach.bytes),"仍占用磁盘")
                }
                if let unknown=monitor.week?.unknown,unknown>0 {
                    Text("另有 \(Fmt.bytes(unknown)) 旧记录无法确认操作来源。").reviewNote()
                }
                Divider()
                Text("清理后的变化").font(.headline)
                if monitor.traces.isEmpty {
                    if let mark=model.spaceCheckpoint {
                        SpaceCheckpointView(point:mark,latest:model.diskPulse.current)
                    }else {
                        Text("还没有带复测的本机回执。下次处理后会在这里对照 30 秒、1 分钟和 5 分钟的可用空间。")
                            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                }else{
                    ForEach(monitor.traces){row in
                        VStack(alignment:.leading,spacing:12){
                            HStack{
                                Text(row.source.rawValue).fontWeight(.semibold)
                                Text((row.source == .sharing ? "原独占 ":"文件 ")+Fmt.bytes(row.files))
                                Spacer()
                                Text("当时全盘净变化 "+signed(row.net)).foregroundStyle(ink)
                                Text(Fmt.when(row.date)).foregroundStyle(.secondary)
                            }.monospacedDigit()
                            HStack{
                                ForEach(row.points.indices,id:\.self){index in
                                    let point=row.points[index]
                                    VStack(alignment:.leading,spacing:5){
                                        Text(point.elapsed==0 ? "完成时":"\(point.elapsed) 秒后").foregroundStyle(.secondary)
                                        Text(Fmt.bytes(point.free)+" 可用").monospacedDigit()
                                        if let swap=point.swap{Text("交换已用 "+Fmt.bytes(swap)).foregroundStyle(.secondary).font(.callout)}
                                    }.frame(maxWidth:.infinity,alignment:.leading)
                                }
                            }
                            if let note=row.allocationNote{
                                Text(note).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
                            }
                            if let delta=row.lastDelta{
                                Text("完成后全盘再变化 "+signed(delta)+"，包含其他应用的读写。").foregroundStyle(.secondary).font(.callout)
                            }
                        }.padding(15).background(tint,in:RoundedRectangle(cornerRadius:13))
                    }
                }
            }.padding(24)
        }
    }
}

private struct VolumePlot:View {
    let rows:[DiskReading]
    let ink:Color
    private let amber=Color(red:0.78,green:0.48,blue:0.13)
    private func line(_ key:KeyPath<DiskReading,Int64?>,_ size:CGSize,_ maximum:Int64)->Path{
        var line=Path()
        guard let start=rows.first?.date,let end=rows.last?.date,end>start else{return line}
        var last:Date?
        for r in rows{
            guard let n=r[keyPath:key] else{last=nil;continue}
            let x=r.date.timeIntervalSince(start)/end.timeIntervalSince(start)
            let y=1-Double(n)/Double(maximum)
            let p=CGPoint(x:x*size.width,y:y*size.height)
            if let prior=last,r.date.timeIntervalSince(prior)<90{line.addLine(to:p)}
            else{line.move(to:p);line.addLine(to:CGPoint(x:p.x+0.01,y:p.y))}
            last=r.date
        }
        return line
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12){
            HStack(spacing:14){
                Label("磁盘可用",systemImage:"minus").foregroundStyle(ink)
                if rows.contains(where:{$0.swap != nil}){Label("交换已用",systemImage:"minus").foregroundStyle(amber)}
                if rows.contains(where:{$0.swapAllocated != nil}){Label("交换已分配",systemImage:"ellipsis").foregroundStyle(.secondary)}
                Spacer()
                if let start=rows.first,let end=rows.last{
                    Text(start.date.formatted(date:.omitted,time:.standard)+" – "+end.date.formatted(date:.omitted,time:.standard)).foregroundStyle(.secondary)
                }
            }.font(.callout)
            if rows.count>=2 {
                let peak=max(1,rows.map{max($0.free,$0.swap ?? 0,$0.swapAllocated ?? 0)}.max() ?? 1)
                HStack{
                    VStack(alignment:.trailing){
                        Text(Fmt.bytes(peak))
                        Spacer()
                        Text("0")
                    }.reviewNote(.caption)
                    GeometryReader{box in
                        VStack{Divider();Spacer();Divider();Spacer();Divider()}
                        line(\.plotFree,box.size,peak).stroke(ink,style:StrokeStyle(lineWidth:2.5,lineCap:.round,lineJoin:.round))
                        line(\.swapAllocated,box.size,peak).stroke(Color.secondary,style:StrokeStyle(lineWidth:1.5,lineCap:.round,dash:[3,4]))
                        line(\.swap,box.size,peak).stroke(amber,style:StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
                    }
                }.frame(height:90).accessibilityElement(children:.ignore)
                    .accessibilityLabel("最近十分钟的可用空间和交换区变化")
            }else {
                Text("记录下一次读数后即可查看走势。").foregroundStyle(.secondary)
            }
        }.padding(16).background(ink.opacity(0.06),in:RoundedRectangle(cornerRadius:13))
    }
}
private extension DiskReading {
    var plotFree:Int64?{free}
}

