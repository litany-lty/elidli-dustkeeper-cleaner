import SwiftUI

struct GoalWatchStrip:View {
    @ObservedObject var model:AppModel
    let line:GoalWaterline
    let ink:Color
    let open:()->Void
    private var keeper:GoalKeeper{model.keeper}
    private var title:String{
        if keeper.running{return keeper.enabled ? "正在复核闲置缓存":"正在停手"}
        if keeper.enabled{return "本轮自动守护中"}
        return "本目标仅监测"
    }
    var body:some View {
        VStack(alignment:.leading,spacing:6){
            HStack(spacing:10){
                Label(title,systemImage:keeper.enabled ? "shield.checkered":"waveform.path.ecg")
                    .fontWeight(.medium).foregroundStyle(ink).fixedSize()
                Text(line.balance).foregroundStyle(.secondary).monospacedDigit()
                    .fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:2)
                Button("持续守护…",action:open).buttonStyle(.link).fixedSize()
                if keeper.enabled && !keeper.running{
                    Button("停止守护"){model.stopKeeper()}.controlSize(.small)
                }
            }
            if let trend=line.trend{Text(trend).fixedSize(horizontal:false,vertical:true)}
            if keeper.enabled,!keeper.running,let reason=model.keepBlocked{Text(reason).foregroundStyle(.secondary)}
            if let note=keeper.message{Text(note).fixedSize(horizontal:false,vertical:true)}
            if keeper.enabled,let last=keeper.last,last.bytes>0{
                Text(last.summary).fixedSize(horizontal:false,vertical:true)
            }
        }.font(.callout)
    }
}

