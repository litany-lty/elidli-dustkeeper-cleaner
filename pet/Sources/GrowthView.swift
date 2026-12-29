import SwiftUI
import AppKit

final class GrowthDesk:ObservableObject {
    @Published var history=GrowthHistory()
    @Published var note=""
    lazy var monitor=GrowthMonitor{[weak self] h,text in
        DispatchQueue.main.async{[weak self] in self?.note=text;self?.history=h}
    }
}

enum GrowthAction {case goal,care,policy,workspace,memory}
struct GrowthRules {
    let percent:Int?
    let fixed:Int64?
    let keeper:Bool
    let automatic:Bool
    let plan:CarePlan?
    static func snapshot(_ model:AppModel)->Self{
        let g=model.goalMode.session
        return Self(percent:g?.percent,fixed:g?.target,keeper:model.keeper.enabled,automatic:model.renewableKey != nil,plan:model.care.plan)
    }
    func advice(at time:Date)->String{
        guard let plan,plan.valid(at:time) else{return "先检查闲置缓存。新产生的文件会先留着。"}
        let items=plan.renewable.filter{$0.isCompiler && ($0.forecast?.days ?? 0)>=7}
        guard !items.isEmpty else{return "本次检查没有符合守护条件的编译缓存。"}
        let possible=items.filter{$0.forecast?.watching==true && ($0.forecast?.earliest ?? .distantFuture)<=time}
        let amount=possible.reduce(Int64(0)){$0+$1.bytes}
        return amount>0 ? "已到复核时间的编译缓存最多 "+GoalMath.space(amount)+"，仍需确认没有在用。":"有 \(items.count) 组可重建的编译缓存，先观察，暂不计入可清空间。"
    }
}

private struct GrowthCurve:View{
    let digest:GrowthDigest
    let ink:Color
    @Binding var focus:UUID?
    var body:some View{
        GeometryReader{frame in
            Canvas{context,size in
                let data=digest.periods
                guard let a=data.first?.level,let b=data.last?.level,b.at>a.at else{return}
                func x(_ time:Double)->CGFloat{4+(size.width-8)*(time-a.at)/(b.at-a.at)}
                let levels=digest.changes
                let values=levels.map(\.used)+levels.compactMap(\.swap)
                let low=values.min() ?? 0,high=values.max() ?? 0
                func y(_ v:Int64)->CGFloat{
                    high==low ? size.height/2:5+(size.height-10)*Double(high-v)/Double(high-low)
                }
                var zero=Path()
                zero.move(to:CGPoint(x:4,y:y(0)))
                zero.addLine(to:CGPoint(x:size.width-4,y:y(0)))
                context.stroke(zero,with:.color(.secondary.opacity(0.25)),lineWidth:1)
                for (i,p) in data.enumerated() where p.id==focus && i>0{
                    let left=x(data[i-1].level.at),width=max(2,x(p.level.at)-left)
                    context.fill(Path(CGRect(x:left,y:0,width:width,height:size.height)),with:.color(ink.opacity(0.17)))
                }
                for swap in [false,true]{
                    var path=Path(),connected=false
                    let color=swap ? Color.orange:ink
                    for (i,p) in data.enumerated(){
                        guard let v=swap ? levels[i].swap:levels[i].used else{connected=false;continue}
                        let dot=CGPoint(x:x(p.level.at),y:y(v))
                        if !connected || p.gap{path.move(to:dot)}else{path.addLine(to:dot)}
                        if !connected || p.gap || p.id==focus || i==data.count-1{
                            let r:CGFloat=p.id==focus ? 4:2
                            context.fill(Path(ellipseIn:CGRect(x:dot.x-r,y:dot.y-r,width:2*r,height:2*r)),with:.color(color))
                        }
                        connected=true
                    }
                    context.stroke(path,with:.color(color),style:StrokeStyle(lineWidth:1.8,lineCap:.round,dash:swap ? [4,4]:[]))
                }
            }.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged{event in
                focus=digest.interval(at:(event.location.x-4)/max(1,frame.size.width-8))?.id
            })
        }.frame(height:80)
        .accessibilityLabel("按时间选段")
        .accessibilityAdjustableAction{direction in
            let data=digest.periods
            guard data.count>1 else{return}
            let i=data.firstIndex{$0.id==focus} ?? (direction == .increment ? 0:data.count)
            focus=data[min(data.count-1,max(1,i+(direction == .increment ? 1:-1)))].id
        }
    }
}

