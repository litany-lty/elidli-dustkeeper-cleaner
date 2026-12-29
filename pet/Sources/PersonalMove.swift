import Foundation
import Darwin

// The default operation parks files locally. No purge, cross-volume
// fallback, recursive move, or automatic enrollment is available here.
struct PersonalMove {
    typealias Transfer=(URL)throws->URL?
    let home:URL
    let transfer:Transfer?
    init(home:URL=URL(fileURLWithPath:NSHomeDirectory()),transfer:Transfer?=nil){
        // Resolve only the supplied home, as the local inventory does.
        // Every path below it still rejects symlinks.
        var buffer=[CChar](repeating:0,count:Int(PATH_MAX))
        if let resolved=realpath(home.path,&buffer){
            self.home=URL(fileURLWithPath:String(cString:resolved),isDirectory:true)
        }else{self.home=home}
        self.transfer=transfer
    }
    struct Return {
        let source:PersonalFile
        let trash:URL
        let change:Int64
    }
    struct Result {
        var permanent=false
        var moved=[PersonalFile]()
        var backups=[Return]()
        var skipped=0
        var stopped=false
        var message:String{
            if permanent{
                let total=moved.reduce(Int64(0)){GoalMath.add($0,$1.exclusive)}
                return "已永久清理 \(moved.count) 份，原独占 "+WorkStudy.space(total)+"。"+(skipped>0 ? "另有 \(skipped) 份变化、在用或无法处理，已跳过。":"")+(stopped ? "已停止后续处理。":"")
            }
            var s=moved.isEmpty ? "没有移动文件。":"已暂存 \(moved.count) 份，仍占用磁盘空间。"
            if skipped>0{s+=" \(skipped) 份已变化、在用或无法移动，留在原处。"}
            if backups.count<moved.count{s+=" 有文件无法核实，请查看暂存记录。"}
            if stopped{s+=" 已停止后续操作。"}
            return s
        }
    }
    static func time(_ t:timespec)->Int64{Int64(t.tv_sec)&*1_000_000_000 &+ Int64(t.tv_nsec)}
    func verified(_ f:PersonalFile)->Bool{
        guard f.valid,let fd=try? ArchiveFS.fd(home.path+"/"+f.directory) else{return false}
        defer{close(fd)}
        guard let folder=try? ArchiveID.descriptor(fd),folder.ino==f.parent,folder.dev==f.device,folder.owner==getuid(),
              let entry=try? ArchiveID.at(fd,f.name) else{return false}
        return entry.birth==f.born && f.reviewFile.matches(entry)
    }
    func apply(_ approved:[PersonalGroup],fresh:PersonalList,permanent:Bool=false,allowed:()->Bool,step:(Int)->Void)->Result{
        var result=Result(permanent:permanent)
        let selected=approved.flatMap(\.members)
        guard !selected.isEmpty,selected.count<=24000,Set(selected.map(\.inode)).count==selected.count,
              fresh.valid,fresh.activity,approved.allSatisfy(\.valid) else{result.skipped=selected.count;return result}
        var index=[String:(PersonalFile,String,String)]()
        for g in fresh.rows{for f in g.members{index[f.path]=(f,g.kind,g.peer)}}
        var done=0
        for group in approved{
            for item in group.members{
                guard allowed() else {result.stopped=true;return result}
                defer {done+=1;if done%8==0 || done==selected.count{step(done)}}
                guard item.available,let (now,kind,peer)=index[item.path],item.matches(now),now.available,
                      group.kind==kind,group.peer==peer,verified(item) else{result.skipped+=1;continue}
                do{
                    if let backup=try item.reviewFile.transfer(home:home.path,mode:permanent ? .permanent:.stage,
                                                              trash:transfer,birth:item.born,allowed:allowed) {
                        result.backups.append(Return(source:item,trash:backup.destination,change:backup.moved.changed))
                    }
                    result.moved.append(item)
                }catch is CancellationError{
                    result.stopped=true
                    result.skipped+=selected.count-done
                    return result
                }catch{result.skipped+=1}
            }
        }
        return result
    }
    func putBack(_ r:Return,authorized:()->Bool={true})->PersonalFile?{
        let f=r.source
        guard f.valid,let fd=try? ArchiveFS.fd(r.trash.deletingLastPathComponent().path) else{return nil}
        defer{close(fd)}
        guard let id=try? ArchiveID.at(fd,r.trash.lastPathComponent),id.owner==getuid(),
              id.birth==f.born,id.changed==r.change else{return nil}
        let backup=ReviewSelection.Return(file:f.reviewFile,destination:r.trash,moved:id)
        guard let restored=backup.restoredIdentity(home:home.path,allowed:PersonalFile.allowed,authorized:authorized) else{return nil}
        return PersonalFile(path:f.path,device:f.device,inode:f.inode,parent:f.parent,size:f.size,exclusive:f.exclusive,
                            changed:restored.changed,modified:f.modified,born:f.born,days:f.days,quiet:f.quiet,block:"")
    }
}

