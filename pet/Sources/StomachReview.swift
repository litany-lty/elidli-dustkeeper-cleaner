import AppKit
import SwiftUI

enum StomachGroup: String, CaseIterable {
    case graphics = "图形编译缓存"
    case installers = "安装包"
    case personal = "作品与资料"
    case duplicates = "重复副本"
    case updates = "应用更新与迁移"
    case dependencies = "依赖与构建"
    case caches = "其他缓存"
    case other = "其他暂存"
}

extension StomachEntry {
    var reviewGroup: StomachGroup {
        if kind == "duplicate" { return .duplicates }
        let path = (pendingBites.first?.orig ?? "").lowercased()
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        if path.contains("/org.blenderfoundation.blender/") &&
            ["com.apple.gpuarchiver","com.apple.metal","com.apple.metalfe"].contains(name) { return .graphics }
        if kind == "installer" || ["xip","dmg","pkg","mpkg","apk","ipa"].contains(ext) { return .installers }
        if kind == "deps" || kind == "build_cache" { return .dependencies }
        if ["cache","disk_cache","tool_cache"].contains(kind) {
            if ["updater",".update",".shipit","migration"].contains(where: name.contains) { return .updates }
            return .caches
        }
        if ["fed","old_download","old_media","render_frames","ai_report","old_version","dated_dir"].contains(kind) {
            return .personal
        }
        return .other
    }

    var reviewTitle: String {
        switch reviewGroup {
        case .graphics:
            let name = (pendingBites.first?.orig ?? "") as NSString
            if name.lastPathComponent == "com.apple.gpuarchiver" { return "Blender · GPU 编译缓存" }
            if name.lastPathComponent == "com.apple.metalfe" { return "Blender · Metal 前端缓存" }
            return "Blender · Metal 着色器缓存"
        case .duplicates: return "暂存的重复副本 · \(pendingBites.count) 份"
        case .updates:
            let name = ((pendingBites.first?.orig ?? "") as NSString).lastPathComponent
            return name.lowercased().contains("migration") ? "应用迁移备份 · " + name : "应用更新 · " + name
        default: return title
        }
    }

    static func overview(_ entries: [StomachEntry]) -> String {
        guard !entries.isEmpty else { return "打开「胃里」了，暂存记录以这里的最新清单为准。" }
        let grouped = Dictionary(grouping: entries, by: \.reviewGroup)
        let sizes = grouped.mapValues { $0.reduce(Int64(0)) { $0 + $1.bytes } }
        let top = sizes.sorted { $0.value > $1.value }.prefix(2).map {
            $0.key.rawValue + " " + Fmt.bytes($0.value)
        }.joined(separator: "、")
        return "我胃里暂存了 \(entries.count) 项，共 \(Fmt.bytes(sizes.values.reduce(0,+)))。占得最多的是\(top)。点「核对」能看详情。"
    }

    var reviewAdvice: String {
        if sort_active == true {
            return kind == "sort_render" ? "只在脚本和成片未变、原位仍为空且无活动时，到期自动永久删除。" : "只在原位有完全相同的替代文件时，到期自动永久删除。"
        }
        if kind=="sort_render" || kind=="sort_download" {return "这批托管已暂停，可以恢复原文件。"}
        if digest_paused == false { return "本次授权下自动暂存。到期前可以放回原处。" }
        switch reviewGroup {
        case .graphics: return "Blender 编译缓存可重建。先核对指纹，恢复前检查原位置。"
        case .installers: return "先确认已安装的版本，离线重装或需要回退时请保留。"
        case .personal: return "可能是唯一的作品或资料，先核对其他位置的原件。"
        case .duplicates: return keep_path?.isEmpty != false ? "旧记录缺少保留路径，先选择原件核对。" : "可重新核对保留件是否仍在、内容是否一致。"
        case .updates: return "可能含待安装更新或迁移备份，建议保留。"
        case .dependencies: return "可能含本地修改或离线依赖，先确认工程还能重建。"
        case .caches: return "缓存目录也可能包含应用状态，请先核对。"
        case .other: return "仅凭名称或时间无法确认用途，建议保留。"
        }
    }
}

struct StoredFinding: Decodable {
    let message: String
    let matched, changed: Bool
}

struct StomachGroupPicker: View {
    let entries: [StomachEntry]
    @Binding var group: StomachGroup?

    var body: some View {
        let groups = Dictionary(grouping: entries, by: \.reviewGroup)
        let totals = groups.mapValues { $0.reduce(Int64(0)) { $0 + $1.bytes } }
        HStack {
            Picker("暂存类型", selection: $group) {
                Text("全部 · \(entries.count) 项").tag(nil as StomachGroup?)
                ForEach(groups.keys.sorted { (totals[$0] ?? 0) > (totals[$1] ?? 0) }, id: \.self) { key in
                    Text(key.rawValue + " · " + Fmt.bytes(totals[key] ?? 0)).tag(Optional(key))
                }
            }.labelsHidden().fixedSize()
            Spacer()
            if let group,let shown=groups[group] {
                Text("\(shown.count) 项").reviewNote()
            }
        }
        .padding(.horizontal,18).padding(.vertical,8)
        .onChange(of: entries) { values in
            if let key = group, !values.contains(where: { $0.reviewGroup == key }) { group = nil }
        }
    }
}

extension StomachView {
    func verify(_ entry: StomachEntry, choose: Bool = false) {
        guard model.canAct, checking == nil else { return }
        var args = ["review-stored","--id",entry.id,"--budget","45s"]
        if choose {
            let panel = NSOpenPanel()
            panel.title = "选择要和暂存内容核对的保留件"
            panel.prompt = "只读核对"
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            args += ["--path",url.path]
        }
        guard model.canAct, model.stomach.contains(entry) else { return }
        checking = entry.id
        findings.removeValue(forKey: entry.id)
        ForageCLI.shared.run(args, as: StoredFinding.self) { result in
            checking = nil
            guard model.stomach.contains(entry) else { return }
            switch result {
            case .success(let finding): findings[entry.id] = finding
            case .failure(let err): model.alert("未能完成核对",err.localizedDescription)
            }
        }
    }
}
