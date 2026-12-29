import AppKit
import SwiftUI

struct WebSurvey: Decodable {
    let files, apps, busy, recent, unverified: Int
    let bytes, eligible_auto: Int64
    let busy_apps: [String]?
    let limited: Bool
    var observed: [CareChoice]?

    var summary: String {
        if files == 0 { return limited ? "这轮没能完整核实应用缓存，暂时保留。" : "这轮没有适合清理的应用网页缓存。" }
        return "\(apps) 款应用中核实了 \(files.formatted()) 个旧缓存文件，合计 \(Fmt.bytes(bytes))。"
    }
    var busyLine: String {
        guard let list = busy_apps, !list.isEmpty else {
            return limited ? "这轮仅覆盖部分缓存，不能断定其他应用都空闲。" : "这轮没发现占用这些缓存的应用。"
        }
        let examples = list.prefix(3).joined(separator:"、")
        return "\(examples)" + (list.count > 3 ? " 等 \(list.count) 款应用" : "") + " 仍在使用数据，先保留。退出应用后可重新检查。"
    }
}

struct WebWatch: Codable {
    let checked: Date
    let watching, skipped, deleted_count: Int
    let observed_bytes, deleted_bytes: Int64
    let limited: Bool

    var line: String {
        let result = deleted_count > 0 ? "上次处理了 \(Fmt.bytes(deleted_bytes))。" : ""
        return result + "正在观察 \(watching.formatted()) 个文件，共 \(Fmt.bytes(observed_bytes))。" + (limited ? "分批核验中。" : "")
    }
}

extension CareChoice {
    var isWeb: Bool { kind == "web_cache" }
    var webApp: String? {
        guard isWeb || kind == "web_observed", let suffix = path.components(separatedBy:"/Library/Application Support/").last,
              suffix != path, let name = suffix.split(separator:"/").first else { return nil }
        return String(name)
    }
}

extension CarePlan {
    var webItems: [CareChoice] { eligible.filter(\.isWeb) + (web?.observed ?? []) }
    func webTarget(_ row:CareChoice)->CareChoice? {
        let matches=webItems.filter{($0==row || $0.matureChoice==row) && $0.path.utf8.elementsEqual(row.path.utf8)}
        return matches.count==1 ? matches.first:nil
    }
    var webAnswer: String {
        guard let web else { return "我还没有应用缓存的核验结果。" }
        var result = web.summary
        let apps = Dictionary(grouping:webItems,by:{ $0.webApp ?? $0.title })
            .mapValues { $0.reduce(Int64(0)) { $0 + $1.bytes } }
        if let first = apps.max(by: { a,b in a.value == b.value ? a.key > b.key : a.value < b.value }) {
            result += "其中 \(first.key) 最多，占 \(Fmt.bytes(first.value))。"
        }
        let held = (web.observed ?? []).reduce(Int64(0)) { $0+$1.bytes }
        if held > 0 { result += "其中 " + Fmt.bytes(held) + " 只观察，已排除在清理方案外。" }
        let available=eligible.filter(\.isWeb).reduce(Int64(0)){$0+$1.bytes}
        if available > 0 {result += "可手动核对 " + Fmt.bytes(available) + "。"}
        else if web.bytes > 0 {result += "这轮没有可选的网页缓存。"}
        if web.busy > 0 { result += "\(web.busy) 款应用正在使用，已跳过。" }
        if web.limited && web.files > 0 { result += "还有部分缓存待检查。" }
        return result
    }
}

struct WebCacheLine: View {
    @ObservedObject var model: AppModel
    let survey: WebSurvey
    let readOnly: Bool
    @State private var expanded = false

