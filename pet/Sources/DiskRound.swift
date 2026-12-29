import Foundation

/// Numeric receipt tied to the original goal. No file identifiers, paths,
/// cleanup tickets, process names or permission survive an app restart.
struct DiskOutcome: Codable, Equatable {
    let began,at:Date
    let target,before:Int64
    let after:Int64?
    let processed:Int64
    let finished,skipped,stopped,partial,staged:Int
    let sharing:Bool
    // Only aggregate counts survive a restart. No raw engine messages
    // or user-controlled file names enter the preferences.
    var issues:[Int]?=nil
    // Fixed category + totals only. Never archive WorkResult itself: it has
    // selection tokens and free-form engine output. Work counts refer to files.
    var work:WorkKind?=nil
    var unfinishedGroups:Int?=nil
    // Only numbers from a confirmed foreground deletion. The APFS counters
    // can lag; a fixed, delayed sample includes other writers on this volume.
    var personal:Bool?=nil
    static func netSample(_ first:DiskReading?,_ last:DiskReading?)->Int64?{
        guard let a=first,let b=last,let id=a.volume,!id.isEmpty,b.volume==id,
              a.total>0,a.total==b.total,b.date>=a.date,
              (0...a.total).contains(a.free),(0...b.total).contains(b.free) else{return nil}
        return b.free-a.free
    }
    static func manual(_ result:PersonalMove.Result,goal:SpaceGoal,start:DiskReading,end:DiskReading)->Self?{
        guard result.permanent,!result.moved.isEmpty,goal.matches(start,at:start.date),
              netSample(start,end) != nil else{return nil}
        let count=result.moved.count
        let value=Self(began:goal.began,at:end.date,target:goal.target,before:start.free,after:end.free,
            processed:result.moved.reduce(0){GoalMath.add($0,$1.exclusive)},finished:count,
            skipped:result.skipped,stopped:result.stopped ? 1:0,partial:0,staged:0,sharing:false,personal:true)
        return value.belongs(goal,end) ? value:nil
    }
    static func workReceipt(_ item:WorkResult,goal:SpaceGoal,reading:DiskReading)->Self?{
        let receipt=Self(began:goal.began,at:reading.date,target:goal.target,before:item.before_bytes,
            after:item.after_bytes,processed:item.deleted_bytes,finished:item.files,skipped:0,stopped:0,
            partial:0,staged:0,sharing:false,work:item.kind,unfinishedGroups:item.remaining)
        return receipt.belongs(goal,reading) ? receipt:nil
    }
    var category:String{personal==true ? "所选文件":work?.tab ?? (sharing ? "共享副本":"缓存")}
    var amountLabel:String{work != nil || personal==true ? "文件原独占 ":(sharing ? "共享副本原独占 ":"缓存处理量 ")}
    private var validCounts:Bool{
        if personal==true{
            return !sharing && work==nil && unfinishedGroups==nil && issues==nil && after != nil &&
                (1...4096).contains(finished) && (0...(4096-finished)).contains(skipped) &&
                (0...1).contains(stopped) && partial==0 && staged==0
        }
        if work != nil{
            guard let unfinishedGroups else{return false}
            return !sharing && issues==nil && [skipped,stopped,partial,staged].allSatisfy{$0==0}
              && (0...128).contains(unfinishedGroups) && (0...128*2048).contains(finished)
              && (finished==0)==(processed==0)
        }
        return unfinishedGroups==nil && [finished,skipped,stopped,partial,staged].allSatisfy{(0...768).contains($0)}
    }
    static let protectionReasons=[
        "系统记录的文件来源不一致，已保留两份",
        "创建或修改时间无法原样保留，已保留两份",
        "权限、文件标识或占用有变化，已保留两份",
        "未能确认两份已共享磁盘空间，已保留原文件",
        "磁盘未确认写入完成，已保留原文件",
        "未能核实权限或来源，已保留两份"
    ]
    static func counts(_ skips:[GoalReceipt.Skip])->[Int]{
        protectionReasons.map{reason in skips.filter{$0.why==reason}.count}
    }
    var protectionNote:String?{
        guard sharing,let issues,issues.count==Self.protectionReasons.count,
              issues.allSatisfy({(0...768).contains($0)}),issues.reduce(0,+)<=skipped else{return nil}
        let lines=issues.enumerated().compactMap{index,n in n>0 ? "\(n) 份"+Self.protectionReasons[index]:nil}
        return lines.isEmpty ? nil:lines.joined(separator:"。")
    }
    var net:Int64? {after.map{$0-before}}
    static let key="diskOutcome.v1"
    static let previousKey="diskPrevious.v1"
    func belongs(_ goal:SpaceGoal,_ reading:DiskReading)->Bool {
        goal.began==began && goal.target==target && goal.matches(reading,at:reading.date) &&
        at>=began && at<=reading.date && (0...reading.total).contains(before) &&
        (after.map{(0...reading.total).contains($0)} ?? true) && processed>=0 && validCounts
    }
    static func load(_ defaults:UserDefaults = .standard,previous:Bool=false)->Self?{
        guard let data=defaults.data(forKey:previous ? previousKey:key),data.count<=1024 else{return nil}
        return try? JSONDecoder().decode(Self.self,from:data)
    }
    var status:String{
        if personal==true{
            return "已永久清理 \(finished) 份"+(skipped>0 ? " · 跳过 \(skipped) 份":"")+(stopped>0 ? " · 已停止":"")
        }
        var parts=[String]()
        if work != nil,let unfinishedGroups{
            let done=finished==0 ? "没有移除文件":"已清理 \(finished) 份"
            return unfinishedGroups>0 ? done+" · \(unfinishedGroups) 组未完成":done
        }
        if finished>0 {parts.append("完成 \(finished) "+(sharing ? "份":"组"))}
        if skipped>0 {parts.append("跳过 \(skipped)")}
        if partial>0 {parts.append("部分完成 \(partial)")}
        if staged>0 {parts.append("暂存 \(staged)")}
        if stopped>0 {parts.append("未开始 \(stopped)")}
        return parts.isEmpty ? "未处理":parts.joined(separator:" · ")
    }
}

