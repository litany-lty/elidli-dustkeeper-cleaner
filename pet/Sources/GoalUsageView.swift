import SwiftUI
import AppKit

/// This sheet owns an independent, disposable what-if selection. It has no
/// callbacks into cleanup, service exit, stage adoption or transfer.
struct GoalUsageSheet:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var meter:ResourceMonitor
    let ink:Color
    let close:()->Void
    @State private var days=0
    @State private var compared=Set<String>()
    @State private var detail:String?
    @State private var missing:String?
    @State private var search=""
    private var reading:DiskReading?{model.diskPulse.current}
    private func mayCompare(_ area:GoalUsageReport.Area)->Bool{
        !state.denyFiles([area.url.path])
    }
    private func amount(_ value:Int64)->String{GoalMath.space(value)}
    var body:some View{
        AgentPanel("工作区占用",width:664,close:close){
            if let usage=state.inventory(model), let disk=reading,let goal=model.goalMode.session,
               goal.matches(disk,at:Date()){
                content(usage,disk,goal)
            }else{
                Text("目标、保护设置或读数已变化，请返回目标页重新核实。").fixedSize(horizontal:false,vertical:true)
            }
        }.tint(ink)
    }
    @ViewBuilder private func content(_ usage:GoalUsageReport,_ disk:DiskReading,_ goal:SpaceGoal)->some View{
        let eligible=usage.trial(minDays:max(7,days),excluding:{!mayCompare($0)})
        let list=days==0 ? usage.rows:eligible
        let query=search.trimmingCharacters(in:.whitespacesAndNewlines)
        let filtered=list.filter{query.isEmpty || $0.folder.localizedCaseInsensitiveContains(query) || $0.label.contains(query)}
        let picked=filtered.filter{compared.contains($0.id)}
        let amount=picked.reduce(Int64(0)){$0+$1.exclusive}
        let estimate=GoalOutlook(disk,goal,ceiling:amount)
        HStack(spacing:15){
            metric("工作文件",usage.work)
            Divider()
            metric("其中已核实独占",usage.exclusive)
            Divider()
            metric("交付件 · 保留",usage.outputs)
        }.padding(14).frame(height:78).background(ink.opacity(0.067),in:RoundedRectangle(cornerRadius:13))
        Text("检查文稿下的创作工作区和符合条件的本机项目。独占量仅统计可核实的较大文件，访问记录可能不完整。"+(usage.limited || usage.skipped>0 ? "已跳过受保护或未能核实的内容。":""))
            .reviewExplanation()
        HStack{
            AgentTabs("工作区范围",$days,[(0,"按占用"),(7,"7 天未见读写"),(30,"30 天未见读写")]).frame(width:307)
            Spacer()
            TextField("搜索目录或类型",text:$search).textFieldStyle(.roundedBorder).frame(width:182)
        }.onChange(of:days){_ in compared=[];search="";detail=nil}
        .onChange(of:search){_ in compared=[];detail=nil}
        if days>0{
            HStack{
                if !usage.activity_known{
                    Text("未能核实占用情况，本次暂停试算。")
                }else if filtered.isEmpty{
                    Text("没有符合条件的目录。")
                }else{
                    Text("只试算迁往其他磁盘，未移动文件。").fontWeight(.medium)
                    Spacer()
                    Button(compared.isEmpty ? "试算这 \(filtered.count) 个":"清空试算"){
                        compared=compared.isEmpty ? Set(filtered.map(\.id)):[]
                    }.buttonStyle(.link)
                }
            }
        }else{
            Text(eligible.isEmpty ? "点目录名查看位置。当前没有符合迁移试算条件的工作目录。" :
                    "其中 \(eligible.count) 个目录至少 7 天未见读写，可试算异盘迁移。点目录名查看位置。").font(.callout)
        }
        AgentPreview{
            ForEach(filtered){area in
                areaRow(area,peak:(days==0 ? filtered.first?.bytes:filtered.first?.exclusive) ?? 1)
                Divider()
            }
            if filtered.isEmpty{
                Text(query.isEmpty ? "仅列出检查完整、未看到占用且有独占数据的工作目录。仅凭时间不能确定文件无用。":"没有匹配的工作目录。")
                    .foregroundStyle(.secondary).padding(.vertical,18).fixedSize(horizontal:false,vertical:true)
            }
        }.frame(height:188)
        if days>0, !picked.isEmpty,let estimate{
            Text("试算 \(picked.count) 个目录，已核实独占 "+self.amount(amount)+"。"+estimate.conclusion)
                .fontWeight(.medium).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)
            Text("假设异盘备份核验完成，原盘独占块全部释放。快照可能延迟回收。未叠加缓存或副本收益。")
                .reviewExplanation()
        }else{
            Text("按最后变动时间和检查时可见的占用筛选。先核对依赖和备份，移到同一磁盘不会增加可用空间。")
                .reviewExplanation()
        }
    }
    private func metric(_ title:String,_ n:Int64)->some View{
        ReviewLabel(Text(title).foregroundStyle(.secondary).font(.callout),
            Text(amount(n)).font(.title3.bold().monospacedDigit()).foregroundStyle(ink), spacing: 5).frame(maxWidth:.infinity,alignment:.leading)
    }
    @ViewBuilder private func areaRow(_ a:GoalUsageReport.Area,peak:Int64)->some View{
        let chosen=compared.contains(a.id)
        VStack(alignment:.leading,spacing:6){
            HStack(spacing:10){
                if days>0{
                    Toggle("加入试算",isOn:Binding(get:{chosen},set:{flag in
                        if flag{compared.insert(a.id)}else{compared.remove(a.id)}
                    })).labelsHidden().accessibilityLabel("试算 "+a.title)
                }
                VStack(alignment:.leading,spacing:5){
                    Button{detail=detail==a.id ? nil:a.id}label:{
                        HStack(spacing:6){
                            Image(systemName:detail==a.id ? "chevron.down":"chevron.right").font(.caption)
                            Text(verbatim:a.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        }
                    }.buttonStyle(.plain).help(a.folder)
                    Text(a.source+" · "+a.label+" · "+a.reason).reviewNote(.caption)
                }
                Spacer(minLength:0)
                AgentBar(value:days==0 ? a.bytes:a.exclusive,peak:peak,ink:ink.opacity(0.70)).frame(width:70,height:6)
                VStack(alignment:.trailing,spacing:4){
                    Text(days==0 ? amount(a.bytes):"独占 "+amount(a.exclusive)).fontWeight(.semibold)
                    Text(days>0 ? "总占用 "+amount(a.bytes):a.exclusive>0 ? "核实独占 "+amount(a.exclusive):"未核实独占量")
                        .reviewNote(.caption)
                }.fixedSize().monospacedDigit()
            }
            if detail==a.id{
                HStack(alignment:.top){
                    Text(verbatim:"~/Documents/"+a.folder).textSelection(.enabled)
                        .reviewExplanation()
                    Spacer(minLength:4)
                    if missing==a.id{
                        Text("目录已变化，请重新核实").foregroundStyle(.secondary).font(.callout)
                    }else{
                        Button("在访达中显示"){
                            guard a.revealable,state.inventory(model) != nil,mayCompare(a) else{missing=a.id;return}
                            NSWorkspace.shared.activateFileViewerSelecting([a.url])
                        }.buttonStyle(.link).fixedSize()
                    }
                }
            }
        }.padding(.vertical,9).padding(.trailing,10)
    }
}
