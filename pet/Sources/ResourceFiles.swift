import SwiftUI

struct ResourceFiles:View {
    @ObservedObject var model:AppModel
    @ObservedObject var monitor:ResourceMonitor
    @ObservedObject var audit:ResourceAudit
    let ink:Color
    @State private var expanded:String?
    @State private var search=""
    private var developer:Bool{monitor.tab==2}
    var body:some View{
        VStack(spacing:0){
            AgentResult(title:developer ? "运行包与开发插件":"换一个工作目录深查",detail:subtitle,
                dish:developer ? .pancakes:.bento,size:54){
                if audit.busy {
                    Button("停止检查"){audit.cancel()}
                }else{
                    Button(developer ? (audit.legacy==nil ? "开始复核":"重新复核"):"选择目录…"){
                        search=""
                        if developer{audit.inspectLegacy()}else{audit.chooseFolder()}
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                }
            }.padding(22).background(ink.opacity(0.06))
            if audit.busy {
                VStack(spacing:14){
                    ProgressView()
                    Text(audit.stage.label).font(.headline)
                    if let n=audit.stage.count{Text(n).foregroundStyle(.secondary)}
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }else{
                AgentPreview(spacing:14,side:24,vertical:20){
                    if let text=audit.problem{Label(text,systemImage:"info.circle").foregroundStyle(.secondary)}
                    if developer{legacy}else{folder}
                }
            }
        }.onChange(of:monitor.tab){_ in search="";expanded=nil}
    }
    private var subtitle:String{
        if developer{
            if let report=audit.legacy{
                return "\(report.groups) 组可复核 · 占用 \(Fmt.bytes(report.bytes)) · 另保留 \(report.skipped) 组"+(report.partial ? " · 部分未核实":"")
            }
            return "对照当前构建和已安装版本，保留回退包、近期使用和引用不明的项目。"
        }
        if let report=audit.folder{return report.folder.compactPath}
        return "查看大文件和内容相同的副本。只检查你选的本地文件夹。"
    }
    @ViewBuilder private var legacy:some View{
        if let report=audit.legacy{
            if !report.items.isEmpty {
                ReviewRow(Text("已复核 \(report.scanned_at.formatted(date:.omitted,time:.standard))").foregroundStyle(.secondary),
                    TextField("筛选项目或版本",text:$search).textFieldStyle(.roundedBorder).frame(maxWidth:240))
                let matches=report.items.filter{row in search.isEmpty || [row.group,row.project,row.kind,row.path].contains{$0.localizedCaseInsensitiveContains(search)}}
                if matches.isEmpty{Text("没有符合筛选条件的旧版本。")}
                ForEach(matches){item in
                    version(item)
                    Divider()
                }
            }else{
                Label("这轮没有证据充分的旧版本",systemImage:"checkmark.circle").font(.headline).foregroundStyle(ink)
            }
            if let notes=report.notes,!notes.isEmpty{
                Text("为什么保留").font(.headline)
                ForEach(notes.indices,id:\.self){i in
                    Text(notes[i]).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
            }
        }else if audit.problem==nil {
            hint("历史运行包","核对 Maven 工程的当前构建、启动类、版本库跟踪状态和包内容，保留当前及最近三版。",.roll)
            Divider()
            hint("旧版开发插件","对照 JetBrains 已安装版本与插件标识。无法排除当前引用、用户扩展或占用时整组保留。",.cookie)
            Divider()
            Text("仅读取必要的本机文件。系统可能更新访问时间，未见打开记录也不能证明从未使用。").foregroundStyle(.secondary)
        }
    }
    private func hint(_ title:String,_ description:String,_ dish:WhaleDish)->some View{
        HStack(spacing:18){
            DishArt(dish:dish,size:44)
            ReviewLabel(Text(title).font(.headline),
                Text(description).fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary), spacing: 6)
        }.padding(.vertical,12)
    }
    private func version(_ row:LegacyCheck.Item)->some View{
        VStack(alignment:.leading,spacing:10){
            AgentResult(title:row.project+" · "+row.group,
                detail:"\(row.display) · \(row.files) 个文件 · 已观察到的最近活动在 \(row.idle_days) 天前",
                dish:row.kind=="runtime_jar" ? .roll:.cookie,size:42,amount:Fmt.bytes(row.bytes)){
                Button("访达"){reveal([row.path])}.help(row.path)
            }
            DisclosureGroup("复核依据",isExpanded:Binding(get:{expanded==row.id},set:{expanded=$0 ? row.id:nil})){
                VStack(alignment:.leading,spacing:7){
                    Text(row.path.compactPath).textSelection(.enabled)
                    Text(row.reason)
                    if let proof=row.evidence{ForEach(proof.indices,id:\.self){i in Text(proof[i]).foregroundStyle(.secondary)}}
                }.font(.callout).fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
            }.padding(.leading,54)
        }
    }
    @ViewBuilder private var folder:some View {
        if let report=audit.folder{
            ReviewRow(Text("已查 \(report.visited.formatted()) 项 · 全文比对 \(report.compared) 份").font(.headline),
                Text("\(report.matched) 份同内容副本").foregroundStyle(ink))
            reasons(report.scope,limited:report.limited)
            if report.files.isEmpty{Text("这轮没有核实到符合条件的大文件或副本。").foregroundStyle(.secondary)}
            ForEach(report.files.indices,id:\.self){i in
                let f=report.files[i]
                HStack(spacing:13){
                    DishArt(dish:f.counterpart == nil ? .file("large",f.path):.twins,size:38)
                    VStack(alignment:.leading,spacing:5){
                        Text((f.path as NSString).lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(f.usage ?? "无法仅凭时间判断是否仍有用").reviewNote()
                        if let peer=f.counterpart{
                            Button("查看相同文件 · "+(peer as NSString).lastPathComponent){reveal([peer])}
                                .lineLimit(1).buttonStyle(.link).help(peer)
                        }
                    }
                    Spacer()
                    Text(Fmt.bytes(f.bytes)).monospacedDigit()
                    Button("访达"){reveal([f.path])}.help(f.path)
                }
                Divider()
            }
        }else{
            if let p=model.goalMode.plan {
                Text("目标模式上次检查").font(.headline)
                Text("本机 Codex 和 ChatGPT 项目 · 已访问 \(p.visited.formatted()) 项，全文比对 \(p.compared.formatted()) 份。")
                if let blocked=p.blocked{Text(blocked).foregroundStyle(.secondary)}
                reasons(p.scope,limited:p.limited || p.overview_limited)
                Divider()
            }
            hint("按文件内容核对","比对至少 1 MiB 的同大小候选，另列至少 16 MiB 的支持格式。相同文件也可能被不同项目引用。",.twins)
            hint("控制检查范围","每次最多读取 8 GiB，展示 128 条。范围太大可选择更小的子目录。",.bento)
        }
    }
    @ViewBuilder private func reasons(_ reasons:[ScopeReason]?,limited:Bool)->some View {
        if let reasons,!reasons.isEmpty{
            VStack(alignment:.leading,spacing:8){
                Text(limited ? "部分未查完":"已跳过的范围").fontWeight(.semibold)
                ForEach(reasons){row in
                    HStack{Text(row.reason).fixedSize(horizontal:false,vertical:true);Spacer();Text(row.count.formatted()).monospacedDigit()}
                        .reviewNote()
                }
            }.padding(14).background(ink.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
        }else if limited{Text("仍有范围未核实，建议选择较小的子目录。").foregroundStyle(.secondary)}
    }
}