/// Foreground review only. A session owns an optional quick inventory,
/// a separate on-demand copy inventory and explicit, per-batch exclusions.
struct DiskRound {
    var receipt=DiskOutcome.load()
    var previous=DiskOutcome.load(previous:true)
    var cacheAt:Date?
    var copiesAt:Date?
    var cacheVersion:Int?
    var copyVersion:Int?
    var cacheVolume:String?
    var copyVolume:String?
    var omitted=Set<String>()
    var ownedHolds=Set<String>()
    var attempted=Set<String>()
    var note:String?
    var detail:String?
    var dismissReceipt=false

    mutating func record(_ result:DiskOutcome,_ defaults:UserDefaults = .standard){
        previous=receipt
        if let previous,let data=try? JSONEncoder().encode(previous){defaults.set(data,forKey:DiskOutcome.previousKey)}
        else{defaults.removeObject(forKey:DiskOutcome.previousKey)}
        receipt=result;dismissReceipt=false
        if let data=try? JSONEncoder().encode(result){defaults.set(data,forKey:DiskOutcome.key)}
    }
    static func key(_ p:String)->String {ReserveItem.fileKey(p)}
    func refused(_ p:String)->Bool {omitted.contains(Self.key(p)) || attempted.contains(Self.key(p))}
    static func blocked(_ model:AppModel)->Bool{
        let state=model.objectives
        return state.protectFiles || state.stage || state.older || state.scope != nil ||
            model.manualReviewOutsideCare || !model.care.picks.isEmpty || model.guardChannel != nil ||
            state.review || model.keeper.running || model.goalMode.receipt?.pending == true
    }
    func cacheRows(_ model:AppModel,_ reading:DiskReading)->[CareChoice]{
        guard cacheVersion==model.safetyGeneration,cacheVolume != nil,cacheVolume==reading.volume,
              let plan=model.care.plan,plan.report.scanned_at==cacheAt else{return []}
        return plan.coachChoices(at:reading.date){!model.objectives.denyFiles($0)}
    }
    func copyRows(_ model:AppModel,_ reading:DiskReading)->[SharedWorkCopy]{
        guard copyVersion==model.safetyGeneration,copyVolume != nil,copyVolume==reading.volume,
              let plan=model.goalMode.plan,plan.expires_at==copiesAt,plan.valid(at:reading.date),plan.sound else{return []}
        return plan.choices.filter{!$0.requiresPick && !model.objectives.denyFiles([$0.path,$0.keep])}
    }
    struct Selection {
        let cache:[CareChoice]
        let copies:[SharedWorkCopy]
        var cacheSize:Int64{cache.reduce(0){GoalMath.add($0,$1.bytes)}}
        var copySize:Int64{copies.reduce(0){GoalMath.add($0,$1.bytes)}}
        var bytes:Int64 {GoalMath.add(cacheSize,copySize)}
        var empty:Bool {cache.isEmpty && copies.isEmpty}
        static let none=Selection(cache:[],copies:[])
    }

