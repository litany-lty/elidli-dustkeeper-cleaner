import SwiftUI

/// Offline receipts contain only reviewed local labels, closed-choice advice
/// and numeric transport metadata. A saved scope cannot be applied as an action.
struct DeepReceipt:Codable {
    struct Entry:Codable{
        let project,kind:String
        let files:Int
        let bytes:Int64
        let local:String
        let page,rank:Int?
        let suggestion:String?
        let localCheck:String?
    }
    let schema:String
    let at:Int64
    let requested,changed,protected,skipped,shared:Int
    let limited:Bool
    let rows:[Entry]
    let requests:[PriorityAnalysis.Evidence]
    init(_ value:DeepReview,picks:[String:PriorityChoice],evidence:[PriorityAnalysis.Evidence]){
        schema="dustkeeper.advice/1";at=value.at;requested=value.requested
        changed=value.changed;protected=value.protected;skipped=value.skipped;shared=value.shared;limited=value.limited
        requests=evidence
        rows=value.rows.map{g in
            let result=picks[g.id]
            return Entry(project:g.title,kind:g.proof.rawValue,files:g.members.count,bytes:g.bytes,
                         local:g.localTitle,page:result?.page,rank:result?.rank,suggestion:result?.call.rawValue,localCheck:g.advisory)
        }
    }
}

