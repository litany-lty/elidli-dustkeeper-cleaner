import SwiftUI
import AppKit

struct ReserveRows:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var meter:ResourceMonitor
    let ink:Color
    @Binding var section:Int
    @State private var search=""
    @State private var limit=24
    @State private var expandedLoads=false
    private var work:[ReserveItem]{state.diskRows.filter{$0.family == .share}}
    private var cache:[ReserveItem]{state.diskRows.filter{$0.family == .cache}}
    private func category(_ title:String,_ rows:[ReserveItem])->String {
        if title=="缓存" && !state.currentCache(model){return "缓存 · 待查"}
        if title=="副本" && !state.currentCopies(model){return "副本 · 待查"}
        let n=rows.filter{state.held[$0.id] != nil}.count
        return n==0 ? "\(title) \(rows.count)":"\(title) \(rows.count-n) 可选"
    }
    private var visible:[ReserveItem]{
        let items=section==0 ? cache:section==1 ? work:state.services
        let query=search.trimmingCharacters(in:.whitespacesAndNewlines)
        return items.filter{$0.matches(query)}
    }
    private var diskOpen:Bool{
        guard let d=model.diskPulse.current,let target=state.target(model),
              let session=model.goalMode.session,session.matches(d,at:Date()) else{return false}
        return d.free<target
    }
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Divider()
            HStack(spacing:12){
                AgentTabs("核对类别",$section,[category("缓存",cache),category("副本",work),"内存"]).frame(width:290)
                Spacer()
                if section==0 && model.care.plan != nil{
                    Toggle("仅满 30 天网页缓存",isOn:Binding(get:{state.older},set:{state.setOlder($0,model)}))
                        .toggleStyle(.checkbox).disabled(!model.canAct).fixedSize()
                }
                if section != 2{
                    TextField("查名称或路径",text:$search).textFieldStyle(.roundedBorder).frame(maxWidth:166)
                }else{Button("打开进程排行…"){model.onResources?(0)}.buttonStyle(.link)}
            }
            if section==2{memoryInfo}
            else if state.protectFiles{Text("本轮暂停文件处理，暂不勾选。").foregroundStyle(.secondary)}
            else if !diskOpen{Text(model.goalMode.session == nil ? "这一轮只关注内存。":"本轮磁盘已够用或读数待核实，暂停勾选。").foregroundStyle(.secondary)}
            else if visible.isEmpty{noFiles}
            else{
                let showing=visible
                if section==1{ManualPicker(model:model,state:state,rows:showing,ink:ink)}
                LazyVStack(spacing:0){
                    ForEach(showing.prefix(limit)){r in
                        entry(r)
                        Divider().padding(.leading,36)
                    }
                    if showing.count>limit{
                        Button("再看 \(min(50,showing.count-limit)) 项"){limit+=50}.buttonStyle(.link).padding(.top,12)
                    }
                }
            }
        }.onAppear{
            if model.goalMode.session==nil{section=2}
            else if section != 2 {section=cache.isEmpty && !work.isEmpty ? 1:0}
            else if state.goal==nil{section=0}
        }.onChange(of:section){_ in limit=24;search=""}
         .onChange(of:search){value in
            limit=24
            state.narrow(section==0 ? .cache:section==1 ? .share:nil,to:value)
         }
         .onDisappear{state.narrow(nil,to:"")}
    }
    private var noCopyMessage:String{
        guard let plan=model.goalMode.plan else{return "逐份比对工作副本，保留两个路径。"}
        if let blocked=plan.blocked{return blocked}
        guard plan.valid(at:Date()) else{return "上次清单已过期，请重新核实。"}
        if plan.choices.isEmpty && plan.observationLabel != nil{return "相同副本已暂留，本轮没有可共享项。"}
        return "本轮没有可选的工作副本。"
    }
    private var noFiles:some View{
        HStack(spacing:10){
            if !search.isEmpty{
                Text("没有匹配项").foregroundStyle(.secondary)
                Button("清除筛选"){search=""}.buttonStyle(.link)
            }else if section==0{
                Text(!state.currentCache(model) ? "缓存待核实。可只查缓存，或回到上方检查完整方案。":state.older ? "未发现能独立核验的 30 天网页缓存。":"本次未发现符合条件的缓存。")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("只查缓存"){model.startCare(CareRequest(goal:.explore,readOnly:true),refresh:true)}.disabled(!model.canAct)
            }else{
                Text(noCopyMessage).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button("只查副本"){model.inspectGoal(refresh:true)}.disabled(!model.canAct)
                Button("其他目录…"){model.onResources?(3)}
            }
        }.padding(.vertical,6)
    }
    private func protectedName(_ s:ServiceEvidence,_ at:Date,_ tick:TimeInterval)->String?{
        guard !meter.partial,let m=meter.current else{return nil}
        return ResourceGuidance.protectedLoad(s,memory:m.memory,at:at,uptime:tick)
    }
    private var memoryInfo:some View{
        VStack(alignment:.leading,spacing:8){
            if let g=state.goal{
                Text(state.status.label+" · 需连续 \(g.duration<60 ? "30 秒":"\(g.duration/60) 分钟")")
                    .fontWeight(.medium)
                Text("按单进程占用排列。进程可能共享内存，不能将占用量相加当作可释放量。")
                    .reviewExplanation()
                ForEach(state.services){r in entry(r)}
                let shown=Set(state.services.compactMap{$0.service?.id})
                let now=Date(),tick=ProcessInfo.processInfo.systemUptime
                let items=meter.rows.filter{!shown.contains($0.id) &&
                    ($0.sample.role.service || protectedName($0.sample,now,tick) != nil)}
                ForEach(items.prefix(expandedLoads ? items.count:8)){row in
                    HStack{
                        Image(systemName:"shield").foregroundStyle(ink)
                        let sample=row.sample
                        let extra=protectedName(sample,now,tick)
                        let fresh = !meter.partial && sample.isFresh(at:now,uptime:tick)
                        VStack(alignment:.leading,spacing:2){
                            Text(extra ?? sample.role.rawValue).lineLimit(1).help(sample.title)
                            if fresh,extra != nil || meter.serviceRows.filter({$0.sample.role==sample.role}).count>1{
                                Text(verbatim:"进程 \(sample.id.pid)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }.fixedSize()
                        if fresh,let amount=extra==nil ? sample.visibleFootprint(at:now,uptime:tick):sample.footprint{
                            Text(GoalMath.space(amount)).font(.callout.monospacedDigit()).fixedSize()
                        }
                        Text(!fresh ? "正在重新核对，暂不建议退出。":
                             extra != nil ? "可能有未保存的工作，仅展示占用。请在原应用中管理。":
                             row.eligible ? "不满足本轮的退出条件。":row.explanation).reviewExplanation()
                        Spacer()
                    }
                }
                if items.count>8{
                    Button(expandedLoads ? "收起其余负载":"再看 \(items.count-8) 项"){expandedLoads.toggle()}.buttonStyle(.link)
                }
                if items.isEmpty && state.services.isEmpty {
                    Text(meter.advice).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
            }else{
                Text("本轮没有内存目标。进程占用只作参考。").foregroundStyle(.secondary)
            }
        }
    }
    private func entry(_ r:ReserveItem)->some View{
        let held=state.held[r.id] != nil
        let picked=state.selected[r.id] != nil
        return HStack(spacing:11){
            Toggle("选择 "+r.title,isOn:Binding(get:{picked},set:{state.choose(r,$0)}))
                .toggleStyle(.checkbox).labelsHidden().disabled(held || !model.canAct)
            if let dish=r.dish{FoodPlate(dish:dish,size:40,selected:picked)}
            else{Image(systemName:"hammer").foregroundStyle(ink).frame(width:36)}
            VStack(alignment:.leading,spacing:4){
                Text(r.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(r.copy?.path ?? r.title)
                Text(r.family == .share ? r.group+" · "+r.reason:r.cache?.reason ?? r.group)
                    .lineLimit(2).reviewNote()
            }.frame(maxWidth:.infinity,alignment:.leading)
            VStack(alignment:.trailing,spacing:3){
                if let id=r.service?.id {
                    if !meter.partial,let row=meter.serviceRows.first(where:{$0.id==id}),
                       let value=row.sample.visibleFootprint(at:Date(),uptime:ProcessInfo.processInfo.systemUptime){
                        Text("占用 "+Fmt.bytes(value)).fontWeight(.medium).monospacedDigit()
                    }
                    Text("能腾出多少需复测").reviewNote(.caption)
                }else{
                    Text(Fmt.bytes(r.bytes)).fontWeight(.medium).monospacedDigit()
                }
                if let days=r.cache?.idle_days{Text("最少闲置 \(days) 天").reviewNote(.caption)}
            }
            Button(held ? "取消保留":"本轮保留"){
                if held{state.unkeep(r.id)}else{state.keep(r,model)}
            }.disabled(!model.canAct).buttonStyle(.link).fixedSize()
        }.padding(.vertical,10).help(r.location+"\n"+r.reason)
    }
}
