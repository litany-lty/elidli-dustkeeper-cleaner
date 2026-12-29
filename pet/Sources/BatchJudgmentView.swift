import SwiftUI

extension BatchJudgment {
    enum Section:String,CaseIterable {
        case all="全部",review="值得复核",hold="先保留",local="仅本机"
        init(_ call:Call?){
            guard let call else{self = .local;return}
            switch call {
            case .keepFrames,.keepProject,.keepRelease,.keepRestore,.keepOffline,
                 .waitActivity,.waitEvidence,.waitCost,.checkSource:self = .hold
            default:self = .review
            }
        }
    }
    // Explicit opt-in receipt. Ordinals are local to this scan. Only
    // aggregate counts and disposition codes, never paths or model text.
    func receipt(_ plan:WorkBatch,_ preference:CleanupQuestion.Preference)->Data?{
        guard attempted,!busy,!invalid,!calls.isEmpty else{return nil}
        let rows:[[String:Any]]=plan.groups.enumerated().map{index,group in
            ["group":index+1,"directories":group.members.count,"occupied_bytes":group.bytes,
             "review":calls[group.id]?.rawValue ?? "local","section":Section(calls[group.id]).rawValue]
        }
        let summary:[String:Any]=["scanned_at":plan.stamp,"preference":preference.rawValue,
            "read_only":true,"received_pages":received,"planned_pages":plan.pages.count,
            "patterns":plan.facts.count,"eligible":plan.lookup.count,"accounted_usd":spent,
            "model":"deepseek-flash","thinking":true,"groups":rows]
        return try? JSONSerialization.data(withJSONObject:summary,options:[.prettyPrinted,.sortedKeys])
    }
}

