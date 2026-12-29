import Foundation

/// A read-only explanation for an occupied location. There is deliberately
/// no size, path, permission, execution mode or network callback in a verdict.
/// Only a fresh WorkProof can offer an independently verified subset.
enum LocalReview:String {
    case active,weights,rollback,updater,owned,dependency,offline,references,parts,index,missing,original
    var needsProtection:Bool {
        switch self {
        case .parts,.index,.dependency,.offline:return false
        default:return true
        }
    }
    var text:String{
        switch self {
        case .active:return "工作区仍在使用或最近在写入。请等任务结束，保留工程和回退文件。"
        case .weights:return "包含模型文件。即使在缓存目录里，也可能是唯一的离线权重。请先查来源和使用它的程序。"
        case .rollback:return "安装包可能用于发布或回退。即使版本号相同，也要核对签名、完整内容和设备状态。"
        case .updater:return "更新可能还没完成。保留待装包和更新记录，只单独核实已有完整副本的外层压缩包。"
        case .owned:return "由原应用管理，保留本地历史、数据库、运行环境和恢复点。"
        case .dependency:return "锁文件只能说明依赖版本。先核对下载来源、本地改动、原生组件和离线重装条件。"
        case .offline:return "清理后可能需要联网重新下载。请先确认仍能取得同版工具，保留本地编译和修改过的部分。"
        case .references:return "别处可能还引用同一批数据。先查硬链接、共享块和实际独占量。"
        case .parts:return "只核实编译库中能逐字节还原的独占副本，保留工程、库和构建记录。"
        case .index:return "到「核实工作文件」检查独立索引。编译产物、历史和锁文件继续保留。"
        case .missing:return "缺少完整的来源、使用或恢复证据。先保留，不能把整组占用算成可清空间。"
        case .original:return "保留原件。先确认交付、备份和引用关系，避免移除唯一版本。"
        }
    }

    static func assess(_ tags:Set<ObservationTag>)->Self? {
        func has(_ candidates:ObservationTag...)->Bool{!tags.isDisjoint(with:candidates)}
        if has(.model){return .weights}
        if has(.pending,.updateMeta) || (has(.update) && has(.installedOpen,.payloadPartial)){return .updater}
        if has(.active,.workspaceOpen,.parentOpen,.buildOpen,.changing,.installedOpen,.mounted){return .active}
        if has(.backup,.migration,.history,.system,.database,.service,.virtualMachine,.session){return .owned}
        if has(.update,.distribution,.versions,.installer,.differentSeal) || (has(.package) && has(.app,.build)){return .rollback}
        if has(.source,.frames,.project) && !has(.dependency,.virtualEnv){return .original}
        if has(.installed,.runtime,.container){return .owned}
        if has(.dependency,.virtualEnv) || (has(.lockfile) && !has(.incremental,.compile)){return .dependency}
        if has(.cache) && has(.package,.manager){return .offline}
        if has(.privateNone) && has(.externalClones,.externalLink){return .references}
        if has(.coverageLimited,.partialProbe,.unknown,.privateUnknown,.linkUnknown,.linksSkipped){return .missing}
        if has(.index,.incremental){return .index}
        if has(.objects,.compile,.build){return .parts}
        if has(.ide,.cache,.mixed,.archive,.download,.noManifest){return .missing}
        return nil
    }
}

extension VolumeInventory.Row {
    var localReview:LocalReview? {
        var tags=Set<ObservationTag>()
        let parts=Set(folder.lowercased().split(separator:"/").map(String.init))
        if active || observed{tags.insert(.active)}
        if partial{tags.insert(.coverageLimited)}
        if mix["model",default:0]>0 || format=="model" {tags.insert(.model)}
        if mix["installer",default:0]>0 || format=="installer"{tags.insert(.installer)}
        if mix["database",default:0]>0{tags.insert(.database)}
        if mix["source",default:0]>0 && kind=="cache"{tags.insert(.source)}
        if !parts.isDisjoint(with:["pending","staging"]) && kind=="update" {tags.insert(.pending)}
        if parts.contains("_npx") && parts.contains(".npm"){tags.formUnion([.cache,.package,.manager])}
        if parts.contains("node_modules") || parts.contains(".venv") || kind=="deps" {tags.insert(.dependency)}
        if evidence=="lockPresent" || evidence=="lockMismatch" {tags.insert(.lockfile)}
        if kind=="update" {tags.insert(.update)}
        if kind=="history" {tags.insert(.history)}
        if kind=="build"{tags.insert(.build)}
        if kind=="derived" && parts.contains("incremental"){tags.insert(.incremental)}
        if kind=="downloads" && format=="archive" {tags.insert(.download)}
        return LocalReview.assess(tags)
    }
}
