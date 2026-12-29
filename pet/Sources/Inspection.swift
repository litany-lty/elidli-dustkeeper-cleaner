import Combine
import SwiftUI

struct InspectionStage {
    var label = "正在准备检查"
    var count: String?
    var workProgress=false
    var step = 0
    var portion:Double?
    init() {}
    init?(_ line:String,deepReview:Bool=false) {
        let tokens = line.split(separator:" ")
        guard tokens.count == 4, tokens[0] == "@inspect",
              let done=Int(tokens[2]),let total=Int(tokens[3]),done>=0,(total>=done || total==0 && ["pickWalk","goalWalk","goalUsage","taskWalk","taskLab","workCheck","workTracks","workProof","legacyRuntime","legacyPlugins","volumeWalk","volumeReferences"].contains(String(tokens[1]))) else { return nil }
        switch tokens[1] {
        case "pickWalk":
            label="整理值得看的文件"
            if done>0{count="已看过 \(done.formatted()) 项"}
        case "taskLab":
            guard total==0,done<=2_000_000 else{return nil}
            label="正在汇总 Codex 临时工作区"
            if done>0{count="已查看 \(done.formatted()) 个条目"}
        case "taskFinish":
            label="复查交付成果与占用状态"
        case "workTracks":
            guard total==0,done<=12288 else{return nil}
            label="正在比对编码流和成片"
            if done>0{count="已检查 "+WorkStudy.space(Int64(done)*1048576)}
        case "workCheck":
            guard total==0,done<=8192 else{return nil}
            if deepReview{
                guard done<500 else{return nil}
                label="核对安装包内容和版本"
                count="正在检查第 \(done+1) 份"
                break
            }
            label="正在核对文件内容和引用"
            if done>0{count="已核对 "+GoalMath.space(Int64(done)*1024*1024)}
        case "taskWalk":
            guard total==0,done<=2_000_000 else{return nil}
            label="正在核对任务、成果与后续活动"
            if done>0{count="已查看 \(done.formatted()) 个条目"}
        case "pictureShare":
            guard total>0,total<=4096 else{return nil}
            label="核对图片共享结果";count="\(done.formatted()) / \(total.formatted()) 份"
        case "twinsProof","twinsClear":
            guard total>0,total<=1000000 else{return nil}
            step=1;label=tokens[1]=="twinsProof" ? "对照暂存副本与保留件":"复核所选暂存副本"
            portion=Double(done)/Double(total)
            count=tokens[1]=="twinsClear" ? "已处理 \(done) / \(total) 份":"已核对 \(done) / \(total) 组"
        case "volumeWalk":
            label="正在盘点本机目录和独占空间"
            if done>0{count="已查看 \(done.formatted()) 个条目"}
        case "volumeCheck":
            step=1;label=deepReview ? "核对保留件、可恢复性和占用状态":"核对分片、依赖和更新记录"
        case "volumeBackup":
            guard total>0,total<=64 else{return nil}
            step=1;label="逐份比对回退包与保留的应用"
            portion=Double(done)/Double(total);count="已检查 \(done) / \(total) 个压缩包"
        case "volumeCompare":
            step=2;label="逐份核实内容相同的大文件"
            if total>0{portion=Double(done)/Double(total);count="已比对 \(done.formatted()) / \(total.formatted()) 组大小"}
        case "volumeReferences":
            guard total==0,done<=600000 else{return nil}
            step=2;label="核对工作副本的用途和引用"
            if done>0{count="已复核 \(done.formatted()) 个工作区条目"}
        case "volumeFinish":
            step=3;label="复核磁盘余量和目录占用"
        case "legacyRuntime","legacyPlugins":
            step=tokens[1]=="legacyRuntime" ? 1 : 2
            label=step==1 ? "对照当前构建、运行版本与回退包":"对照已安装的开发工具和旧插件"
            if total>0 {portion=Double(done)/Double(total);count="已核对 \(done) / \(total) 组"}
        case "renderReview":
            label="交叉核对生成日志、剪辑表与原帧"
            if total>0{portion=Double(done)/Double(total);count="\(done) / \(total) 份记录"}
        case "renderTrim":
            label="仅清理已选渲染帧"
            if total>0{portion=Double(done)/Double(total);count="\(done.formatted()) / \(total.formatted()) 张"}
        case "goalUsage":
            label="统计工作区的占用与近期变化"
            if done>0{count="已看过 \(done.formatted()) 项"}
        case "goalOverview": label="核对智能扫描里的创作文件"
        case "workProof":
            label="核对索引、共享占用与工作文件"
            guard total==0,done<=610000 else{return nil}
            if done>0{count="已看过 \(done.formatted()) 项"}
        case "workStream":
            label="从保留视频逐字节核对裸流"
            if total>0{portion=Double(done)/Double(total);count="已核对 \(done) / \(total) 份"}
        case "workClear":
            workProgress=true
            label="仅处理已确认的文件"
            if total>0{portion=Double(done)/Double(total);count="已处理 \(done) / \(total) 个文件"}
        case "goalWalk":
            step=1
            label="查找同项目工作副本"
            if done>0{count="已核对 \(done.formatted()) 个条目"}
        case "goalCompare":
            step=2
            label="逐份核对完整内容"
            if total>0{portion=Double(done)/Double(total);count="已核对 \(done) / \(total) 组"}
        case "goalEvidence": step=3;label="比对重复帧与压缩包内的文件"
        case "goalFinish": step=3;label="复查使用情况与可用空间"
        case "goalApply":
            step=2
            label="复核原件并共享工作副本"
            if total>0{portion=Double(done)/Double(total);count="已复核 \(done) / \(total) 份"}
        case "inventory": label="正在核对缓存和项目目录"
        case "inventoryFiles": step=1; label="正在汇总大文件与渲染工程"
        case "inventoryWeb": step=2; label="正在核对网页缓存与观察记录"
        case "index": label="正在查找保留件和核对占用"
        case "stored":
            label="正在比对暂存文件"
            step=1
            if total > 0 {portion=Double(done)/Double(total)}
            count="已核对 \(done) / \(total) 组"
        case "temporary":
            label="正在核对临时工作目录"
            step=2
            if total > 0 { count="已核对 \(done) 组暂存" }
        case "evidence": step=3; label="正在比对安装版本和重复内容"
        case "depth": step=3; label="正在复核用途、依赖和回退需要"
        case "caches": step=4; label="正在核对应用缓存和编译缓存"
        case "finish": step=5; label="正在复查保留件和可用空间"
        default: return nil
        }
    }
}

