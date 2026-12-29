import Foundation

// A second, explicitly labelled observation-only task. No links to the
// cleanup planner and no access to its classifications or to local IDs.
enum ObservationTag:String,Codable,CaseIterable {
    case project,source,workspace,media,graphics,frames,images,video,audio,output,archive,model,runtime
    case app,installed,update,migration,backup,package,distribution,versions,installer,download
    case build,compile,incremental,intermediate,debug,release,dependency,virtualEnv,toolchain,repository
    case cache,index,history,browser,ide,temporary,wrapper,log,objects,library,tool,service,system
    case database,session,container,profile,sandbox,messaging,virtualMachine,diskImage,directory,mixed,unknown
    case active,observedBefore,workspaceOpen,parentOpen,installedOpen,buildOpen,changing,writtenDay,writtenWeek
    case manifest,lockfile,manager,toolAvailable,noManifest,nearOutput,indexedFrames,links,externalLink
    case mounted,notMounted,pending,updateMeta,sameApp,sameVersion,newer,older,otherVersion,sameSeal,differentSeal
    case payloadMatches,payloadPartial,linkMatch,linkUnknown,linksSkipped,sameLength,hardlinks,clones,externalClones
    case coverageLimited,partialProbe,privateNone,privateSome,privateAll,privateUnknown,remainder
}
struct NeutralQuestion {
    struct Row {
        let size:CleanupQuestion.Size
        let count:CleanupQuestion.Amount
        let age:CleanupQuestion.Age
        let tags:[ObservationTag]
        init?(_ row:AnonymousSample.Group) {
            guard let tags=row.observed,!tags.isEmpty,tags.count<=32,Set(tags).count==tags.count else{return nil}
            // Reuse only quantizers. Never send the native kind, allowed
            // actions, model decisions, file counts or opaque ID.
            size = .init(row.bytes)
            count = row.files<=1 ? .one:row.files<16 ? .few:.many
            age = .init(row.age)
            self.tags=ObservationTag.allCases.filter{tags.contains($0)}
        }
    }
    enum Choice:String,Codable,CaseIterable {case regenerate,ask,keep,unknown}
    enum Reason:String,Codable,CaseIterable {
        case rebuild,download,version,unique,reference,source,active,system,rollback,sharing,coverage,purpose
    }
    struct Finding:Encodable {
        let index:Int
        let choice:Choice
        let reason:Reason
    }
    let start:Int
    let rows:[Row]
    static func pages(_ groups:[AnonymousSample.Group])->[Self]? {
        if groups.allSatisfy({$0.observed==nil}){return []}
        let rows=groups.compactMap(Row.init)
        guard rows.count==groups.count else{return nil}
        func question(_ r:Range<Int>)->Self { Self(start:r.lowerBound,rows:Array(rows[r])) }
        return GoalAdvisor.pages(count:rows.count,limit:6){GoalAdvisor.fits(question($0))}?.map(question)
    }
    func message()->[[String:String]]? {
        guard (1...6).contains(rows.count) else{return nil}
        let prompt="""
        你是磁盘观察盲测员。独立判断每行，不可执行或推荐删除。每行是页内序号、分配量档、文件数档、最新修改时间档、观测标签。day/week/month/older/unknown为不足一天/周/月/更久/未知。未见活动并不等于闲置。partialProbe仅抽样，private为样本的独占分配；副本相同不保证可替代。缺失证据不能当作否定。
        只选上述事实支持的分类：regenerate低风险可再生，ask需本人取舍，keep保留，unknown证据不足。每行附一个最关键依据码，只能是 rebuild、download、version、unique、reference、source、active、system、rollback、sharing、coverage、purpose。只返回JSON对象 {"rows":[[序号,"分类","依据码"]]}，从0开始，每行恰好一次，禁止其他字段或文字。
        """
        let input:[[Any]]=rows.enumerated().map{i,v in
            [i,v.size.rawValue,v.count.rawValue,v.age.rawValue,v.tags.map(\.rawValue)]
        }
        return GoalAdvisor.messages(prompt,input)
    }
    func parse(_ answer:String)->[Finding]? {
        guard (1...6).contains(rows.count) else{return nil}
        return GoalAdvisor.rows(answer,key:"rows",count:rows.count){i,tokens in
            guard tokens.count==2,let choice=Choice(rawValue:tokens[0]),let reason=Reason(rawValue:tokens[1]) else{return nil}
            return Finding(index:i,choice:choice,reason:reason)
        }
    }
}
