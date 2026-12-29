import SwiftUI

/// The same large-file entry point is used on Home and in the goal workspace.
struct SpaceLaunchers{
    let sources:()->Void
    let works:()->Void
    let enabled:Bool
    let mayOpenWorks:Bool
}
struct SpaceTile:View{
    let name,detail:String
    let dish:WhaleDish
    let tint:Color
    let enabled:Bool
    let action:()->Void
    @State private var hovering=false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    var body:some View{
        Button(action:action){
            VStack(alignment:.leading,spacing:6){
                HStack(spacing:6){
                    DishArt(dish:dish,size:30).accessibilityHidden(true)
                    Text(name).font(.system(size:15,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.86)
                    Spacer(minLength:0)
                    Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(tint)
                }
                Text(detail).foregroundStyle(.secondary).font(.callout).lineLimit(2)
                    .fixedSize(horizontal:false,vertical:true)
            }
            .padding(.horizontal,10).padding(.vertical,11).frame(maxWidth:.infinity,minHeight:84,alignment:.leading)
            .background(tint.opacity(hovering ? 0.12:scheme == .dark ? 0.075:0.04),in:RoundedRectangle(cornerRadius:15,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:15,style:.continuous).stroke(tint.opacity(hovering ? 0.55:0.16)))
            .contentShape(RoundedRectangle(cornerRadius:15))
        }
        .buttonStyle(.plain).disabled(!enabled)
        .onHover{value in hovering=value && enabled}
        .animation(reduceMotion ? nil:.easeOut(duration:0.13),value:hovering)
        .accessibilityLabel(name).accessibilityHint(detail)
        .help(detail)
    }
}
struct SpaceRule:View{
    let ink:Color
    let free,total,target:Int64
    var body:some View{
        GeometryReader{g in
            let f=max(0,min(1,Double(free)/Double(max(total,1))))
            let t=max(0,min(1,Double(target)/Double(max(total,1))))
            ZStack(alignment:.leading){
                Capsule().fill(ink.opacity(0.12)).frame(height:7)
                Capsule().fill(ink).frame(width:g.size.width*f,height:7)
                if t>0{
                    Capsule().fill(ink).frame(width:3,height:14)
                        .offset(x:min(max(0,g.size.width-3),max(0,g.size.width*t-1.5)))
                }
            }.frame(height:14)
        }.frame(height:14).accessibilityHidden(true)
    }
}

enum SpaceSteps{
    static func observation(_ approved:Int?,paused:Bool)->String{
        guard let n=approved else{return "提醒不会更改文件。暂时无法核实自动清理是否开启，请先检查规则。"}
        if n==0{return "这里只记录变化或发出提醒。自动清理未开启。"}
        if paused{return "提醒不会更改文件。另有 \(n) 类自动清理仍获授权，暂停结束后可继续运行。"}
        return "提醒不会更改文件。另有 \(n) 类自动清理仍获授权，切换页面不会关闭它们。"
    }
    static func storageNotice(_ count:Int,skips:Int,more:Bool)->String{
        var text=count>0 ? "已暂存 \(count) 项，仍占磁盘空间。可到「胃里与恢复」取回。":"未暂存任何文件。"
        if skips>0{text+="跳过 \(skips) 项。"}
        if more{text+="重新检查可继续查看。"}
        return text
    }
    static func removalNotice(bytes:Int64,change:Int64?,errors:Int)->String{
        var text=bytes>0 ? "已永久删除 \(Fmt.bytes(bytes))，无法撤回。":"本次没有已确认的删除量。"
        if errors>0{text+="有 \(errors) 项未完成。"}
        if let change {
            let result=Fmt.diskChange(change)
            if !result.isEmpty{text+="\n"+String(result.drop(while:{" ·".contains($0)}))+"。"}
        }else if bytes>0{text+="暂未取得磁盘净变化。"}
        return text
    }
    static func restoreGroup(_ entry:StomachEntry,entries:[StomachEntry])->[StomachEntry]{
        guard entries.contains(entry) else{return []}
        guard let id=entry.batch_id,!id.isEmpty else{return [entry]}
        return entries.filter{$0.batch_id==id}
    }
    static func allowRecentUndo(search:String,group:Bool,filter:Bool)->Bool{
        search.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && !group && !filter
    }
    static func menuTitle(hasChoice:Bool)->String{
        hasChoice ? "继续核对已选文件…":"投喂与暂存…"
    }
    static func netExplanation(_ processed:Int64,_ change:Int64?)->String?{
        guard let net=change else{return "没有取得处理后的磁盘读数，暂时无法确认净变化。"}
        if processed>0 && net<0{return "处理期间全盘可用空间仍在下降。新写入或系统占用可能抵消清理效果。"}
        if processed>0 && net==0{return "可用空间暂时没变。其他写入或系统延迟记账都可能影响读数。"}
        return nil
    }
}