/// Local-only browsing. Search text, labels and paths never enter the plan.
struct DeepBrowse{
    struct Block:Identifiable{
        let id:String
        let rows:[DeepRow]
        let bytes:Int64
    }
    let blocks:[Block]
    let ids:Set<String>
    let bytes:Int64
    let hasPictures:Bool
    init(_ input:[DeepRow],query:String,category:DeepRow.Category?,order:Int,choices:[String:PriorityChoice]){
        let key=query.trimmingCharacters(in:.whitespacesAndNewlines)
        let rows=input.filter{g in
            if let category,g.category != category{return false}
            if order==2 && (g.busy || choices[g.id] != nil){return false}
            return key.isEmpty || !g.matchingFiles(key).isEmpty
        }
        ids=Set(rows.map(\.id))
        hasPictures=rows.contains(where:\.pictureCandidate)
        bytes=rows.reduce(0){GoalMath.add($0,$1.bytes)}
        func largest(_ a:DeepRow,_ b:DeepRow)->Bool{
            a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes
        }
        if order==3{
            var all=[Block]()
            for (name,groups) in Dictionary(grouping:rows,by:\.folder){
                let total=groups.reduce(Int64(0)){GoalMath.add($0,$1.bytes)}
                all.append(Block(id:name,rows:groups.sorted(by:largest),bytes:total))
            }
            blocks=all.sorted{a,b in a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes}
        }else{
            let local=rows.sorted{a,b in
                if order==1{
                    let l=Self.priority(a,choices),r=Self.priority(b,choices)
                    if l != r{return l<r}
                }
                return largest(a,b)
            }
            let sorted=order==1 && !choices.isEmpty ? local.orderedByAgent{$0.busy ? nil:choices[$0.id]}:local
            blocks=sorted.isEmpty ? []:[Block(id:"",rows:sorted,bytes:bytes)]
        }
    }
    private static func priority(_ g:DeepRow,_ choices:[String:PriorityChoice])->Int{
        if g.busy{return 9}
        if let c=choices[g.id]?.call {
            switch c{
            case .waitActivity,.waitCost,.waitEvidence,.keepRestore,.keepOffline,.keepFrames,.keepRelease,.keepProject:return 8
            default:break
            }
        }
        switch g.proof{
        case .volatileCopy:return 8
        case .sameAPK,.restorable:return 0
        case .rust,.same:return 1
        case .priorAPK:return 2
        case .master,.sequence,.anchor,.model,.buildExtra:return 7
        default:return 4
        }
    }
}
struct DeepReviewPage:View {
    @ObservedObject var model:AppModel
    @ObservedObject var desk:PersonalDesk
    let ink:Color
    let close:()->Void
    @State private var pendingRefresh=false
    @State private var newScope:Data?
    @State private var proposal:ReviewSource?
    @State private var pending:PersonalDesk.AnalysisRequest?
    @State private var browse=AgentBrowse(section:3)
    @State private var pictureIDs=Set<String>()
    @State private var sharing=false
    @State private var filter:DeepRow.Category?
    @State private var message=""
    private var active:Bool{desk.reading || desk.thinking}
    private var title:String{(desk.big?.requested ?? 0) > 0 ? "复查原清单":"大项分析"}
    private var editDisabled:Bool{active || !desk.selected.isEmpty || model.objectives.protectFiles}
    private var narrowed:Bool{filter != nil || browse.section==2 || !browse.query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}
    private func reset(){
        filter=nil
        browse=AgentBrowse(section:3)
    }
    private func inspect(scope:Data?=nil){
        guard !editDisabled else{return}
        if !desk.receipts.isEmpty && desk.big != nil {
            newScope=scope;pendingRefresh=true
        }else{message="";desk.checkLarge(model,scope:scope)}
    }
    var body:some View{
        let screen=NSScreen.main?.visibleFrame.size ?? NSSize(width:815,height:800)
        AgentPanel(title,width:min(735,max(490,screen.width-72)),height:min(662,max(365,screen.height-122)),
                   bar:54,close:active ? nil:close,tools:{
            if !active{
                if !desk.batchReturns.isEmpty{
                    Button("放回 "+String(desk.batchReturns.count)+" 份"){desk.undoBatch(model)}.disabled(!desk.canEdit || !model.canAct)
                }
                if desk.big != nil{
                    Menu("更多"){
                        Button("按项目或清单挑选…"){proposal=ReviewSource(row:nil)}
                        Button("复查其他清单…"){open()}
                        Button("重新深查本机"){inspect()}
                        Divider()
                        Button("保存整份复查范围…"){save(true)}
                        Button("保存全部判断回执…"){save(false)}
                    }.fixedSize().disabled(editDisabled)
                }
            }else{Button("停止"){desk.cancel()}}
        }){
            Divider()
            if desk.reading{
                Spacer()
                ProgressView()
                Text(desk.progressLabel()).multilineTextAlignment(.center).padding(.top,9)
                Text("只在本机核对，随时可以停。").reviewNote()
                Spacer()
            }else if let report=desk.big{
                let shown=DeepBrowse(report.rows,query:browse.query,category:filter,order:browse.section,choices:desk.judgments)
                topline(report,shown)
                let eligible=shown.blocks.flatMap(\.rows).filter(ReviewSource.supported)
                if !eligible.isEmpty{
                    HStack{
                        Text("可一起挑选 "+String(eligible.count)+" 组").foregroundStyle(.secondary)
                        Spacer()
                        Button("批量挑选…"){proposal=ReviewSource(row:nil,batch:eligible,query:browse.query)}
                            .buttonStyle(.borderedProminent).disabled(editDisabled)
                    }.padding(.horizontal,20).padding(.bottom,9)
                }
                Divider()
                AgentPreview(spacing:11,side:18,vertical:14){
                    if !desk.bigNote.isEmpty{Text(desk.bigNote).font(.callout).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)}
                    if !message.isEmpty{Text(message).font(.callout)}
                    if report.changed+report.protected+report.skipped+report.shared>0 || report.limited{
                        Text("变化 \(report.changed) · 保留 \(report.protected) · 未核实 \(report.skipped) · 零独占 \(report.shared)"+(report.limited ? " · 部分范围未查完":""))
                            .reviewNote(.caption)
                    }
                    if !desk.receipts.isEmpty{
                        DisclosureGroup("逐批结果"){
                            ForEach(desk.receipts,id:\.page){r in
                                HStack{
                                    Text(r.accepted>0 ? "第 \(r.page) 批 · 分析 \(r.accepted) 组":"第 \(r.page) 批 · 未采纳")
                                    Spacer()
                                    Text(r.status.map{"HTTP \($0)"} ?? (r.sent ? "未收到状态":"未发送"))
                                    if let usd=r.usd{Text(String(format:"$%.6f",usd))}else if r.sent{Text("费用待核实")}
                                }.font(.callout).monospacedDigit()
                            }
                        }.font(.callout)
                    }
                    if shown.ids.isEmpty{
                        HStack{
                            Text(narrowed ? "没有符合条件的组。":"这次没有找到可列出的大项。").foregroundStyle(.secondary)
                            Spacer()
                        }.padding(.vertical,14)
                    }
                    ForEach(shown.blocks){block in
                        if browse.section==3,let first=block.rows.first,block.rows.count>1{
                            ReviewRow(Text(verbatim:first.title).font(.headline).lineLimit(1).truncationMode(.middle).help(block.id),
                                Text("\(block.rows.count) 组 · "+WorkStudy.space(block.bytes)).foregroundStyle(.secondary)).padding(.top,6)
                        }
                        ForEach(block.rows){g in
                            LargeEvidenceCard(row:g,choice:desk.judgments[g.id],ink:ink,
                                inspect:!editDisabled && ReviewSource.supported(g) ? {proposal=ReviewSource(row:g,query:browse.query)}:nil,
                                expanded:$browse[open:g.id])
                        }
                    }
                }.id("\(browse.section)/\(filter?.rawValue ?? 8)/\(browse.query)")
                Divider()
                footer(shown)
            }else{
                Spacer()
                VStack(spacing:12){
                    DishArt(dish:.bento,size:94).accessibilityHidden(true)
                    Text("先从大项目看起").font(.system(size:23,weight:.bold))
                    Text("在本机核对副本和可恢复性，按项目占用排序。").foregroundStyle(.secondary)
                    HStack(spacing:20){
                        Button("深查本机"){inspect()}.buttonStyle(.borderedProminent)
                        Button("复查清单…"){open()}.buttonStyle(.link)
                        Button("按项目或清单挑选…"){proposal=ReviewSource(row:nil)}.buttonStyle(.link)
                    }.controlSize(.large).padding(.top,7).disabled(editDisabled)
                    if !desk.bigNote.isEmpty{
                        Text(desk.bigNote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }.frame(maxWidth:435).padding(22)
                    .background(ink.opacity(0.045),in:RoundedRectangle(cornerRadius:24))
                Text("只读检查。DeepSeek 分析可选，使用前会请你确认费用。")
                    .reviewNote().padding(.top,16)
                Spacer()
            }
        }.tint(ink)
        .interactiveDismissDisabled(active || sharing)
        .sheet(isPresented:$sharing){
            PictureReviewPage(model:model,desk:desk,ink:ink,visibleIDs:pictureIDs){sharing=false}
        }
        .confirmAnalysis($pending,model:model,desk:desk,deep:true){message=""}
        .alert("要替换这份分析结果吗？",isPresented:$pendingRefresh){
            Button("保留当前结果",role:.cancel){newScope=nil}
            Button("重新检查"){
                guard !editDisabled else{return}
                message="";desk.checkLarge(model,scope:newScope);newScope=nil
            }
        }message:{
            Text("本机检查会清空当前的分批建议和费用记录。你可以先在「更多」里保存判断回执。不会自动再次请求 DeepSeek。")
        }
        .sheet(item:$proposal){source in
            ReviewSelectionPage(model:model,source:source,close:{proposal=nil}).tint(ink)
        }
        .onAppear{desk.reloadReturns()}
        .onChange(of:desk.big?.at){_ in reset()}
        .onDisappear{if active{desk.cancel()}}
    }
    private func footer(_ shown:DeepBrowse)->some View{
        HStack(spacing:12){
            if desk.thinking{
                ProgressView().controlSize(.small)
                Text(desk.waiting ? "正在读取本机连接…":desk.analysisProgress)
                Spacer()
            }else{
                Button("复查整份清单"){inspect(scope:desk.lastScope)}
                    .disabled(editDisabled).help("重新核对整份清单并清空本页分析结果")
                if shown.hasPictures{
                    Button("核对重复图片…"){pictureIDs=shown.ids;sharing=true}
                        .help("只核对当前列表中的图片。保留两个路径，确认前不会共享存储。")
                        .disabled(editDisabled || !model.canAct)
                }
                Spacer(minLength:2)
                if let request=desk.requestForVisible(shown.ids){
                    let plan=request.plan
                    VStack(alignment:.trailing,spacing:2){
                        Text("\(plan.units.count) 组 · \(plan.pages.count) 批")
                        Text(plan.reserveText).foregroundStyle(.secondary)
                    }.font(.caption).monospacedDigit().fixedSize()
                    Button(desk.resuming ? "DeepSeek 续查…":"DeepSeek 分析…"){pending=request}
                        .buttonStyle(.borderedProminent).disabled(editDisabled)
                }else if !desk.judgments.isEmpty && desk.deepPlan==nil{
                    Label("已分析全部空闲组",systemImage:"checkmark.circle").foregroundStyle(ink)
                }else if !shown.ids.isEmpty{
                    Text(narrowed ? "当前范围没有待分析的空闲组":"目前只显示本机结果").reviewNote()
                }
            }
        }.padding(.horizontal,20).frame(minHeight:60)
    }
    private func topline(_ report:DeepReview,_ shown:DeepBrowse)->some View{
        VStack(alignment:.leading,spacing:8){
            HStack(alignment:.firstTextBaseline){
                Text("独占 "+WorkStudy.space(report.bytes)).font(.title2.bold()).foregroundStyle(ink)
                Text("\(Set(report.rows.map(\.folder)).count) 个项目 · \(report.rows.count) 组 · \(report.count.formatted()) 份").font(.headline)
                Spacer()
                Text("实际可释放量需另核对").reviewNote(.caption)
            }
            DeepCategoryBar(rows:report.rows,filter:$filter,ink:ink)
            HStack(spacing:9){
                AgentSearch(browse:$browse,tabs:[(3,"按项目"),(0,"按大小"),(1,"先核对"),(2,"待分析")],width:290,
                    prompt:"搜项目、文件或版本",label:"显示",find:"搜索项目和文件")
                if narrowed{Button("显示全部",action:reset).buttonStyle(.link).fixedSize()}
            }
            if narrowed{
                Text(shown.ids.isEmpty ? "当前匹配 0 组":"匹配 \(shown.ids.count) 组 · "+WorkStudy.space(shown.bytes)+"　按整组显示").font(.callout).foregroundStyle(ink)
            }
        }.padding(.horizontal,20).padding(.vertical,12)
    }
    private func open(){
        guard !editDisabled,let url=AgentDocument.choose("只读复查",title:"复查本机清单") else{return}
        do{inspect(scope:try AgentDocument.read(url,limit:24<<20,localScope:true))}
        catch{desk.reportProblem(error.localizedDescription)}
    }
    private func save(_ scope:Bool){
        guard let v=desk.big,!active else{return}
        let name=scope ? "鲸鱼娘-复查范围.json":"鲸鱼娘-判断回执.json"
        let note=scope ? "含本机相对路径和文件版本，建议只在本机保存。":"含项目标签和逐批统计，不含密钥或模型原文。"
        guard let url=AgentDocument.destination(name,note:note) else{return}
        do{
            let encoder=JSONEncoder()
            let payload:Data
            if scope{
                let snapshot=v.scope
                guard snapshot.valid else{message="没有可保存的范围或清单太大。";return}
                payload=try encoder.encode(snapshot)
                guard payload.count<=24<<20 else{message="清单超过 24 MiB，请缩小范围。";return}
            }else{
                payload=try encoder.encode(DeepReceipt(v,picks:desk.judgments,evidence:desk.receipts))
            }
            try payload.write(to:url,options:.withoutOverwriting)
            message="已保存。"
        }catch{message="没能保存，请换一个新文件名。"}
    }
}

private struct DeepCategoryBar:View {
    let rows:[DeepRow]
    @Binding var filter:DeepRow.Category?
    let ink:Color
    var body:some View{
        HStack(spacing:6){
            ForEach(DeepRow.Category.allCases,id:\.rawValue){c in
                let amount=rows.reduce(Int64(0)){$1.category==c ? GoalMath.add($0,$1.bytes):$0}
                let chosen=filter==c
                Button{filter=chosen ? nil:c}label:{
                    ReviewLabel(Text(c.label).font(.caption).lineLimit(1).minimumScaleFactor(0.85),
                        Text(WorkStudy.space(amount)).font(.headline).monospacedDigit(), spacing: 3).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,10).padding(.vertical,6)
                        .background(ink.opacity(chosen ? 0.16:0.05),in:RoundedRectangle(cornerRadius:9))
                        .overlay(RoundedRectangle(cornerRadius:9).stroke(ink.opacity(chosen ? 0.7:0)))
                }.buttonStyle(.plain).disabled(amount==0 && !chosen)
                .accessibilityValue(chosen ? "已选择":"未选择")
                .help(chosen ? "显示全部":"只看这一类")
            }
        }
    }
}

