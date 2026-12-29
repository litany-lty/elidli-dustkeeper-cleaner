import SwiftUI

struct UpdateObservation: Codable,ObservationReport {
    struct Group: Codable {
        let product, old, installed, successor, kind, note: String
        let bytes: Int64
        let checks, days: Int
        var previous_checks: Int?
        var previous_phase, pause_reason: String?
        var progress: String {
            guard checks > 0 else {
                if let previous = previous_checks, previous > 0 { return "上次 \(previous) 次 · 待复核" }
                return "待重新核验"
            }
            return days == 0 ? "已核验 \(checks) 次 · 首日" : "已核验 \(checks) 次 · 跨 \(days) 天"
        }
        var brief: String {
            if checks == 0 {
                let why = pause_reason == "settings" ? "观察条件有变化" : (pause_reason == "gap" ? "复核间隔过长" : "还需核实")
                return "\(product) \(why)，\(progress)，先保留"
            }
            switch kind {
            case "lower_need": return "\(product) 已有同构建的新版包，保留旧包的必要性较低"
            case "pending": return "\(product) 还有更新待完成，先留着"
            case "watch": return "\(product) \(progress)"
            case "fallback": return "\(product) 暂缺其他离线安装包，留作回退"
            default: return "\(product) 的证据不连续，已保护"
            }
        }
    }
    let started, checked, until: Date
    let finished: Bool
    let groups: [Group]
    var bytes: Int64 { groups.reduce(0){$0 + $1.bytes} }
    var line: String {
        let prefix = finished ? "观察结束。" : "正在观察 \(groups.count) 组旧更新。"
        let result = groups.prefix(3).map(\.brief).joined(separator:"。")
        let ending = finished ? "没有删除文件。" : "到 \(until.formatted(date:.abbreviated,time:.shortened)) 自动停止，不会删除。"
        return prefix + (result.isEmpty ? "" : result + "。") + ending
    }
}
extension AppModel {
    func toggleUpdateObservation() {
        guard canAct, let s = status else {return}
        let stop = s.update_observation?.finished == false || s.update_observation_blocked == true
        observe("update",\.update_observation,stop:stop,stopped:"已停止观察旧更新，暂存继续保留。")
    }
}

struct UpdateObservationLine: View {
    @ObservedObject var model: AppModel
    let eligible: Bool
    let readOnly: Bool
    @State private var expanded = false
    var body: some View {
        let watch = model.status?.update_observation
        let blocked = model.status?.update_observation_blocked == true
        let active = watch?.finished == false || blocked
        if eligible || watch != nil || blocked {
            DisclosureGroup(isExpanded:$expanded) {
                VStack(alignment:.leading,spacing:8) {
                    if blocked {
                        Text("观察记录没能通过校验，文件继续保留。可先停止观察，再开始新一轮。").foregroundStyle(.orange)
                    } else if let watch {
                        ForEach(watch.groups.indices,id:\.self) { index in
                            let g = watch.groups[index]
                            VStack(alignment:.leading,spacing:3) {
                                ReviewRow(Text("\(g.product)  \(g.old)").fontWeight(.medium),
                                    Text(g.progress).monospacedDigit())
                                Text(g.note).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                            }
                        }
                        Text("上次检查 \(watch.checked.formatted(date:.abbreviated,time:.shortened))  ·  \(watch.finished ? "已结束" : "截止") \(watch.until.formatted(date:.abbreviated,time:.shortened))")
                            .reviewNote(.caption)
                    }
                    Text("仅观察首批旧包。运行时通常每 12 小时复查，至少间隔 24 小时才累计一次。连续满 14 天且至少 5 次核验后评估回退需要，到期不删除。")
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    if !readOnly {
                        Button(active ? "停止观察" : "仅观察 30 天") {model.toggleUpdateObservation()}
                            .disabled(!model.canAct || model.status == nil)
                    }
                }.font(.callout).padding(.top,6)
            } label: {
                HStack {
                    Text("旧更新包").fontWeight(.medium)
                    if blocked { Text("观察已暂停").foregroundStyle(.orange) }
                    else if let watch {
                        Text(watch.finished ? "已结束" : (watch.groups.contains { $0.checks == 0 } ? "仅观察 · 待复核" : "仅观察")).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(watch.groups.count) 组 · \(Fmt.bytes(watch.bytes))").monospacedDigit()
                    } else {Text("可仅观察").foregroundStyle(.secondary)}
                }
            }
        }
    }
}

extension AppModel {
    func showObservation(_ q:CareQuestion) {
        guard let status else {alert("观察详情","暂时没读到最新记录。");return}
        var title="观察详情", lines=[String]()
        switch q {
        case .updateProgress:
            title="旧更新包 · 仅观察"
            if let o=status.update_observation,!((status.update_observation_blocked) ?? false) {
                for g in o.groups {
                    lines.append("\(g.product) \(g.old) · \(Fmt.bytes(g.bytes))\n\(g.progress)\n\(g.note)")
                }
                lines.append("上次检查 \(o.checked.formatted(date:.abbreviated,time:.shortened))。\(o.finished ? "已结束。" : "截止 " + o.until.formatted(date:.abbreviated,time:.shortened) + "。")每隔至少 24 小时累计一次，满 14 天且核验至少 5 次后评估。到期不删除。")
            }
        case .archives:
            title="旧暂存缓存"
            lines.append(status.archiveReply)
            for kind in Set(status.archives?.groups?.map(\.kind) ?? []).sorted() {
                lines.append(status.archiveReply(for:kind,now:Date()))
            }
        case .webPolicy:
            title="应用缓存 · 仅观察"
            if let w=status.web_observation,status.web_observation_blocked != true {
                lines.append("本轮名单约 \(Fmt.bytes(w.trackedBytes))。"+w.line)
                lines.append("至少闲置 30 天，观察满 7 天且核实 3 次才算稳定。仅观察不授权自动清理。")
            }
        default:break
        }
        alert(title,lines.isEmpty ? "当前没有可核实的记录。" : lines.joined(separator:"\n\n"))
    }
}
