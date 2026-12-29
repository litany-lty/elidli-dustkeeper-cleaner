import AppKit
import SwiftUI

struct PersonalShelf:View{
    @ObservedObject var model:AppModel
    @ObservedObject var desk:PersonalDesk
    let ink:Color
    var launchers:SpaceLaunchers?=nil
    private enum Page { case files(String?), history, deep }
    @State private var sheet=false
    @State private var page:Page = .files(nil)
    @State private var interruptedQuick=false
    private var canInspect:Bool{
        (desk.canEdit || desk.readingQuick) && desk.selected.isEmpty && !desk.presenting &&
        !model.objectives.protectFiles && !desk.applying && !desk.thinking && desk.confirm.isEmpty
    }
    private func present(_ next:Page){
        guard !desk.presenting else{return}
        switch next {
        case .files: break
        case .history,.deep:
            guard canInspect else{return}
            interruptedQuick=desk.pauseQuickForAnalysis()
        }
        page=next
        desk.presenting=true
        sheet=true
    }
    private func resume(){
        if case .files=page,!desk.applying{
            desk.back()
            if desk.thinking{desk.cancel()}
        }
        desk.presenting=false
        switch page {
        case .files: page = .files(nil)
        case .deep: desk.returnFromAnalysis(model,interrupted:interruptedQuick)
        case .history: if interruptedQuick || !desk.ready{desk.appear(model)}
        }
        interruptedQuick=false
    }
    var body:some View{
        VStack(alignment:.leading,spacing:9){
            if let shortcuts=launchers{
                HStack(spacing:10){
                    SpaceTile(name:"大项分析",detail:desk.analysisShortcut,dish:.bento,tint:ink,enabled:canInspect){present(.deep)}
                        .accessibilityIdentifier("open-large")
                    SpaceTile(name:"清理旧版本",detail:"旧渲染和对比图",dish:.pancakes,tint:ink,enabled:canInspect){present(.history)}
                    SpaceTile(name:"按作品整理",detail:"区分成品和草稿",dish:.popcorn,tint:ink,
                              enabled:shortcuts.mayOpenWorks && !desk.presenting,action:shortcuts.works)
                    SpaceTile(name:"空间分布",detail:"看看空间用在哪",dish:.sushi,tint:ink,
                              enabled:shortcuts.enabled && !desk.presenting,action:shortcuts.sources)
                }.padding(.bottom,10)
            }
            HStack{
                Text("待你判断").font(.title3.weight(.semibold))
                Spacer()
                if launchers==nil{
                    Button("清理旧版本…"){present(.history)}.buttonStyle(.link).disabled(!canInspect)
                    Button(desk.big==nil ? "大项分析…":"继续大项分析…"){present(.deep)}.buttonStyle(.link).disabled(!canInspect)
                }
                if !desk.undoRows.isEmpty{
                    Button("撤销暂存"){desk.undo(model)}.disabled(!desk.canEdit || !model.canAct)
                }
                if desk.reading && desk.rows.isEmpty{
                    Button("停止"){desk.cancel()}.buttonStyle(.link)
                }else{
                    Button(desk.selected.isEmpty ? "挑选文件…":"继续挑选 · 已选 \(desk.selected.count) 份"){present(.files(nil))}
                        .buttonStyle(.link).fontWeight(.medium).disabled(desk.presenting)
                }
            }
            if desk.reading || desk.applying {
                HStack(spacing:10){
                    ProgressView().controlSize(.small)
                    Text(desk.progressLabel()).foregroundStyle(.secondary)
                }.padding(.vertical,9)
            }else if desk.rows.isEmpty{
                HStack{
                    Text(!desk.note.isEmpty ? desk.note:desk.kept.isEmpty ? "已查范围内没有新的建议。":"已保留的文件暂不推荐。")
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:4)
                    if desk.canEdit && !desk.note.isEmpty && !model.objectives.protectFiles {
                        Button("重新检查首页"){desk.refresh(model,deep:false)}.buttonStyle(.link)
                    }
                }
            }else {
                VStack(spacing:0){
                    let picks=desk.shortlist
                    ForEach(picks){g in
                        Button{present(.files(g.id))}label:{
                            AgentResult(title:g.label,detail:g.shelfHint,dish:g.dish,size:36,ink:ink,
                                amount:g.available.isEmpty ? "暂留":g.exclusive>0 ? WorkStudy.space(g.exclusive):"仍在共享",compact:true){
                                Image(systemName:"chevron.right").reviewNote(.caption)
                            }.padding(.horizontal,14).padding(.vertical,9).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(desk.presenting).help(g.label)
                        if g.id != picks.last?.id{Divider().padding(.leading,60)}
                    }
                }.background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:15))
                 .overlay(RoundedRectangle(cornerRadius:15).stroke(ink.opacity(0.11)))
                Text("这里显示文件占用。暂存仍占空间。").reviewNote(.caption)
            }
        }.tint(ink)
        .onAppear{desk.appear(model)}
        .onChange(of:model.safetyGeneration){_ in desk.appear(model)}
        .sheet(isPresented:$sheet,onDismiss:resume){
            switch page {
            case .history: VersionPage(model:model,state:desk.versions,ink:ink){sheet=false}
            case .deep: DeepReviewPage(model:model,desk:desk,ink:ink){sheet=false}
            case .files(let focus): PersonalReview(model:model,desk:desk,ink:ink,first:focus){sheet=false}
            }
        }
    }
}

