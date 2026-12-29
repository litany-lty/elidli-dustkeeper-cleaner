import AppKit
import SwiftUI

// A target is a fixed free-space reading, never a recurring grant or a
// moving "free another X" request. No action tickets persist.
struct SpaceGoal: Codable, Equatable {
    let began:Date
    let baseline:Int64
    let target:Int64
    let incremental:Bool
    var volume:String?
    var capacity:Int64?
    var percent:Int?
    func matches(_ r:DiskReading,at now:Date)->Bool{
        guard valid(at:now,total:r.total),capacity==nil || capacity==r.total,
              volume==nil || volume==r.volume else{return false}
        if let percent{return !incremental && GoalMath.required(r.total,percent)==target}
        return true
    }
    static let key="localFreeSpaceGoal.v1"
    static let lifetime:TimeInterval = 7*86400

    init?(_ goal: CareGoal, free:Int64, total:Int64, at now:Date) {
        guard free>=0,free<=total,goal != .explore else {return nil}
        let value=goal.target(free:free)
        guard value>0,value<=total else {return nil}
        if case .gain(let n)=goal {
            guard n>0,n<=total-free else {return nil}
            incremental=true
        } else {incremental=false}
        began=now;baseline=free;target=value;capacity=total
    }
    var request: CareGoal {incremental ? .gain(target-baseline):.floor(target)}
    func gap(_ current:Int64)->Int64 {max(0,target-max(current,0))}
    // A live volume change includes writes by other programs. It is
    // deliberately separate from the receipt's attributed work.
    func movement(_ current:Int64)->String? {
        guard current>=0,baseline>=0 else {return nil}
        let difference=current-baseline
        guard abs(difference)>=1_000_000 else{return nil}
        return (difference<0 ? "比开始时少 ":"比开始时多 ")+Fmt.bytes(abs(difference))
    }
    func progress(_ current:Int64)->Double {
        if current>=target{return 1}
        let origin=incremental ? baseline : 0
        return max(0,min(1,Double(max(current,0)-origin)/Double(max(1,target-origin))))
    }
    func valid(at now:Date,total:Int64)->Bool {
        baseline>=0 && baseline<=total && target>0 && target<=total && (!incremental || target>baseline) &&
        (0..<Self.lifetime).contains(now.timeIntervalSince(began))
    }
    static func load(defaults: UserDefaults = .standard,reading:DiskReading? = DiskReading.current())->SpaceGoal? {
        guard let reading,let data=defaults.data(forKey:key),
              let goal=try? JSONDecoder().decode(SpaceGoal.self,from:data),goal.matches(reading,at:reading.date) else {return nil}
        return goal
    }
    static func save(_ value: SpaceGoal?,defaults:UserDefaults = .standard) {
        if let value,let data=try? JSONEncoder().encode(value){defaults.set(data,forKey:key)}
        else{defaults.removeObject(forKey:key)}
    }
}

struct SharedWorkCopy: Decodable,Identifiable,Hashable {
    let id:String
    let path:String
    let keep:String
    let project:String
    let kind:String
    let bytes:Int64
    let days:Int
    let delivered:Bool
    let in_overview:Bool
    var revision:String?=nil
    var manual_only:Bool?=nil
    var requiresPick:Bool{manual_only==true || ["数值工作副本","三维工作副本","光照工作副本","内嵌网页副本","离线包副本"].contains(kind)}
    var label:String{
        guard requiresPick,let range=path.range(of:"/work/") else{return name}
        return String(path[range.upperBound...])
    }
    func samePair(_ prior:SharedWorkCopy)->Bool {
        guard !requiresPick,!prior.requiresPick,let revision,!revision.isEmpty,revision==prior.revision else{return false}
        return path==prior.path && keep==prior.keep && bytes==prior.bytes && kind==prior.kind &&
            project==prior.project && delivered==prior.delivered
    }
    var dish:WhaleDish {
        switch kind{
        case "数值工作副本","三维工作副本":return .sushi
        case "内嵌网页副本","离线预览":return .sandwich
        case "离线包副本":return .croissant
        case "光照工作副本","图像副本":return .cake
        default:return .popcorn
        }
    }
    var name:String {(path as NSString).lastPathComponent}
    func matches(_ s:String)->Bool {
        s.isEmpty || [project,path,keep,kind,dish.name].contains{$0.localizedCaseInsensitiveContains(s)}
    }
}
struct FrameEvidence:Decodable {
    let count:Int
    let nearby:Int
    let matching:Int
    let extra:Int64
    let complete:Bool
    let note:String?
    var line:String {
        var parts=["\(count) 帧"]
        if matching>0 {parts.append("\(matching) 帧有相同内容")}
        if nearby>0 {parts.append("附近有 \(nearby) 个视频")}
        if !complete {parts.append("部分未核实")}
        return parts.joined(separator:" · ")
    }
}

