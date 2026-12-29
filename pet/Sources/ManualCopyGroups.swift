import SwiftUI

// A convenient explicit selection never changes the planner. No item
// outside the current search or with a protected keeper can enter a batch.
struct ManualCopies:Identifiable {
    let id,title:String
    let rows:[ReserveItem]
    var bytes:Int64 {rows.reduce(0){GoalMath.add($0,$1.bytes)}}
    var tickets:[String]{rows.map(\.ticket)}
    static func collect(_ source:[ReserveItem],permitted:(ReserveItem)->Bool)->[Self] {
        var titles=[String:String](),groups=[String:[ReserveItem]]()
        for row in source {
            guard row.family == .share,let copy=row.copy,copy.requiresPick,copy.delivered,
                  row.ticket==copy.id,row.bytes==copy.bytes,permitted(row),
                  let start=copy.path.range(of:"/work/"),let end=copy.keep.range(of:"/outputs/"),
                  copy.path[..<start.lowerBound]==copy.keep[..<end.lowerBound] else{continue}
            let task=String(copy.path[start.upperBound...].split(separator:"/").first ?? "")
            guard !task.isEmpty else{continue}
            let key=String(copy.path[..<start.lowerBound])+"\n"+task+"\n"+copy.kind
            groups[key,default:[]].append(row)
            titles[key]=task+" · "+copy.kind
        }
        return groups.compactMap{key,rows in
            guard rows.count>1,rows.count<=GoalState.maxBatch,Set(rows.map(\.id)).count==rows.count else{return nil}
            return Self(id:key,title:titles[key] ?? "",rows:rows.sorted{$0.ticket<$1.ticket})
        }.sorted{a,b in a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes}
    }
}

extension GoalWorkspace{
    func manualGroups(_ rows:[ReserveItem])->[ManualCopies] {
        guard !protectFiles,!editing else{return []}
        return ManualCopies.collect(rows){row in
            guard let file=row.copy,self.includes(row) else{return false}
            return held[row.id]==nil && !denyFiles([file.path,file.keep])
        }
    }
    func pickManual(_ group:ManualCopies,_ model:AppModel){
        guard model.canAct,currentCopies(model),let disk=DiskReading.current(),
              let session=model.goalMode.session,session.matches(disk,at:Date()),
              limit(session.target,session:session,reading:disk) != nil,
              let live=manualGroups(diskRows).first(where:{$0.id==group.id}),live.tickets==group.tickets,
              live.rows.map(\.evidence)==group.rows.map(\.evidence) else{
            notice="项目、筛选或目标有变化，请重新勾选。";return
        }
        let adding=live.rows.filter{selected[$0.id]==nil}
        guard summary.shares+adding.count<=GoalState.maxBatch else{
            notice="这组超出本轮上限，请减少已选项目或缩小搜索范围。";return
        }
        var next=selected
        if adding.isEmpty{for row in live.rows{next[row.id]=nil}}
        else{for row in adding{next[row.id]=row}}
        invalidate();selected=next
        notice=adding.isEmpty ? "已取消这组的勾选。":"已勾选「"+live.title+"」。核对清单后再决定，文件尚未改动。"
    }
}
struct ManualPicker:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let rows:[ReserveItem]
    let ink:Color
    private func caption(_ g:ManualCopies)->String{
        let all=g.rows.allSatisfy{state.selected[$0.id] != nil}
        return (all ? "取消勾选  ":"勾选  ")+g.title+" · "+String(g.rows.count)+" 份 · "+GoalMath.space(g.bytes)
    }
    var body:some View{
        let groups=state.manualGroups(rows)
        if !groups.isEmpty {
            HStack(spacing:10){
                Image(systemName:"rectangle.on.rectangle").foregroundStyle(ink)
                Text("这些副本有相同的交付件。共享后两个路径都在，工作副本的文件编号会变。")
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Menu("按项目勾选"){
                    ForEach(groups){g in
                        Button(caption(g)){state.pickManual(g,model)}
                    }
                }.fixedSize().disabled(!model.canAct || !state.currentCopies(model))
            }.padding(.horizontal,12).padding(.vertical,10)
                .background(ink.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
        }
    }
}