struct GrowthView:View{
    @ObservedObject var desk:GrowthDesk
    let rules:GrowthRules
    let ink:Color
    let finish:(GrowthAction?)->Void
    @State var seconds=900
    @State private var clearing=false
    @State private var showAll=false
    @State private var selected:GrowthZone?
    @State private var focus:UUID?
    @State private var more=false
    @State private var page=10
    @State private var details=false
    @Environment(\.colorScheme) private var scheme
    private var pct:Int{rules.percent ?? desk.history.targetPercent}
    private var paused:Bool{desk.history.paused}
    private var height:CGFloat{min(670,max(360,(NSScreen.main?.visibleFrame.height ?? 770)-140))}
    private var wash:Color{ink.opacity(scheme == .dark ? 0.12:0.065)}
    private func size(_ v:Int64)->String{GoalMath.space(v)}
    private func signed(_ v:Int64)->String{v==0 ? "0 B":(v<0 ? "−":"+")+size(abs(v))}
    private func duration(_ span:Double)->String{
        let n=max(0,Int(span.rounded()))
        if n>=3600{return "\(n/3600) 小时 \(n%3600/60) 分钟"}
        return n<60 ? "\(n) 秒":"\(n/60) 分 \(n%60) 秒"
    }
    private func clock(_ at:Double)->String{Date(timeIntervalSince1970:at).formatted(date:.omitted,time:.standard)}
    private func label(_ n:Int64)->String{n==0 ? "占用没有变化":(n>0 ? "占用净增 ":"空间净增 ")+size(abs(n))}
    private func chooser(_ t:String,_ icon:String,_ action:GrowthAction)->some View{
        Button{finish(action)}label:{Label(t,systemImage:icon)}.controlSize(.regular)
    }
    var body:some View{
        let digest=GrowthDigest(desk.history,seconds:Double(seconds))
        let segment=digest.focused(on:focus)
        let current=segment ?? digest
        VStack(spacing:0){
            ReviewRow(Text("谁在占空间").font(.title2.bold()), spacing: 12) {
                AgentTabs("观察时段",$seconds,[(60,"1 分钟"),(900,"15 分钟"),(3600,"1 小时"),(86400,"24 小时")]).frame(width:276)
                Button("完成"){finish(nil)}.keyboardShortcut(.cancelAction)
            }.padding(.horizontal,22).frame(height:60)
            Divider()
            ScrollViewReader{proxy in
                ScrollView{
                    VStack(alignment:.leading,spacing:16){
                        if !desk.note.isEmpty{Text(desk.note).foregroundStyle(.orange)}
                        if let l=desk.history.latest{summary(l,digest,segment).id("timeline")}
                        else{
                            Text(paused ? "监测已暂停，继续后从新的读数开始。":"正在读取当前可用空间…").padding(.vertical,18)
                        }
                        if let n=current.net{
                            evidence(current)
                            if !current.rows.isEmpty{sources(current)}
                            else if n != 0{Text("这一段有磁盘变化，还没找到能对应上的文件。").foregroundStyle(.secondary)}
                        }
                        if digest.net != nil{intervals(digest,proxy)}
                        GrowthLookupPanel()
                        guidance
                        DisclosureGroup("监测范围与隐私",isExpanded:$details){
                            VStack(alignment:.leading,spacing:8){
                                Text("约每 20 秒看一次本机数据卷。观察常见工作区、下载、临时目录和缓存。只在本机保存分类、目录简称、应用名和用量，最多 24 小时、1,440 次或 2 MiB。")
                                Text("不读取文件内容。遇到权限限制、共享文件、休眠、快速创建后消失或首次发现已有文件，可能无法归因。暂停监测不改变已有清理设置。")
                                Button("清除监测记录…"){clearing=true}.disabled(desk.history.periods.isEmpty)
                            }.foregroundStyle(.secondary).padding(.top,7)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(22)
                }
            }
            Divider()
            HStack{
                Circle().fill(paused ? Color.secondary:ink).frame(width:7,height:7)
                Text(paused ? "已暂停 · 显示历史读数":"本机监测中").foregroundStyle(.secondary)
                if let l=desk.history.latest{Text(Date(timeIntervalSince1970:l.at).formatted(date:paused ? .numeric:.omitted,time:.standard)).monospacedDigit().foregroundStyle(.secondary)}
                Spacer()
                Button(paused ? "继续监测":"暂停监测"){desk.monitor.pause(!paused)}
                Button("立即复测"){desk.monitor.sample()}.disabled(paused)
            }.padding(.horizontal,22).frame(height:50)
        }.frame(width:min(650,max(530,(NSScreen.main?.visibleFrame.width ?? 900)-110)),height:height)
        .background(Color(nsColor:.windowBackgroundColor)).tint(ink)
        .onChange(of:seconds){_ in page=10;focus=nil;selected=nil;showAll=false}
        .onChange(of:segment?.periods.last?.id){_ in selected=nil;showAll=false}
        .alert("清除本机监测记录？",isPresented:$clearing){
            Button("取消",role:.cancel){}
            Button("清除记录",role:.destructive){desk.monitor.clear()}
        }message:{Text("仅清除增长曲线和来源统计。不会删除工作文件，也不会更改清理设置。")}
    }
    private func peakText(_ t:Double,_ d:GrowthDigest)->String{
        let s="到 \(clock(t))，占用最多增加 \(size(d.peak))"
        return d.rebound>0 ? s+"，之后一度回落 "+size(d.rebound):s
    }
    private func summary(_ l:GrowthLevel,_ d:GrowthDigest,_ segment:GrowthDigest?)->some View{
        let target=rules.fixed ?? GoalMath.required(l.capacity,pct) ?? 0
        let name=rules.percent==nil && rules.fixed != nil ? size(target):"\(pct)%"
        return VStack(alignment:.leading,spacing:10){
            HStack(alignment:.firstTextBaseline){
                Text((paused ? "上次可用 ":"可用 ")+GoalMath.share(l.free,l.capacity)).font(.system(size:25,weight:.semibold,design:.rounded)).foregroundStyle(ink)
                Text(size(l.free)+" / "+size(l.capacity)).foregroundStyle(.secondary)
                Spacer()
                Button(rules.fixed==nil ? "设置 \(pct)% 目标…":"查看目标"){finish(.goal)}.buttonStyle(.bordered)
            }.monospacedDigit()
            Text(l.free<target ? "距可用 "+name+" 还差 "+size(target-l.free):"已达到 "+name+"，多出 "+size(l.free-target)).font(.headline)
            if let net=d.net,let a=d.periods.first?.level{
                HStack{
                    Text("━ 占用变化").foregroundStyle(ink)
                    if a.swap != nil{Text("┄ 交换容量").foregroundStyle(.orange)}
                    Spacer()
                    Text(duration(l.at-a.at)+" · "+label(net)).monospacedDigit()
                }.font(.callout)
                GrowthCurve(digest:d,ink:ink,focus:$focus)
                HStack(spacing:14){
                    Button("整段"){focus=nil}.disabled(segment==nil)
                    Button("余量下降最多"){focus=d.worst?.id}.disabled(d.worst==nil)
                    Button("回升最多"){focus=d.best?.id}.disabled(d.best==nil)
                    Button("最近一段"){focus=d.periods.last?.id}
                }.buttonStyle(.link)
                let window=segment ?? d
                HStack{
                    Text(clock(window.periods.first?.level.at ?? a.at)+" – "+clock(window.periods.last?.level.at ?? l.at))
                    Spacer()
                    if segment?.breaks==1{Text("监测中断，无法归因")}
                    else{
                        if let segment,let n=segment.net{Text(label(n)).fontWeight(.medium)}
                        Text(window.swapChange.map{"交换 "+signed($0)} ?? "交换读数缺失")
                    }
                }.font(.callout).monospacedDigit()
                if segment==nil{
                    if let t=d.peakAt{Text(peakText(t,d)).font(.callout)}
                    if d.breaks>0{Text("有 \(d.breaks) 段监测中断。净变化按两端读数计算，中断处不推算来源。").font(.callout)}
                }
            }else{Text(paused ? "继续后会重新建立基线。":"已有第一笔读数。再等约 20 秒，就能看到变化。").foregroundStyle(.secondary)}
        }.padding(15).background(wash,in:RoundedRectangle(cornerRadius:14))
    }
    private var guidance:some View{
        VStack(alignment:.leading,spacing:8){
            ReviewRow(Text("哪些可以自动清理").font(.headline),
                Text(rules.keeper ? "目标守护中":rules.automatic ? "自动清理已开启 · 目标守护未开启":"目标守护未开启").foregroundStyle(.secondary).font(.callout))
            Text(rules.advice(at:Date())).fixedSize(horizontal:false,vertical:true)
            Text("目标守护只处理已授权、闲置至少 7 天并经隔日复核的指定编译缓存。作品、下载和交换文件都保留。").foregroundStyle(.secondary).font(.callout)
            HStack(spacing:10){
                chooser("检查缓存","arrow.clockwise",.care)
                Button("自动清理设置"){finish(.policy)}
                Spacer()
                Button("查看工作目录"){finish(.workspace)}.buttonStyle(.link)
            }.padding(.top,3)
        }
    }

    private func sources(_ d:GrowthDigest)->some View{
        VStack(alignment:.leading,spacing:5){
            ReviewRow(Text("增长来自哪里").font(.headline),
                Text("净占用").reviewNote())
            let sorted=d.rows.sorted{a,b in
                let x=max(a.added,a.down),y=max(b.added,b.down)
                return x==y ? a.zone.name<b.zone.name:x>y
            }
            ForEach(Array(sorted.prefix(showAll ? sorted.count:4))){line in
                source(line,d)
            }
            if sorted.count>4{Button(showAll ? "收起":"查看全部 \(sorted.count) 个来源"){showAll.toggle()}.buttonStyle(.link)}
            if let left=d.remaining{
                HStack{Text("未解释的差额");Spacer();Text(signed(left)).monospacedDigit()}.foregroundStyle(.secondary)
                Text("按文件独占空间与系统交换容量估算。新增和回落可反复发生，不能当作可清空间。").reviewNote()
            }
        }
    }
    private func source(_ line:GrowthLine,_ d:GrowthDigest)->some View{
        let open=selected==line.zone
        return VStack(alignment:.leading,spacing:7){
            AgentDisclosure(line.zone.name,"新增 "+size(line.added)+"    回落 "+size(line.down),
                amount:signed(line.delta),open:open,lines:2,extra:{
                    if line.delta==0 && line.added>0{Text("已回落").font(.callout).foregroundStyle(ink)}
                }){selected=open ? nil:line.zone}
            if open{
                Text(line.zone.kind.consequence).foregroundStyle(.primary)
                Text(line.effect).foregroundStyle(.secondary)
                if line.strength==0,let hint=d.evidence(line.zone){Text("部分时段有线索。"+hint.effect).foregroundStyle(.secondary)}
                HStack{
                    if line.zone.kind == .swap{Button("看内存压力"){finish(.memory)}}
                    else if [.tools,.cache].contains(line.zone.kind){Button("去复核缓存"){finish(.care)}}
                    else{Button("去看工作目录"){finish(.workspace)}}
                    Spacer()
                    Text("其中新建 "+size(line.created)).reviewNote()
                }
            }
        }.padding(.horizontal,10).padding(.vertical,8)
        .background(open ? wash:Color(nsColor:.controlBackgroundColor).opacity(0.58),in:RoundedRectangle(cornerRadius:9))
    }
    private func evidence(_ d:GrowthDigest)->some View{
        VStack(alignment:.leading,spacing:5){
            DisclosureGroup{
                ForEach(d.writers.dropFirst()){w in
                    HStack{Text(w.name);Spacer();Text(size(w.bytes)).monospacedDigit()}
                }
                Text(d.writers.isEmpty ? "未捕捉到可核对的主要写入。":"只比较两次都在运行的进程，可能含其他磁盘。写入量不计入净增。")
                    .foregroundStyle(.secondary)
                if d.periods.count>2{Text("占用累计增加 "+size(d.ascent)+"，累计减少 "+size(d.fall)+"。")}
            }label:{
                HStack{
                    Text("同期写入").font(.headline)
                    if let w=d.writers.first{Text(w.name+"  "+size(w.bytes)).lineLimit(1)}
                    Spacer()
                    Text("\(d.writerIntervals) / \(d.periods.count-1) 段有记录").foregroundStyle(.secondary)
                }
            }
            if let h=d.held,let t=d.heldAt,h>0{Text(clock(t)+" 发现约 "+size(h)+" 已移除但仍在打开的文件，关闭后才有可能释放。")}
            if d.discrepancies>0{Text("\(d.discrepancies) 段文件记录不全，可能有首次看到的旧文件、权限限制或遗漏的事件。").foregroundStyle(.secondary)}
        }.font(.callout)
    }
    private func intervals(_ d:GrowthDigest,_ proxy:ScrollViewProxy)->some View{
        let records=d.periods.indices.dropFirst().reversed()
        return DisclosureGroup("按时间查看",isExpanded:$more){
            VStack(alignment:.leading,spacing:8){
                ForEach(Array(records.prefix(page)),id:\.self){i in
                    let p=d.periods[i]
                    Button{
                        focus=p.id
                        proxy.scrollTo("timeline",anchor:.top)
                    }label:{
                        ReviewRow(Text(clock(d.periods[i-1].level.at)+" – "+clock(p.level.at))) {
                            Text(p.used.map(label) ?? "中断后重新观察")
                            Image(systemName:"chevron.right").foregroundStyle(ink)
                        }.monospacedDigit().contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if records.count>page{Button("再看 10 段"){page+=10}}
            }.padding(.top,8)
        }
    }
}


private struct GrowthLookupPanel:View{
    @State private var start=Date().addingTimeInterval(-3600)
    @State private var end=Date()
    @State private var active:ArchiveStop?
    @State private var result:GrowthLookback?
    @State private var note=""
    @State private var expanded=false
    var body:some View{
        DisclosureGroup("回查监测前的增长",isExpanded:$expanded){
            VStack(alignment:.leading,spacing:9){
                Text("过去 48 小时内可查一段，最长 24 小时。仅核对当时新建、现在仍在且未再更改的文件。").reviewNote()
                HStack{
                    DatePicker("从",selection:$start,displayedComponents:[.date,.hourAndMinute])
                    DatePicker("到",selection:$end,displayedComponents:[.date,.hourAndMinute])
                }.datePickerStyle(.field).disabled(active != nil)
                HStack{
                    if active != nil{
                        ProgressView().controlSize(.small)
                        Text("正在本机核对，最多约 45 秒…")
                        Button("停止回查"){cancel()}
                    }else{Button("回查这一段"){query()}}
                }
                if !note.isEmpty{Text(note).foregroundStyle(.secondary)}
                if let result{
                    Text("现在仍占 "+GoalMath.space(result.total)).font(.headline)
                    ForEach(Array(result.rows.prefix(12))){r in
                        ReviewRow(Text(r.zone.name),
                            Text("\(r.files) 份 · "+GoalMath.space(r.bytes)).monospacedDigit())
                    }
                    Text(result.incomplete ? "只查到部分记录。":"系统日志可能已合并或过期。")
                    Text("旧文件改写、已经消失的文件和交换空间无法据此还原。这些是当前占用，不能当作当时的净增或可清理量。")
                        .reviewNote()
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,6)
        }
        .onChange(of:start){_ in result=nil;note=""}
        .onChange(of:end){_ in result=nil;note=""}
        .onChange(of:expanded){v in if !v{cancel()}}
        .onDisappear{cancel()}
    }
    private func cancel(){active?.stop();active=nil}
    private func query(){
        let now=Date()
        let a=Calendar.current.dateInterval(of:.minute,for:start)?.start ?? start
        let b=min(now,Calendar.current.dateInterval(of:.minute,for:end)?.end ?? end)
        result=nil;note=""
        guard a<b,b.timeIntervalSince(a)<=86400,now.timeIntervalSince(a)<172800,end<=now else{
            note="请选过去 48 小时内的时间，结束需晚于开始，且不超过一天。";return
        }
        let token=ArchiveStop()
        active=token
        DispatchQueue.global(qos:.utility).async{
            let reply=try? GrowthLookback.scan(from:a,to:b,stop:token)
            DispatchQueue.main.async{
                guard active===token else{return}
                active=nil;result=reply
                if reply==nil{note="读不到这一段系统记录。原来的监测不受影响。"}
            }
        }
    }
}

