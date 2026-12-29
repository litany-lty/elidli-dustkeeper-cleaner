import Foundation

/// These are the only extra attributes a deep scan may send. No free text,
/// version strings, hashes, file names or recovery identifiers cross this boundary.
enum DeepProof:String, Codable, CaseIterable {
    case sameAPK, volatileCopy, priorAPK, latestAPK, restorable, track, rust, buildExtra, master, test, preview, video, sequence, asset, model, installer, archive, same, anchor, unresolved
    var choices:[CleanupQuestion.Call] {
        switch self {
        case .sameAPK,.same:return [.checkPaths,.checkLinks,.keepProject]
        case .volatileCopy:return [.keepRelease,.checkPaths]
        case .priorAPK:return [.checkVersion,.keepRelease,.waitActivity]
        case .latestAPK,.installer:return [.keepRelease,.checkPurpose]
        case .restorable:return [.checkTrack,.checkLinks,.keepProject]
        case .rust:return [.checkRebuild,.waitCost,.waitActivity]
        case .track,.unresolved:return [.waitEvidence,.keepProject,.checkPurpose]
        case .test,.sequence:return [.keepFrames,.checkLinks,.checkTrial,.waitActivity]
        case .master:return [.checkSource,.keepProject,.checkEdit]
        case .preview:return [.checkTrial,.checkEdit,.keepProject,.waitActivity]
        case .video:return [.checkOutput,.checkLinks,.keepProject]
        case .anchor:return [.keepRestore,.checkLinks]
        case .asset,.model,.archive:return [.keepProject,.checkReuse,.checkSource]
        case .buildExtra:return [.keepProject,.checkSource,.waitEvidence]
        }
    }
    var title:String{
        switch self {
        case .sameAPK:return "内容相同的安装包"
        case .same:return "内容相同的副本"
        case .volatileCopy:return "相同副本可能被覆盖"
        case .priorAPK:return "同应用较早的构建"
        case .latestAPK:return "本次看到的较新构建"
        case .restorable:return "能从视频还原的裸流"
        case .track:return "未证实能还原的裸流"
        case .rust:return "Rust 编译中间文件"
        case .buildExtra:return "编译目录中的其他文件"
        case .master:return "疑似母版或成片"
        case .test:return "试渲与验收图"
        case .sequence:return "序列帧"
        case .preview:return "预览与试片"
        case .video:return "其他视频"
        case .asset:return "工程与素材"
        case .model:return "本地模型"
        case .archive:return "归档与映像"
        case .installer:return "安装与更新文件"
        case .anchor:return "其他文件依赖的保留件"
        case .unresolved:return "证据不足"
        }
    }
    var reason:String{
        switch self{
        case .sameAPK:return "整包 SHA-256 相同。另一份仍在，但旧下载链接或测试脚本可能依赖原路径。"
        case .volatileCopy:return "内容相同，但参照在临时或滚动构建位置。下次编译或清缓存可能覆盖它，先保留带版本的文件。"
        case .same:return "完整内容一致。若程序分别使用两处路径，优先保留路径。"
        case .priorAPK:return "同一包名下有更高构建号。不同设备、签名或测试用途可能不兼容，移除将失去旧版回退。"
        case .latestAPK,.installer:return "尚无替代证据，可能需要离线安装或回退。"
        case .restorable:return "已从保留视频逐字节还原核对。脚本如果直接用裸流，仍需先恢复。"
        case .track:return "没有核实可完整还原的保留视频，不能只看文件名或时长。"
        case .rust:return "同一工程有 Cargo.toml 和 Cargo.lock。通常可重新编译，需保留依赖、工具链和自定义构建产物。"
        case .buildExtra:return "这里可能有可执行文件、原生库、脚本或字体。没有逐项证明可重建，先保留。"
        case .master:return "可能含唯一剪辑、净版或高规格导出。确认无需重剪前先保留。"
        case .test:return "目录和名称有试验特征。网页、动画或评测脚本可能逐帧读取，先核对引用。"
        case .sequence:return "帧序列缺一张也可能影响重剪，不能靠成片还原。"
        case .preview:return "有对照或试片特征。定稿后再确认是否还要回看，旧剪辑未必能重现。"
        case .video:return "没有核实同内容保留件，可能是唯一导出。"
        case .model:return "可能由多个项目共同使用，先确认还可重新下载。"
        case .archive,.asset:return "可能包含源文件或独有素材，先确认交付物能否替代。"
        case .anchor:return "本轮其他判断依赖这份文件。不要与副本一起处理。"
        case .unresolved:return "无法核实格式、版本或重建条件。保留原状。"
        }
    }
}