// Each instance owns one process. Read-only checks may discard callbacks.
// Mutations keep their receipt callback. Only their own child gets a stop request.
final class InspectionTask {
    private let deepReview:Bool
    init(deepReview:Bool=false){self.deepReview=deepReview}
    private let lock=NSLock()
    private var cancelled=false
    private var process:Process?
    var report: ((InspectionStage)->Void)?
    let began=Date()
    func start(_ p:Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else {throw CancellationError()}
        try p.run()
        process=p
    }
    func stop() {
        lock.lock()
        defer {lock.unlock()}
        cancelled=true
        if let p=process,p.isRunning {p.terminate()}
    }
    func read(_ stream:FileHandle) {
        var buffer=Data()
        while true {
            let data=stream.availableData
            if data.isEmpty {return}
            buffer.append(data)
            while let newline=buffer.firstIndex(of:10) {
                let line=String(decoding:buffer[..<newline],as:UTF8.self)
                buffer.removeSubrange(...newline)
                if let stage=InspectionStage(line,deepReview:deepReview) {
                    DispatchQueue.main.async { [weak self] in self?.report?(stage) }
                }
            }
            if buffer.count>1024 {buffer.removeAll()}
        }
    }
}

extension AppModel {
    func inspect<T:Decodable>(_ command:String,budget:String,options:[String] = [],as type:T.Type,done:@escaping(Result<T,Error>)->Void) {
        let task=InspectionTask()
        inspectionTask=task
        inspection=InspectionStage()
        task.report={ [weak self,weak task] stage in
            guard let task,let self,self.inspectionTask === task else {return}
            self.inspection=stage
        }
        ForageCLI.shared.inspect(command,budget:budget,options:options,task:task,as:type) { [weak self] result in
            guard let self,self.inspectionTask === task else {return}
            self.inspectionTask=nil
            done(result)
        }
    }
    func applyCaches(_ ids:[String],target:Int64,work:AgentWork,done:@escaping(Result<CareResult,Error>)->Void) {
        let task=InspectionTask()
        cacheStopping=false
        cacheTask=task
        let options=["--ids",ids.joined(separator:","),"--target-bytes",String(target),"--confirm"]
        ForageCLI.shared.inspect("care-apply",budget:"90s",options:options,task:task,as:CareResult.self) { [weak self] result in
            guard let self,self.cacheTask === task else{return}
            self.cacheTask=nil
            self.cacheStopping=false
            let phase=AgentSubject.cacheOutcome(result,items:ids,limit:target)
            self.agent.record(work,phase)
            if phase == .unknown,case .success=result {
                done(.failure(CLIError(error:"回执与核对清单不符。")))
            }else{done(result)}
        }
    }