struct PersonalReview:View {
    @ObservedObject var model:AppModel
    @ObservedObject var desk:PersonalDesk
    let ink:Color
    let first:String?
    let close:()->Void
    @State private var browse=AgentBrowse()
    @State private var ask:PersonalDesk.AnalysisRequest?
    @State private var seal=""
    @State private var started=false
    private var reviewing:Bool{!desk.confirm.isEmpty}
    private var results:[PersonalGroup]{
        if reviewing{return desk.confirm}
        var groups=browse.section==2 ? desk.kept:browse.section==3 ? desk.chosen:desk.rows
        if browse.section==1{groups.sort{$0.exclusive != $1.exclusive ? $0.exclusive>$1.exclusive:$0.id<$1.id}}
        else if browse.section==0,desk.advice.isEmpty,let first,let i=groups.firstIndex(where:{$0.id==first}){
            groups.insert(groups.remove(at:i),at:0)
        }
        let term=browse.query.trimmingCharacters(in:.whitespacesAndNewlines)
        if !term.isEmpty{
            groups=groups.compactMap{g in
                if g.title.localizedCaseInsensitiveContains(term) || g.folder.localizedCaseInsensitiveContains(term){return g}
                let matches=g.retaining{$0.path.localizedCaseInsensitiveContains(term)}
                return matches ?? (g.label.localizedCaseInsensitiveContains(term) ? g:nil)
            }
        }
        return groups
    }
    var body:some View{
        let screen=NSScreen.main?.visibleFrame.size ?? NSSize(width:960,height:840)
        AgentPanel(reviewing ? "核对所选文件":"挑选文件",width:min(740,max(510,screen.width-72)),
                   height:min(650,max(376,screen.height-122)),bar:56,exit:reviewing ? "返回修改":"完成",
                   close:desk.applying ? nil:reviewing ? desk.back:close){
            if !reviewing && !desk.applying{tools}
            Divider()
            if desk.applying || desk.reading || desk.thinking {progress}
            else{content}
            Divider()
            bottom
        }.tint(ink)
        .interactiveDismissDisabled(desk.applying)
        .onAppear{if !started{started=true;if let first{browse.expanded.insert(first)}}}
        .onChange(of:reviewing){_ in browse.expanded=[]}
        .confirmAnalysis($ask,model:model,desk:desk,deep:false){browse.section=0}
    }
    private var tools:some View{
        HStack(spacing:10){
            AgentSearch(browse:$browse,tabs:[(0,"推荐"),(1,"按大小"),(2,"已保留"),(3,"已选")],width:242,prompt:"搜索项目、类型或文件名")
            Menu{
                if !desk.advice.isEmpty {Button("本机排序"){desk.local()}}
                if browse.section != 2,let request=desk.requestForPersonal(Set(results.map(\.id))){
                    Button("DeepSeek 分析 \(request.plan.units.count) 组…"){ask=request}
                }
                if desk.remembered || desk.manualConnection{
                    Button("断开已记住的主动分析连接"){desk.forgetAnalysis()}
                }
                if desk.canReset{Button("显示刚才略过的组"){desk.resetSkipped(model)}}
                Button("重新检查"){browse.query="";browse.section=0;desk.refresh(model,deep:false)}.disabled(!desk.selected.isEmpty)
            }label:{Image(systemName:"ellipsis.circle")}.frame(width:44).accessibilityLabel("排序与更多选项")
        }.padding(.horizontal,20).padding(.bottom,13).disabled(!desk.canEdit)
    }
    private var content:some View{
        let shown=results
        let older=(!reviewing && browse.section != 2) ? PersonalDesk.olderInstallers(shown,query:browse.query):[]
        return AgentPreview(spacing:11,side:18,vertical:13){
            if !desk.connection.isEmpty && !reviewing && !desk.connected{Text(desk.connection).reviewNote()}
            if reviewing{
                Text("只处理下面列出的文件。依赖原位置的工程可能找不到它们。")
                    .fixedSize(horizontal:false,vertical:true)
            }else if !desk.note.isEmpty || !desk.undoRows.isEmpty || !desk.batchReturns.isEmpty{
                HStack{
                    Text(desk.note).fixedSize(horizontal:false,vertical:true)
                    Spacer()
                    if !desk.undoRows.isEmpty{Button("撤销暂存"){desk.undo(model)}.disabled(!model.canAct)}
                    else if !desk.batchReturns.isEmpty{Button("放回已暂存的 "+String(desk.batchReturns.count)+" 份"){desk.undoBatch(model)}.disabled(!model.canAct)}
                }.padding(12).background(ink.opacity(0.08),in:RoundedRectangle(cornerRadius:11))
            }
            if !reviewing && browse.section != 2 && browse.section != 3 && !shown.isEmpty{
                HStack{
                    Text("\(shown.count) 组").foregroundStyle(.secondary)
                    Spacer()
                    let suggestions=shown.filter{$0.kind=="duplicate" && !$0.peer.isEmpty}.flatMap(\.available)
                    if !suggestions.isEmpty{
                        Button("选有副本的文件"){desk.set(suggestions,on:true)}.buttonStyle(.link)
                    }
                    Button(browse.query.isEmpty ? "全选当前列表":"选中筛选结果"){desk.set(shown.flatMap(\.available),on:true)}
                }
            }
            if !older.isEmpty{
                ReviewRow(Text("同系列旧安装包 · 7 天以上未修改").font(.callout)) {
                    let selected=older.allSatisfy{desk.selected.contains($0.inode)}
                    Button(selected ? "取消这 \(older.count) 份":"选这 \(older.count) 份旧版"){
                        desk.set(older,on:!selected)
                    }.disabled(!desk.canEdit)
                }.padding(.vertical,4)
            }
            if shown.isEmpty{
                Text(!browse.query.isEmpty ? "没有匹配的文件。":browse.section==2 ? "还没有保留的文件。":"已查范围内没有更多建议。")
                    .foregroundStyle(.secondary).padding(.vertical,30)
            }
            ForEach(shown){g in
                PersonalCard(model:model,desk:desk,g:g,ink:ink,held:browse.section==2 && !reviewing,review:reviewing,
                    expanded:$browse[open:g.id])
            }
            if !reviewing && browse.section != 2{
                Text("已看过 \(desk.visited.formatted()) 项"+(desk.limited ? "，部分目录未查完":"")+(desk.skipped>0 ? "。\(desk.skipped) 项无法核实权限或占用，已跳过。":"。"))
                    .reviewNote(.caption)
            }
        }.id(reviewing ? 3:browse.section)
    }
    private var progress:some View{
        VStack(spacing:14){
            ProgressView()
            Text(desk.waiting ? "正在打开本机加密文件…":desk.thinking ? desk.analysisProgress:desk.progressLabel())
            if desk.reading || desk.thinking || desk.canStop{
                Button(desk.applying ? "停止后续处理":"取消"){desk.cancel()}
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    private var selectionHint:String{
        let visible=Set(results.flatMap{$0.members.map(\.inode)})
        let outside=desk.selected.subtracting(visible).count
        return outside>0 ? "另有 \(outside) 份在当前筛选外，下一步会一起列出。":"下一步先看完整清单，不会直接处理。"
    }
    private var bottom:some View{
        HStack(spacing:12){
            if desk.selected.isEmpty{
                Text(browse.section==2 ? "保留的文件不会自动勾选。":"先勾选，再核对。暂存仍占空间，可以放回。").reviewNote()
                Spacer()
                if !desk.applying && !desk.reading && !desk.thinking{
                    Button("再查更多目录"){browse.query="";browse.section=0;desk.refresh(model,deep:true)}.disabled(!desk.canEdit)
                }
            }else{
                VStack(alignment:.leading,spacing:3){
                    Text("\(desk.selected.count) 份 · 独占 "+WorkStudy.space(desk.bytes)).fontWeight(.semibold).monospacedDigit()
                    Text(reviewing ? "暂存仍占空间，永久删除无法撤回。":selectionHint).reviewNote(.caption)
                }
                Spacer(minLength:4)
                if !desk.applying{
                    if reviewing{
                        Button("取消"){desk.back();desk.clear()}
                        Button("永久删除 "+String(desk.selected.count)+" 份",role:.destructive){desk.commit(model,permanent:seal)}.tint(.red).foregroundStyle(.red).focusable(false).disabled(!model.canAct || seal.isEmpty || seal != desk.fingerprint)
                        Button("暂存，可撤销"){desk.commit(model)}.buttonStyle(.borderedProminent).disabled(!model.canAct)
                    }else{
                        Button("取消选择"){desk.clear()}.buttonStyle(.plain)
                        Button("核对所选…"){desk.review(model);seal=desk.fingerprint}.buttonStyle(.borderedProminent).disabled(!model.canAct || !desk.canEdit)
                    }
                }
            }
        }.padding(.horizontal,22).frame(height:66)
    }
}

struct PersonalCard:View {
    @ObservedObject var model:AppModel
    @ObservedObject var desk:PersonalDesk
    let g:PersonalGroup
    let ink:Color
    let held,review:Bool
    @Binding var expanded:Bool
    @State private var limit=24
    private var picked:Int{g.members.reduce(0){$0+(desk.selected.contains($1.inode) ? 1:0)}}
    private var visiblePath:String{
        if expanded || review{return g.members.count==1 ? g.members[0].path:g.folder}
        if let i=g.folder.range(of:"/.local/"){return String(g.folder[..<i.lowerBound])}
        return g.folder
    }
    private var same:Bool{g.kind=="installer" && g.members.count>1}
    var body:some View{
        let count=picked
        let selectable=g.available
        let amount=selectable.isEmpty ? "暂留":g.exclusive==0 ? "仍在共享":WorkStudy.space(g.exclusive)
        return AgentFinding(ink:ink,title:g.label,path:g.sample,caption:g.evidence,amount:amount,expanded:$expanded,dish:g.dish,
            pick:held || review ? nil:.init(count:count,total:selectable.count,label:(count==0 ? "选择":"取消或修改选择")+g.label,
                enabled:!selectable.isEmpty && desk.canEdit){desk.set(selectable,on:$0)}) {
            Text(g.risk).fixedSize(horizontal:false,vertical:true)
            if let advice=desk.advice[g.id],!review{Text("DeepSeek 建议先看 · "+advice).foregroundStyle(ink).font(.callout)}
            if expanded{Text(verbatim:"~/"+visiblePath).reviewNote().textSelection(.enabled)}
            if let first=g.members.first,!first.available,g.members.count==1{Text(first.why).foregroundStyle(.secondary)}
            HStack(spacing:14){
                Button(expanded ? "收起":"查看明细"){expanded.toggle()}.buttonStyle(.link)
                if g.members.count==1{Button("在 Finder 显示"){desk.reveal(g.members[0])}.buttonStyle(.link)}
                if count>0 && !review && g.members.count>1{Text("已选 \(count) 份").font(.caption).foregroundStyle(ink)}
                Spacer()
                if !review {
                    if !held{Button("略过"){desk.skip(g,model:model)}.buttonStyle(.plain).foregroundStyle(.secondary)}
                    Button(held ? "放回清单":"保留"){desk.preserve(g.members,keep:!held,model:model)}.disabled(!model.canAct)
                }
            }
        } evidence:{details}
    }
    private var details:some View{
        let files=g.ordered
        return VStack(alignment:.leading,spacing:9){
            Divider()
            if !g.peer.isEmpty {
                Text((g.kind=="duplicate" ? "内容相同的另一份":"修改时间更晚的安装包")+"　~/"+g.peer)
                    .fixedSize(horizontal:false,vertical:true).font(.callout).textSelection(.enabled)
            }
            if same{Text(verbatim:g.sample).font(.callout).textSelection(.enabled)}
            if same,!review,!held{
                ReviewRow(Text("按修改时间从新到旧").foregroundStyle(.secondary),
                    Button("保留最近一份，选其余"){desk.keepNewest(g,model:model)}).font(.callout)
            }
            ForEach(Array(files.prefix(limit).enumerated()),id:\.element.id){index,f in
                HStack(alignment:.center,spacing:9){
                    if !review && !held && files.count>1 {
                        Toggle("",isOn:Binding(get:{desk.selected.contains(f.inode)},set:{desk.set([f],on:$0)}))
                            .labelsHidden().toggleStyle(.checkbox).disabled(!f.available).accessibilityLabel(f.name+" 第\(index+1)份")
                    }
                    VStack(alignment:.leading,spacing:3){
                        Text(verbatim:same ? "\(index+1)　"+date(f):f.name)
                            .fontWeight(.medium).lineLimit(2).truncationMode(.middle).help(f.path)
                        if !same{Text(date(f)).foregroundStyle(.secondary).font(.caption)}
                        if !f.available{Text(f.why).foregroundStyle(.secondary)}
                    }
                    Spacer()
                    Text(f.exclusive==0 ? "仍在共享":WorkStudy.space(f.exclusive)).monospacedDigit()
                    Button{desk.reveal(f)}label:{Image(systemName:"folder")}
                        .accessibilityLabel("在 Finder 显示第 \(index+1) 份").help(f.path)
                }.font(.callout)
            }
            if files.count>limit{Button("再看 \(min(48,files.count-limit)) 份"){limit+=48}.buttonStyle(.link)}
        }
    }
    private func date(_ item:PersonalFile)->String{
        let t=Date(timeIntervalSince1970:Double(item.modified)/1e9)
        return t.formatted(date:.numeric,time:.standard)
    }
}