struct DeepRef:Codable,Equatable {
    let path:String
    let inode:UInt64
    let size,modified,changed,exclusive:Int64
    var valid:Bool{
        let allowed=PersonalFile.roots.contains(String(path.split(separator:"/").first ?? "")) ||
            [".codex/visualizations/",".minimax/bunny/spaces/",".workbuddy/workspace/sessions/"].contains(where:{path.hasPrefix($0)})
        return allowed && VolumeInventory.safe(path,area:"home",file:true) && path.utf8.count<=1100 &&
            inode>0 && size>0 && size<1<<47 && modified>0 && changed>0 && exclusive>=0 && exclusive<1<<47
    }
}
struct DeepScope:Codable{
    static let format="dustkeeper.review/1"
    let schema:String
    let files,references:[DeepRef]
    var valid:Bool{
        guard schema==Self.format,(1...60000).contains(files.count),references.count<=10000 else{return false}
        var seen=Set<UInt64>(),paths=Set<String>()
        return (files+references).allSatisfy{$0.valid && seen.insert($0.inode).inserted && paths.insert($0.path).inserted}
    }
}

// Local only. Never include script matches, registry counts, or source text
// in Fact. Literal mentions increase caution but cannot prove disuse.
struct DeepNotes:Decodable {
    let scripts,registry:Int
    let compared:Bool
    let unconfirmed:Int
    var valid:Bool{(0...3000).contains(scripts) && (0...8192).contains(registry) &&
        unconfirmed>=0 && unconfirmed<=registry && (!compared || registry>0)}
}
struct DeepMember:Decodable,Identifiable {
    var mentions:Int?=nil
    let file:DeepRef
    let peer:DeepRef?
    let code:Int64?
    let version:String?
    var id:UInt64{file.inode}
}
struct DeepRow:Decodable,Identifiable {
    let folder:String
    let kind:DeepProof
    let family:String?
    let members:[DeepMember]
    let bytes:Int64
    let days,quiet:Int
    let busy,source,numbered,output:Bool
    var notes:DeepNotes?=nil
    var advisory:String?{
        guard !busy,let n=notes,n.valid else{return nil}
        if kind == .rust{
            if !n.compared{return "本机依赖未核全，重建可能需要联网。"}
            if n.unconfirmed>0{return "锁定的 \(n.registry) 项公共依赖里，有 \(n.unconfirmed) 项在默认源码目录未核到。部分可能只供其他平台，重建前确认下载条件。"}
            return "默认源码目录中找到 \(n.registry) 项依赖的清单。尚未重编，仍要确认工具链。"
        }
        guard n.scripts>0 else{return nil}
        let hits=members.filter{($0.mentions ?? 0)>0}.count
        if hits>0{return "保留原路径。\(hits) 份文件的名称在项目脚本或网页中出现过，可能存在同名或旧引用。"}
        return "已看过 \(n.scripts.formatted()) 份脚本或网页，未见文件名直接出现。仍可能通过变量拼接路径。"
    }
    var id:String{"deep/"+String(members.first?.id ?? 0)}
    var title:String{
        let last=(folder as NSString).lastPathComponent
        if last=="src-tauri"{return ((folder as NSString).deletingLastPathComponent as NSString).lastPathComponent}
        return last
    }
    var evidence:String{
        let versions=members.compactMap(\.code)
        if let lo=versions.min(),let hi=versions.max(){
            return "构建号 "+(lo==hi ? String(lo):"\(lo)–\(hi)")+" · "+(family ?? "")
        }
        return folder
    }
    var valid:Bool{
        guard notes?.valid != false,!members.isEmpty, members.count<=60000,days>=0,quiet>=0,
              VolumeInventory.safe(folder,area:"home",file:true),bytes>0,
              bytes==members.reduce(Int64(0),{GoalMath.add($0,$1.file.exclusive)})else{return false}
        for m in members {
            guard (0...(notes?.scripts ?? 0)).contains(m.mentions ?? 0),m.file.valid,m.file.exclusive>0,m.file.path.hasPrefix(folder+"/") else{return false}
            if let p=m.peer,(!p.valid || p.inode==m.file.inode || p.path==m.file.path){return false}
            if [.same,.sameAPK,.restorable,.priorAPK].contains(kind),m.peer==nil{return false}
        }
        return (kind != .rust && kind != .buildExtra) || source
    }
    var proof:DeepProof {
        guard kind == .sameAPK || kind == .same else{return kind}
        for m in members {
            guard let path=m.peer?.path.lowercased() else{return .unresolved}
            let segments=Set(path.split(separator:"/"))
            if !segments.isDisjoint(with:["tmp","temp","caches","cache","intermediates","deriveddata"]) ||
                path.contains("/build/outputs/") || path.contains("/target/debug/") ||
                path.hasSuffix("/app-debug.apk") || path.hasSuffix("/app-release.apk"){
                return .volatileCopy
            }
        }
        return kind
    }
    var fact:CleanupQuestion.Fact{
        var signals=[CleanupQuestion.Signal]()
        if source{signals.append(.source)}
        if output{signals.append(.output)}
        if numbered{signals.append(.sequence)}
        if kind == .master{signals.append(.master)}
        if kind == .preview || kind == .test{signals.append(.trial)}
        if kind == .rust || kind == .buildExtra{signals.append(.build)}
        if kind == .anchor{signals.append(.recovery)}
        if kind == .unresolved{signals.append(.uncertain)}
        return .init(.workspace,bytes:bytes,files:members.count,unchanged:days,quiet:quiet,numbered:numbered,
                     recent:days==0,signals:signals,proof:proof)
    }
    enum Category:Int, CaseIterable {
        case covered,rebuild,review,keep
        var label:String {
            switch self{
            case .covered:return "有副本或可还原"
            case .rebuild:return "有望重建"
            case .review:return "需取舍"
            case .keep:return "先保留"
            }
        }
    }
    var category:Category {
        guard !busy else{return .keep}
        switch proof{
        case .sameAPK,.same,.restorable:return .covered
        case .rust:return .rebuild
        case .priorAPK,.preview,.test:return .review
        default:return .keep
        }
    }
    var pictureCandidate:Bool{
        guard !busy,kind == .test || kind == .sequence || kind == .same else{return false}
        return members.contains{file in
            let ext=(file.file.path as NSString).pathExtension.lowercased()
            return ext=="png" || ext=="jpg" || ext=="jpeg"
        }
    }
    var localTitle:String {
        if busy{return "暂留 · 占用未排除"}
        switch proof{
        case .volatileCopy:return "保留稳定版本"
        case .sameAPK,.same,.restorable:return members.contains(where:{($0.mentions ?? 0)>0}) ? "保留原路径":"先核对保留的那份"
        case .rust:return (notes?.unconfirmed ?? 0)>0 ? "先确认重建条件":"可考虑重建"
        case .priorAPK:return "确认回退需求"
        case .preview,.test:return "确认是否定稿"
        default:return "建议保留"
        }
    }
}
struct DeepReview:Decodable {
    let schema:String
    let at:Int64
    let requested,visited,skipped,changed,protected,shared:Int
    let limited,activity:Bool
    let rows:[DeepRow]
    var bytes:Int64{rows.reduce(0){GoalMath.add($0,$1.bytes)}}
    var count:Int{rows.reduce(0){$0+$1.members.count}}
    var valid:Bool{
        guard schema==DeepScope.format,at>0,(0...60000).contains(requested),
              [visited,skipped,changed,protected,shared].allSatisfy({(0...20_000_000).contains($0)}),
              count<=60000,requested==0 || count+skipped+changed+protected+shared==requested else{return false}
        var ids=Set<UInt64>(),paths=Set<String>()
        return rows.allSatisfy{g in g.valid && (activity || g.busy) && g.members.allSatisfy{
            ids.insert($0.id).inserted && paths.insert($0.file.path).inserted
        }}
    }
    var scope:DeepScope{
        let files=rows.flatMap{$0.members.map(\.file)}
        var ids=Set(files.map(\.inode))
        let refs=rows.flatMap{$0.members.compactMap(\.peer)}.filter{ids.insert($0.inode).inserted}
        return DeepScope(schema:schema,files:files,references:refs)
    }
}

