import AppKit
import Foundation

struct LegacyCheck:Decodable {
    struct Item:Decodable,Identifiable {
        let kind,project,group,path,reason,fingerprint:String
        let files,idle_days:Int
        let bytes:Int64
        let latest:Date
        let evidence:[String]?
        var id:String{path}
        var display:String{kind=="runtime_jar" ? "历史运行包":"旧版插件"}
    }
    let items:[Item]
    let notes:[String]?
    let scanned_at:Date
    let bytes:Int64
    let groups,skipped:Int
    let read_only,partial:Bool
    var consistent:Bool {
        guard read_only,bytes>=0,groups==items.count,Set(items.map(\.path)).count==groups else{return false}
        var sum:Int64=0
        for row in items{
            guard row.path.hasPrefix("/"),!row.fingerprint.isEmpty,row.idle_days>=30,row.files>0,row.bytes>0,
                row.bytes<=Int64.max-sum,["runtime_jar","ide_plugin"].contains(row.kind) else{return false}
            sum+=row.bytes
        }
        return sum==bytes
    }
}
struct FolderCheck:Decodable {
    let folder:String
    let files:[GoalFinding]
    let scope:[ScopeReason]?
    let visited,compared,matched:Int
    let read_bytes:Int64
    let limited:Bool
}

/// Read-only jobs have their own cancellation handles. No path in a result
/// is ever converted to a ticket or passed to a mutation command.
final class ResourceAudit:ObservableObject {
    @Published var legacy:LegacyCheck?
    @Published var folder:FolderCheck?
    @Published var stage=InspectionStage()
    @Published var busy=false
    @Published var problem:String?
    private var job:InspectionTask?
    private func begin()->InspectionTask {
        let handle=InspectionTask()
        busy=true
        stage=InspectionStage()
        problem=nil
        job=handle
        handle.report={ [weak self,weak handle] value in
            if let self,let handle,self.job===handle{self.stage=value}
        }
        return handle
    }
    func cancel(){
        let old=job
        job=nil
        busy=false
        old?.stop()
        if old != nil {problem="已停止本次只读检查。"}
    }
    func close(){
        cancel()
        legacy=nil
        folder=nil
        problem=nil
    }
    func inspectLegacy(){
        guard !busy else{return}
        let task=begin()
        legacy=nil
        ForageCLI.shared.inspect("legacy-review",budget:"90s",task:task,as:LegacyCheck.self){ [weak self] result in
            guard let self,self.job===task else{return}
            self.busy=false
            self.job=nil
            switch result {
            case .success(let report) where report.consistent:self.legacy=report
            case .success:self.problem="复核结果数量不一致，先保留全部项目。"
            case .failure(let error):self.problem=error.localizedDescription
            }
        }
    }
    func chooseFolder(){
        guard !busy else{return}
        let panel=NSOpenPanel()
        panel.canChooseFiles=false
        panel.canChooseDirectories=true
        panel.canCreateDirectories=false
        panel.allowsMultipleSelection=false
        panel.resolvesAliases=false
        panel.prompt="只读比对"
        panel.message="选择个人目录下的一个本地工作文件夹，只查大文件和同内容副本。"
        guard panel.runModal() == .OK,let url=panel.url,url.isFileURL else{return}
        inspectFolder(url.path)
    }
    func inspectFolder(_ path:String){
        guard !busy else{return}
        let task=begin()
        folder=nil
        ForageCLI.shared.inspect("goal-folder",budget:"180s",options:["--folder",path],task:task,as:FolderCheck.self){ [weak self] result in
            guard let self,self.job===task else{return}
            self.busy=false
            self.job=nil
            switch result {
            case .success(let report) where report.folder==path && report.files.count<=128:self.folder=report
            case .success:self.problem="目录身份有变化，请重新选择。"
            case .failure(let error):self.problem=error.localizedDescription
            }
        }
    }
}