struct GoalFinding:Decodable {
    var frames:FrameEvidence?=nil
    var usage:String?=nil
    let path:String
    let bytes:Int64
    let counterpart:String?
    let idle_days:Int
}
struct GoalBucket:Decodable,Identifiable {
    let kind:String
    let reason:String
    let count:Int
    let bytes:Int64
    let files:[GoalFinding]
    var id:String {kind}
    var detail:String {
        let frames=files.compactMap(\.frames)
        guard !frames.isEmpty else{return reason}
        let count=frames.reduce(0){$0+$1.count}
        let duplicates=frames.reduce(Int64(0)){$0+$1.extra}
        let partial=frames.count != files.count || frames.contains{!$0.complete}
        let done=frames.filter(\.complete).count
        let lead="\(count.formatted()) 帧" + (partial ? "，已核实 \(done)/\(frames.count) 组。":"。")
        if duplicates>0 {return lead+"已核实的重复画面占 "+Fmt.bytes(duplicates)+"。帧号可能用于剪辑，不计入可省空间。"}
        return lead+reason
    }
}
struct ScopeReason:Decodable,Identifiable {
    let code,reason:String
    let count:Int
    var id:String {code}
}
struct CopyObservation:Decodable,Identifiable {
    let code,reason:String
    let count:Int
    let bytes:Int64
    var id:String{code}
}
struct GoalAnalysis:Decodable {
    var observations:[CopyObservation]?=nil
    // The source contains aggregate counts only. An observation is never
    // converted to a row, a saving estimate, or an action selector.
    var observationLabel:String? {
        guard let rows=observations,!rows.isEmpty,sound else{return nil}
        let count=rows.reduce(0){$0+$1.count}
        let bytes=rows.reduce(Int64(0)){$0+$1.bytes}
        return "暂留 \(count.formatted()) 份相同副本 · \(Fmt.bytes(bytes))，未计入可省空间"
    }
    var incompatibleNote:String? {
        guard let rows=observations,sound else{return nil}
        let origins=rows.first{$0.code=="origin"}?.count ?? 0
        let dates=rows.first{$0.code=="dates"}?.count ?? 0
        guard origins+dates>0 else{return nil}
        let field=origins==0 ? "时间":dates==0 ? "来源":"来源或时间"
        return "\(origins+dates) 份副本共享后无法保留原来的\(field)信息，已保留。文件变化后再判断。"
    }
    var scope:[ScopeReason]?=nil
    var cache_estimate:Int64?=nil
    let free_bytes:Int64
    let expires_at:Date
    let choices:[SharedWorkCopy]
    let overview:[GoalBucket]
    let overview_bytes:Int64
    let overview_savings:Int64
    let saving_bytes:Int64
    let visited:Int
    let compared:Int
    let limited:Bool
    let overview_limited:Bool
    let pending:Bool
    let blocked:String?
    var sound:Bool {
        if let notes=observations {
            guard notes.count<=17,Set(notes.map(\.id)).count==notes.count,
                  notes.allSatisfy({!$0.code.isEmpty && $0.code.utf8.count<48 && !$0.reason.isEmpty &&
                      $0.reason.utf8.count<=300 && (1...90000).contains($0.count) &&
                      $0.bytes>0 && $0.bytes<=Int64($0.count)*(9<<30)}),
                  notes.reduce(choices.count,{$0+$1.count})<=90000 else{return false}
        }
        guard (cache_estimate ?? 0)>=0,saving_bytes>=0,choices.count<=4096,Set(choices.map(\.id)).count==choices.count,
              Set(choices.map(\.path)).count==choices.count else {return false}
        var sum:Int64=0
        let targets=Set(choices.map(\.path))
        for c in choices {
            guard c.id.hasPrefix("G1."),c.id.count<=136,!c.id.contains(","),!targets.contains(c.keep),
                  c.days>=3,c.bytes>0,c.bytes<(9<<30) else{return false}
            sum+=c.bytes
        }
        return sum==saving_bytes
    }
    func valid(at now:Date)->Bool {
        blocked==nil && !pending && now<expires_at && expires_at.timeIntervalSince(now)<=1801
    }
}
struct GoalReceipt:Decodable {
    let before_bytes:Int64
    var after_bytes:Int64?
    func resampled(from start:DiskReading?,to end:DiskReading?)->Self{
        // Use the later reading even if it is lower. Never select the
        // larger number or add verified bytes to the observed free space.
        var copy=self
        copy.after_bytes=nil
        guard let start,let end,let mount=start.volume,!mount.isEmpty,end.volume==mount,
              start.total>0,end.total==start.total,start.date<=end.date,
              end.date.timeIntervalSince(start.date)<=720,before_bytes>=0,before_bytes<=start.total,
              end.free>=0,end.free<=end.total else{return copy}
        copy.after_bytes=end.free
        return copy
    }
    let target_bytes:Int64
    let shared_bytes:Int64
    let done:[String]
    let skipped:[Skip]
    let pending:Bool
    let pending_id:String?
    let stopped:Int
    let reason:String?
    struct Skip:Decodable{let id:String;let why:String}
    var summary:String {
        let verified="已共享 \(done.count) 份，原独占 \(Fmt.bytes(shared_bytes))"
        let net=after_bytes.map{Fmt.diskChange($0-before_bytes)} ?? " · 最终空间未核实"
        return verified+net
    }
    var status:String {
        var parts=[String]()
        if !skipped.isEmpty{parts.append("跳过 \(skipped.count) 份")}
        if stopped>0 {
            if !pending && (reason=="复核时已达到目标，已停止共享" || reason=="开始时已达标，没有处理文件") {parts.append("达标后保留 \(stopped) 份")}
            else{parts.append("未完成 \(stopped) 份")}
        }
        if let reason,!reason.isEmpty,!(stopped>0 && reason=="复核时已达到目标，已停止共享"){parts.append(reason)}
        return parts.joined(separator:" · ")
    }
}


