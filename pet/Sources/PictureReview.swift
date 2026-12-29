import Foundation
import SwiftUI

/// Separate from the network plan. A remote response never holds an approval code.
struct PictureReview:Decodable{
    struct Pair:Decodable,Identifiable,Equatable {
        let path,keep,stamp:String
        let bytes:Int64
        var id:String{path}
    }
    let at,exclusive_bytes,shared_bytes:Int64
    let checked:Int
    let options:[Pair]?
    let confirmation:String?
    let done:[Int]?
    let skips:[String:Int]?
    let stop:String?
    let pending:Bool
    var pairs:[Pair]{options ?? []}
    func verified(for scope:DeepScope,after previous:PictureReview?=nil)->Bool{
        guard scope.valid,(0...70000).contains(checked),pairs.count<=4096,
              Date().timeIntervalSince1970>=Double(at)-1 else{return false}
        let sources=Dictionary(uniqueKeysWithValues:scope.files.map{($0.path,$0.exclusive)})
        let allowed=["png","jpg","jpeg"]
        let all=Set(sources.keys).union(scope.references.map(\.path))
        let names=Set(pairs.map(\.path))
        guard names.count==pairs.count,pairs.allSatisfy({p in
            allowed.contains((p.path as NSString).pathExtension.lowercased()) &&
            (p.keep as NSString).pathExtension.lowercased()==(p.path as NSString).pathExtension.lowercased() &&
            all.contains(p.keep) && !names.contains(p.keep) && sources[p.path]==p.bytes && p.bytes>0 &&
            p.stamp.count==64 && p.stamp.allSatisfy(\.isHexDigit)
        }),pairs.reduce(Int64(0),{GoalMath.add($0,$1.bytes)})==exclusive_bytes else{return false}
        if let previous{
            let ids=done ?? []
            guard previous.at==at,previous.pairs==pairs,confirmation==nil,
                  Set(ids).count==ids.count,ids.allSatisfy({pairs.indices.contains($0)})else{return false}
            return ids.reduce(Int64(0),{GoalMath.add($0,pairs[$1].bytes)})==shared_bytes
        }
        guard shared_bytes==0,done==nil,!pending,Date().timeIntervalSince1970-Double(at)<900 else{return false}
        if pairs.isEmpty{return confirmation==nil}
        let prefix="I1.\(at)."
        guard let c=confirmation,c.hasPrefix(prefix),c.count==prefix.count+64 else{return false}
        return c.dropFirst(prefix.count).allSatisfy(\.isHexDigit)
    }
    func subset(_ ids:Set<String>,scope:DeepScope)->DeepScope?{
        guard !ids.isEmpty,ids.isSubset(of:Set(pairs.map(\.path))) else{return nil}
        let refs=Set(pairs.filter{ids.contains($0.path)}.map(\.keep))
        let result=DeepScope(schema:scope.schema,files:scope.files.filter{ids.contains($0.path)},
            references:(scope.files+scope.references).filter{refs.contains($0.path)})
        return result.valid && result.files.count==ids.count && result.references.count==refs.count ? result:nil
    }
    func matches(_ selected:[Pair])->Bool{
        guard selected.count==pairs.count,Set(selected.map(\.path)).count==selected.count else{return false}
        let old=Dictionary(uniqueKeysWithValues:selected.map{($0.path,$0)})
        return pairs.allSatisfy{old[$0.path]?.keep==$0.keep && old[$0.path]?.bytes==$0.bytes}
    }
    var outcome:String{
        var message="已共享 \((done ?? []).count) / \(pairs.count) 份，原独占 "+WorkStudy.space(shared_bytes)+"。"
        if pending {return message+" 有中断待核实，先保留恢复目录里的文件。"}
        if let stop,!stop.isEmpty{message+=" "+stop+"。"}
        if let skips{
            for reason in skips.keys.sorted(){message+="\n\(skips[reason] ?? 0) 份 · "+reason}
        }
        return message
    }
}

