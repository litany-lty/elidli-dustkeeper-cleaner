import AppKit
import SwiftUI
import Combine

struct WorkProofSummary:View{
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    let open:()->Void
    private var rows:[WorkOption]{state.proofRows(model)}
    private var fresh:Bool{state.workGeneration==model.safetyGeneration && state.workProof?.valid(at:Date())==true}
    private var reviewNote:String{
        guard fresh,let proof=state.workProof else{return "查索引、更新包和中间文件，扣除仍在共享的占用。"}
        if let blocked=proof.blocked{return blocked}
        if let row=proof.observations?.filter({$0.allOutside}).max(by:{$0.allocated<$1.allocated}){
            return row.title+"的 "+GoalMath.space(row.allocated)+" 仍在共享，本轮不计入。"
        }
        return "本轮没有可选文件。可以查看保留原因。"
    }
    var body:some View{
        let options=rows
        let bytes=options.reduce(Int64(0)){GoalMath.add($0,$1.private_bytes)}
        let first=options.first?.kind
        let same=first.flatMap{kind in options.allSatisfy{$0.kind==kind} ? kind:nil}
        let title=options.isEmpty ? "开发缓存与工作文件":(same?.name ?? "单独核实的工作文件")+" · "+GoalMath.space(bytes)
        let detail=options.isEmpty ? reviewNote:same?.effect ?? "按影响分开确认，暂未计入上方方案。"
        AgentResult(title:title,detail:detail,dish:first?.dish ?? .pancakes){
            if fresh{Button(options.isEmpty ? "查看依据…":"核对并选择…",action:open).fixedSize().disabled(!model.canAct)}
            else{Button("核实工作文件",action:model.verifyWork).disabled(!model.canAct)}
        }.monospacedDigit().padding(.horizontal,15).padding(.vertical,12)
         .background(ink.opacity(0.07),in:RoundedRectangle(cornerRadius:13))
    }
}

struct WorkReceiptLine:View{
    let result:WorkResult
    let ink:Color
    let close:()->Void
    var body:some View{
        AgentResult(title:result.kind.name+" · 本轮回执",detail:result.summary,dish:result.kind.dish,size:34){
            Button(action:close){Image(systemName:"xmark")}.buttonStyle(.plain).accessibilityLabel("收起工作清理回执")
        }.font(.callout).monospacedDigit().padding(12).background(ink.opacity(0.08),in:RoundedRectangle(cornerRadius:12))
    }
}

