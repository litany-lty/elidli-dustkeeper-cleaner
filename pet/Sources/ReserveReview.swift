import SwiftUI
import AppKit

/// The user must always be able to reach another category, even with a
/// full batch of hundreds of files. Never jump to a different action when
/// the final row is withdrawn by a live reading.
enum ReviewSection:Int, CaseIterable, Hashable {
    case sharing,cache,service,held,removed
    var family:ReserveItem.Family? {
        switch self{
        case .sharing:return .share
        case .cache:return .cache
        case .service:return .service
        default:return nil
        }
    }
    var title:String{family?.title ?? (self == .held ? "本轮保留":"已撤下")}
    var icon:String{
        switch self{
        case .sharing:return "doc.on.doc"
        case .cache:return "arrow.triangle.2.circlepath"
        case .service:return "hammer"
        case .held:return "hand.raised"
        case .removed:return "arrow.uturn.backward"
        }
    }
    var action:String?{
        switch self{
        case .sharing:return "核对共享…"
        case .cache:return "核对永久清除…"
        case .service:return "核对启动身份…"
        default:return nil
        }
    }
}

/// Construct once per render. Every page uses the same immutable row set.
struct ReviewSnapshot{
    let rows:[ReserveItem.Family:[ReserveItem]]
    let kept:[String:String]
    let changes:[String]
    init(_ state:GoalWorkspace){
        rows=Dictionary(grouping:state.intent,by:\.family)
        kept=state.held
        changes=state.changes
    }
    func list(_ tab:ReviewSection)->[ReserveItem]{
        guard let family=tab.family else{return []}
        return rows[family] ?? []
    }
    func count(_ tab:ReviewSection)->Int{
        if tab == .held{return kept.count}
        if tab == .removed{return changes.count}
        return list(tab).count
    }
    var isEmpty:Bool {rows.isEmpty && kept.isEmpty && changes.isEmpty}
    func objective(_ tab:ReviewSection,disk:Int64?,memory:MemoryGoal?)->String? {
        guard count(tab)>0 else{return nil}
        switch tab{
        case .service:
            guard let m=memory,let n=m.target else{return nil}
            return "内存目标 "+GoalMath.gib(n)+"，需持续 "+(m.duration<60 ? "30 秒。":"\(m.duration/60) 分钟。")
        case .sharing,.cache:return disk.map{"磁盘达到 "+GoalMath.gib($0)+" 后停止。"}
        case .held,.removed:return nil
        }
    }
    var first:ReviewSection {ReviewSection.allCases.first{count($0)>0} ?? .removed}
}