    // Do not spend the same gap twice. Keep every original path, even when
    // an already approved copy of it would also cover the deficit.
    func selection(_ model:AppModel,_ r:DiskReading)->Selection{
        guard let session=model.goalMode.session,session.matches(r,at:r.date),
              !Self.blocked(model),session.gap(r.free)>0 else{return .none}
        let gap=session.gap(r.free)
        // The same overlap and evidence checks apply in simple and
        // detailed mode, including a cache nested around a keeper.
        let safe=Set(ReserveItem.catalog(work:model.goalMode.plan,care:model.care.plan,older:false,at:r.date).map(\.ticket))
        let cache=cacheRows(model,r).filter{safe.contains($0.id) && !refused($0.path)}
        let copies=copyRows(model,r).filter{safe.contains($0.id) && !refused($0.path)}
        let chosen=CarePlan.covering(cache,need:gap)
        let left=max(0,gap-chosen.reduce(0){GoalMath.add($0,$1.bytes)})
        let ids=GoalState.recommend(copies,gap:left)
        return Selection(cache:chosen,copies:copies.filter{ids.contains($0.id)})
    }
}

// A partially successful batch consumes its tickets. A different
// batch may still fit the remaining gap. Offer only untouched rows
// from this same, still valid snapshot and require a new confirmation.
extension GoalAnalysis {
    func remaining(after items:[SharedWorkCopy],at now:Date,free:Int64)->GoalAnalysis?{
        guard valid(at:now),sound,free>=0,!items.isEmpty else{return nil}
        let used=Set(items.map(\.id))
        guard used.count==items.count,used.isSubset(of:Set(choices.map(\.id))) else{return nil}
        let rows=choices.filter{!used.contains($0.id)}
        guard !rows.isEmpty else{return nil}
        return GoalAnalysis(free_bytes:free,expires_at:expires_at,choices:rows,
            overview:[],overview_bytes:0,overview_savings:0,saving_bytes:rows.reduce(0){$0+$1.bytes},
            visited:visited,compared:compared,limited:limited,overview_limited:true,pending:false,blocked:nil)
    }
}
extension CarePlan {
    func remaining(after items:[CareChoice],at now:Date,free:Int64)->CarePlan?{
        guard valid(at:now),eligible.count==choices.count,free>=0,!items.isEmpty else{return nil}
        let used=Set(items.map(\.id))
        guard used.count==items.count,used.isSubset(of:Set(choices.map(\.id))) else{return nil}
        let rows=choices.filter{!used.contains($0.id)}
        guard !rows.isEmpty else{return nil}
        return CarePlan(report:report,choices:rows,deferred:deferred,free_bytes:free,expires_at:expires_at)
    }
}

extension AppModel {
    func keepQuickSpace(_ path:String,shown:DiskRound.Selection){
        guard canAct,!DiskRound.blocked(self),let r=DiskReading.current() else{return}
        let current=quickSpace.selection(self,r)
        let visible=Set(shown.cache.map(\.id)+shown.copies.map(\.id))
        let key=DiskRound.key(path)
        let catalog=ReserveItem.catalog(work:goalMode.plan,care:care.plan,older:false,at:r.date)
        guard let row=catalog.first(where:{$0.id==key}),visible.contains(row.ticket),
              visible==Set(current.cache.map(\.id)+current.copies.map(\.id)),
              objectives.held[key]==nil else{quickSpace.note="清单已变，请核对新的范围。";return}
        // Only the explicit hold is shared across pages. Freeze hidden
        // alternatives here so a refusal never selects a replacement.
        let previous=safetyGeneration
        objectives.keep(row,self)
        guard objectives.held[key] != nil else{return}
        quickSpace.ownedHolds.insert(key)
        objectives.quickHoldKeys.insert(key)
        quickSpace.omitted.formUnion(catalog.filter{!visible.contains($0.ticket)}.map(\.id))
        if previous==quickSpace.cacheVersion{quickSpace.cacheVersion=safetyGeneration}
        if previous==quickSpace.copyVersion{quickSpace.copyVersion=safetyGeneration}
        quickSpace.note="已保留「"+row.title+"」。本轮不会自动补选。"
    }
    func undoQuickHolds(){
        guard canAct,!DiskRound.blocked(self) else{return}
        for key in quickSpace.ownedHolds where objectives.quickHoldKeys.contains(key) && objectives.held[key] != nil {
            objectives.unkeep(key)
        }
        quickSpace.ownedHolds=[];quickSpace.omitted=[];quickSpace.note=nil
    }
    func readQuickSpace(){
        guard canAct,!DiskRound.blocked(self),let session=goalMode.session,let r=DiskReading.current(),
              session.matches(r,at:r.date),r.volume != nil,session.gap(r.free)>0 else{return}
        let version=safetyGeneration
        diskPulse.record(r)
        care.phase = .checking
        care.failure=nil
        quickSpace.note=nil
        inspect("coach-plan",budget:"12s",as:CarePlan.self){result in
            self.care.phase = .idle
            guard let end=DiskReading.current(),end.volume==r.volume,version==self.safetyGeneration,
                  session==self.goalMode.session,session.matches(end,at:end.date),!DiskRound.blocked(self)
            else {self.quickSpace.note="目标、保护或磁盘有变化，已停止。";return}
            self.diskPulse.record(end)
            guard case .success(let value)=result,value.valid(at:end.date),value.eligible.count==value.choices.count,
                  value.free_bytes>=0,value.free_bytes<=end.total else{
                self.quickSpace.note="缓存清单未完整核实，仍可单独检查副本。"
                self.quickSpace.cacheVersion=nil
                return
            }
            self.care.request=CareRequest(goal:.explore,readOnly:true)
            self.care.accept(value,afterAction:false)
            self.quickSpace.cacheAt=value.report.scanned_at
            self.quickSpace.cacheVolume=end.volume
            self.quickSpace.cacheVersion=version
            self.objectives.sample(end,model:self,force:true)
            self.onChange?()
        }
    }

