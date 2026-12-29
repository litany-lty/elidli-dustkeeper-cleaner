import AppKit
import SwiftUI

private struct VersionProject:Identifiable{
    let id:String
    let series:[VersionHistory.Series]
    let picks:[VersionHistory.Pick]
    let available,occupied:Int64
    let count:Int
    init(_ root:String,_ entries:[VersionHistory.Series],_ offered:[VersionHistory.Pick]){
        id=root;series=entries.sorted{$0.total>$1.total};picks=offered
        available=offered.reduce(0){GoalMath.add($0,$1.row.bytes)}
        occupied=entries.reduce(0){GoalMath.add($0,$1.total)}
        count=entries.reduce(0){$0+$1.revisions.count}
    }
    var title:String{(id as NSString).lastPathComponent}
}

struct VersionPage:View{
    @ObservedObject var model:AppModel
    @ObservedObject var state:VersionDesk
    let ink:Color
    let close:()->Void
    @State private var expanded=Set<String>()
    @State private var details=Set<String>()
    @State private var category=0
    @State private var query=""
    @State private var restore=false
    @State private var info=false
    @Environment(\.colorScheme) private var scheme
    private var shade:Color{ink.opacity(scheme == .dark ? 0.14:0.06)}
    private var displayed:[VersionProject]{
        guard let report=state.report else{return []}
        let input=state.reviewing ? state.chosen:state.picks
        let choices=Dictionary(grouping:input,by:{$0.family.id})
        let needle=query.trimmingCharacters(in:.whitespacesAndNewlines)
        let allowed=report.families.filter{g in
            if state.reviewing{return choices[g.id] != nil}
            if category==0 && choices[g.id]==nil{return false}
            if category==1 && g.role != "render"{return false}
            if category==2 && g.role != "compare"{return false}
            return needle.isEmpty || g.root.localizedCaseInsensitiveContains(needle) || g.title.localizedCaseInsensitiveContains(needle) ||
                g.revisions.contains{$0.label.localizedCaseInsensitiveContains(needle) || $0.sample.localizedCaseInsensitiveContains(needle)}
        }
        let sets=Dictionary(grouping:allowed,by:\.root)
        let result=sets.map{key,value in VersionProject(key,value,value.flatMap{choices[$0.id] ?? []})}
        return result.sorted{a,b in
            if a.available != b.available{return a.available>b.available}
            return a.occupied==b.occupied ? a.id<b.id:a.occupied>b.occupied
        }
    }
    var body:some View{
        let screen=NSScreen.main?.visibleFrame.size ?? NSSize(width:856,height:780)
        AgentPanel(state.reviewing ? "最后核对":"清理旧版本",width:min(760,max(560,screen.width-84)),
                   height:min(676,max(390,screen.height-112)),bar:62,dish:.pancakes,
                   exit:state.reviewing ? "返回修改":"完成",close:state.running ? nil:state.reviewing ? state.back:close,tools:{header}){
            Divider()
            if state.running{loading}
            else if state.report==nil{idle}
            else{contents}
            Divider()
            footer
        }.tint(ink)
        .interactiveDismissDisabled(state.running || state.reviewing)
        .onAppear{if state.report==nil && !state.running && state.message.isEmpty{state.browse(model)}}
        .onChange(of:model.safetyGeneration){_ in state.safetyChanged()}
        .onChange(of:model.objectives.revision){_ in if model.objectives.pausesUnattended{state.safetyChanged()}}
        .onChange(of:state.report?.visited){_ in expanded=[];details=[];query="";category=0}
        .onDisappear{if state.running{state.stop()}else{state.back()}}
        .alert("恢复这次运行中移走的 \(state.returns.count) 份旧版本文件？",isPresented:$restore){
            Button("取消",role:.cancel){}
            Button("全部放回原处"){state.undo(model)}
        }message:{Text("只恢复「清理旧版本」暂存且仍能核对的文件。原位置已有新文件时会跳过。")}
    }
    @ViewBuilder private var header:some View{
        Button{info.toggle()}label:{Image(systemName:"info.circle")}.buttonStyle(.plain)
            .accessibilityLabel("保留规则").popover(isPresented:$info){
                VStack(alignment:.leading,spacing:10){
                    Text("哪些会留下").font(.headline)
                    Text("同一套版本保留最高两版。旧渲染至少 14 天未改，近 7 天未见使用。未编号的试稿和对比图按修改日归组，至少 30 天未改、近 14 天未见使用。")
                    Text("跳过工程、母版、已知引用、正在使用和证据不足的文件。改名、动态引用和未打开的剪辑工程可能无法识别。")
                    Text("单次对比图和同名旧媒体至少 30 天未改，近 14 天未见使用。它们可能包含唯一内容，只能逐轮勾选。")
                }.frame(width:324).fixedSize(horizontal:false,vertical:true).padding(18)
            }
        if state.running{
            if state.canStop{Button("停止"){state.stop()}}
        }else if !state.reviewing{
            Menu("检查范围"){
                Button("选一个项目…"){state.folder(model)}
                Button("重新检查常用目录"){state.browse(model)}
                Button("深入检查更多目录"){state.browse(model,long:true)}
            }.fixedSize().disabled(!state.selection.isEmpty)
        }
    }
    private var loading:some View{
        VStack(spacing:14){
            ProgressView()
            Text(state.progress).monospacedDigit()
            Text(state.moving ? "正在按整轮核对。遇到变动会停下。":"只在本机检查。源码、成片和最近两轮保留。")
                .reviewNote()
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    private var idle:some View{
        VStack(spacing:16){
            DishArt(dish:.bento,size:72)
            Text(state.message.isEmpty ? "按项目查看早期渲染和对比图":state.message)
                .font(.headline).multilineTextAlignment(.center).frame(maxWidth:460).fixedSize(horizontal:false,vertical:true)
            HStack{
                Button("选一个项目…"){state.folder(model)}
                Button("检查常用目录"){state.browse(model)}.buttonStyle(.borderedProminent)
            }.controlSize(.large)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    private var contents:some View{
        let projects=displayed
        let amount=projects.reduce(Int64(0)){GoalMath.add($0,$1.available)}
        return VStack(spacing:0){
            if state.reviewing{
                Text("只移走下列文件，原目录可能缺帧。确认旧轮次不再用于剪辑或重做后再继续。")
                    .frame(maxWidth:.infinity,alignment:.leading).padding(16).background(shade)
            }else{
                HStack(spacing:10){
                    AgentTabs("按类型",$category,["可核对","旧渲染","对比图","所有版本"]).frame(maxWidth:314)
                    TextField("搜索项目或版本",text:$query).textFieldStyle(.roundedBorder)
                    if !query.isEmpty{Button("清除"){query=""}.buttonStyle(.link)}
                }.padding(.horizontal,20).padding(.top,13)
            }
            HStack(spacing:7){
                Text("\(projects.count) 个项目").font(.headline)
                Text("可核对 "+WorkStudy.space(amount)).foregroundStyle(ink).fontWeight(.semibold)
                Spacer()
                if !state.reviewing,let report=state.report{
                    Text((report.limited ? "部分范围 · ":"")+"已查 \(report.visited.formatted()) 项").reviewNote()
                }
            }.padding(.horizontal,22).padding(.vertical,11)
            AgentPreview(spacing:12,side:18,bottom:18){
                if !state.message.isEmpty{Text(state.message).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)}
                if projects.isEmpty{
                    Text(category==0 && query.isEmpty ? "已查范围里没有能直接推荐的旧轮次。":"没有匹配的项目。").font(.headline)
                    HStack{
                        Button("查看所有版本"){category=3;query=""}
                        if state.selection.isEmpty{Button("选一个项目…"){state.folder(model)}}
                    }
                }
                ForEach(projects){p in project(p)}
            }.id("\(category)-\(query)-\(state.reviewing)")
        }
    }
    private func project(_ p:VersionProject)->some View{
        let show=state.reviewing || expanded.contains(p.id)
        let bulk=p.picks.filter{!$0.manualOnly}
        let picked=bulk.allSatisfy{state.selection.contains($0.id)}
        return VStack(alignment:.leading,spacing:9){
            HStack(spacing:10){
                AgentDisclosure(p.title,"~/"+p.id,amount:WorkStudy.space(p.picks.isEmpty ? p.occupied:p.available),
                    open:state.reviewing ? nil:show,amountColor:ink,extra:{
                        Text(p.picks.isEmpty ? "仅保留 · \(p.count) 轮":"可核对 \(p.picks.count) 轮").reviewNote(.caption)
                    }){if show{expanded.remove(p.id)}else{expanded.insert(p.id)}}.help(p.id)
                if !state.reviewing && !bulk.isEmpty{
                    Button(picked ? "取消选择":"选旧轮次"){state.choose(bulk,on:!picked);expanded.insert(p.id)}
                        .help("只选择当前列表里有两轮保留版本的候选。单次对比图和同名旧媒体不会一起选。")
                }
            }
            if !show{
                if bulk.count<p.picks.count{Text("有单次对比图或同名旧媒体，展开后单独判断。").reviewNote()}
                else if !bulk.isEmpty{Text("每套保留最近两轮，旧渲染可能需要重做。").reviewNote()}
            }else{
                ForEach(p.series){g in
                    Divider()
                    Text(verbatim:g.summary).fontWeight(.medium).textSelection(.enabled)
                    Text((g.dated ? "按修改日 · ":"")+g.keepers).reviewNote()
                    ForEach(g.revisions.indices,id:\.self){i in
                        let option=VersionHistory.Pick(family:g,rank:i)
                        let candidate=p.picks.contains{$0.id==option.id}
                        if !state.reviewing || candidate{revision(option,candidate)}
                    }
                }
            }
        }.padding(14)
        .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:15))
        .overlay(RoundedRectangle(cornerRadius:15).stroke(ink.opacity(0.15)))
    }
    private func revision(_ p:VersionHistory.Pick,_ available:Bool)->some View{
        let r=p.row
        let open=details.contains(p.id)
        return VStack(alignment:.leading,spacing:6){
            HStack(spacing:9){
                if available && !state.reviewing{
                    Toggle("",isOn:Binding(get:{state.selection.contains(p.id)},set:{state.choose([p],on:$0,individually:true)}))
                        .labelsHidden().toggleStyle(.checkbox).accessibilityLabel("选择 "+r.label)
                }
                Text(verbatim:r.label).fontWeight(.medium).lineLimit(1)
                Text("\(r.count) 份 · "+WorkStudy.space(r.bytes)).monospacedDigit().fixedSize()
                Spacer(minLength:3)
                Text(available || !r.selectable ? r.explanation:"本轮保留").reviewExplanation()
                Button(open ? "收起":available ? "文件":"位置"){
                    if open{details.remove(p.id)}else{details.insert(p.id)}
                }.buttonStyle(.link)
            }
            if available{
                Text(verbatim:"\(r.days) 天未改 · ~/"+r.sample+(r.count>1 ? " 等":""))
                    .lineLimit(2).truncationMode(.middle).reviewNote(.caption).textSelection(.enabled)
            }
            if open{
                if available{
                    AgentPreview(spacing:6){
                        ForEach(p.files){f in Text(verbatim:"~/"+f.path).textSelection(.enabled)}
                    }.frame(height:min(170,CGFloat(r.count)*38)).font(.callout)
                }else{Text(verbatim:"~/"+r.sample).font(.caption).textSelection(.enabled)}
            }
        }.padding(.vertical,3)
    }
    private var footer:some View{
        let selected=state.chosen
        let bytes=selected.reduce(Int64(0)){GoalMath.add($0,$1.row.bytes)}
        let count=selected.reduce(0){$0+$1.row.count}
        let hidden=selected.isEmpty || state.reviewing ? 0:state.selection.subtracting(Set(displayed.flatMap{$0.picks.map(\.id)})).count
        return HStack(spacing:10){
            if state.running{Text(state.moving ? "只处理刚才确认的文件":"检查不会移动或删除文件").foregroundStyle(.secondary)}
            else if selected.isEmpty{
                Text("暂存仍占空间，需要时可以放回原位置。").reviewNote()
            }else{
                VStack(alignment:.leading,spacing:4){
                    Text("已选 \(selected.count) 轮 · \(count) 份 · "+WorkStudy.space(bytes)).fontWeight(.semibold)
                    Text(state.reviewing ? "暂存仍占空间，可撤销。":hidden>0 ? "含筛选外的 \(hidden) 轮，下一步核对全部。":"下一步核对完整清单，不会立即移动。").reviewNote(.caption)
                }
            }
            Spacer(minLength:3)
            if selected.isEmpty && !state.running && !state.returns.isEmpty{
                Button("恢复 \(state.returns.count) 份…"){restore=true}
            }else if !selected.isEmpty && !state.running{
                Button("取消选择"){state.clear()}.buttonStyle(.link)
                if state.reviewing{
                    Button("暂存所选，可撤销"){state.commit(model)}.buttonStyle(.borderedProminent).disabled(!model.canAct)
                }else{
                    Button("核对所选…"){state.review()}.buttonStyle(.borderedProminent)
                }
            }
        }.padding(.horizontal,20).frame(minHeight:60)
    }
}