struct GoalWatchPanel:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    let close:()->Void
    private var k:GoalKeeper{model.keeper}
    private var line:GoalWaterline?{model.waterline()}
    private var policy:Bool{model.status?.auto_renewable==true}

    var body:some View{
        VStack(spacing:0) {
            ReviewRow(Text("持续守护").font(.title2.bold()),
                Text(k.running ? (k.enabled ? "复核中":"正在停手"):k.enabled ? "本轮自动守护中":"本目标仅监测").foregroundStyle(ink)).padding(.horizontal,22).padding(.vertical,16)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:10){
                    if let line{
                        measures(line)
                        if let trend=line.trend{Text(trend).foregroundStyle(ink).fontWeight(.medium)}
                        if let message=k.message {Text(message)}
                        if let last=k.last{Text(last.summary)}
                        rules(line)
                    }else{
                        Text("数据卷或目标变化。重新核对目标后才能开启。")
                    }
                    if !policy{
                        Text("自动守护只使用已允许的闲置缓存。常规闲置缓存规则可独立运行，开启后还需单独确认本轮守护。")
                    }else if model.renewableKey==nil {
                        Text("正在核对已授权的闲置缓存规则。")
                    }else if !k.running,let reason=model.keepBlocked {
                        Text(reason).foregroundStyle(.secondary)
                    }
                }.fixedSize(horizontal:false,vertical:true)
                 .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,22).padding(.vertical,16)
            }
            Divider()
            HStack(spacing:12){
                if k.enabled || k.running {
                    Button(k.enabled ? "停止守护":"正在停手…"){model.stopKeeper()}.disabled(!k.enabled)
                    Spacer()
                    Button("完成",action:close).keyboardShortcut(.cancelAction)
                }else{
                    Button("返回",action:close).keyboardShortcut(.cancelAction)
                    Spacer()
                    if !policy{
                        Button("设置闲置缓存规则…"){model.toggleCleanup(.renewable)}
                            .disabled(model.status==nil || model.keepBlocked != nil)
                    }else{
                        Button("开启本轮自动守护…"){
                            model.confirmKeeper()
                            if k.enabled{close()}
                        }.buttonStyle(.borderedProminent)
                         .disabled(line==nil || model.renewableKey==nil || model.keepBlocked != nil)
                    }
                }
            }.controlSize(.large).padding(.horizontal,22).padding(.vertical,14)
        }.frame(width:608,height:536).tint(ink)
    }
    private func measures(_ b:GoalWaterline)->some View {
        VStack(alignment:.leading,spacing:13){
            HStack{
                metric("磁盘可用",b.free)
                metric("目标底线",b.floor)
                metric(b.deficit>0 ? "还差":"高于底线",abs(b.free-b.floor))
            }
            let points=model.diskPulse.timeline.filter{d in
                d.volume==b.volume && d.total==b.capacity && d.date>=b.began &&
                    (0...Double(b.seconds)+0.999).contains(b.observedAt.timeIntervalSince(d.date))
            }
            if points.count>=2,b.seconds>=30{
                GoalSparkline(points:points,ink:ink).frame(height:36)
            }
            Text(b.balance).reviewNote().monospacedDigit()
        }.padding(13).background(ink.opacity(0.07),in:RoundedRectangle(cornerRadius:13))
    }
    private func metric(_ title:String,_ n:Int64)->some View{
        ReviewLabel(Text(title).reviewNote(),
            Text(GoalMath.space(n)).font(.title3.bold().monospacedDigit()).foregroundStyle(ink), spacing: 5).frame(maxWidth:.infinity,alignment:.leading)
    }
    @ViewBuilder private func rules(_ b:GoalWaterline)->some View{
        VStack(alignment:.leading,spacing:8) {
            Text("边写入，边看实际余量").font(.headline)
            Text("开启后，低于 "+GoalMath.gib(b.trigger)+" 时复核，回升到 "+GoalMath.gib(b.stop)+" 就停。持续下降时最多提前 1 GiB。")
            if b.deficit>k.available{
                Text("缺口超过"+(k.enabled ? "剩余":"本轮")+"额度，单靠自动守护达不到目标。请优先复核其他大目录。")
                    .fontWeight(.medium).foregroundStyle(ink)
            }
            if k.enabled {
                Text("本轮已处理 "+GoalMath.space(k.spent)+"，额度还剩 "+GoalMath.space(k.available)+"。")
            }
            Text("只用通过复核的闲置编译缓存").font(.headline).padding(.top,3)
            if policy,let history=model.status?.renewal,history.checked<=Date(){
                Text(history.watching>0 ? "上次检查有 \(history.watching) 组、"+GoalMath.space(history.observed_bytes)+" 仍在观察，尚不能算作可回收空间。":"上次检查没有缓存进入观察，当前可能没有可清理项。").foregroundStyle(.secondary)
            }
            Text("至少 7 天未用，间隔 24 小时复核一致才可永久清理。每次最多 2 GiB，本轮最多 8 GiB。跳过在用、变动和受保护的内容，保留作品和原有暂存。")
            Text("内存不足时只释放鲸鱼娘自己的闲置语音模型。其他进程需另行确认。")
            Text("关闭面板后继续。改目标、退出应用或目标过期即停。常规规则独立运行。")
                .reviewNote()
        }.fixedSize(horizontal:false,vertical:true)
    }
}

/// Locally zoomed free-space history. A gap never draws a synthetic segment.
private struct GoalSparkline:View {
    let points:[DiskReading]
    let ink:Color
    var body:some View{
        Canvas{ctx,size in
            guard let first=points.first,let last=points.last,
                  let high=points.map(\.free).max(),let low=points.map(\.free).min() else{return}
            let span=last.date.timeIntervalSince(first.date)
            guard span>0 else{return}
            let range=max(Double(high-low),16*1048576)
            var path=Path(),prev:Date?,tail=CGPoint.zero
            for d in points {
                let x=4+(size.width-8)*CGFloat(d.date.timeIntervalSince(first.date)/span)
                let y=size.height/2-(size.height-10)*CGFloat((Double(d.free-low)-Double(high-low)/2)/range)
                tail=CGPoint(x:x,y:y)
                if let prev,d.date.timeIntervalSince(prev)<75{path.addLine(to:tail)}
                else{path.move(to:tail)}
                prev=d.date
            }
            ctx.stroke(path,with:.color(ink),style:StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
            ctx.fill(Path(ellipseIn:CGRect(x:tail.x-3,y:tail.y-3,width:6,height:6)),with:.color(ink))
        }.accessibilityHidden(true)
    }
}