struct ReserveSheet:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    @State private var tab:ReviewSection

    init(model:AppModel,state:GoalWorkspace,ink:Color){
        self.model=model;self.state=state;self.ink=ink
        _tab=State(initialValue:ReviewSnapshot(state).first)
    }
    var body:some View {
        let snapshot=ReviewSnapshot(state)
        let list=snapshot.list(tab)
        return AgentPanel("本轮核对单",width:708,height:498,bar:56,exit:"返回改选",close:{state.review=false}){
            Divider()
            HStack(spacing:0){
                categories(snapshot)
                Divider()
                VStack(spacing:0){
                    heading(list,hasItems:snapshot.count(tab)>0)
                    Divider()
                    AgentPreview(spacing:12,side:18,vertical:18){
                        if snapshot.count(tab)==0{
                            Text("这类已没有项目。可切换类别或返回改选。").foregroundStyle(.secondary)
                        }else if tab == .held{kept(snapshot)}
                        else if tab == .removed{
                            ForEach(snapshot.changes.indices,id:\.self){i in
                                Text(snapshot.changes[i]).font(.callout).fixedSize(horizontal:false,vertical:true)
                                Divider()
                            }
                        }else{
                            ForEach(list){row in
                                item(row)
                                Divider()
                            }
                        }
                    }.id(tab)
                    if let family=tab.family,let action=tab.action,!list.isEmpty{
                        Divider()
                        HStack{
                            Button(list.count==1 ? "取消勾选":"取消这类勾选"){
                                state.deselect(family)
                                if ReviewSnapshot(state).isEmpty{state.review=false}
                            }.buttonStyle(.link).disabled(!model.canAct)
                            Spacer()
                            Button(action){
                                state.perform(family,model:model,shown:list.map(\.ticket))
                            }.disabled(!model.canAct).controlSize(.large)
                        }.padding(.horizontal,18).padding(.vertical,12)
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }.tint(ink)
    }

    private func categories(_ snapshot:ReviewSnapshot)->some View{
        VStack(alignment:.leading,spacing:5){
            ForEach(ReviewSection.allCases,id:\.self){section in
                let n=snapshot.count(section)
                if section == .held{Divider().padding(.vertical,6)}
                Button{
                    tab=section
                }label:{
                    HStack(spacing:7){
                        Image(systemName:section.icon).frame(width:18)
                        Text(section.title).fontWeight(tab==section ? .semibold:.regular)
                        Spacer(minLength:4)
                        Text("\(n)").monospacedDigit().font(.callout)
                    }.foregroundStyle(tab==section ? ink:Color.primary)
                     .padding(.horizontal,10).padding(.vertical,9).contentShape(Rectangle())
                     .background(tab==section ? ink.opacity(0.13):Color.clear,in:RoundedRectangle(cornerRadius:8))
                }.buttonStyle(.plain).disabled(n==0)
                 .accessibilityLabel("\(section.title)，\(n) 项")
                 .accessibilityAddTraits(tab==section ? .isSelected:[])
            }
            Spacer()
            VStack(alignment:.leading,spacing:6){
                if let objective=snapshot.objective(tab,disk:state.target(model),memory:state.goal){
                    Text(objective)
                }
                Text("每类单独确认。其他类别不会跟着执行。")
            }.reviewExplanation().padding(8)
        }.padding(12).frame(width:184).background(ink.opacity(0.035))
    }

    private func heading(_ list:[ReserveItem],hasItems:Bool)->some View{
        VStack(alignment:.leading,spacing:7){
            ReviewRow(Text(tab.title).font(.headline)) {
                if let family=tab.family,family != .service,!list.isEmpty{
                    let bytes=list.reduce(Int64(0)){GoalMath.add($0,$1.bytes)}
                    Text("最多 "+Fmt.bytes(bytes)).font(.headline).foregroundStyle(ink).monospacedDigit()
                }
            }
            if hasItems{
                Text(description(list)).reviewExplanation()
            }
        }.padding(.horizontal,18).padding(.vertical,14)
    }
    private func description(_ list:[ReserveItem])->String{
        switch tab{
        case .sharing:return "保留两条路径，修改其中一份不会影响另一份。工作副本的文件标识会改变，旧书签可能失效。"
        case .cache:
            let largest=list.compactMap(\.cache).filter(\.wholeGroup).map(\.bytes).max() ?? 0
            return "清除后无法撤销。"+(largest>0 ? "最大整组 "+Fmt.bytes(largest)+"，开始后将做完这一组，可能超出缺口。":"每个可独立处理的单元前复测，最后一个单元可能超出缺口。")
        case .service:return "一次只复核一个空闲服务。先检查它是否还空闲、有没有重启，再由你确认是否退出。"
        case .held:return state.pausesUnattended ? "有文件被保留，桌面端暂停后台清理。重启后本轮保留失效，重要文件请加长期保护。":"本轮不会再次试选。取消保留也不会自动勾选。"
        case .removed:return "这些项目已退出本轮选择，不会自动补入其他项目。"
        }
    }
    @ViewBuilder private func kept(_ snapshot:ReviewSnapshot)->some View{
        ForEach(snapshot.kept.keys.sorted(),id:\.self){key in
            HStack{
                Text(snapshot.kept[key] ?? "").fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button("取消保留"){
                    state.unkeep(key)
                    if ReviewSnapshot(state).isEmpty{state.review=false}
                }.buttonStyle(.link).disabled(!model.canAct).fixedSize()
            }
            Divider()
        }
    }
    private func item(_ row:ReserveItem)->some View{
        HStack(alignment:.top,spacing:10){
            if let dish=row.dish{DishArt(dish:dish,size:32)}
            VStack(alignment:.leading,spacing:5){
                HStack{
                    Text(row.title).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    if row.bytes>0{Text(Fmt.bytes(row.bytes)).monospacedDigit().fixedSize()}
                    Button("保留"){state.keep(row,model)}.buttonStyle(.link).fixedSize().disabled(!model.canAct)
                }
                if row.copy==nil{Text(row.reason).font(.callout)}
                Text(verbatim:row.location).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
                if let copy=row.copy{
                    Text(verbatim:"保留件 "+copy.keep).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

