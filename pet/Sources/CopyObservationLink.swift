import SwiftUI

/// Only a breakdown. These groups have no selection or action control.
struct CopyObservationLink:View {
    let plan:GoalAnalysis
    @State private var open=false
    var body:some View{
        if let label=plan.observationLabel,let rows=plan.observations {
            Button{open=true}label:{
                HStack(spacing:6){
                    Image(systemName:"shield")
                    Text(label).fixedSize(horizontal:false,vertical:true)
                    Image(systemName:"chevron.right").font(.caption.bold())
                }
            }
            .buttonStyle(.link).font(.callout)
            .accessibilityLabel("暂留的原因，"+label).help("暂留的原因")
            .popover(isPresented:$open,arrowEdge:.bottom){
                VStack(alignment:.leading,spacing:14){
                    ReviewRow(Text("暂留的原因").font(.title3.bold()),
                        Button("知道了"){open=false}.buttonStyle(.link), alignment: .firstTextBaseline)
                    Text("这些副本内容相同。两份都留在原处，重新检查前不会加入建议。")
                        .reviewExplanation()
                    ForEach(rows){item in
                        Divider()
                        HStack(alignment:.firstTextBaseline,spacing:12){
                            Text(item.reason).fixedSize(horizontal:false,vertical:true)
                            Spacer(minLength:6)
                            Text("\(item.count.formatted()) 份").monospacedDigit().fixedSize().foregroundStyle(.secondary)
                            Text(Fmt.bytes(item.bytes)).monospacedDigit().fontWeight(.medium).frame(minWidth:85,alignment:.trailing)
                        }
                    }
                }.padding(20).frame(width:492)
            }
        }
    }
}
