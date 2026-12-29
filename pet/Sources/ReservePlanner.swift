import Foundation

/// The three engines never share a confirmation. These rows carry an intent
/// and evidence, not a capability. They are discarded on application exit.
struct ReserveItem:Identifiable {
    enum Family:Int,CaseIterable,Hashable {
        case share,cache,service
        var title:String{switch self{case .share:return "工作副本";case .cache:return "可再生缓存";case .service:return "编译服务"}}
    }
    let id:String                 // stable exclusion key
    let evidence:[String]         // required to retain a choice on refresh
    let ticket:String             // current plan only
    let family:Family
    let title,reason,group:String
    let bytes:Int64
    let cost:Int
    var cache:CareChoice?
    var copy:SharedWorkCopy?
    var service:ServiceDecision?
    var location:String{cache?.path ?? copy?.path ?? service?.sample.scope ?? ""}
    func matches(_ query:String)->Bool{
        query.isEmpty || [title,group,location,dish?.name ?? ""].contains{$0.localizedCaseInsensitiveContains(query)}
    }
    var dish:WhaleDish?{cache?.dish ?? copy?.dish}
    static func root(_ s:String)->String {
        (s as NSString).standardizingPath.precomposedStringWithCanonicalMapping.lowercased()
    }
    static func fileKey(_ path:String)->String{"file:"+root(path)}
    static func serviceKey(_ row:ServiceDecision)->String{"task:"+row.id.restartKey}

    static func catalog(work:GoalAnalysis?,care:CarePlan?,older:Bool,at now:Date)->[Self]{
        let sharing=work.flatMap{$0.sound && $0.valid(at:now) ? $0.choices:nil} ?? []
        let caches=care.flatMap{$0.valid(at:now) ? $0.suggested:nil} ?? []
        var items=[Self]()
        let roots=Set(caches.map{root($0.path)})
        var blocked=Set<String>()
        var seen=Set<String>()
        // A cache directory and a source or keeper underneath it must not
        // participate in two plans. Fail closed on aliased or nested roots.
        func overlaps(_ path:String)->Bool{
            guard path.hasPrefix("/"),root(path)==path.precomposedStringWithCanonicalMapping.lowercased() else{return true}
            if roots.isEmpty{return false}
            var prefix="",hit=false
            for part in root(path).split(separator:"/"){
                prefix+="/"+part
                if roots.contains(prefix){blocked.insert(prefix);hit=true}
            }
            return hit
        }
        let keepers=Set(sharing.map{root($0.keep)})
        for file in sharing{
            let a=overlaps(file.path),b=overlaps(file.keep)
            let k=fileKey(file.path)
            guard seen.insert(k).inserted else{blocked.insert(root(file.path));continue}
            guard !a,!b,!keepers.contains(root(file.path)),let rev=file.revision,!rev.isEmpty else{continue}
            items.append(Self(id:k,evidence:[file.path,file.keep,rev,file.project,file.kind,String(file.bytes),String(file.delivered)],
                ticket:file.id,family:.share,title:file.label,reason:file.requiresPick ? "需手动勾选。保留两份路径，文件标识会变。":"保留两份路径，改写后可能再次占空间。",group:file.requiresPick ? file.kind:file.project,
                bytes:file.bytes,cost:file.delivered ? 0:1,copy:file))
        }
        for c in caches{
            guard let f=older ? c.matureChoice:c,let revision=f.revision,!revision.isEmpty else{continue}
            let k=fileKey(f.path)
            guard seen.insert(k).inserted else{blocked.insert(root(f.path));continue}
            items.append(Self(id:k,evidence:[f.path,revision,String(f.files ?? 0),f.kind,String(f.bytes),f.impact ?? ""],
                  ticket:f.id,family:.cache,title:f.title,reason:f.effect,group:f.title,bytes:f.bytes,cost:2+f.cost,cache:f))
        }
        if !blocked.isEmpty {items.removeAll{blocked.contains(root($0.location))}}
        return items.sorted{
            if $0.bytes != $1.bytes{return $0.bytes>$1.bytes}
            return $0.id<$1.id
        }
    }
    static func services(_ rows:[ServiceDecision],at now:Date)->[Self]{
        let valid=rows.filter{$0.eligible && $0.sample.role == .gradle &&
            (0...18).contains(now.timeIntervalSince($0.sample.date))}
        let counts=Dictionary(grouping:valid,by:serviceKey)
        return valid.compactMap{d in
            let key=serviceKey(d)
            guard counts[key]?.count==1 else{return nil}
            let stamp=[String(d.id.pid),String(d.id.start),String(d.id.generation),String(d.id.parentStart),
                       String(d.since),String(d.sample.completion)]
            return Self(id:key,evidence:stamp,ticket:stamp.joined(separator:"."),family:.service,
               title:d.sample.title,reason:d.sample.role.cost,group:d.sample.scope,bytes:0,cost:1,service:d)
        }
    }
}