private struct LargeEvidenceCard:View {
    let row:DeepRow
    let choice:PriorityChoice?
    let ink:Color
    let inspect:(()->Void)?
    @Binding var expanded:Bool
    @State private var cap=15
    private var dish:WhaleDish{
        switch row.kind{
        case .sameAPK,.same:return .twins
        case .priorAPK,.latestAPK,.installer:return .taiyaki
        case .test,.sequence:return .pancakes
        case .video,.master,.preview,.restorable,.track:return .popcorn
        case .rust,.buildExtra,.archive:return .croissant
        default:return .bento
        }
    }
    var body:some View{
        let fact="\(row.members.count.formatted()) 份 · "+(row.days==0 ? "一天内有更新":"\(row.days) 天未修改")
        AgentFinding(ink:ink,title:row.title+" · "+row.proof.title,path:row.folder,caption:fact,
            amount:WorkStudy.space(row.bytes),expanded:$expanded,dish:dish) {
            Text(row.proof.reason).font(.callout).fixedSize(horizontal:false,vertical:true)
            if let note=row.advisory{
                Text(note).font(.callout.weight(.medium)).fixedSize(horizontal:false,vertical:true)
            }
            if let choice{
                Text("DeepSeek · "+choice.call.title+"　·　第 \(choice.page) 批").foregroundStyle(ink).font(.callout.weight(.medium))
            }else if row.advisory == nil || row.localTitle != "保留原路径"{
                Text("本机 · "+row.localTitle).foregroundStyle(.secondary).font(.callout)
            }
            ReviewRow(Button(expanded ? "收起":"查看依据与文件"){expanded.toggle()}.buttonStyle(.link)) {
                if let inspect{Button("挑选要清理的文件…",action:inspect)}
            }
        } evidence:{
            Divider()
            Text(verbatim:row.evidence).reviewNote(.caption).textSelection(.enabled)
            ForEach(row.members.prefix(cap)){m in
                VStack(alignment:.leading,spacing:4){
                    Text(verbatim:"~/"+m.file.path).textSelection(.enabled)
                    Text(WorkStudy.space(m.file.exclusive)+(m.version.map{" · 版本 "+$0} ?? "")).foregroundStyle(.secondary)
                    if let hits=m.mentions,hits>0{
                        Text("名称见于 \(hits) 份脚本或网页").foregroundStyle(.secondary)
                    }
                    if let peer=m.peer{
                        Text(verbatim:"参照　~/"+peer.path).foregroundStyle(ink).textSelection(.enabled)
                    }
                }.font(.caption).fixedSize(horizontal:false,vertical:true)
                Divider()
            }
            if row.members.count>cap{Button("再看 30 份"){cap+=30}.buttonStyle(.link)}
        }
    }
}