    /// One button opens the existing native confirmation for the exact
    /// visible batch. A changed gap never substitutes different files.
    func reviewQuickSpace(_ shown:[String],sharing:Bool){
        guard canAct,!shown.isEmpty,let session=goalMode.session,let r=DiskReading.current(),
              !DiskRound.blocked(self),session.matches(r,at:r.date),session.gap(r.free)>0 else{
            quickSpace.note="当前不需要或无法处理。请查看磁盘余量和保留项。";return
        }
        diskPulse.record(r)
        let snapshot=quickSpace.selection(self,r)
        let revision=objectives.revision
        quickSpace.note=nil
        if sharing {
            let rows=snapshot.copies
            guard rows.map(\.id)==shown else{quickSpace.note="清单已变，请核对新的范围。";return}
            goalMode.selection=Set(shown)
            confirmGoalSharing(round:revision,quick:true)
            if !goalMode.applying {
                goalMode.selection=[]
                quickSpace.note=goalMode.failure ?? "没有执行共享。"
            }
        }else{
            let rows=snapshot.cache
            guard rows.map(\.id)==shown else{quickSpace.note="清单已变，请核对新的范围。";return}
            let saved=care
            care.request=CareRequest(goal:.floor(session.target))
            care.webOnly30=false
            care.target=session.target
            care.picks=Set(shown)
            guard Set(care.pending(at:r.date).map(\.id))==care.picks else{
                care=saved;quickSpace.note="缓存清单已变化，请重新检查。";return
            }
            confirmCare(bound:session,round:revision,quick:true)
            if care.phase != .applying {
                let note=care.failure
                if goalMode.session==session,care.picks==Set(shown),objectives.revision==revision {care=saved}
                else {care.previewOnly()}
                quickSpace.note=note ?? "没有删除缓存。"
            }
        }
    }
    func rememberQuickCache(_ result:CareResult,_ goal:SpaceGoal,_ start:DiskReading?,items:[CareChoice]){
        guard let d=DiskReading.current(),d.volume==start?.volume,d.volume != nil,
              goal==goalMode.session,goal.matches(d,at:d.date) else{return}
        diskPulse.record(d)
        quickSpace.record(DiskOutcome(began:goal.began,at:d.date,target:goal.target,before:result.before_bytes,
            after:d.free,processed:result.deleted_bytes,finished:result.deleted_count,skipped:result.skipped.count,
            stopped:result.stopped,partial:result.partial?.count ?? 0,staged:result.staged ?? 0,sharing:false))
        quickSpace.detail=result.reason ?? result.skipped.first?.why ?? result.partial?.first?.why
        quickSpace.attempted.formUnion(items.map{DiskRound.key($0.path)})
    }
    func rememberQuickShare(_ result:GoalReceipt,_ goal:SpaceGoal,items:[SharedWorkCopy]){
        guard let d=DiskReading.current(),goal==goalMode.session,goal.matches(d,at:d.date) else{return}
        quickSpace.record(DiskOutcome(began:goal.began,at:d.date,target:goal.target,before:result.before_bytes,
            after:result.after_bytes,processed:result.shared_bytes,finished:result.done.count,skipped:result.skipped.count,
            stopped:result.stopped,partial:0,staged:0,sharing:true,issues:DiskOutcome.counts(result.skipped)))
        let other=result.skipped.first{!DiskOutcome.protectionReasons.contains($0.why)}?.why
        let details=[result.reason,quickSpace.receipt?.protectionNote,other].compactMap{$0}.filter{!$0.isEmpty}
        quickSpace.detail=details.isEmpty ? nil:details.joined(separator:"。")
        quickSpace.attempted.formUnion(items.map{DiskRound.key($0.path)})
    }
}
