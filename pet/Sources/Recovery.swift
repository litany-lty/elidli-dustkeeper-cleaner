import SwiftUI

struct EvidenceFilter {
    let id=UUID()
    let ids:Set<String>
    let bytes:Int64
    let missing:Bool
    var label:String {
        (missing ? "原保留件缺失" : "所选依据") + " · \(ids.count) 组 · \(Fmt.bytes(bytes))"
    }
    init(items:[StoredAssessment]){
        ids=Set(items.map(\.id))
        bytes=items.reduce(0){$0+$1.bytes}
        missing = !items.isEmpty && items.allSatisfy{$0.verdict?.kind=="missing"}
    }
    init(temporary:[TemporaryFinding]){
        ids=Set(temporary.map(\.path))
        bytes=temporary.reduce(0){$0+$1.bytes}
        missing=false
    }
}
enum ReviewSearch {
    static func match(_ term:String,_ fields:[String?])->Bool {
        let value=term.trimmingCharacters(in:.whitespacesAndNewlines)
        return value.isEmpty || fields.contains{ $0?.localizedStandardContains(value)==true }
    }
}
extension Array where Element==StoredAssessment {
    var prioritizingMissing:Self {
        filter{$0.verdict?.kind=="missing"} + filter{$0.verdict?.kind != "missing"}
    }
}
extension StomachEntry {
    func matches(_ term:String)->Bool {
        ReviewSearch.match(term, [title,reviewTitle,keep_path,kind] + pendingBites.map{Optional($0.orig)})
    }
}
extension AppModel {
    func lastAdvice(_ entry:StomachEntry)->StoredAssessment? {
        [spaceReview,care.plan?.report].compactMap{$0}.sorted{$0.scanned_at>$1.scanned_at}
            .compactMap{ $0.stored.first{ $0.id==entry.id && $0.bytes==entry.bytes } }.first
    }
    func missingKeeper(_ entry:StomachEntry)->Bool {
        (recoveryFilter?.missing==true && recoveryFilter?.ids.contains(entry.id)==true) ||
        lastAdvice(entry)?.verdict?.kind=="missing"
    }
}

struct RecoveryPreview:View {
    @ObservedObject var model:AppModel
    let entry:StomachEntry
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        VStack(alignment:.leading,spacing:15){
            HStack {
                FoodPlate(dish:entry.dish,size:42)
                Text("恢复预览").font(.title2.bold())
                Text(entry.dish.name).foregroundStyle(.secondary)
            }
            if model.missingKeeper(entry) {
                Label("原保留件缺失，这可能是最后的副本。",systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
            }
            Text("将放回 \(entry.pendingBites.count) 件 · \(Fmt.bytes(entry.bytes))")
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    ForEach(entry.pendingBites,id:\.stored) { bite in
                        Text(bite.orig.compactPath).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:180)
            Text("重名时不会覆盖已有文件。").reviewNote()
            HStack {
                Spacer()
                Button("取消"){dismiss()}.keyboardShortcut(.cancelAction)
                Button("确认放回原处"){
                    guard model.canAct, model.stomach.contains(entry), !entry.pendingBites.isEmpty else {return}
                    dismiss()
                    model.spit(entry)
                }.disabled(!model.canAct || !model.stomach.contains(entry) || entry.pendingBites.isEmpty)
            }
        }.padding(23).frame(width:500)
    }
}
