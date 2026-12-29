import AppKit
import SwiftUI

struct RenderSummary:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    let review:RenderReview
    let open:()->Void
    var body:some View{
        let shots=state.renderChoices(model)
        let available=shots.reduce(Int64(0)){$0+$1.bytes}
        let outside=shots.reduce(Int64(0)){$0+$1.outside_bytes}
        let title=shots.isEmpty ? "工作区深查":"渲染帧需要你取舍 · 最多 "+GoalMath.space(available)
        let detail=shots.isEmpty ? (review.held_bytes>0 ? "保留 "+GoalMath.space(review.held_bytes)+" 编号图片，未核实到可单独清理的镜头。":"已按实际独占空间分类。") :
            (outside>0 ? "其中 "+GoalMath.space(outside)+" 未入对应剪辑表。":"这些帧出现在剪辑表中。")+"重剪可能要补渲，未计入常规方案。"
        AgentResult(title:title,detail:detail,icon:shots.isEmpty ? "externaldrive":"film.stack",ink:ink){
            Button(shots.isEmpty ? (state.captures?.groups.isEmpty==false ? "录制与截图…":"查看分类…"):"核对镜头…",action:open)
                .disabled(!model.canAct).fixedSize()
        }.padding(.horizontal,15).padding(.vertical,12)
         .background(ink.opacity(0.075),in:RoundedRectangle(cornerRadius:13))
    }
}