struct BatchJudgmentView:View {
    @ObservedObject var model:AppModel
    @ObservedObject var scan:TaskInspection
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    let close:()->Void
    let follow:(TaskInventory.Group)->Void
    @StateObject private var run=BatchJudgment()
    @State private var plan:WorkBatch?
    @State private var context:CleanupQuestion.Context?
    @State private var preference:CleanupQuestion.Preference = .space
    @State private var filter:BatchJudgment.Section = .all
    @State private var query=""
    @State private var message:String?
    private var canRead:Bool {
        !scan.busy && scan.preview==nil && CleanupInquiry.canRead(model) &&
          (model.batchJudgment==nil || model.batchJudgment===run)
    }
    private func valid(_ plan:WorkBatch,_ snapshot:CleanupQuestion.Context)->Bool{
        guard canRead,model.batchJudgment===run,scan.report?.scanned_at==plan.stamp,
              snapshot == .current(model) else{return false}
        let age=Date().timeIntervalSince1970-Double(plan.stamp)
        return age>=0 && age<=900
    }
    private func inspect(){
        scan.refresh(model)
        guard let report=scan.report,canRead else{return}
        let snapshot=CleanupQuestion.Context.current(model)
        context=snapshot
        model.batchJudgment=run
        plan=WorkBatch(report,gap:snapshot.gap){!state.denyFiles($0.locations)}
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Image(systemName:"square.stack.3d.up").foregroundStyle(ink).font(.title2)
                Text("整批判断").font(.title2.bold())
                Spacer()
                if run.busy {
                    Button("停止判断"){run.stop()}.keyboardShortcut(.cancelAction)
                }else{
                    Button("返回作品"){close()}.keyboardShortcut(.cancelAction)
                }
            }
            if let plan,let context,!run.invalid {
                let total=plan.groups.reduce(0){$0+$1.members.count}
                Text("\(plan.groups.count) 组作品  ·  \(total) 个目录  ·  占用 \(WorkStudy.space(plan.allBytes))")
                    .font(.headline).monospacedDigit()
                if run.busy {
                    activity(plan)
                }else if !run.attempted {
                    consent(plan,context)
                }else{
                    results(plan)
                }
            }else{
                Spacer()
                Text(run.note ?? "这份清单尚不能整批判断。请检查使用状态和保护设置，再重新核对。")
                    .frame(maxWidth:.infinity).multilineTextAlignment(.center)
                Spacer()
            }
        }
        .onAppear{inspect()}
        .onDisappear{run.stop();if model.batchJudgment===run {model.batchJudgment=nil}}
        .onChange(of:state.revision){_ in run.invalidate()}
        .onChange(of:scan.report?.scanned_at){_ in run.invalidate()}
        .task{@MainActor in
            while !Task.isCancelled{
                if let plan,let context,!run.invalid,!valid(plan,context){run.invalidate()}
                do{try await Task.sleep(nanoseconds:1_000_000_000)}catch{return}
            }
        }
    }
    private func consent(_ plan:WorkBatch,_ context:CleanupQuestion.Context)->some View{
        let count=plan.eligible.reduce(0){$0+$1.members.count}
        let remaining=plan.groups.reduce(0){$0+$1.members.count}-count
        let enough=BatchJudgment.affordable(plan,BrainConfig.spendingLimit,BrainConfig.spentToday)
        return VStack(alignment:.leading,spacing:12){
            ScrollView{
                VStack(alignment:.leading,spacing:15){
                    Picker("这次更想",selection:$preference){
                        ForEach(CleanupQuestion.Preference.allCases,id:\.self){Text($0.title).tag($0)}
                    }.pickerStyle(.segmented)
                    VStack(alignment:.leading,spacing:9){
                        Label("请 DeepSeek 复核 \(count) 个目录",systemImage:"checklist")
                            .font(.headline).foregroundStyle(ink)
                        Text("只发用途、大小和时间范围、交付与依赖标记。文件名、路径、文件内容和聊天记录都留在 Mac 上。")
                        if remaining>0 {Text("另有 \(remaining) 个目录只在本机保留，包括活动、受保护或与恢复有关的内容。")}
                        Text("相同证据合并为 \(plan.facts.count) 类，分 \(plan.pages.count) 次分析。只提供建议，不会移动或删除。")
                    }.fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                     .padding(15).background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:12))
                    if context.ticket==nil {
                        Label("仅为本批读取一次本机加密文件。结束或停止后断开，不会开启在线闲聊。",systemImage:"lock")
                            .fixedSize(horizontal:false,vertical:true)
                    }
                    if plan.partial {Text("本机核对有未覆盖项，不能据此认定整项可清。").foregroundStyle(.secondary)}
                    if let note=run.note {Text(note)}
                }.padding(.vertical,3)
            }
            Divider()
            HStack{
                if plan.pages.isEmpty {Text("这一批全部留在本机。")}
                else if !enough {Text("今日分析余量不足，本次只看本机建议。")}
                else {Text(String(format:"本批费用预估不超过 $%.4f",ceil(plan.limit*10000)/10000)).monospacedDigit()}
                Spacer()
                Button(context.ticket==nil ? "分析这批":"开始整批判断"){
                    scan.refresh(model)
                    guard valid(plan,context) else{run.invalidate();return}
                    run.start(plan,preference:preference,live:context.ticket){valid(plan,context)}
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!enough)
            }
        }
    }
    private func activity(_ plan:WorkBatch)->some View{
        VStack(spacing:14){
            Spacer()
            if run.waiting {
                ProgressView().controlSize(.small)
                Text("正在读取本机加密文件").font(.headline)
                Text("读取失败会停止，不会自动重试。")
            }else{
                Text("DeepSeek 正在判断第 \(min(run.done+1,plan.pages.count)) / \(plan.pages.count) 批")
                    .font(.headline).monospacedDigit()
                ProgressView(value:Double(run.done),total:Double(plan.pages.count)).frame(maxWidth:380)
                Text("已核验 \(run.calls.count) 组作品 · 文件留在原处")
            }
            Spacer()
        }.frame(maxWidth:.infinity)
    }
    private func results(_ plan:WorkBatch)->some View{
        let reviewed=plan.groups.filter{run.calls[$0.id] != nil}
        let word=query.trimmingCharacters(in:.whitespacesAndNewlines)
        let ordered=plan.groups.orderedByAgent{group in plan.lookup[group.id].flatMap{run.ranked[$0]}}
        let visible=ordered.filter { group in
            (filter == .all || filter == BatchJudgment.Section(run.calls[group.id])) &&
            (word.isEmpty || group.members.contains{($0.folder+"\n"+$0.example).localizedCaseInsensitiveContains(word)})
        }
        return VStack(alignment:.leading,spacing:9){
            if let note=run.note{Text(note).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
            HStack{
                Text("DeepSeek 已判断 \(reviewed.count) 组 · 涉及 \(WorkStudy.space(WorkBatch.total(reviewed)))，不计为可清空间")
                    .font(.headline).foregroundStyle(ink)
                Spacer()
                Text(String(format:"预估费用 $%.5f",run.spent)).monospacedDigit()
                if !reviewed.isEmpty {Button("保存摘要…"){save(plan)}.buttonStyle(.link)}
            }
            let counts=Dictionary(grouping:ordered,by:{BatchJudgment.Section(run.calls[$0.id])})
            AgentTabs("筛选",$filter,BatchJudgment.Section.allCases.map{part in
                (part,"\(part.rawValue) \(part == .all ? ordered.count:counts[part]?.count ?? 0)")
            })
            HStack{
                TextField("搜索本机作品或目录",text:$query).frame(maxWidth:230)
                Spacer()
                Text("\(visible.count) 组 · 占用 \(WorkStudy.space(WorkBatch.total(visible)))，不计入已释放空间")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            if let message{Text(message).reviewNote()}
            AgentPreview(spacing:11,vertical:3,trailing:10){
                if visible.isEmpty {Text("这里没有符合条件的作品。").foregroundStyle(.secondary)}
                ForEach(visible){group in row(group)}
            }
        }
    }
    private func row(_ group:TaskInventory.Group)->some View{
        let answer=run.calls[group.id]
        let row=group.mainFolder
        let local=row.details.isEmpty ? row.study?.reason ?? "使用情况还不能确定。":row.details
        return VStack(alignment:.leading,spacing:5){
            ReviewRow(Text(group.title).lineLimit(1).truncationMode(.middle).font(.headline).help(group.title)) {
                Text(WorkStudy.space(group.bytes)).monospacedDigit()
                if answer != nil {Button("看作品"){follow(group)}.buttonStyle(.link)}
            }
            Text(answer?.title ?? "仅本机 · 继续保留").foregroundStyle(ink).fontWeight(.medium)
            if let answer {Text(answer.detail).fixedSize(horizontal:false,vertical:true)}
            Text(local).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
        }
    }
    private func save(_ plan:WorkBatch){
        guard let data=run.receipt(plan,preference) else{return}
        guard let path=AgentDocument.destination("鲸鱼娘-整批判断-\(plan.stamp).json",title:"保存本机判断摘要",
            note:"只含本次序号、占用和建议分类，不含路径、文件名或对话。") else{return}
        do{
            guard let context,valid(plan,context) else{run.invalidate();return}
            try data.write(to:path,options:.withoutOverwriting)
            message="摘要已保存。"
        }catch{message="无法写入，请另选一个新文件名。"}
    }
}
