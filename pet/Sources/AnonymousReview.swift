import Foundation

/// A local exchange format for comparing a frozen sample. No identity from
/// this file can be serialized by CleanupQuestion. These records never enter
/// a disk plan, a deletion selector, a staging workflow or a chat prompt.
struct AnonymousSample:Codable {
    let schema,freeze:String
    let gap:Bool
    let groups:[Group]
    struct Group:Codable {
        let id,kind:String
        let bytes:Int64
        let files,age,quiet:Int
        let numbered,recent:Bool
        let signals:[String]
        var observed:[ObservationTag]?=nil
        var fact:CleanupQuestion.Fact? {
            guard let k=CleanupQuestion.Kind(rawValue:kind) else{return nil}
            return .init(k,bytes:bytes,files:files,unchanged:age>=0 ? age:nil,
                         quiet:quiet>=0 ? quiet:nil,numbered:numbered,recent:recent,
                         signals:signals.compactMap(CleanupQuestion.Signal.init(rawValue:)))
        }
    }
    static let maxBytes=4<<20
    private static func hex(_ value:String,_ width:Int)->Bool {
        value.utf8.count==width && value.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)}
    }
    // Require the locally normalized, canonical projection. Unknown fields,
    // repeated keys or free-form classifications cannot cross this boundary.
    static func decode(_ data:Data)->Self? {
        guard data.count<=maxBytes,let value=try? JSONDecoder().decode(Self.self,from:data),
              value.schema=="whale-observations-v1",hex(value.freeze,24),
              (1...8192).contains(value.groups.count),
              Set(value.groups.map(\.id)).count==value.groups.count else{return nil}
        for row in value.groups {
            if row.observed != nil && NeutralQuestion.Row(row)==nil{return nil}
            guard hex(row.id,16),row.bytes>=0,row.files>=0,row.age >= -1,row.quiet >= -1,
                  row.kind=="unmapped" || CleanupQuestion.Kind(rawValue:row.kind) != nil,
                  row.signals.count<=CleanupQuestion.Signal.allCases.count,
                  Set(row.signals).count==row.signals.count,
                  row.signals.allSatisfy({CleanupQuestion.Signal(rawValue:$0) != nil}) else{return nil}
        }
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        guard let canonical=try? encoder.encode(value),canonical==data else{return nil}
        return value
    }
    struct Result:Codable {
        let id:String
        let pattern,page,position,rank:Int?
        let options:[String]
        let verdict:String?
        let state:String
    }
    struct Comparison:Codable {
        let id:String
        let page,position:Int
        let decision:NeutralQuestion.Choice?
        let reason:NeutralQuestion.Reason?
        let state:String
    }
    struct Report:Codable {
        let freeze,source,model:String
        let thinking:Bool
        let assigned,projected,patterns,plannedPages:Int
        let accountedUSD:Double
        let requests:[BatchJudgment.PageEvidence]
        let results:[Result]
        let extraPages:Int
        let comparisons:[Comparison]
        var previousReceipt:String?=nil
        var retryPages:[Int]?=nil
    }
    func receipt(_ run:BatchJudgment,plan:WorkBatch)->Data? {
        guard !run.busy,!run.invalid,plan.groups.isEmpty else{return nil}
        return render(plan,isolated:run.isolated,spent:run.spent,requests:run.evidence,
                      ranked:run.ranked,observed:run.comparisons)
    }
    // One canonical layout for both saving and checking a supplied receipt.
    func render(_ plan:WorkBatch,isolated:Bool,spent:Double,requests:[BatchJudgment.PageEvidence],
                ranked:[Int:PriorityChoice],observed:[Int:NeutralQuestion.Finding])->Data?{
        guard Set(requests.map(\.page)).count==requests.count else{return nil}
        let outcomes=Dictionary(uniqueKeysWithValues:requests.map{($0.page,$0.outcome)})
        var pages=[Int:Int]()
        for (page,range) in plan.pages.enumerated() {for idx in range{pages[idx]=page}}
        let results=groups.map{row -> Result in
            guard let i=plan.lookup[row.id],let page=pages[i] else{
                return Result(id:row.id,pattern:nil,page:nil,position:nil,rank:nil,options:[],verdict:nil,state:"unmapped")
            }
            return Result(id:row.id,pattern:i,page:page,position:i-plan.pages[page].lowerBound,rank:ranked[i]?.rank,
                          options:plan.facts[i].options.map(\.rawValue),verdict:ranked[i]?.call.rawValue,
                          state:outcomes[page] ?? "not_requested")
        }
        var extra=[Comparison]()
        for (i,q) in plan.additional.enumerated() {
            let page=plan.pages.count+i
            for offset in q.rows.indices {
                let index=q.start+offset
                guard groups.indices.contains(index) else{return nil}
                let f=observed[index]
                extra.append(Comparison(id:groups[index].id,page:page,position:offset,
                                        decision:f?.choice,reason:f?.reason,state:outcomes[page] ?? "not_requested"))
            }
        }
        let value=Report(freeze:freeze,source:isolated ? "isolated":"provided_input",model:"deepseek-flash",thinking:true,
                         assigned:groups.count,projected:plan.lookup.count,patterns:plan.facts.count,
                         plannedPages:plan.pages.count,accountedUSD:spent,requests:requests,results:results,
                         extraPages:plan.additional.count,comparisons:extra,previousReceipt:plan.parentReceipt,retryPages:plan.repeatPages)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        return try? encoder.encode(value)
    }
}

extension WorkBatch {
    // Keep the original vocabulary, deduplication, prompt, allowed answers
    // and paging. Do not fabricate TaskInventory rows or natural coverage.
    init?(sample:AnonymousSample) {
        let rows=sample.groups.compactMap{row in row.fact.map{(row.id,$0)}}
        guard let projection=AgentAnalysisPages(rows),let additional=NeutralQuestion.pages(sample.groups) else{return nil}
        self.projection=projection
        self.additional=additional
        self.stamp=0
        self.groups=[]
        self.partial=true
        self.gap=sample.gap
    }
}