extension AgentWorkPlan {
    var shots:[RenderShot]{state.renderChoices(model)}
    private var remaining:[RenderShot]{shots.filter{$0.count(includeUsed)>0}}
    var selection:RenderSelection?{
        let picked=remaining.filter{picks.contains($0.id)}
        guard picked.count==picks.count else{return nil}
        return RenderSelection(shots:picked,includeUsed:includeUsed)
    }
    @ViewBuilder var frameTabs:some View{
        if !shots.isEmpty || state.captures?.groups.isEmpty==false{
            Picker("查看内容",selection:$tab){
                if !shots.isEmpty{Text("渲染帧").tag(0)}
                if state.captures?.groups.isEmpty==false{Text("录制与截图").tag(shots.isEmpty ? 0:2)}
                Text("占用分类").tag(1)
            }.labelsHidden().pickerStyle(.segmented).frame(width:284)
            .onChange(of:tab){_ in picks=[];warning=nil}
        }
    }
    @ViewBuilder func frameBrowser(_ inventory:GoalUsageReport,_ review:RenderReview)->some View{
        if let detail=state.captures,!detail.groups.isEmpty,(tab==2 || (shots.isEmpty && tab==0)){
            CaptureList(details:detail,ink:ink)
        }else if tab==1 || shots.isEmpty{categories(inventory,review)}
        else{pickShots}
    }
    @ViewBuilder private func categories(_ usage:GoalUsageReport,_ review:RenderReview)->some View{
        let items=review.breakdown.sorted{$0.value==$1.value ? $0.key<$1.key:$0.value>$1.value}
        let peak=items.first?.value ?? 1
        HStack(alignment:.firstTextBaseline){
            Text("已核实独占").foregroundStyle(.secondary)
            Text(GoalMath.space(usage.exclusive)).font(.title2.bold().monospacedDigit()).foregroundStyle(ink)
            Spacer()
            Text("工作文件 "+GoalMath.space(usage.work)).foregroundStyle(.secondary)
        }
        AgentPreview(spacing:14,vertical:4,trailing:10){
            ForEach(items,id:\.key){item in
                let tokens=content(item.key)
                VStack(alignment:.leading,spacing:5){
                    HStack{
                        Text(tokens.0).fontWeight(.medium).frame(width:120,alignment:.leading)
                        AgentBar(value:item.value,peak:peak,ink:ink.opacity(0.76),minimum:2).frame(height:6)
                        Text(GoalMath.space(item.value)).monospacedDigit().frame(width:110,alignment:.trailing)
                    }
                    Text(tokens.1).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
                }
            }
        }.frame(height:min(343,CGFloat(items.count)*56+12))
        Divider()
        Text("仅统计能核实的独占数据块。已共享的部分、小文件和交付目录不计入分类。")
            .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
    }
    private func content(_ key:String)->(String,String){
        switch key{
        case "frames":return ("编号图片","逐帧核对生成日志和剪辑表。高分辨率母版、缺帧和来源不明的图片保留。")
        case "images":return ("其他图片","可能是原图、对照图或制作用图，单凭日期无法判断用途。")
        case "source":return ("工程与素材","可能是源工程或可编辑版本。")
        case "archives":return ("归档与压缩包","解包目录可能已经修改，不能据此移除压缩包。")
        case "media":return ("视频与音轨","导出视频无法还原母版、无字版和混音分轨。")
        case "model":return ("模型与数组","包含模型、权重或数值数据，可能被其他任务引用。")
        default:return ("其他工作文件","尚未核实可重建路径，保留现状。")
        }
    }
    private var pickShots:some View{
        let groups=Dictionary(grouping:remaining,by:\.cut)
        let cuts=groups.keys.sorted()
        let selection=self.selection
        return VStack(alignment:.leading,spacing:12){
            AgentTabs("处理范围",$includeUsed,[(false,"只看未入剪辑表的帧"),(true,"包含剪辑用过的帧")])
                .onChange(of:includeUsed){_ in picks=[];warning=nil}
            Text(includeUsed ? "选中的镜头会缺帧。若还要重剪，请保留。":"只核对了对应版本的剪辑表，其他版本仍可能引用。")
                .foregroundStyle(includeUsed ? Color.orange:Color.secondary).font(.callout).fixedSize(horizontal:false,vertical:true)
            AgentPreview(spacing:10,trailing:10,alignment:.center){
                if cuts.isEmpty {Text("没有未入表的可选帧，当前剪辑用到的帧已保留。").padding(.vertical,25)}
                ForEach(cuts,id:\.self){cut in
                    if let shots=groups[cut] {edition(cut,shots)}
                }
            }.frame(height:242)
            Text("只列连续、尺寸一致且可核对的独占大图。保留视频、脚本、日志和共享文件。")
                .reviewExplanation()
            Divider()
            if let warning{Text(warning).font(.callout).foregroundStyle(.orange)}
            HStack{
                if let selection{
                    Text("已选 \(selection.frames.formatted()) 张 · 最多 "+GoalMath.space(selection.bytes)).fontWeight(.medium)
                }else{Text("没有勾选任何镜头").foregroundStyle(.secondary)}
                Spacer()
                Button("核对已选…",action:prepare).disabled(selection==nil || !model.canAct || !canProceed).buttonStyle(.borderedProminent)
            }
        }
    }
    var canProceed:Bool{
        guard let goal=model.goalMode.session else{return false}
        return state.limit(goal.target,session:goal,reading:model.diskPulse.current) != nil
    }
    private func toggle(_ list:[RenderShot],name:String)->some View{
        let ids=Set(list.map(\.id))
        return Toggle(name,isOn:Binding(get:{ids.isSubset(of:picks)},set:{flag in
            if flag{picks.formUnion(ids)}else{picks.subtract(ids)}
            warning=nil
        })).toggleStyle(.checkbox).labelsHidden().accessibilityLabel(name)
    }
    private func edition(_ cut:String,_ list:[RenderShot])->some View{
        let picked=list.filter{picks.contains($0.folder)}.count
        let size=list.reduce(Int64(0)){$0+$1.bytes(includeUsed)}
        return DisclosureGroup{
            VStack(spacing:9){
                ForEach(list){s in
                    HStack(spacing:9){
                        toggle([s],name:s.title)
                        Text(verbatim:s.title).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(s.count(includeUsed)) 张 · "+GoalMath.space(s.bytes(includeUsed))).monospacedDigit()
                        Button("定位"){
                            guard shots.contains(s) else{return}
                            NSWorkspace.shared.activateFileViewerSelecting([s.url])
                        }.buttonStyle(.link).accessibilityLabel("在访达中显示 "+s.title)
                    }.font(.callout).help(s.folder)
                }
            }.padding(.top,8)
        }label:{
            HStack(spacing:10){
                toggle(list,name:cut)
                VStack(alignment:.leading,spacing:4){
                    Text(verbatim:cut.components(separatedBy:"/work/").last ?? cut).fontWeight(.medium)
                        .lineLimit(1).truncationMode(.middle).help(cut)
                    Text("\(list.count) 个镜头 · \(list.map(\.days).min() ?? 0) 天未改"+(picked>0 ? " · 已选 \(picked) 个":""))
                        .reviewNote(.caption)
                }
                Spacer()
                Text(GoalMath.space(size)).monospacedDigit().fontWeight(.medium)
            }
        }.padding(12).background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:11))
    }
    func framePlan(_ value:RenderSelection,_ ceiling:Int64)->some View{
        AgentPlan(total:"\(value.frames.formatted()) 张 · 最多 "+GoalMath.space(value.bytes),
            effect:value.includeUsed ? "包含剪辑用过的帧。清理后原剪辑可能无法直接输出，需要补渲。":"只处理未入对应剪辑表的帧。其他版本可能仍需这些图。",
            boundary:"检测到活动、文件变化或达到 "+GoalMath.gib(ceiling)+" 即停止。",
            warning:"跳过废纸篓，无法撤销。保留视频、脚本与日志。",height:202,items:value.shots,location:\.folder){s in
            Text("\(s.count(value.includeUsed)) 张 · \(s.capture_width) × \(s.capture_height)"+(s.rescaled ? "（剪辑时缩放）":"")+" · "+GoalMath.space(s.bytes(value.includeUsed)))
                .reviewExplanation()
        }
    }
}

struct RecentWorkLine:View {
    let rows:[RecentWork]
    let at:Date
    let ink:Color
    @State private var expanded=false
    var body:some View{
        if let top=rows.first,let title=top.label{
            VStack(alignment:.leading,spacing:8){
                HStack(spacing:8){
                    Image(systemName:"clock.arrow.circlepath").foregroundStyle(ink)
                    Text("检查前 15 分钟新增").fontWeight(.medium)
                    Text(title).foregroundStyle(.secondary)
                    Spacer(minLength:4)
                    Text(GoalMath.space(top.private_bytes)).fontWeight(.semibold).monospacedDigit()
                    Button(expanded ? "收起":"看原因"){expanded.toggle()}.buttonStyle(.link)
                }
                if expanded{
                    ForEach(rows.dropFirst().map{$0},id:\.label){entry in
                        ReviewRow(Text(entry.label ?? "").foregroundStyle(.secondary),
                            Text(GoalMath.space(entry.private_bytes)).monospacedDigit())
                    }
                    Text("截至 "+at.formatted(date:.omitted,time:.shortened)+"，仅列新建大文件当前独占的空间。其他文件也在增减，全盘变化看上方余量。生成中的文件先保留。")
                        .reviewExplanation()
                }
            }.padding(.horizontal,14).padding(.vertical,11).background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:12))
        }
    }
}