// Capacity is scoped to what the person can actually see. A selection can
// cover less than one filtered page, and a batch can cover less than the list.
struct GoalProjection {
    let shown:Int64
    let picked:Int64
    let pickedCount:Int
    let scopeCount:Int
    let narrowed:Bool
    let gap:Int64?
    let cache:Int64
    let emptyPlan:Bool
    init(rows:[SharedWorkCopy], selection:Set<String>, plan:GoalAnalysis,gap:Int64?,filtered:Bool) {
        scopeCount=rows.count
        shown=rows.reduce(0){$0+$1.bytes}
        let chosen=rows.filter{selection.contains($0.id)}
        pickedCount=chosen.count
        picked=chosen.reduce(0){$0+$1.bytes}
        emptyPlan=plan.choices.isEmpty
        narrowed=filtered
        self.gap=gap
        cache=plan.cache_estimate ?? 0
    }
    var amount:Int64 {pickedCount>0 ? picked:shown}
    var remaining:Int64? {gap.map{max(0,$0-amount)}}
    var title:String {
        if gap==0 {return "已达标，剩下的先留着"}
        if emptyPlan {return "未找到可共享的工作副本"}
        if scopeCount==0 {return "当前筛选没有匹配的副本"}
        if pickedCount>0 {return "已选副本最多可省 "+Fmt.bytes(picked)}
        return (narrowed ? "筛选结果最多可省 ":"全部副本最多可省 ")+Fmt.bytes(shown)
    }
    var hint:String {
        if gap==0 {return "我会停止选取，不再处理文件。"}
        if scopeCount==0 && !emptyPlan {return "没有选中任何文件。换个关键词，或清除筛选后再试。"}
        var parts=[String]()
        if let remaining {
            if remaining>0 {
                parts.append((pickedCount>0 ? "按已选估算还差 ":"按占用估算还差 ")+Fmt.bytes(remaining)+"。")
            } else if pickedCount>0 {parts.append("按已选估算可以达标。以实际可用空间为准，够用就停。")}
        } else {parts.append("这里只估算，设置目标后可按缺口选取。")}
        if pickedCount==GoalState.maxBatch {
            parts.append("本轮已选满 \(GoalState.maxBatch) 份。处理后可再查剩下的。")
        } else if pickedCount==0 && scopeCount>GoalState.maxBatch {
            parts.append("每轮最多选 \(GoalState.maxBatch) 份。")
        }
        if (remaining ?? 0)>0 && pickedCount<GoalState.maxBatch {
            if narrowed {parts.append("可清除筛选再选。")}
            else if cache>0 {parts.append("另有 "+Fmt.bytes(cache)+" 缓存可单独核对。")}
            else {parts.append("可再看缓存和大文件。")}
        }
        if parts.isEmpty {return "保留两个路径，两份都能单独编辑。只处理你确认的副本。"}
        return parts.joined()
    }
}

