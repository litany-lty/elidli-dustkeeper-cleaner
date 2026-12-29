import AppKit
import SwiftUI

struct TrackEntry:Decodable,Identifiable,Hashable {
    let id,path,keeper:String
    let size:Int64
    let available,occupied:Bool
    static func raw(_ p:String)->Bool {
        guard VolumeInventory.safe(p,area:"home",file:true),!p.contains("\\"),
              p.lowercased().hasSuffix(".h264") else{return false}
        let parts=p.split(separator:"/")
        guard parts.count>=5,parts.count<=17,parts[0]=="Documents",!parts.contains(where:{$0.hasPrefix(".")}) else{return false}
        let project=parts[1].lowercased()
        let start=project=="chatgpt" ? 3 : (project=="codex" ? 4:2)
        return parts.count>=start+3 && parts[start]=="work" && project != "antigravity"
    }
    var valid:Bool{
        guard !(available && occupied),id.hasPrefix("T1."),id.utf8.count==46,id.utf8.dropFirst(3).allSatisfy({(65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0==45 || $0==95}),
              Self.raw(path),VolumeInventory.safe(keeper,area:"home",file:true),
              keeper.lowercased().hasSuffix(".mp4"),!keeper.contains("\\"),!keeper.split(separator:"/").contains(where:{$0.hasPrefix(".")}),
              (Int64(1)<<20...Int64(2)<<30).contains(size) else{return false}
        return path.split(separator:"/").dropLast()==keeper.split(separator:"/").dropLast()
    }
}
struct TrackIndex:Decodable {
    let tracks:[TrackEntry]
    let limited:Bool
    var valid:Bool{tracks.count<=1024 && Set(tracks.map(\.id)).count==tracks.count && tracks.allSatisfy(\.valid)}
}
struct TrackRestored:Decodable {
    let id,reason:String
    let size:Int64
    let restored:Bool
}

struct ObjectBackup:Decodable,Identifiable,Hashable {
    let id,folder,name,keeper:String
    let size:Int64
    static func validFolder(_ path:String)->Bool {
        let parts=path.split(separator:"/")
        guard VolumeInventory.safe(path,area:"home",file:true),!path.contains("\\"),
              let first=parts.first,["Documents","Developer","Projects","IdeaProjects","WorkBuddy","workspace","code","src","repos"].contains(String(first)),
              path.contains("/build/"),path.hasSuffix("/release/deps") else{return false}
        return !parts.contains(where:{$0.hasPrefix(".")})
    }
    static func validName(_ value:String)->Bool{
        value.utf8.count<=256 && VolumeInventory.safe(value,area:"home",file:true) &&
        value.range(of:#"^([a-zA-Z_][a-zA-Z0-9_]{0,96})-[0-9a-f]{16}\.\1\.[0-9a-f]{12,16}-cgu\.[0-9]{1,4}\.rcgu\.o$"#,options:.regularExpression) != nil
    }
    var valid:Bool{
        guard Self.validFolder(folder),Self.validName(name),(1024...Int64(192<<20)).contains(size),
              id.utf8.count==46,id.range(of:#"^O1\.[a-zA-Z0-9_-]{43}$"#,options:.regularExpression) != nil,
              let stem=name.split(separator:".").first else{return false}
        return keeper=="lib"+String(stem)+".rlib" || keeper=="lib"+String(stem)+".a"
    }
}
struct ObjectRecoveryIndex:Decodable {
    let rows:[ObjectBackup]
    let limited:Bool
    var valid:Bool {rows.count<=2048 && rows.allSatisfy(\.valid) && Set(rows.map(\.id)).count==rows.count}
}


/// A recovery is always a write to the original location. The two indexes
/// authenticate different formats. Everything after decoding is shared.
struct RecoveryAsset:Identifiable,Hashable {
    let id,path,source:String
    let size:Int64
    let unavailable:String?
    var subject:AgentSubject{AgentSubject(.restore,.restore,self)}
    func matches(_ r:TrackRestored)->Bool{r.restored && r.id==id && r.size==size}
    func allowed(_ model:AppModel)->Bool{
        let home=URL(fileURLWithPath:NSHomeDirectory())
        return unavailable==nil && model.canAct && !model.objectives.denyFiles([path,source].map{home.appendingPathComponent($0).path})
    }
}
protocol RecoverySource:Decodable {
    static var video:Bool {get}
    var limited:Bool {get}
    var valid:Bool {get}
    var assets:[RecoveryAsset] {get}
}
extension TrackIndex:RecoverySource {
    static let video=true
    var assets:[RecoveryAsset]{tracks.map{
        let message=$0.occupied ? "原位置已有文件，不会覆盖。":"位置、保护或占用已变化。"
        return RecoveryAsset(id:$0.id,path:$0.path,source:$0.keeper,size:$0.size,unavailable:$0.available ? nil:message)
    }}
}
extension ObjectRecoveryIndex:RecoverySource {
    static let video=false
    var assets:[RecoveryAsset]{rows.sorted{$0.size>$1.size}.map{
        RecoveryAsset(id:$0.id,path:$0.folder+"/"+$0.name,source:$0.folder+"/"+$0.keeper,size:$0.size,unavailable:nil)
    }}
}

typealias TrackRecoveryLine=AssetRecovery<TrackIndex>
typealias ObjectRecoveryLine=AssetRecovery<ObjectRecoveryIndex>

struct AssetRecovery<Source:RecoverySource>:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    let ink:Color
    @State private var rows=[RecoveryAsset]()
    @State private var incomplete=false
    @State private var show=false
    @State private var token=UUID()
    @StateObject private var approval=AgentApproval<RecoveryAsset>()
    private var video:Bool { Source.video }
    private var name:String {video ? "视频裸流":"编译副本"}
    private func reload(){
        let request=UUID()
        token=request
        approval.discard(model)
        let folder=video ? "track-recovery":"object-recovery"
        guard FileManager.default.fileExists(atPath:NSHomeDirectory()+"/.dustkeeper-pet/"+folder) else{
            rows=[];incomplete=false;return
        }
        let args=[video ? "goal-tracks":"goal-objects","--budget",video ? "12s":"25s"]
        ForageCLI.shared.run(args,as:Source.self){outcome in
            guard request==token else{return}
            approval.discard(model)
            if case .success(let index)=outcome,index.valid {rows=index.assets;incomplete=index.limited}
            else{rows=[];incomplete=true}
        }
    }
    var body:some View {
        VStack {
            if !rows.isEmpty || incomplete {
                HStack(spacing:12){
                    Image(systemName:video ? "film.stack":"arrow.uturn.backward.circle").foregroundStyle(ink)
                    Text(incomplete ? name+"的恢复记录未查全":"\(rows.count) 份"+name+"的恢复记录").font(.callout.weight(.semibold))
                    Spacer()
                    Button("重新核对",action:reload).buttonStyle(.link)
                    if !rows.isEmpty {Button("恢复…"){show=true}}
                }.padding(12).background(ink.opacity(0.06),in:RoundedRectangle(cornerRadius:12)).disabled(!model.canAct)
            }
        }.onAppear(perform:reload).onChange(of:state.workResult?.deleted_bytes){_ in reload()}
            .sheet(isPresented:$show,onDismiss:{approval.discard(model);model.guardSettingsOpen=false}){
                VStack(alignment:.leading,spacing:14){
                    ReviewRow(Text(video ? "从保留视频恢复裸流":"从共享的库副本还原").font(.title2.bold()),
                        Button("关闭"){show=false}.keyboardShortcut(.cancelAction))
                    Text("校验后写回原位置，不覆盖新文件。恢复会重新占用空间，文件编号会变化。"+(video ? "恢复后只有你可读写。":""))
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:10){ForEach(rows){r in row(r)}}
                    }.frame(height:min(370,max(160,(NSScreen.main?.visibleFrame.height ?? 800)-275)))
                    if incomplete{Text("部分记录未能核实，请先重新核对。").foregroundStyle(.secondary)}
                    approval.controls("确认恢复到原位置",in:model,destructive:false,close:{show=false},valid:{rows.contains($0) && $0.allowed(model)},apply:restore)
                }.padding(22).frame(width:590).tint(ink).onAppear{model.guardSettingsOpen=true}
            }
    }
    private func row(_ r:RecoveryAsset)->some View {
        VStack(alignment:.leading,spacing:7){
            ReviewRow(Text(verbatim:(r.path as NSString).lastPathComponent).fontWeight(.semibold),Text(GoalMath.space(r.size)).monospacedDigit())
            Text(verbatim:r.path).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            HStack{
                Text(verbatim:(video ? "保留视频  ":"保留库  ")+(r.source as NSString).lastPathComponent)
                if video && r.unavailable==nil {
                    Button("查看 MP4"){_ = VolumeInventory.reveal(r.source,area:"home",file:true)}.buttonStyle(.link)
                }
                Spacer()
                if let warning=r.unavailable {Text(warning).foregroundStyle(.secondary)}
                else {
                    Button(approval.selection==r ? "已选择":"选择"){
                        approval.discard(model)
                        approval.present(r,for:r.subject,in:model)
                    }.disabled(!r.allowed(model))
                }
            }
        }.padding(12).background(ink.opacity(approval.selection==r ? 0.12:0.04),in:RoundedRectangle(cornerRadius:12))
    }
    private func restore(_ row:RecoveryAsset,_ ticket:AgentWork){
        model.agent.commit(ticket,for:row.subject,valid:{rows.contains(row) && row.allowed(model)}){ work in
            model.applyGoalBatch(work,command:video ? .video:.object,options:["--id",row.id,"--confirm-restore"],
                                 ceiling:0,ids:[row.id],failure:"未能确认恢复。请检查原位置、保留件、文件占用和剩余空间。不会覆盖已有文件。",
                                 finish:reload){(receipt:TrackRestored,_,_) in
                row.matches(receipt) ? AgentFileResult(receipt.reason,.reported,0,0,nil,[]):nil
            }
        }
    }
}