    func stopCaches(){
        guard let task=cacheTask,!cacheStopping else{return}
        cacheStopping=true
        task.stop()
    }

    func cancelInspection() {
        guard let task=inspectionTask, goalMode.phase == .checking || spaceChecking ||
              care.phase == .checking || care.phase == .checkingAgain || disk.phase == .scanning else {return}
        inspectionTask=nil
        objectives.cancelScan()
        task.stop()
        let message=(care.phase == .checkingAgain ? GoalInterruption.followUp : .inspection).message
        pet?.chat.inspectionFinished(message)
        if goalMode.phase == .checking {
            goalMode.phase = .idle
            goalMode.failure = message
            goalMode.selection = []
        } else if disk.phase == .scanning {
            disk=DiskInspection(error:message)
        } else if spaceChecking {
            spaceChecking=false
            spaceReviewError=message
        } else {
            care.phase = .idle
            care.picks=[]
            if let failure=care.failure,message==GoalInterruption.followUp.message {
                care.failure=failure+" "+message
            }else{care.failure=message}
        }
        onChange?()
    }
}

struct InspectionView:View {
    @ObservedObject var model:AppModel
    @Environment(\.colorScheme) private var colorScheme
    private var ink:Color {colorScheme == .dark ? .mint : Color(red:0.02,green:0.41,blue:0.46)}
    private var stages:[String] {
        if model.disk.phase == .scanning {return ["目录","大文件","网页缓存","复查"]}
        let main=["查找保留件","暂存","临时目录","用途与副本"]
        return model.spaceChecking ? main : main + ["应用缓存","复查"]
    }
    var body:some View {
        let stage = model.inspection
        let current = min(stage.step, stages.count-1)
        let start = model.inspectionTask?.began ?? Date()
        VStack(spacing:0) {
            ZStack {
                Circle().fill(ink.opacity(0.08)).frame(width:108,height:108)
                if let sprite=model.pet?.stage.lib.frames(for:"think").first {
                    Image(decorative:sprite,scale:1).resizable().scaledToFit().frame(width:96,height:96)
                } else {
                    Image(systemName:"magnifyingglass").font(.largeTitle).foregroundStyle(ink)
                }
            }.padding(.bottom,16)
            Text(stage.label).font(.system(size:19,weight:.semibold,design:.rounded))
            TimelineView(.periodic(from:.now,by:1)) { tick in
                Text([stage.count,"已用 \(max(0,Int(tick.date.timeIntervalSince(start)))) 秒"].compactMap{$0}.joined(separator:" · "))
                    .monospacedDigit().foregroundStyle(.secondary)
            }.padding(.top,7)
            HStack(spacing:6) {
                ForEach(stages.indices,id:\.self) { i in
                    VStack(spacing:8) {
                        Capsule().fill(ink.opacity(0.13)).frame(height:5)
                            .overlay(alignment:.leading) {
                                GeometryReader { bar in
                                    let part = i < current ? 1.0 : i == current ? (stage.portion ?? 1.0) : 0.0
                                    Capsule().fill(ink.opacity(i == current && stage.portion == nil ? 0.62 : 1))
                                        .frame(width:bar.size.width*part)
                                }
                            }
                        Text(stages[i]).font(.callout).lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(i == current ? ink : .secondary)
                    }.frame(maxWidth:.infinity)
                }
            }.frame(maxWidth:490).padding(.vertical,28)
            .accessibilityElement(children:.ignore).accessibilityLabel("当前阶段，"+stage.label)
            HStack(spacing:12) {
                Button("停止检查") {model.cancelInspection()}
                Button("后台继续") {model.onBackgroundInspection?()}.buttonStyle(.borderedProminent).tint(ink)
            }.controlSize(.large)
            Label("只读检查，不会清理文件",systemImage:"lock").reviewNote().padding(.top,14)
        }.padding(.horizontal,26).frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}
extension CarePlan {
    var coverageHint:String? {
        switch (report.limited,web?.limited == true) {
        case (false,false):return nil
        case (false,true):return "网页缓存仅查到部分"
        case (true,false):return "暂存或临时目录未查全"
        case (true,true):return "暂存、临时目录或网页缓存未查全"
        }
    }
}

/// A foreground investigation owns the disk reservation, child, progress
/// channel and visible snapshot as a unit. Only a mutation retains its UI
/// owner through completion so that closing a sheet cannot lose a receipt.
class AgentInventory<Report:Decodable>:ObservableObject {
    @Published private(set) var report:Report?
    @Published private(set) var stage=InspectionStage()
    @Published private(set) var stopping=false
    @Published var problem:String?
    @Published private var current:InspectionTask?
    private var access:AnyCancellable?
    var busy:Bool {current != nil}
    var generation:Int?
    private(set) var mount:String?
    private(set) var storing=false
    func clear(_ message:String?=nil){
        guard !storing else{return}
        current?.stop()
        current=nil
        access=nil
        stopping=false
        report=nil
        problem=message
        generation=nil
        mount=nil
    }
    func cancel(){
        guard let current,!stopping else{return}
        stopping=true
        current.stop()
    }
    deinit{if !storing {current?.stop()}}