private struct WorkFileList:View{
    let rows:[WorkOption.Member]
    @State private var open=false
    @State private var limit=12
    var body:some View{
        DisclosureGroup("查看 \(rows.count) 个文件",isExpanded:$open){
            if open {
                LazyVStack(alignment:.leading,spacing:7){
                    ForEach(rows.prefix(limit)){item in
                        HStack(alignment:.firstTextBaseline){
                            Text(verbatim:item.name).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                            Spacer(minLength:10)
                            Text(GoalMath.space(item.private_bytes)).monospacedDigit().fixedSize()
                        }
                    }
                    if rows.count>limit{
                        Button("再看 \(min(30,rows.count-limit)) 个"){limit+=30}.buttonStyle(.link)
                    }
                }.padding(.vertical,6)
            }
        }.font(.callout)
    }
}
/// Each source keeps its own evidence and filters. Selection, the disk limit,
/// the native confirmation and the transfer of the captured ticket are shared.
struct AgentWorkPlan:View {
    enum Source { case files, frames }
    let source:Source
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    let close:()->Void
    @State var picks=Set<String>()
    @State var includeUsed=false
    @State var tab=0
    @State private var filter:WorkKind?
    @State var warning:String?
    @State private var explain=false
    @State private var now=Date()
    @StateObject private var approval=AgentApproval<Decision>()
    private enum Decision {
        case files(WorkDecision)
        case frames(RenderSelection,session:SpaceGoal,ceiling:Int64,generation:Int,round:Int)
    }
    private var options:[WorkOption]{state.proofRows(model,at:now)}
    private var types:[WorkKind]{WorkKind.allCases.filter{kind in options.contains{$0.kind==kind}}}
    private var current:WorkKind?{filter ?? types.first}
    private var chosen:[WorkOption]{options.filter{$0.kind==current && picks.contains($0.id)}}
    private var fresh:Bool{state.workGeneration==model.safetyGeneration && state.workProof?.valid(at:now)==true && !state.protectFiles}
    private var height:CGFloat{min(398,max(180,(NSScreen.main?.visibleFrame.height ?? 800)-374))}
    var body:some View {
        let confirming=approval.selection != nil
        let browse=source == .frames ? "工作区深查":"工作文件复核"
        let title=confirming ? (source == .frames ? "确认永久清理":"确认清理范围"):browse
        AgentPanel(title,width:source == .frames ? 666:646,exit:confirming ? "取消":"完成",close:close,tools:{
            if source == .frames && !confirming {frameTabs}
        }){
            if source == .frames {
                if let inventory=state.inventory(model),let scan=state.renderReview,scan.valid(inventory,at:Date()){
                    if let decision=approval.selection {confirmation(decision)}
                    else {frameBrowser(inventory,scan)}
                }else{Text("清单或保护条件已变，请返回目标页重新核实。").foregroundStyle(.secondary)}
            }else if fresh,let proof=state.workProof {
                if let decision=approval.selection {confirmation(decision)}
                else {review(proof)}
            }else{Text("清单已过期，或目标与保护设置已变。请返回重新核实。").fixedSize(horizontal:false,vertical:true)}
        }.tint(ink).onDisappear{approval.discard(model)}
         .onReceive(Timer.publish(every:3,on:.main,in:.common).autoconnect()){now=$0}
    }
    @ViewBuilder private func review(_ proof:WorkProof)->some View{
        if types.count>1{
            let chosenKind=Binding(get:{current ?? .rust},set:{filter=$0;picks=[];warning=nil})
            AgentTabs("按影响选择",chosenKind,types.map{($0,$0.tab)})
        }
        if let k=current{
            AgentResult(title:k.name,detail:k.effect,dish:k.dish,size:42){}
        }
        AgentPreview(spacing:12,vertical:4,trailing:10){
            if let note=proof.blocked{Text(note).fixedSize(horizontal:false,vertical:true)}
            ForEach(options.filter{$0.kind==current}){row in rowView(row)}
            if options.isEmpty && proof.blocked==nil{
                Text(proof.choices.isEmpty ? "没有通过本轮复核的项目。":"本轮没有其余可选项目。").font(.headline)
            }
            if let observations=proof.observations,!observations.isEmpty{
                WorkAccounting(rows:observations,ink:ink)
            }
            if !proof.holds.isEmpty{
                DisclosureGroup("为什么保留这些文件",isExpanded:$explain){
                    ForEach(Array(proof.holds.enumerated()),id:\.offset){_,held in
                        ReviewRow(Text(held.reason).fixedSize(horizontal:false,vertical:true),
                            Text("\(held.count) 处").monospacedDigit().fixedSize(), alignment: .firstTextBaseline).font(.callout).padding(.top,6)
                    }
                }.padding(.top,4)
            }
            if proof.limited{Text("有目录未查完，只显示核实过的项目。").foregroundStyle(.secondary)}
        }.frame(maxHeight:height)
        Divider()
        if let warning{Text(warning).font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)}
        ReviewRow(Button("重新核实"){close();model.verifyWork()}.disabled(!model.canAct)) {
            if !options.isEmpty{
                Text(picks.isEmpty ? "尚未勾选":"已选 \(picks.count) 组 · "+GoalMath.space(chosen.reduce(Int64(0)){GoalMath.add($0,$1.private_bytes)})).monospacedDigit()
                Button("下一步",action:prepare).buttonStyle(.borderedProminent)
                    .disabled(!model.canAct || picks.isEmpty || chosen.count != picks.count)
            }
        }
    }
    private func rowView(_ row:WorkOption)->some View{
        VStack(alignment:.leading,spacing:7){
            HStack(alignment:.firstTextBaseline){
                Toggle(isOn:Binding(get:{picks.contains(row.id)},set:{on in
                    if on{picks.insert(row.id)}else{picks.remove(row.id)};warning=nil
                })){Text(verbatim:row.title).fontWeight(.semibold).fixedSize(horizontal:false,vertical:true)}
                    .toggleStyle(.checkbox).disabled(picks.count>=128 && !picks.contains(row.id))
                Spacer()
                Text(GoalMath.space(row.private_bytes)).font(.headline).monospacedDigit().foregroundStyle(ink)
            }
            Text(verbatim:row.folder).textSelection(.enabled).reviewExplanation()
            Text(row.evidence).fixedSize(horizontal:false,vertical:true)
            if let details=row.members{WorkFileList(rows:details)}
            Text(row.retain).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ReviewRow(Text("\(row.files) 个文件 · \(row.days) 天未改").foregroundStyle(.secondary)) {
                Button("在访达中定位"){
                    if !VolumeInventory.reveal(row.folder,area:"home",file:row.kind == .rollback || row.kind == .stream){warning="位置有变化，请重新核实。"}
                }.buttonStyle(.link)
                Button("本轮保留"){
                    let prior=current
                    state.keepProof(row,model);picks.remove(row.id)
                    if let prior,types.contains(prior){filter=prior}else{filter=nil;picks=[]}
                    warning=nil
                }.buttonStyle(.link)
            }.font(.callout)
        }.padding(13).background(ink.opacity(picks.contains(row.id) ? 0.09:0.035),in:RoundedRectangle(cornerRadius:12))
    }
    func prepare(){
        guard let session=model.goalMode.session,
              let ceiling=state.limit(session.target,session:session,reading:DiskReading.current()) else{
            warning="目标或勾选已变化，请重新核实。"
            return
        }
        let generation=model.safetyGeneration,round=state.revision
        if source == .frames,let selection {
            approval.present(.frames(selection,session:session,ceiling:ceiling,generation:generation,round:round),
                for:AgentSubject(.works,.clear,selection.tickets),in:model)
        }else if source == .files,chosen.count==picks.count,
                 let value=WorkDecision(chosen,session:session,ceiling:ceiling,generation:generation,round:round){
            approval.present(.files(value),for:AgentSubject(.works,.clear,value.ids),in:model)
        }
        if approval.selection==nil{warning="目标或勾选已变化，请重新核实。"}
    }
    @ViewBuilder private func confirmation(_ decision:Decision)->some View{
        switch decision{
        case .frames(let value,let session,let ceiling,let generation,let round):
            framePlan(value,ceiling)
            approval.controls("永久清理已选帧",in:model,back:"返回改选",close:close,valid:{_ in
                value.matches(shots) && generation==model.safetyGeneration && round==state.revision &&
                    session==model.goalMode.session && canProceed
            }){_,ticket in
                DispatchQueue.main.async{
                    model.applyRenderSelection(value,session:session,ceiling:ceiling,generation:generation,round:round,proposal:ticket)
                }
            }
        case .files(let d):confirmFiles(d)
        }
    }
    @ViewBuilder private func confirmFiles(_ d:WorkDecision)->some View{
        AgentPlan(total:"\(d.files) 个文件 · 最多 "+GoalMath.space(d.bytes),effect:d.kind.effect,
            boundary:"可用空间达到 "+GoalMath.space(d.ceiling)+" 就停。遇到活动或变更会停手，不另选文件。",
            warning:d.kind == .packed ? "不进废纸篓。可在这里恢复到原位置，文件编号会变。不会覆盖新文件。保留的库副本现在共享存储，原库更新后可能单独占用空间。":d.kind == .stream ? "不经过废纸篓。原路径会暂时失效，恢复后的文件编号和权限会变。MP4 损坏、移动或改写后可能无法恢复。":"不经过暂存或废纸篓，无法从鲸鱼娘恢复。",
            height:height-(d.kind == .stream ? 105:64),items:d.rows,location:\.folder){row in
            if let digest=row.manifest {
                Text("\(row.files) 份 · "+GoalMath.space(row.private_bytes)+" · 清单校验 "+String(digest.prefix(20)))
                    .font(.caption.monospacedDigit()).textSelection(.enabled).help(digest)
            }
            Text(row.retain).reviewExplanation()
        }
        let action=d.kind == .packed ? "保留恢复副本，移除所选对象":d.kind == .stream ? "保留 MP4，移除所选裸流":"永久清理已选文件"
        approval.controls(action,in:model,close:close,valid:{_ in
            let available=state.proofRows(model)
            return d.session==model.goalMode.session && d.generation==model.safetyGeneration &&
                d.round==state.revision && d.rows.allSatisfy{available.contains($0)}
        }){_,ticket in model.applyProof(d,proposal:ticket)}
    }
}
