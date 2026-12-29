import SwiftUI

struct ArchiveAmount {
    let count:Int
    let bytes:Int64
    static func size(_ bytes:Int64)->String {
        let names=["B","KiB","MiB","GiB","TiB"]
        var value=Double(max(0,bytes)),i=0
        while value>=1024 && i<names.count-1 {value/=1024;i+=1}
        return (i==0 ? String(Int(value)):String(format:value<10 ? "%.2f":"%.1f",value))+" "+names[i]
    }
}
struct ArchiveOverview:View {
    let project:String
    let disk:Int64
    let included,lost,builds:ArchiveAmount
    let ink:Color
    @Binding var tab:Int
    private var items:[ArchiveAmount]{[included,lost,builds]}
    private let names=["存到 Git","移除后会失去","通常能重建"]
    private let icons=["arrow.up.doc.fill","exclamationmark.triangle.fill","arrow.triangle.2.circlepath"]
    private func color(_ i:Int)->Color{i==0 ? ink:i==1 ? .orange:.secondary}
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            HStack{
                Image(systemName:"folder.fill").foregroundStyle(ink).font(.title2)
                Text(verbatim:project).font(.title3.bold()).lineLimit(1).truncationMode(.middle)
                Spacer(minLength:8)
                Text("已核实独占").reviewNote()
                Text(ArchiveAmount.size(disk)).font(.title2.bold()).monospacedDigit().foregroundStyle(ink)
                    .help("只计能核实的独占块。共享块和未核实部分按零计算。快照和其他读写会影响实际余量。")
            }
            HStack(spacing:10){
                ForEach(0..<3,id:\.self){i in
                    let item=items[i],tone=color(i)
                    Button{tab=i}label:{
                        VStack(alignment:.leading,spacing:7){
                            Label(names[i],systemImage:icons[i]).fontWeight(.medium)
                            ReviewRow(Text(ArchiveAmount.size(item.bytes)).font(.headline).monospacedDigit(),
                                Text("\(item.count.formatted()) 项").reviewNote(.caption), alignment: .lastTextBaseline, gap: 3)
                        }.padding(.horizontal,12).padding(.vertical,11).frame(maxWidth:.infinity,alignment:.leading)
                        .background(tone.opacity(tab==i ? 0.105:0.045),in:RoundedRectangle(cornerRadius:12))
                        .overlay(RoundedRectangle(cornerRadius:12).stroke(tone.opacity(tab==i ? 0.68:0.17)))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(names[i])
                    .accessibilityValue("\(item.count) 项，"+ArchiveAmount.size(item.bytes)+(tab==i ? "，已选":""))
                }
            }
        }
    }
}
