import Foundation

/// This projection consumes the exact highlights already on screen. It emits
/// only bounded evidence classes. Project IDs, titles, folders, local reports,
/// task references and recoverable files cannot cross the transport boundary.
extension TaskInventory {
    // A second, read-only view for large projects which cannot be retired.
    // Group before filtering, exclude active siblings and never create a ref.
    func largeWorks(allow:(Row)->Bool)->[Group] {
        guard read_only,activity_known,!stale else{return []}
        let groups=portfolio(.all,term:""){row in
            allow(row) && row.canExplore
        }.filter{$0.bytes>=128<<20 && !$0.canPreview}.sorted{
            $0.bytes==$1.bytes ? $0.id<$1.id:$0.bytes>$1.bytes
        }
        return Array(groups.prefix(3))
    }
    func comparison(_ group:Group,large:Bool=false)->CleanupQuestion.Fact? {
        let rows=group.members
        guard read_only,activity_known,!stale,!rows.isEmpty,rows.count<=2048,
              rows.allSatisfy({$0.files>0 && $0.files<=2_000_000}) else{return nil}
        if large {
            guard !group.canPreview,group.bytes>=128<<20,rows.allSatisfy(\.canExplore) else{return nil}
            let linked=rows.contains{$0.cited || $0.web}
            let source=rows.contains{$0.masters>0 || $0.sources>0 || ($0.study?.editable ?? 0)>0}
            return projection(group,kind:linked ? .workLinked:(source ? .workArchive:.workUnknown),large:true)
        }
        guard !limited,rows.allSatisfy({!$0.open && !$0.paused && !$0.sibling_active &&
              !$0.stopped && !$0.continued && !$0.updated}) else{return nil}
        // Partly known works can only request a preservation or wait judgment.
        if origin_limited==true || rows.contains(where:{$0.partial || $0.ambiguous || $0.incomplete || $0.cited || $0.web}) {
            guard group.canPreview,group.bytes>0 else{return nil}
            return .init(.workHint,bytes:group.bytes,files:rows.reduce(0){$0+$1.files},numbered:rows.contains{$0.frames>0})
        }
        var bytes=group.bytes
        let kind:CleanupQuestion.Kind
        if !group.canPreview {
            guard group.members.count==1,let hint=trial(group.first) else{return nil}
            bytes=hint.bytes
            if let zip=group.first.study?.package,zip.matched>0,!zip.skipped,zip.bytes==hint.bytes,
               packages==true,group.first.delivery>0 {kind = .workMatch}
            else if let track=group.first.study?.media_proof,track.full>0,!track.limited,
                    tracks_checked==true,track.full_bytes==hint.bytes {kind = .workTrack}
            else if let study=group.first.study,study.trials>0,study.trials==hint.bytes {kind = .workTrial}
            else {kind = .workHint}
        }else if group.members.allSatisfy({$0.study?.ref != nil}) {
            switch group.choice {
            case .final:
                kind = packages==true && group.members.allSatisfy({$0.study?.package?.complete==true && $0.delivery>0}) ? .workMatch:.workDraft
            case .retire:kind = .workExperiment
            case .edit:kind = .workTrial
            }
        }else{kind = .workHint}
        guard bytes>0 else{return nil}
        return projection(group,kind:kind,bytes:bytes)
    }

    // A blind large-work review excludes delivery history. Only a full
    // foreground batch can include its extra, enumerated evidence tags.
    func projection(_ group:Group,kind:CleanupQuestion.Kind,bytes:Int64?=nil,
                    large:Bool=false,signals:[CleanupQuestion.Signal]=[])->CleanupQuestion.Fact {
        let rows=group.members
        func days(_ dates:[Int64])->Int? {
            guard dates.allSatisfy({$0>0 && $0<=scanned_at}),let stamp=dates.max() else{return nil}
            return Int((scanned_at-stamp)/86400)
        }
        let writes=rows.flatMap{[$0.changed,$0.written]}
        let activity=writes+rows.flatMap{[$0.access]+[large ? 0:$0.delivery,$0.latest_turn].filter{$0>0}}
        let recent:Bool
        if large {recent=rows.contains{r in [r.written,r.access,r.latest_turn].contains{$0>0 && $0<=scanned_at && scanned_at-$0<86400}}}
        else if signals.isEmpty {recent=rows.contains(where:\.touched)}
        else {recent=activity.contains{$0>0 && $0>scanned_at-86400}}
        return .init(kind,bytes:bytes ?? group.bytes,files:rows.reduce(0){$0+$1.files},
                     unchanged:days(writes),quiet:days(activity),
                     numbered:rows.contains{$0.frames>0 || ($0.study?.sequences ?? 0)>0},
                     recent:recent,signals:signals)
    }
}