struct GoalState {
    enum Phase {case idle,checking,reviewing,sharing,stopping}
    var phase=Phase.idle
    var session:SpaceGoal?=SpaceGoal.load()
    var plan:GoalAnalysis?
    var selection=Set<String>()
    var selectionNote:String?
    mutating func recheck(_ draft:[SharedWorkCopy],at now:Date,reading:DiskReading?,samePlan:Bool=false){
        selection=[]
        selectionNote=nil
        guard !draft.isEmpty else{return}
        guard let reading else{selectionNote="读不到当前余量，已撤销勾选。";return}
        if let session {
            guard session.matches(reading,at:now),session.gap(reading.free)>0 else{
                selectionNote="目标已满足或已过期，原勾选已清空。"
                return
            }
        }
        guard let plan,plan.sound,plan.valid(at:now) else{selectionNote="原清单已失效，等待重新核验。";return}
        let byPath=Dictionary(uniqueKeysWithValues:plan.choices.map{($0.path,$0)})
        for old in draft {
            guard let item=byPath[old.path],!old.requiresPick,!item.requiresPick,(samePlan && item.id==old.id) || item.samePair(old) else{continue}
            selection.insert(item.id)
        }
        let dropped=draft.count-selection.count
        selectionNote="保留 \(selection.count) 份勾选"+(dropped==0 ? "。":"，\(dropped) 份已变化、未再核实或需重新手选。")+"执行前仍需确认。"
    }
    var failure:String?
    var receipt:GoalReceipt?
    var processed:[SharedWorkCopy]=[]
    var latest:Date?
    var canStop:Bool {phase == .checking || phase == .sharing}
    var applying:Bool {phase == .sharing || phase == .stopping}
    static let maxBatch=768

    var selected:[SharedWorkCopy] {(plan?.choices ?? []).filter{selection.contains($0.id)}}
    var selectedBytes:Int64 {selected.reduce(0){$0+$1.bytes}}
    mutating func resetTarget(_ value:SpaceGoal?) {
        session=value
        selectionNote=nil
        if value==nil {processed=[];receipt=nil;plan=nil;latest=nil}
        selection=[]
        failure=nil
        SpaceGoal.save(value)
    }
    func candidates(at now:Date,reading:DiskReading?)->[SharedWorkCopy] {
        guard let reading,let goal=session,goal.matches(reading,at:now),
              goal.gap(reading.free)>0,plan?.valid(at:now)==true,
              phase == .idle,!selection.isEmpty,selection.count<=Self.maxBatch else{return []}
        let items=selected
        return items.count==selection.count ? items:[]
    }

