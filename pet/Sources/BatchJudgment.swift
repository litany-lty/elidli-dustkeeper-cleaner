import Foundation
import LocalAuthentication

/// The only remote projection of a work group is a bounded Fact. One fact
/// may represent several indistinguishable groups, never several actions.
struct WorkBatch {
    typealias Group=TaskInventory.Group
    typealias Fact=CleanupQuestion.Fact
    let stamp:Int64
    let groups:[Group]
    let projection:AgentAnalysisPages
    var facts:[Fact]{projection.patterns}
    var pages:[Range<Int>]{projection.pages}
    var lookup:[String:Int]{projection.lookup}
    let gap,partial:Bool
    var additional:[NeutralQuestion]=[]
    var totalPages:Int{pages.count+additional.count}
    var repeatPages:[Int]?=nil
    var parentReceipt:String?=nil
    var requestCount:Int{repeatPages?.count ?? totalPages}
    func originalPage(_ position:Int)->Int{repeatPages?[position] ?? position}
    var limit:Double{Double(requestCount)*GoalAdvisor.cleanupReserveUSD}
    var eligible:[Group]{groups.filter{lookup[$0.id] != nil}}
    var allBytes:Int64{Self.total(groups)}
    static func total(_ groups:[Group])->Int64 {groups.reduce(0){GoalMath.add($0,$1.bytes)}}

    init?(_ report:TaskInventory,gap:Bool,allow:(TaskInventory.Row)->Bool) {
        guard report.consistent,!report.stale,report.activity_known,report.packages==true,
              report.tracks_checked==true,report.video_metadata,!report.rows.isEmpty else{return nil}
        self.stamp=report.scanned_at
        self.gap=gap
        let all=report.groups(.all,term:"")
        let eligible=all.compactMap{group -> (String,Fact)? in
            // One active or protected sibling excludes the entire group.
            guard group.members.allSatisfy({row in
                row.canExplore && allow(row) && row.study?.finished==nil && (row.study?.anchors ?? 0)==0
            }) else{return nil}
            return (group.id,Self.project(group,report))
        }
        guard let projection=AgentAnalysisPages(eligible) else{return nil}
        self.projection=projection
        groups=all
        partial=report.limited || report.origin_limited==true || eligible.count<all.count
    }
    static func partition(_ facts:[Fact])->[Range<Int>]? {
        // Budget the longest preference and both false boolean literals.
        GoalAdvisor.pages(count:facts.count,limit:CleanupQuestion.countLimit){
            GoalAdvisor.fits(CleanupQuestion(facts:Array(facts[$0]),preference:.projects,limited:false,gap:false))
        }
    }

    func question(_ page:Int,_ preference:CleanupQuestion.Preference)->CleanupQuestion {
        projection.question(page,preference,partial:partial,gap:gap)
    }

    static func project(_ group:Group,_ report:TaskInventory)->Fact {
        let rows=group.members
        var marks=[CleanupQuestion.Signal]()
        func mark(_ flag:CleanupQuestion.Signal,_ yes:(TaskInventory.Row)->Bool){
            if rows.contains(where:yes){marks.append(flag)}
        }
        mark(.delivery){$0.delivery>0}
        mark(.output){$0.study?.project_output==true}
        mark(.linked){$0.cited || $0.study?.linked_output==true}
        mark(.web){$0.web}
        mark(.source){$0.sources>0 || ($0.study?.editable ?? 0)>0}
        mark(.master){$0.masters>0 || ($0.study?.masters ?? 0)>0}
        mark(.trial){$0.trials>0 || ($0.study?.trials ?? 0)>0}
        mark(.build){$0.derived>0 || ($0.study?.builds ?? 0)>0}
        mark(.sequence){$0.frames>0 || ($0.study?.sequences ?? 0)>0}
        mark(.packagePart){($0.study?.package?.matched ?? 0)>0}
        mark(.track){($0.study?.media_proof?.full ?? 0)>0}
        mark(.resumed){$0.continued || ($0.delivery>0 && ($0.latest_turn>$0.delivery || $0.written>$0.delivery))}
        mark(.interrupted){$0.stopped}
        mark(.uncertain){$0.ambiguous}
        mark(.incomplete){$0.incomplete || $0.partial || $0.study?.package?.skipped==true || $0.study?.media_proof?.limited==true}
        if marks.isEmpty{marks.append(.incomplete)}
        let kind:CleanupQuestion.Kind
        if marks.contains(.linked) || marks.contains(.web) {kind = .workLinked}
        else if group.canPreview,let hint=report.comparison(group) {kind=hint.kind}
        else if marks.contains(.source) || marks.contains(.master) {kind = .workArchive}
        else {kind = .workUnknown}
        return report.projection(group,kind:kind,signals:marks)
    }
}

/// Cancellation has its own identity, including while macOS owns the
/// authorization dialog. A late credential can never start another page.
final class OneBatchAccess {
    private let context=LAContext()
    private let lock=NSLock()
    private var stopped=false
    typealias Lookup = (LAContext) -> BrainConfig.OneRead
    private var deliver: ((BrainConfig.OneRead?) -> Void)?

    // The callback belongs to exactly one gate. Closing, timeout and return
    // race for it; a cancelled gate never calls its owner.
    private func take() -> ((BrainConfig.OneRead?) -> Void)? {
        defer { context.invalidate() }
        return lock.withLock {
            stopped = true
            defer { deliver = nil }
            return deliver
        }
    }
    func cancel(){ _ = take() }
    static func open(_ lookup:@escaping Lookup = BrainConfig.readLocalForAnalysis,
                     timeout:TimeInterval = BrainConfig.keyWait,
                     done:@escaping (BrainConfig.OneRead?) -> Void) -> OneBatchAccess {
        let gate = OneBatchAccess()
        gate.deliver = done
        DispatchQueue.main.asyncAfter(deadline:.now()+timeout) { [weak gate] in gate?.take()?(nil) }
        DispatchQueue.global(qos:.userInitiated).async {
            let value = gate.read(lookup)
            DispatchQueue.main.async { gate.take()?(value) }
        }
        return gate
    }
    func read(_ lookup:(LAContext)->BrainConfig.OneRead)->BrainConfig.OneRead {
        guard lock.withLock({ !stopped }) else { return .cancelled }
        let value=lookup(context)
        return lock.withLock { stopped ? .cancelled:value }
    }
}