extension TaskInventory.Row {
    var canExplore:Bool {
        files>0 && exclusive>0 && !open && !paused && !sibling_active && !updated &&
        state != "busy" && homeFolder.utf8.count<=768 && WorkEvidence.Row.safe(homeFolder)
    }
}
extension TaskInventory.Group {
    var mainFolder:TaskInventory.Row {
        members.sorted{$0.exclusive==$1.exclusive ? $0.folder<$1.folder:$0.exclusive>$1.exclusive}.first ?? first
    }
}
final class WorkJudgment:ObservableObject {
    @Published private(set) var preference:CleanupQuestion.Preference = .effort
    @Published private(set) var thinking=false
    @Published private(set) var order=[String]()
    @Published private(set) var calls=[String:CleanupQuestion.Call]()
    @Published private(set) var note:String?
    private var handle:PriorityAnalysis?
    private var pass=UUID()
    private var answerContext:CleanupQuestion.Context?
    func refresh(_ model:AppModel){
        if let answerContext,answerContext != .current(model){reset()}
    }
    private let environment:GoalAdvisor.Environment?
    init(environment:GoalAdvisor.Environment?=nil){self.environment=environment}
    func reset(){
        pass=UUID();answerContext=nil
        handle?.cancel()
        handle=nil
        if thinking {thinking=false}
        if !order.isEmpty {order=[]}
        if !calls.isEmpty {calls=[:]}
        if note != nil {note=nil}
    }
    // Identical advice for several works is easier to read once. Never
    // merge across a missing, replaced or differently assessed group.
    func sharedCall(_ ids:[String])->CleanupQuestion.Call? {
        guard ids.count>1,ids==order,ids.count==calls.count,let first=ids.first,let answer=calls[first],
              ids.allSatisfy({calls[$0]==answer}) else{return nil}
        return answer
    }
    func ranked(_ rows:[TaskInventory.Group])->[TaskInventory.Group] {
        guard !order.isEmpty,order.count==rows.count,Set(order)==Set(rows.map(\.id)) else{return rows}
        return order.compactMap{id in rows.first{$0.id==id}}
    }

    func local(_ pref:CleanupQuestion.Preference,_ report:TaskInventory,_ rows:[TaskInventory.Group]){
        reset()
        preference=pref
        // Stable sorting preserves the displayed order for ties.
        switch pref {
        case .space:
            func bytes(_ g:TaskInventory.Group)->Int64 { g.canPreview ? g.bytes:(report.trial(g.first)?.bytes ?? 0) }
            order=rows.sorted{bytes($0)>bytes($1)}.map(\.id)
        case .projects:
            order=rows.sorted{$0.choice == .edit && $1.choice != .edit}.map(\.id)
        case .effort:break
        }
        note="本机建议 · "+pref.title
    }

    struct Offer:Equatable,Identifiable {
        var id:UUID {pass}
        let pass:UUID
        let credential:UUID?
        let stamp:Int64
        let folders:[[String]]
        let facts:[CleanupQuestion.Fact]
        let large,gap:Bool
        var context:CleanupQuestion.Context?=nil
    }
    func offer(_ rows:[TaskInventory.Group],_ report:TaskInventory,_ model:AppModel,large:Bool=false)->Offer {
        let context=CleanupQuestion.Context.current(model)
        return Offer(pass:pass,credential:context.ticket,stamp:report.scanned_at,folders:rows.map(\.folderKeys),
                     facts:rows.compactMap{report.comparison($0,large:large)},large:large,gap:context.gap,context:context)
    }
    func compare(_ pref:CleanupQuestion.Preference,rows:[TaskInventory.Group],scan:TaskInspection,model:AppModel,large:Bool=false,approved:Offer?){
        guard !thinking else{return}
        scan.refresh(model)
        guard let report=scan.report,!scan.busy,scan.preview==nil,CleanupInquiry.canRead(model) else{return}
        func highlights(_ current:TaskInventory,_ owner:AppModel)->[TaskInventory.Group] {
            if large {return current.largeWorks{!owner.objectives.denyFiles($0.locations)}}
            return current.firstWorks{!owner.objectives.denyFiles($0.locations)}
        }
        let picks=highlights(report,model)
        guard let approved,let context=approved.context,!picks.isEmpty,picks.count==approved.facts.count,
              approved.folders==rows.map(\.folderKeys),approved==offer(picks,report,model,large:large),
              approved.credential != nil || environment != nil else{
            reset();note="作品状态有变化，本次只看本机结果。";return
        }
        let partial=large || report.limited || report.origin_limited==true ||
            approved.facts.contains{$0.kind == .workHint} || report.rows.count>picks.flatMap(\.members).count
        let inputs=zip(picks,approved.facts).map{PriorityPlan.Unit(key:$0.id,bytes:$0.bytes,fact:$1)}
        guard let plan=PriorityPlan(inputs,partial:partial,preference:pref,preservingOrder:true),plan.pages.count==1 else{
            local(pref,report,picks)
            return
        }
        reset()
        preference=pref
        let token=pass
        thinking=true
        model.workJudgment=self
        let env=environment ?? GoalAdvisor.batchEnvironment(.live,live:true)
        let analysis=PriorityAnalysis(plan:plan,gap:approved.gap,env:env){[weak self,weak scan,weak model] in
            guard let self,let scan,let model,self.pass==token else{return false}
            scan.refresh(model)
            guard self.pass==token,model.workJudgment===self,!scan.busy,scan.preview==nil,
                  let current=scan.report,current.scanned_at==approved.stamp,context == .current(model),
                  CleanupInquiry.canRead(model) else{return false}
            let fresh=highlights(current,model)
            return fresh.map(\.folderKeys)==approved.folders && fresh.map(\.id)==picks.map(\.id) &&
                fresh.compactMap{current.comparison($0,large:large)}==approved.facts
        }
        handle=analysis
        analysis.start{[weak self] run in
            guard !run.active,let self,self.pass==token,self.handle===run else{return}
            self.thinking=false
            self.handle=nil
            guard !run.invalid else{self.reset();return}
            guard run.picks.count==picks.count else{
                self.local(pref,report,picks)
                self.note="仅本机建议。"+(run.failure?.explanation ?? "本次未取得可靠判断。")
                return
            }
            self.answerContext=context
            self.order=run.picks.map(\.id)
            self.calls=Dictionary(uniqueKeysWithValues:run.picks.map{($0.id,$0.call)})
            self.note="DeepSeek 判断 · "+pref.title+" · 未更改选择"
        }
    }
}
