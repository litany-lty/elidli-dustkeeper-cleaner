import SwiftUI

/// Deliberately separate from natural discovery. Import and export remain
/// offline. Only the foreground batch button can authorize any API request.
struct AnonymousReviewView:View {
    @Environment(\.dismiss) private var dismiss
    var standaloneClose:(()->Void)?=nil
    @StateObject private var run=BatchJudgment()
    @State private var sample:AnonymousSample?
    @State private var plan:WorkBatch?
    @State private var message:String?
    @State private var repeatConfirmed=false
    @AppStorage("brainLastSample.v1") private var lastSample=""

    var body:some View{
        VStack(alignment:.leading,spacing:16){
            ReviewRow(Text("核对匿名清单").font(.title2.bold()),
                Button("完成"){if let close=standaloneClose{close()}else{dismiss()}}.disabled(run.busy))
            Text("只分析你选入的清单。结果与本机扫描分开记录，不能用于执行清理。")
                .foregroundStyle(.secondary)
            if let sample,let plan {
                overview(sample,plan)
                if run.busy{
                    ProgressView(value:Double(run.done),total:Double(max(1,plan.requestCount)))
                    ReviewRow(Text(run.waiting ? "正在打开本机加密文件…":"已完成 \(run.done) / \(plan.requestCount) 次"),
                        Button("停止"){run.stop()}.keyboardShortcut(.cancelAction))
                }else if run.attempted || plan.totalPages==0 {
                    Text("本次核实 \(run.received) 次回复，原有判断覆盖 \(run.calls.count) / \(sample.groups.count) 组。")
                    if !plan.additional.isEmpty{Text("独立对照覆盖 \(run.comparisons.count) / \(sample.groups.count) 组。")}
                    if let note=run.note{Text(note).foregroundStyle(.secondary)}
                    ReviewRow(Text(String(format:"计入预估 $%.5f",run.spent)).monospacedDigit(),
                        Button("保存结果…"){save(sample,plan)})
                }else{
                    request(sample,plan)
                }
            }else{
                Text("请选择本机生成的匿名观察清单。载入后先核对范围，不会立即联网。")
                Button("选择清单…"){choose()}.buttonStyle(.borderedProminent)
            }
            if let message{Text(message).reviewNote()}
        }
        .fixedSize(horizontal:false,vertical:true)
        .padding(24).frame(width:528)
        .onChange(of:run.busy){busy in if !busy{remember()}}
        .onDisappear{run.stop();remember()}
    }
    private func overview(_ sample:AnonymousSample,_ plan:WorkBatch)->some View{
        VStack(alignment:.leading,spacing:7){
            Text("清单 \(sample.groups.count) 组 · 已匹配 \(plan.lookup.count) 组").font(.headline)
            if let pages=plan.repeatPages {
                let count=pages.filter{$0<plan.pages.count}.count
                Text("只复验未通过的 \(pages.count) 批 · 原有 \(count) 批，独立 \(pages.count-count) 批")
                Text("沿用原始分组。已通过的页不重发，复验结果单独保存。")
            }else{
            Text("原有判断合并为 \(plan.facts.count) 类，分 \(plan.pages.count) 次核对。")
            if !plan.additional.isEmpty {
                Text("另做独立对照，全部 \(sample.groups.count) 组分 \(plan.additional.count) 次判断可再生性与保留风险。")
            }else{Text("未匹配的只留本机。")}
            }
            Text("只发送类别、大小与时间区间、数量档位和证据类型。编号、路径、文件内容和对话留在本机。")
                .foregroundStyle(.secondary)
        }.padding(14).frame(maxWidth:.infinity,alignment:.leading)
            .background(Color.accentColor.opacity(0.07),in:RoundedRectangle(cornerRadius:12))
    }
    @ViewBuilder private func request(_ sample:AnonymousSample,_ plan:WorkBatch)->some View{
        let ticket=BrainSession.live.ticket
        let repeatBatch=lastSample==sample.freeze
        let enough=BatchJudgment.affordable(plan,BrainConfig.spendingLimit,BrainConfig.spentToday)
        Text("DeepSeek Flash 会开启思考，按用量计费。解密或连接失败即停。无效回答单独记下，不会重发。")
        if plan.repeatPages==nil{
            Button("载入上次回执，只复验未通过的批次…"){resume(sample,plan)}
        }
        if repeatBatch || plan.repeatPages != nil{
            Toggle(plan.repeatPages != nil ? "确认仅为这次复验付费":"确认重新付费核对整批",isOn:$repeatConfirmed)
        }
        if !enough{Text("当前日预算不足，未发起请求。")}
        if ticket==nil{Text("仅为这批读取一次本机加密文件。").foregroundStyle(.secondary)}
        HStack{
            Text(String(format:"本批预留 $%.4f",ceil(plan.limit*10000)/10000)).monospacedDigit()
            Spacer()
            Button(ticket==nil ? "分析这批":"开始本次分析"){
                guard !run.attempted,BrainSession.live.ticket==ticket,
                      (!repeatBatch && plan.repeatPages==nil) || repeatConfirmed else{return}
                run.start(plan,preference:.space,live:ticket){
                    BrainSession.live.ticket==ticket && (ticket==nil || BrainConfig.enabled)
                }
            }.buttonStyle(.borderedProminent).disabled(!enough || (repeatBatch || plan.repeatPages != nil) && !repeatConfirmed)
        }
    }
    private func remember(){
        if let sample,run.evidence.contains(where:{$0.transport.sent}){lastSample=sample.freeze}
    }
    private func choose(){
        guard let url=AgentDocument.choose() else{return}
        message="清单格式不匹配，未提交。请使用本机生成的匿名清单。"
        guard let data=try? AgentDocument.read(url,limit:AnonymousSample.maxBytes),
              let value=AnonymousSample.decode(data),let batch=WorkBatch(sample:value) else{return}
        sample=value;plan=batch;message=nil
    }
    private func resume(_ sample:AnonymousSample,_ full:WorkBatch){
        guard let url=AgentDocument.choose() else{return}
        repeatConfirmed=false
        message="回执和清单不匹配，或没有可单独复验的页。没有发送请求。"
        guard let data=try? AgentDocument.read(url,limit:8<<20),
              let retry=sample.retrying(data,full) else{return}
        plan=retry;message=nil
    }
    private func save(_ sample:AnonymousSample,_ plan:WorkBatch){
        guard let output=sample.receipt(run,plan:plan) else{message="结果已失效，未保存。";return}
        let name=(plan.repeatPages==nil ? "鲸鱼娘-匿名核对-":"鲸鱼娘-独立复验-")+"\(Int(Date().timeIntervalSince1970)).json"
        guard let url=AgentDocument.destination(name) else{return}
        do{try output.write(to:url,options:.withoutOverwriting);message="本机结果已保存。"}
        catch{message="未保存，请换一个新文件名。"}
    }
}