    mutating func restrictSelection(to visible:[SharedWorkCopy]) {
        guard phase == .idle && !selection.isEmpty else{return}
        selection.formIntersection(visible.map(\.id))
    }

    // The last serving should be the smallest that covers the remaining
    // gap. Prefer a delivery witness when two choices cost the same.
    static func recommend(_ choices:[SharedWorkCopy],gap:Int64)->Set<String> {
        guard gap>0 else{return []}
        var picked=Set<String>()
        let ordered=choices.filter{!$0.requiresPick}.sorted{
            if $0.bytes != $1.bytes{return $0.bytes>$1.bytes}
            if $0.delivered != $1.delivered{return $0.delivered}
            return $0.path<$1.path
        }
        var left=gap
        for (i,file) in ordered.enumerated() {
            if picked.count==maxBatch {break}
            if file.bytes>=left {
                let best=ordered[i...].prefix(while:{$0.bytes>=left}).min{
                    if $0.bytes != $1.bytes{return $0.bytes<$1.bytes}
                    return $0.delivered && !$1.delivered
                }
                if let best{picked.insert(best.id)}
                break
            }
            picked.insert(file.id);left-=file.bytes
        }
        return picked
    }

    func answer(_ reading:DiskReading?,at now:Date)->String {
        guard let r=reading else{return "暂时读不到可用空间，不继续处理。"}
        var parts=["现有可用空间 \(Fmt.bytes(r.free))。"]
        let gap=session?.gap(r.free)
        if let warning=plan?.blocked ?? failure{return parts[0]+warning}
        if let goal=session,gap==0 {return parts[0]+"已经达到 \(Fmt.bytes(goal.target))，先停在这里。"}
        if let goal=session,goal.incremental,r.free<goal.baseline,let change=goal.movement(r.free) {
            parts.append("现在"+change+"。")
        }
        if let gap{parts.append("还差 \(Fmt.bytes(gap))。")}
        if let plan,plan.valid(at:now) {
            if plan.choices.isEmpty {
                if plan.observationLabel==nil{parts.append("没有核实到可以共享的工作副本。")}
            }else {
                parts.append("找到 \(plan.choices.count) 份工作副本，预计最多能少占 \(Fmt.bytes(plan.saving_bytes))，两个路径都留着。")
            }
            if let label=plan.observationLabel{
                parts.append(label+"。"+(plan.incompatibleNote ?? plan.observations?.first?.reason ?? ""))
            }
            if let gap,gap>plan.saving_bytes {
                parts.append("预计还差 \(Fmt.bytes(gap-plan.saving_bytes))。")
                if let n=plan.cache_estimate,n>0{parts.append("另有 \(Fmt.bytes(n)) 缓存可单独核对。")}
                else{parts.append("可再看大文件和缓存，不会自动扩大处理范围。")}
            }
        } else if let receipt{parts.append(receipt.summary+"。")}
        else if let _=plan {parts.append("上次结果已过期，需要重新检查。")}
        return parts.joined()
    }
}


extension AppModel {
    var lastGoalInspection:Bool {
        guard let done=goalMode.latest else{return false}
        let previous=[disk.report?.scanned_at,spaceReview?.scanned_at,care.plan?.report.scanned_at]
        return goalMode.phase == .idle && !spaceChecking && care.phase == .idle && disk.phase == .idle &&
            done >= (previous.compactMap{$0}.max() ?? .distantPast)
    }
    var goalStatusLine:String {
        if goalMode.phase == .stopping {return "正在核实最后一份副本，结束后会给你实测结果。"}
        if goalMode.canStop{return [inspection.label,inspection.count].compactMap{$0}.joined(separator:"，")+"。"}
        return goalMode.answer(DiskReading.current(),at:Date())
    }
    @discardableResult func setGoal(_ request:CareGoal,restart:Bool=false)->Bool {
        guard canAct else{return false}
        guard let reading=DiskReading.current() else{goalMode.failure="暂时读不到磁盘，请重试。";return false}
        if let prior=goalMode.session,!restart,prior.request==request,prior.matches(reading,at:reading.date){return true}
        guard var goal=SpaceGoal(request,free:reading.free,total:reading.total,at:reading.date) else{
            goalMode.failure="目标超出了磁盘容量，请换一个较小的数值。"
            return false
        }
        goal.volume=reading.volume
        diskPulse.record(reading)
        let draft=goalMode.selected
        goalMode.resetTarget(goal)
        goalMode.recheck(draft,at:reading.date,reading:reading,samePlan:true)
        care.previewOnly()
        goalMode.receipt=nil
        goalMode.processed=[]
        return true
    }

