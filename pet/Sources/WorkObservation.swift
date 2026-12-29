import SwiftUI

// Separate read-only measurements from WorkOption. No path, identity or
// runnable instruction can be derived from a size on this panel.
struct WorkObservation:Decodable {
    let kind,state:String
    let files:Int
    let complete:Bool
    let allocated,`private`,shared,linked,unknown:Int64
    let outside_clones,outside_links,inside_private:Int64
    var outside:Int64{outside_clones+outside_links}
    var valid:Bool{
        let sizes=[allocated,`private`,shared,linked,unknown,outside_clones,outside_links,inside_private]
        guard sizes.allSatisfy({(0...(Int64(1)<<52)).contains($0)}),
              allocated>0,(1...80000).contains(files),
              allocated==`private`+shared+linked+unknown, outside_clones<=shared,
              outside_links+inside_private<=linked, complete || outside+inside_private==0 else{return false}
        switch (kind,state){
        case ("runner","download"),("runner","native"):return complete
        case ("runner","active"),("runner","incomplete"):return true
        case ("ide","owner"),("clang","index"):return complete && `private`==allocated
        case ("rust","index"),("rust","outputs"):return complete
        case ("clones","system"),("clang","recent"):return true
        case ("rust",_),("clang",_),("ide",_):return state=="incomplete" || state=="active"
        default:return false
        }
    }
    var title:String{
        switch kind{
        case "runner":return "npm 临时工具"
        case "ide":return "JetBrains 工程索引"
        case "rust":return "Rust 增量编译目录"
        case "clang":return "clangd 代码索引"
        default:return "系统签名副本"
        }
    }
    var allOutside:Bool {complete && allocated>0 && allocated==outside}
    var explanation:String{
        if allOutside{return "这组数据在别处仍有引用。仅移除这里的副本，无法释放这些数据块。"}
        if !complete{return "只核对了部分文件，暂时无法确定独占空间。"}
        switch state{
        case "native":return "包含安装脚本或本机生成的组件。请保留，直接下载可能无法还原。"
        case "download":return "清单指向公共软件源，清理后可能需要联网重新下载。未验证本地改动和离线重装，先保留。"
        case "owner":return "交给开发工具管理。重建后会重新占用空间，保留本地历史和工程改动。"
        case "outputs":return "未发现成套的可清索引。保留编译产物、元数据和锁文件。"
        case "index":return "只可单独确认清单中通过复核的索引，整个目录不会被移除。"
        case "system":return "由系统管理，保留应用运行所需的副本。"
        case "active":return "可能仍在使用。等任务结束并正常退出工具后再核实。"
        case "recent":return "最近读写过，先让工程继续用。"
        default:return "文件结构、来源或闲置时间还无法核实，暂时保留。"
        }
    }
    var detail:String? {
        guard complete,!allOutside else{return nil}
        var parts=[String]()
        if outside>0{parts.append("组外仍引用 "+GoalMath.space(outside))}
        if inside_private>0{parts.append("组内多处共用 "+GoalMath.space(inside_private))}
        if `private`>0 && `private`<allocated{parts.append("单独占用 "+GoalMath.space(`private`))}
        let rest=allocated-outside-inside_private-`private`
        if rest>0{parts.append("归属待核实 "+GoalMath.space(rest))}
        return parts.isEmpty ? nil:parts.joined(separator:"  ·  ")
    }
}

struct WorkAccounting:View{
    let rows:[WorkObservation]
    let ink:Color
    @State private var expanded=false
    private var visible:[WorkObservation]{
        let sorted=rows.sorted{$0.allocated>$1.allocated}
        return expanded ? sorted:Array(sorted.prefix(4))
    }
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text("以下占用不另计入可清空间").font(.headline)
            ForEach(Array(visible.enumerated()),id:\.offset){i,item in
                if i>0{Divider()}
                VStack(alignment:.leading,spacing:5){
                    HStack(spacing:8){
                        Image(systemName:item.allOutside ? "link":"shield").foregroundStyle(ink)
                        Text(item.title).fontWeight(.medium)
                        Spacer(minLength:4)
                        Text((item.complete ? "账面 ":"已查 ")+GoalMath.space(item.allocated)).monospacedDigit()
                    }
                    if let detail=item.detail {Text(detail).font(.callout).monospacedDigit().foregroundStyle(ink)}
                    Text(item.explanation).reviewNote()
                    if item.kind=="ide" && item.state=="owner"{
                        DisclosureGroup("何时需要重建索引"){
                            Text("仅在搜索或索引异常时考虑。先保存改动，在开发工具中查找 Repair IDE。部分版本的重建会移除所有项目的索引，再为当前项目重建。若没有单独的重建选项，请保留。不要勾选清除本地历史。")
                                .reviewNote().padding(.top,4)
                        }.font(.callout)
                    }
                }.fixedSize(horizontal:false,vertical:true)
            }
            if rows.count>4{
                Button(expanded ? "收起":"查看其余 \(rows.count-4) 处"){expanded.toggle()}.buttonStyle(.link)
            }
        }.padding(14).background(ink.opacity(0.055),in:RoundedRectangle(cornerRadius:13))
    }
}
