import SwiftUI
struct BatchPicker:View{
    let groups:[BatchGroup]
    let original:Int
    @Binding var selection:Set<UInt64>
    let reviewing:Bool
    let prepare:([ReviewFile])->Void
    let commit:([ReviewFile],ReviewSelection.Method)->Void
    @State private var browse=AgentBrowse()
    @State private var caps=[String:Int]()
    @Environment(\.colorScheme) private var scheme
    private var ink:Color{scheme == .dark ? .mint:Color(red:0.015,green:0.40,blue:0.43)}
    private var size:Int{groups.reduce(0){$0+$1.items.count}}
    var body:some View{
        let page=BatchPresentation(groups,selection:selection,query:browse.query,filter:browse.section,confirm:reviewing)
        return VStack(alignment:.leading,spacing:12){
            if reviewing{
                HStack{
                    Image(systemName:"checklist").foregroundStyle(ink)
                    Text("只处理这 \(page.shown.count) 组，共 \(page.selected.count) 份").font(.headline)
                    Spacer()
                    Text(ArchiveAmount.size(page.bytes)).font(.title3.bold()).monospacedDigit()
                }
            }else{
                tools(page)
            }
            if !page.selected.isEmpty{
                let impact=CleanupImpact.files(page.selected)
                ReviewLabel(Text(impact.kept).fontWeight(.medium), Text(impact.loss), spacing: 3).font(.callout).fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .padding(.horizontal,11).padding(.vertical,8)
                    .background((reviewing ? Color.orange:ink).opacity(0.085),in:RoundedRectangle(cornerRadius:10))
            }
            AgentPreview(spacing:7,side:1,vertical:2){
                if page.shown.isEmpty{
                    Text(browse.section==1 ? "没有可直接建议的旧编译依赖。图片和视频请自己选。":browse.section==2 ? "还没选文件。":"没有匹配项。").foregroundStyle(.secondary).padding(.vertical,18)
                }
                ForEach(page.shown){g in row(g)}
            }.frame(maxHeight:.infinity)
            if reviewing{actions(page)}else{summary(page)}
        }.onChange(of:browse.query){_ in caps=[:]}
    }
    private func tools(_ page:BatchPresentation)->some View{
        VStack(spacing:10){
            HStack{AgentSearch(browse:$browse,tabs:[(0,"全部"),(1,"建议"),(2,"已选")],width:208,prompt:"搜索项目或文件")}
            HStack(spacing:12){
                Text("\(page.shown.count) 组").foregroundStyle(.secondary)
                if original>size{Text("另有 \(original-size) 份已保留").reviewNote()}
                Spacer()
                if page.shown.contains(where:\.recommended){
                    Button("按建议选"){selection.formUnion(page.choose(recommended:true))}.buttonStyle(.link)
                        .help("只选当前结果中有依赖清单、超过 7 天未变化的常规编译依赖。")
                }
                if browse.section != 2{
                    Button(browse.query.isEmpty && browse.section==0 ? "全选当前列表":"选中筛选结果"){selection.formUnion(page.choose(recommended:false))}
                        .disabled(page.shown.isEmpty)
                }
            }
        }
    }
    private func row(_ g:BatchGroup)->some View{
        let count=g.items.reduce(0){$0+(selection.contains($1.inode) ? 1:0)}
        let all=count==g.items.count
        let n=caps[g.id] ?? 40
        let sameName=groups.contains{$0.title==g.title && $0.id != g.id}
        let label=(all ? "取消选择 ":"选择 ")+g.title+(sameName ? " "+g.parent:"")
        return AgentFinding(ink:ink,title:g.title,path:g.root,caption:g.reason,amount:ArchiveAmount.size(g.bytes),
            expanded:$browse[open:g.id],symbol:g.icon,parent:sameName ? g.parent:nil,recommended:g.recommended,count:g.items.count,
            pick:reviewing ? nil:.init(count:count,total:g.items.count,label:label){on in
                if on{selection.formUnion(g.items.map(\.inode))}
                else{selection.subtract(g.items.map(\.inode))}
            }) {
        } evidence:{
            Divider()
            Text(verbatim:g.root).reviewNote(.caption).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
            ForEach(g.items.prefix(n)){f in
                HStack(spacing:8){
                    if !reviewing{
                        Toggle("",isOn:Binding(get:{selection.contains(f.id)},set:{v in if v{selection.insert(f.id)}else{selection.remove(f.id)}}))
                            .labelsHidden().toggleStyle(.checkbox).accessibilityLabel(f.name)
                    }
                    let relative=f.path.hasPrefix(g.root+"/") ? String(f.path.dropFirst(g.root.count+1)):f.path
                    Text(verbatim:relative).font(.callout).lineLimit(1).truncationMode(.middle).help(f.path)
                    Spacer()
                    Text(ArchiveAmount.size(f.exclusive)).monospacedDigit().foregroundStyle(.secondary)
                }.frame(minHeight:20)
            }
            if n<g.items.count{Button("继续显示"){caps[g.id]=n+60}.buttonStyle(.link)}
        }
    }
    private func summary(_ page:BatchPresentation)->some View{
        HStack(spacing:11){
            VStack(alignment:.leading,spacing:3){
                Text("已选 \(page.selected.count) 份 · "+ArchiveAmount.size(page.bytes)).font(.headline)
                Text(page.hidden>0 ? "含筛选外已选的 \(page.hidden) 份，下一步一起核对。":"按当前独占空间估算。").reviewNote(.caption)
            }
            Spacer()
            if !selection.isEmpty{Button("取消全选"){selection=[];if browse.section==2{browse.section=0}}.buttonStyle(.link)}
            Button("核对所选…"){prepare(page.selected)}.buttonStyle(.borderedProminent).controlSize(.large).disabled(page.selected.isEmpty)
        }.padding(12).background(ink.opacity(0.065),in:RoundedRectangle(cornerRadius:13))
    }
    private func actions(_ page:BatchPresentation)->some View{
        VStack(alignment:.leading,spacing:10){
            Divider()
            ReviewRow(Text("暂存可放回，暂时不释放空间。").font(.callout),
                Button("暂存，可撤销"){commit(page.selected,.stage)}.buttonStyle(.borderedProminent).controlSize(.large))
            HStack{
                Text("永久删除无法撤销。").foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("永久删除 "+String(page.selected.count)+" 份 · "+ArchiveAmount.size(page.bytes),role:.destructive){
                    commit(page.selected,.permanent)
                }.tint(.red).foregroundStyle(.red).focusable(false)
            }
        }.disabled(page.selected.isEmpty)
    }
}