    func inspectGoal(_ request:CareGoal?=nil, refresh:Bool=false,joint:Bool=false) {
        guard canAct else{return}
        if let request,request != .explore,!setGoal(request){return}
        guard let current=DiskReading.current() else{goalMode.failure="暂时读不到磁盘空间，请重试。";return}
        diskPulse.record(current)
        if let session=goalMode.session,!session.matches(current,at:current.date){goalMode.failure="磁盘或容量发生变化，或目标已到期，请重新确认。";return}
        if request != nil,goalMode.session?.gap(current.free)==0{return}
        if !refresh,let plan=goalMode.plan,plan.valid(at:current.date){return}
        let draft=goalMode.selected,version=safetyGeneration
        goalMode.plan=nil
        goalMode.selection=[]
        goalMode.selectionNote=nil
        goalMode.failure=nil
        goalMode.phase = .checking
        inspect("goal-plan",budget:"360s",as:GoalAnalysis.self) {result in
            self.goalMode.phase = .idle
            self.goalMode.latest=Date()
            switch result {
            case .failure(let error): self.goalMode.failure=error.localizedDescription
            case .success(let report):
                if report.sound {
                    self.goalMode.plan=report
                    self.quickSpace.copiesAt=report.expires_at
                    self.quickSpace.copyVersion=version
                    self.quickSpace.copyVolume=current.volume
                    if self.safetyGeneration==version{self.goalMode.recheck(draft,at:Date(),reading:DiskReading.current())}
                }
                else {self.goalMode.failure="这份清单前后不一致，已停用。请重新深查。"}
            }
            if let reading=DiskReading.current(){self.diskPulse.record(reading)}
            if joint {
                self.objectives.cancelScan()
                self.objectives.sample(DiskReading.current(),model:self,force:true)
            }
            let text=joint && self.goalMode.failure==nil ? self.objectives.explain(self):self.goalStatusLine
            self.pet?.chat.inspectionFinished(text,detail:.goal)
            self.pet?.mention(text)
            self.onChange?()
        }
    }

    func stopGoalWork(){
        if goalMode.phase == .checking {cancelInspection()}
        if goalMode.phase == .sharing {
            goalMode.phase = .stopping
            sharingTask?.stop()
        }
    }

    func goalCaches(){
        guard canAct else{return}
        if let session=goalMode.session,let r=DiskReading.current(){
            guard session.matches(r,at:r.date),session.gap(r.free)>0 else{return}
            guard let target=objectives.limit(session.target,session:session,reading:r) else{return}
            onCare?(CareRequest(goal:.floor(target),readOnly:true),true)
        } else {onCare?(CareRequest(goal:.explore,readOnly:true),true)}
    }