struct ReserveOffer {
    var keys=Set<String>()
    var bytes:Int64=0
    var shares=0,caches=0
    var cost=0
    var approximate=false
    var count:Int{shares+caches}
    var summary:String{
        var parts=[String]()
        if shares>0{parts.append("\(shares) 份副本共享")}
        if caches>0{parts.append("\(caches) 组缓存")}
        return parts.isEmpty ? "未选择磁盘项目":parts.joined(separator:" · ")
    }
    mutating func include(_ r:ReserveItem){
        guard r.family != .service,r.bytes>0,r.cost>=0,r.cost<=8,!keys.contains(r.id),
              r.family == .share ? shares<GoalState.maxBatch:caches<256 else{return}
        keys.insert(r.id)
        if r.family == .share {shares+=1}else{caches+=1}
        bytes=GoalMath.add(bytes,r.bytes)
        cost+=r.cost
    }
    private func beats(_ b:Self,need:Int64,style:GoalPreference)->Bool{
        let g=max(0,need-bytes),other=max(0,need-b.bytes)
        if g != other{return g<other}
        if style == .gentle && cost != b.cost{return cost<b.cost}
        if count != b.count{return count<b.count}
        if cost != b.cost{return cost<b.cost}
        return bytes<b.bytes
    }
    static func choose(_ source:[ReserveItem],gap:Int64,preference:GoalPreference,held:Set<String>)->Self {
        guard gap>0 else{return Self()}
        var rows=source.filter{$0.family != .service && $0.copy?.requiresPick != true && $0.bytes>0 && !held.contains($0.id)}
        guard !rows.isEmpty,Set(rows.map(\.id)).count==rows.count else{return Self()}
        rows.sort{$0.bytes==$1.bytes ? $0.id<$1.id:$0.bytes>$1.bytes}
        var best=Self()
        var lookup=[String:ReserveItem]()
        for r in rows{
            lookup[r.id]=r
            if best.bytes<gap {best.include(r)}
        }
        if best.bytes<gap{return best}
        // Exact comparison for small sets, including cases where an extra
        // low-cost copy avoids a much more disruptive operation.
        if rows.count<=11{
            func visit(_ i:Int,_ prior:Self){
                if prior.bytes>=gap{
                    if prior.beats(best,need:gap,style:preference){best=prior}
                    return
                }
                guard i<rows.count else{return}
                var take=prior
                take.include(rows[i])
                visit(i+1,take);visit(i+1,prior)
            }
            visit(0,Self())
        }else{
            for level in 0...4{
                var option=Self()
                for (i,r) in rows.enumerated() where r.cost<=level{
                    if r.bytes>=gap-option.bytes{
                        var last=r
                        for x in rows[i...] {
                            if x.bytes<gap-option.bytes{break}
                            if x.cost<last.cost || (x.cost==last.cost && x.bytes<last.bytes){last=x}
                        }
                        option.include(last)
                        break
                    }
                    option.include(r)
                }
                if option.beats(best,need:gap,style:preference){best=option}
            }
            var byEffect=Self()
            for r in rows.sorted(by:{$0.cost==$1.cost ? ($0.bytes==$1.bytes ? $0.id<$1.id:$0.bytes>$1.bytes):$0.cost<$1.cost}){
                if byEffect.bytes>=gap{break}
                byEffect.include(r)
            }
            // Trim redundant earlier choices while preserving feasibility.
            if byEffect.bytes>=gap{
                var amount=byEffect.bytes
                var trimmed=Self()
                for r in byEffect.keys.compactMap({lookup[$0]}).sorted(by:{$0.cost==$1.cost ? ($0.bytes==$1.bytes ? $0.id<$1.id:$0.bytes<$1.bytes):$0.cost>$1.cost}){
                    if amount-r.bytes>=gap{amount-=r.bytes}else{trimmed.include(r)}
                }
                if trimmed.beats(best,need:gap,style:preference){best=trimmed}
            }
            best.approximate=true
        }
        return best
    }
}

