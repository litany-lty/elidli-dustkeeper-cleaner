import SwiftUI

/// The file preview must use the same matched members as the discovery list.
extension DeepRow {
    func matchingFiles(_ query:String) -> LazyFilterSequence<[DeepMember]> {
        let all=query.isEmpty || folder.localizedCaseInsensitiveContains(query) ||
            proof.title.localizedCaseInsensitiveContains(query) || family?.localizedCaseInsensitiveContains(query)==true
        return members.lazy.filter{item in
            all || item.file.path.localizedCaseInsensitiveContains(query) ||
                item.version?.localizedCaseInsensitiveContains(query)==true || item.code.map{String($0).contains(query)}==true
        }
    }
}

struct ReviewSource:Identifiable{
    let id=UUID()
    let row:DeepRow?
    var batch:[DeepRow]=[]
    var query=""
    var fromAnalysis:Bool{row != nil || !batch.isEmpty}
    var all:[DeepRow]{row.map{[$0]} ?? batch}
    static func supported(_ row:DeepRow)->Bool{
        !row.busy && [.rust,.test,.sequence,.track,.restorable].contains(row.kind)
    }
    func candidates(path:String,scope:ArchiveScope,project:Bool,stop:ArchiveStop)throws->(files:[ReviewFile],count:Int){
        let home=scope.home
        if !fromAnalysis && project{
            let inventory=try ArchiveScanner(scope:scope,stop:stop).list(path)
            let prefix=String(path.dropFirst(home.count+1))+"/"
            var proposed=[ReviewFile]()
            for file in inventory.entries{
                try stop.check()
                let relative=prefix+file.path
                guard file.file.regular,file.file.links==1,
                      ![ArchiveRole.metadata,.link,.nested,.sensitive].contains(file.role),
                      ReviewFile.discoveryCandidate(file.path),
                      let current=try? ReviewFile.current(relative,home:home),current.valid,current.matches(file.file) else{continue}
                proposed.append(current)
                if proposed.count>60000{throw ArchiveIssue("超过 60,000 份，请选小一点的项目。")}
            }
            return (proposed.sorted{$0.dir==$1.dir ? $0.name<$1.name:$0.dir<$1.dir},proposed.count)
        }
        if !fromAnalysis{
            let m=try ReviewManifest.load(path)
            return (m.files,m.files.count)
        }
        var files=[ReviewFile](),count=0
        let key=query.trimmingCharacters(in:.whitespacesAndNewlines)
        for row in all where Self.supported(row) && row.valid{
            for item in row.matchingFiles(key){
                count+=1
                try stop.check()
                let ref=item.file
                guard let f=try? ReviewFile.current(ref.path,home:home),f.valid,
                      f.inode==ref.inode,f.modified/1_000_000_000==ref.modified,
                      f.changed/1_000_000_000==ref.changed,f.size==ref.size else{continue}
                switch (row.kind,f.kind){
                case (.rust,.cargo),(.sequence,.image),(.test,.image),(.track,.stream),(.restorable,.stream):files.append(f)
                default:continue
                }
            }
        }
        return (try ReviewManifest.unique(files),count)
    }
}
struct ReviewSelectionPage:View{
    @ObservedObject var model:AppModel
    let source:ReviewSource
    let close:()->Void
    @State private var path=""
    @State private var project=false
    @State private var note=""
    private struct Inventory {
        let scope:ArchiveScope
        let valid:()->Bool
        let original:Int
        let groups:[BatchGroup]
    }
    private struct Manifest:Hashable {
        let digest:String
        var store:AgentSubject {AgentSubject(.works,.store,self)}
        var clear:AgentSubject {AgentSubject(.works,.clear,self)}
    }
    @State private var inventory:Inventory?
    @State private var selected=Set<UInt64>()
    @State private var worker:ArchiveStop?
    @StateObject private var approval=AgentApproval<Manifest>()
    @State private var complete=false
    @State private var undoIDs=Set<UInt64>()
    @State private var paused=false
    private var busy:Bool{worker != nil}
    private var review:Bool{approval.selection != nil}
    private func pick(folder:Bool){
        guard let url=AgentDocument.choose(folder ? "检查项目":"检查清单",folder:folder) else{return}
        project=folder
        path=url.path
        inspect()
    }
    private func inspect(){
        let desk=model.personal
        guard !busy,desk.beginHistory(model) else{note="请先完成当前任务，再核对文件。";return}
        let job=ArchiveStop(),version=model.safetyGeneration,stamp=ArchiveBridge.stamps()
        let beforeHolds=Set(model.objectives.held.keys.filter{$0.hasPrefix("file:")})
        let unchanged:()->Bool={
            version==model.safetyGeneration && !model.objectives.protectFiles && stamp==ArchiveBridge.stamps() &&
            beforeHolds==Set(model.objectives.held.keys.filter{$0.hasPrefix("file:")})
        }
        worker=job;note="正在核对文件身份、独占空间和保留设置…"
        let input=path,proposal=source,byProject=project
        ForageCLI.shared.run(["project-guards"],as:ProtectedResult.self){result in
            guard case .success(let protected)=result,unchanged(),let saved=try? PersonalHolds(home:URL(fileURLWithPath:NSHomeDirectory())).read() else{
                worker=nil;note="没有取得完整保护记录，请稍后再试。";desk.endHistory(model,changed:false);return
            }
            var s=ArchiveScope.live
            s.forbidden=Array(Set(protected.paths+model.protectedPaths));s.held=saved
            let scope=s,skipped=desk.omittedForReview
            DispatchQueue.global(qos:.userInitiated).async{
                let result=Result{()throws->([ReviewFile],Int) in
                    try job.check()
                    let candidate=try proposal.candidates(path:input,scope:scope,project:byProject,stop:job)
                    let service=ReviewSelection(scope:scope,stop:job)
                    let good=try service.available(candidate.files,held:skipped,busy:service.activity())
                    try job.check()
                    return (good,candidate.count)
                }
                DispatchQueue.main.async{
                    desk.endHistory(model,changed:false);worker=nil
                    guard unchanged() else{note=ArchiveIssue.changed.note;return}
                    switch result{
                    case .failure(let e):note=(e as? ArchiveIssue)?.note ?? "无法核对清单。没有处理文件。"
                    case .success(let pair):
                        let allowed=pair.0.filter{!model.objectives.denyFiles([scope.home+"/"+$0.path])}
                        var roots=[String:String]()
                        for row in proposal.all{for member in row.members where row.kind != .rust{roots[member.file.path]=row.folder}}
                        selected=[]
                        inventory=allowed.isEmpty ? nil:Inventory(scope:scope,valid:unchanged,original:pair.1,
                            groups:BatchGroup.make(allowed,titles:roots))
                        note=allowed.isEmpty ? "没有可选文件。正在使用、发生变化、受保护或超出范围的文件会保留。":""
                    }
                }
            }
        }
    }
    private func valid(_ items:[ReviewFile],in scan:Inventory)->Bool{
        !busy && !items.isEmpty && items.count==selected.count && Set(items.map(\.id))==selected &&
            scan.valid() && model.personal.omittedForReview.isDisjoint(with:selected) &&
            !model.objectives.denyFiles(items.map{scan.scope.home+"/"+$0.path})
    }
    private func prepare(_ items:[ReviewFile]){
        guard let inventory,valid(items,in:inventory) else{note=ArchiveIssue.changed.note;return}
        let scope=Manifest(digest:ReviewManifest.fingerprint(items))
        if !approval.present(scope,for:scope.store,alternate:scope.clear,in:model){note=ArchiveIssue.changed.note}
    }
    private func apply(_ items:[ReviewFile],mode:ReviewSelection.Method){
        guard let scan=inventory,let manifest=approval.selection,!busy else{return}
        let target=mode == .permanent ? manifest.clear:manifest.store
        guard let ticket=approval.take(target,in:model) else{
            approval.discard(model)
            note="确认已失效，请重新核对所选文件。"
            return
        }
        guard model.agent.commit(ticket,for:target,valid:{valid(items,in:scan) && ReviewManifest.fingerprint(items)==manifest.digest},
                perform:{work in run(items,mode:mode,scan:scan,digest:manifest.digest,work:work)}) else{
            note="清单或保护设置有变，请关闭后重新检查。"
            return
        }
    }
    private func run(_ items:[ReviewFile],mode:ReviewSelection.Method,scan:Inventory,digest:String,work:AgentWork){
        let desk=model.personal,scope=scan.scope
        guard desk.beginHistory(model) else{
            model.agent.record(work,.preserved)
            note="请先完成当前任务，再核对文件。"
            return
        }
        let permanent=mode == .permanent
        let confirmed=selected
        let job=ArchiveStop()
        worker=job;note="正在逐项复核…"
        DispatchQueue.global(qos:.userInitiated).async{
            let start=ArchiveFS.volume(scope.home)
            let result=ReviewSelection(scope:scope,stop:job).apply(items,approval:digest,mode:mode,allowed:{
                DispatchQueue.main.sync{scan.valid() && desk.omittedForReview.isDisjoint(with:confirmed)}
            },progress:{n in DispatchQueue.main.async{note="已核对 \(n) / \(items.count) 份"}})
            if permanent{DispatchQueue.main.async{paused=true;note="正在复测磁盘余量…"}}
            DispatchQueue.main.asyncAfter(deadline:.now()+(!permanent || result.removed.isEmpty ? 0:3)){
                worker=nil;complete=true;selected=[];inventory=nil
                let skipped=items.count-result.removed.count
                let kept=skipped>0 ? "另有 \(skipped) 份留在原处。":""
                if !permanent{
                    desk.recordBatch(result.returns)
                    undoIDs=Set(result.returns.map{$0.file.inode})
                    note=result.removed.isEmpty ? "这批文件留在原处。":"已暂存 \(result.removed.count) 份。空间还没释放，需要时我可以帮你放回。"
                    if !result.removed.isEmpty{note+=kept}
                }else{
                    note="永久删除 \(result.removed.count) 份，处理前独占 "+ArchiveAmount.size(result.bytes)+"。"+kept
                    if let start,let end=ArchiveFS.volume(scope.home){
                        let delta=end-start
                        let label=delta>0 ? "这会儿，磁盘多了 "+ArchiveAmount.size(delta)+" 可用空间。":
                            delta==0 ? "磁盘余量还没有变化。":"磁盘仍有写入，可用空间少了 "+ArchiveAmount.size(-delta)+"。"
                        note=label+"\n"+note+"\n全盘可用 "+ArchiveAmount.size(start)+" → "+ArchiveAmount.size(end)+"，含其他应用的读写。"
                    }
                }
                if result.stopped{note="已停止后续操作。"+note}
                model.agent.record(work,result.removed.isEmpty ? .preserved:skipped>0 || result.stopped ? .partial:.reported)
                desk.endHistory(model,changed:!result.removed.isEmpty)
            }
        }
    }
    var body:some View{
        let title=complete ? "处理结果":review || busy && inventory != nil ? "最后核对":"挑选文件"
        let screen=NSScreen.main?.visibleFrame.size ?? NSSize(width:820,height:790)
        AgentPanel(title,width:min(702,screen.width-80),height:min(592,screen.height-125),
                   exit:complete ? "完成":"取消",close:busy ? nil:close,tools:{
            if let worker,!paused{Button("停止"){worker.stop()}}
            if review && !busy{Button("返回修改"){approval.discard(model)}}
        }){
            Divider()
            if busy{ProgressView().frame(maxWidth:.infinity).padding(.top,60)}
            if !note.isEmpty{Text(note).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)}
            if complete && !undoIDs.isEmpty{
                Button("撤销这次暂存"){
                    model.personal.undoBatch(model,ids:undoIDs){restored,remaining in
                        undoIDs=remaining
                        note="已放回 "+String(restored)+" 份。"+(remaining.isEmpty ? "原位置已核对。":"有同名文件或位置变化，未覆盖。")
                    }
                }.buttonStyle(.borderedProminent).disabled(model.personal.applying)
            }
            if !busy && !complete{
                if let inventory {
                    BatchPicker(groups:inventory.groups,original:inventory.original,selection:$selected,
                        reviewing:review,prepare:prepare,commit:apply)
                }else if !source.fromAnalysis{
                    Text("选一个项目，查找编译依赖、视频裸流、渲染帧和测试图。").font(.headline)
                    Button("选择项目文件夹…"){pick(folder:true)}.buttonStyle(.borderedProminent).controlSize(.large)
                    Divider().padding(.vertical,5)
                    Text("也可以复核本机的 .whalelist.json 清单").foregroundStyle(.secondary)
                    HStack{
                        Button("选择清单…"){pick(folder:false)}
                        TextField("或输入清单的完整路径",text:Binding(get:{project ? "":path},set:{project=false;path=$0})).accessibilityLabel("清单路径").textFieldStyle(.roundedBorder)
                        Button("检查清单"){inspect()}.disabled(project || path.isEmpty)
                    }
                }
            }
            Spacer(minLength:0)
        }
        .onAppear{if source.fromAnalysis{inspect()}}
        .onDisappear{approval.discard(model)}
        .interactiveDismissDisabled(busy || review)
    }
}