    func confirmGoalSharing(limit:Int64?=nil,round:Int?=nil,quick:Bool=false) {
        guard canAct,let session=goalMode.session else{return}
        let items=goalMode.candidates(at:Date(),reading:DiskReading.current())
        guard let cutoff=objectives.limit(limit ?? session.target,session:session,reading:DiskReading.current()),
              !items.isEmpty,!objectives.denyFiles(items.flatMap{[$0.path,$0.keep]}),round==nil || round==objectives.revision else{
            goalMode.selection=[];goalMode.failure="已够用、包含本轮保留项或清单变化。请重新核对。";return
        }
        let generation=safetyGeneration
        let checked=quick ? goalMode.plan:nil
        let dialog = NSAlert(review: "让 \(items.count) 份工作副本共享数据，最多少占 \(Fmt.bytes(goalMode.selectedBytes))？",
            action: "仅共享所列副本", risk: .warning)
        if quick {
            dialog.messageText="让 \(items.count) 份工作副本共享存储，最多少占 \(WorkStudy.space(goalMode.selectedBytes))？"
        }
        dialog.informativeText="保留两个路径，改一份不会改到另一份。仅替换下方工作副本，文件标识会改变，依赖旧标识的书签可能失效。每份复核后释放旧数据块，不能直接撤销。\n\n可用空间达到 \(WorkStudy.space(cutoff)) 即停止。不会删除工程、交付件或开启自动清理。"
        let list=NSHostingView(rootView:GoalConfirmList(items:items))
        list.frame.size=NSSize(width:465,height:min(264,96*items.count))
        dialog.accessoryView=list
        agent.execute(AgentSubject(.goal,.share,items),valid:{
            self.canAct && generation==self.safetyGeneration && session==self.goalMode.session &&
            self.objectives.limit(limit ?? session.target,session:session,reading:DiskReading.current())==cutoff &&
            (round==nil || round==self.objectives.revision) && !self.objectives.denyFiles(items.flatMap{[$0.path,$0.keep]}) &&
            items==self.goalMode.candidates(at:Date(),reading:DiskReading.current())
        },confirm:{
            self.goalMode.phase = .reviewing
            let confirmed=dialog.confirmed()
            self.goalMode.phase = .idle
            if !confirmed,round != nil,round==self.objectives.revision{
                self.objectives.notice="已取消共享。没有改动文件，试选清单仍保留。"
            }
            if confirmed,items != self.goalMode.candidates(at:Date(),reading:DiskReading.current()){
                self.goalMode.selection=[]
                self.goalMode.failure="空间或清单已经变化，这次没有执行。"
            }
            return confirmed
        }){work in
            let ids=items.map(\.id)
            applyGoalBatch(work,command:.sharing,options:["--confirm-sharing"],ceiling:cutoff,ids:ids,
                           failure:"无法核实最后一步。请重新深查，先保留恢复目录中的文件。",
                           keepPlan:quick ? generation:nil){(raw:GoalReceipt,start,reading) in
                let receipt=raw.resampled(from:start,to:reading)
                guard receipt.matches(items,target:cutoff) else{return nil}
                self.goalMode.receipt=receipt
                self.goalMode.processed=items
                if quick {
                    self.rememberQuickShare(receipt,session,items:items)
                    if generation==self.safetyGeneration,self.goalMode.session==session,
                       !receipt.pending,receipt.stopped==0,let d=reading,d.volume==start?.volume,
                       session.matches(d,at:d.date),session.gap(d.free)>0 {
                        self.goalMode.plan=checked?.remaining(after:items,at:d.date,free:d.free)
                    }
                }
                let done=Set(receipt.done)
                let phase:AgentWork.Phase=receipt.pending ? .unknown:done.isEmpty ? .preserved:done.count<ids.count ? .partial:.reported
                return AgentFileResult(receipt.summary,phase,receipt.shared_bytes,receipt.before_bytes,
                                       receipt.after_bytes,items.filter{done.contains($0.id)}.prefix(3).map(\.dish))
            }
        }
    }
}

extension GoalReceipt {
    func matches(_ items:[SharedWorkCopy],target:Int64)->Bool {
        let scope=Set(items.map(\.id)),used=done+skipped.map(\.id)
        guard target_bytes==target,before_bytes>=0,shared_bytes>=0,stopped>=0,
              scope.count==items.count,Set(used).count==used.count,Set(used).isSubset(of:scope),
              used.count<=items.count,stopped==items.count-used.count,
              pending_id.map({pending && scope.contains($0)}) ?? true else{return false}
        return shared_bytes==items.filter{done.contains($0.id)}.reduce(0){GoalMath.add($0,$1.bytes)}
    }
}