extension PersonalFile {
    var reviewFile:ReviewFile {
        ReviewFile(path:path,device:device,inode:inode,parent:parent,size:size,exclusive:exclusive,
                   changed:changed,modified:modified)
    }
}

/// Every local selection is checked on the main thread, then a fresh
/// inventory and the live cancellation gate accompany it to the worker.
final class AgentTransfer {
    private let task=InspectionTask()
    private let stop=BlockOperation()
    func cancel(){stop.cancel();task.stop()}

    func run<R>(_ model:AppModel,_ work:AgentWork,load:(InspectionTask,@escaping(Result<R,Error>)->Void)->Void,
                validate:@escaping(R)->Bool,move:@escaping(R,()->Bool,(Int)->Void)->PersonalMove.Result,
                progress:@escaping(Int)->Void,finish:@escaping(PersonalMove.Result?,Bool)->Void){
        let generation=model.safetyGeneration,held=model.objectives.held
        load(task){[self] result in
            guard !stop.isCancelled,case .success(let list)=result,validate(list) else{
                model.agent.record(work,.preserved)
                return finish(nil,stop.isCancelled)
            }
            DispatchQueue.global(qos:.userInitiated).async{ [self] in
                let receipt=move(list,{
                    !stop.isCancelled && DispatchQueue.main.sync{
                        model.safetyGeneration==generation && !model.objectives.protectFiles &&
                            model.objectives.held==held && !self.stop.isCancelled
                    }
                }){count in DispatchQueue.main.async{progress(count)}}
                DispatchQueue.main.async{
                    let outcome:AgentWork.Phase
                    if receipt.moved.isEmpty {outcome = .preserved}
                    else if receipt.stopped || receipt.skipped>0 {outcome = .partial}
                    else {outcome = receipt.permanent || receipt.moved.count != receipt.backups.count ? .reported:.verified}
                    model.agent.record(work,outcome)
                    finish(receipt,receipt.stopped)
                }
            }
        }
    }
}

extension AppModel {
    /// A native restore click can only spend its own backup records. No
    /// delayed operation can use a new selection or replace an existing file.
    func recover<T,R>(_ items:[T],paths:[String],start:()->Bool,
                      restore:@escaping(T,()->Bool)->R?,done:@escaping([T],[R])->Void) {
        guard !items.isEmpty,items.count==paths.count,Set(paths).count==items.count else{return}
        let key=AgentSubject(.restore,.restore,paths)
        let version=safetyGeneration,held=objectives.held
        guard let ticket=agent.preview(key) else{return}
        agent.commit(ticket,for:key,valid:{self.canAct && !self.objectives.denyFiles(paths)}){work in
            guard start() else{return agent.record(work,.preserved)}
            DispatchQueue.global(qos:.userInitiated).async{ [self] in
                let approved={
                    DispatchQueue.main.sync {
                        version==self.safetyGeneration && !self.objectives.protectFiles && self.objectives.held==held
                    }
                }
                var failed=[T](),success=[R]()
                for item in items {
                    if let file=restore(item,approved){success.append(file)}else{failed.append(item)}
                }
                DispatchQueue.main.async{[failed,success] in
                    self.agent.record(work,failed.isEmpty ? .verified:success.isEmpty ? .unknown:.partial)
                    done(failed,success)
                }
            }
        }
    }
}