    func run<T:Decodable>(_ model:AppModel,_ command:String,budget:String,options:[String],
                          storing:Bool=false,receive:@escaping(Result<T,Error>,Bool)->Void) {
        guard !busy,let lease=model.reserveInspection(cancel:{[weak self] in self?.cancel()}) else{return}
        access=lease
        self.storing=storing
        stage=InspectionStage()
        if storing {model.working=true;stage.label="正在重新核对暂存清单"}
        let task=InspectionTask()
        current=task
        task.report={ [weak self,weak task] step in
            guard let self,let task,self.current===task else{return}
            self.stage=step
        }
        ForageCLI.shared.inspect(command,budget:budget,options:options,task:task,as:T.self){[weak self,weak model] result in
            guard let self,self.current===task else{return}
            let stopped=self.stopping
            self.stopping=false
            self.current=nil
            self.storing=false
            self.access=nil
            if storing {model?.working=false}
            receive(result,stopped)
        }
    }

    func discover(_ model:AppModel,_ command:String,volume:String,budget:String,options:[String],
                  cancelled:String,invalid:String,failed:String,
                  validate:@escaping(Report)->Bool,refresh:@escaping()->Void){
        generation=model.safetyGeneration
        mount=volume
        report=nil
        problem=nil
        run(model,command,budget:budget,options:options){[weak self] (answer:Result<Report,Error>,stopped) in
            guard let self else{return}
            if stopped{return self.clear(cancelled)}
            switch answer {
            case .success(let value) where validate(value):self.report=value;refresh()
            case .success:self.clear(invalid)
            case .failure:self.clear(failed)
            }
        }
    }
}