struct PictureReviewPage:View{
    @ObservedObject var model:AppModel
    @ObservedObject var desk:PersonalDesk
    let ink:Color
    let visibleIDs:Set<String>
    let close:()->Void
    @State private var table:PictureReview?
    @State private var scope:DeepScope?
    @State private var task:InspectionTask?
    @State private var selected=Set<String>()
    @State private var stage="正在本机核对相同图片…"
    @State private var note=""
    @State private var generation=0
    @State private var expected:SpaceGoal?
    @State private var volume:String?
    @State private var approval=false
    @State private var applied=false
    private var allowed:Bool{
        model.canAct && !model.manualReviewOutsideCare && !model.objectives.pausesUnattended &&
        !model.objectives.protectFiles && desk.canEdit && desk.selected.isEmpty &&
        !ProcessInfo.processInfo.arguments.contains("--demo")
    }
    private var validRound:Bool{
        allowed && generation==model.safetyGeneration && expected==model.goalMode.session &&
        volume != nil && DiskReading.current()?.volume==volume && desk.big != nil
    }
    private var chosen:[PictureReview.Pair]{
        (table?.pairs ?? []).filter{selected.contains($0.path)}
    }
    private var amount:String{WorkStudy.space(chosen.reduce(0){GoalMath.add($0,$1.bytes)})}
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            HStack{
                Text("相同图片共享存储").font(.title2.bold())
                Spacer()
                if let job=task{
                    Button("停止"){stage="正在停止…";job.stop()}
                }else{Button("完成",action:close).keyboardShortcut(.cancelAction)}
            }
            if task != nil{
                Spacer()
                VStack(spacing:14){
                    ProgressView()
                    Text(stage)
                    Text(model.working ? "停止后会先核实已经共享的文件。":"只在本机核对。共享前会请你确认。").reviewNote()
                }.frame(maxWidth:.infinity)
                Spacer()
            }else{
                if !note.isEmpty{Text(note).fixedSize(horizontal:false,vertical:true).foregroundStyle(ink)}
                if let table,!table.pairs.isEmpty,!applied{
                    Text("保留每一帧和两处路径。修改一份不会影响另一份。副本文件编号会改变，收藏或工具可能需要重新定位。")
                        .font(.callout).fixedSize(horizontal:false,vertical:true)
                    ReviewRow(Text("本次可复核 \(table.pairs.count.formatted()) 份").font(.headline)) {
                        Button("全选"){selected=Set(table.pairs.map(\.path))}.buttonStyle(.link)
                        Button("清空"){selected=[]}.buttonStyle(.link)
                    }
                    ScrollView{
                        LazyVStack(alignment:.leading,spacing:10){
                            ForEach(table.pairs){pair in
                                VStack(alignment:.leading,spacing:6){
                                    Toggle(isOn:Binding(get:{selected.contains(pair.path)},set:{v in
                                        if v{selected.insert(pair.path)}else{selected.remove(pair.path)}
                                    })){
                                        HStack{
                                            Text(verbatim:(pair.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                            Spacer();Text(WorkStudy.space(pair.bytes)).monospacedDigit()
                                        }.fontWeight(.medium)
                                    }
                                    Text(verbatim:"副本　~/"+pair.path+"\n参照　~/"+pair.keep)
                                        .reviewNote(.caption).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                                    Divider()
                                }
                            }
                        }
                    }
                    ReviewRow(Text("已选 \(selected.count) 份 · 最多 "+amount),
                        Button("复核并共享…"){approval=true}.disabled(selected.isEmpty || !allowed).buttonStyle(.borderedProminent))
                }else{Spacer()}
            }
        }.padding(20).frame(width:620,height:min(580,max(390,(NSScreen.main?.visibleFrame.height ?? 780)-130)))
        .tint(ink).interactiveDismissDisabled(task != nil)
        .onAppear{if scope==nil && !applied{begin()}}
        .onDisappear{task?.stop()}
        .onChange(of:model.safetyGeneration){_ in task?.stop()}
        .onChange(of:model.objectives.revision){_ in if model.objectives.pausesUnattended{task?.stop()}}
        .alert("允许改变所选副本的文件编号？",isPresented:$approval){
            Button("取消",role:.cancel){}
            Button("确认共享 \(selected.count) 份"){reviewSelected()}
        }message:{
            Text("预计最多 "+amount+"。保留文件内容、两处路径和独立修改能力。依赖文件编号的收藏可能失效。来源不一致、在用或变化的项目会跳过。可用空间达到目标时停止。")
        }
    }
    private func begin(){
        guard allowed,let report=desk.big,let disk=DiskReading.current(),let id=disk.volume else{
            note="请先完成其他操作并核对本轮保留设置。";return
        }
        let eligible=report.rows.filter{visibleIDs.contains($0.id) && $0.pictureCandidate}
        let input=DeepScope(schema:DeepScope.format,files:eligible.flatMap{$0.members.map(\.file)},references:[])
        guard input.valid else{note="没有可核对的试渲图或序列帧。";return}
        scope=input;generation=model.safetyGeneration;expected=model.goalMode.session;volume=id
        preview(input,selection:nil)
    }
    private func preview(_ input:DeepScope,selection:[PictureReview.Pair]?){
        guard let data=try? JSONEncoder().encode(input),data.count<=24<<20 else{note="清单过大，请缩小复查范围。";return}
        let job=InspectionTask()
        task=job;stage=selection==nil ? "逐份核对内容、权限和使用状态…":"复核所选副本和参照…"
        ForageCLI.shared.picture(data,nil,target:0,job:job){result in
            guard self.task===job else{return}
            self.task=nil
            guard self.validRound,case .success(let p)=result,p.verified(for:input) else{
                self.table=nil;self.note="已停止或核对条件发生变化，没有开始共享。";return
            }
            if let selection{
                guard p.matches(selection) else{self.table=nil;self.note="所选文件或参照已变化，未开始共享。";return}
                self.apply(input,data,p)
            }else if p.pairs.isEmpty{self.note="已检查 \(p.checked) 份，没有发现符合共享条件的副本。"}
            else{self.table=p}
        }
    }
    private func reviewSelected(){
        guard task==nil,validRound,let scope,let small=table?.subset(selected,scope:scope) else{
            note="清单或保护已变化，请重新核对。";return
        }
        preview(small,selection:chosen)
    }
    private func apply(_ input:DeepScope,_ data:Data,_ preview:PictureReview){
        guard validRound,let approval=preview.confirmation,let disk=DiskReading.current(),
            expected?.matches(disk,at:Date()) != false else{note="目标或授权已变化，未开始共享。";return}
        let target=expected?.target ?? min(disk.total,GoalMath.add(disk.free,preview.exclusive_bytes))
        guard target>disk.free else{note="可用空间已达目标。";return}
        let job=InspectionTask()
        task=job;stage="正在共享已确认的副本…";model.working=true
        job.report={v in if self.task===job {self.stage=v.label+" "+(v.count ?? "")}}
        ForageCLI.shared.picture(data,approval,target:target,job:job){result in
            job.report=nil;self.model.working=false;self.applied=true;self.task=nil
            self.table=nil;self.selected=[]
            if case .success(let answer)=result,answer.verified(for:input,after:preview){
                self.note=answer.outcome
            }else{self.note="无法确认完整结果，请复核文件和中断记录。请勿重复操作。"}
            self.desk.pictureChanged(self.note)
            if let current=DiskReading.current(){self.model.diskPulse.record(current)}
        }
    }
}