    var body: some View {
        let on = model.status?.auto_web == true
        let scripts = model.status?.auto_profile_scripts == true
        let watch = model.status?.web_observation
        let blocked = model.status?.web_observation_blocked == true
        DisclosureGroup(isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:6) {
                if blocked { Text("观察记录异常，已暂停本项清理。请先停止本轮观察。") }
                if let watch {
                    Text(watch.line)
                    let excluded = (survey.observed ?? []).reduce(Int64(0)) { $0 + $1.bytes }
                    if excluded > 0 {
                        Text("本次从清理方案中排除了观察名单里的 " + Fmt.bytes(excluded) + "。").foregroundStyle(.primary)
                    }
                    ForEach(survey.observed ?? []) { choice in
                        ReviewRow(Text(choice.title).lineLimit(1)) {
                            Text(Fmt.bytes(choice.bytes)).monospacedDigit()
                            if !readOnly {
                                Button { model.protectWebApp(choice) } label: { Image(systemName:"shield") }
                                    .disabled(!model.canAct).help("一直保留这款应用的缓存")
                            }
                        }
                    }
                }
                if survey.busy > 0 { Text(survey.busyLine) }
                if survey.recent > 0 {
                    Text("保留了 \(survey.recent.formatted()) 个近期使用或更新的条目。")
                }
                if survey.unverified > 0 {
                    Text("\(survey.unverified.formatted()) 项证据不足，未列入方案。")
                }
                if survey.limited { Text("分批检查，当前仅列出本轮核实的部分。") }
                if let last = model.status?.web_watch, on { Text(last.line) }
                HStack {
                    if scripts && !on && watch==nil {
                        Text("应用脚本缓存正在自动核对。要改成只观察，请先在自动清理里关闭这项。")
                    } else if watch == nil {
                        Text(on ? "授权后至少观察 7 天，期满再次核实。" : "已闲置满 30 天的缓存可单独观察。")
                    } else {
                        Text("仅观察，期满自动停止。")
                    }
                    Spacer()
                    if !readOnly && !on && (!scripts || watch != nil || blocked) {
                        Button(watch == nil && !blocked ? "仅观察 30 天" : "停止观察") { model.toggleWebObservation() }
                            .disabled(model.status == nil || !model.canAct || (watch == nil && !blocked && survey.eligible_auto == 0))
                    }
                    if !readOnly && (on || (watch == nil && !blocked)) {
                        Button(on ? "停用网页缓存自动清理" : "设置自动清理…") { model.toggleCleanup(.web) }
                            .disabled(model.status == nil || (!on && !model.canAct))
                    }
                }
            }.reviewExplanation()
                .frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
        } label: {
            HStack {
                Text("应用网页与代码缓存").fontWeight(.medium)
                if survey.apps > 0 { Text("\(survey.apps) 款应用").foregroundStyle(.secondary) }
                Spacer()
                Text(model.status == nil ? "状态待确认" : (blocked ? "观察待核实" : watch != nil ? (watch?.waiting == true ? "受保护 · 待复核" : "仅观察中") : (on ? "自动清理已开" : "自动清理已关"))).foregroundStyle(.secondary)
                if survey.bytes > 0 {
                    let held=(survey.observed ?? []).reduce(Int64(0)){$0+$1.bytes}
                    if held > 0 {Text("只观察 " + Fmt.bytes(held)).foregroundStyle(.secondary).monospacedDigit()}
                    Text("共查到 " + Fmt.bytes(survey.bytes)).monospacedDigit()
                }
            }
        }
    }
}

extension PetStatus {
    var webAutomationSummary:String{
        if web_observation_blocked==true{return "观察记录需要复核，网页和应用脚本缓存都先保留。"}
        if let watch=web_observation{return watch.line}
        var active=[String]()
        if auto_web==true {active.append("网页缓存")}
        if auto_profile_scripts==true {active.append("应用脚本缓存")}
        guard !active.isEmpty else{return "网页和应用脚本缓存的自动清理都已关闭。可以在「清理空间 → 自动清理与观察」分别开启。"}
        let summary=active.joined(separator:"、")+"已开。闲置 30 天后再观察至少 7 天，核实 3 次才会清理。"
        if active.count>1{return summary}
        return summary + ((auto_web==true ? web_watch:profile_scripts_watch)?.line ?? "等待首次观察。")
    }
}
