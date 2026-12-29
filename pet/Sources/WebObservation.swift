import Foundation

struct WebObservation: Codable,ObservationReport {
    let started, checked, until: Date
    let watching, stable, busy: Int
    let observed_bytes, stable_bytes: Int64
    let limited: Bool
    let missing: Int?
    let missing_bytes: Int64?

    var pause_reason: String?
    var trackedBytes: Int64 { observed_bytes + (missing_bytes ?? 0) }
    var waiting: Bool { watching == 0 && (limited || (missing ?? 0) > 0) }
    var line: String {
        let ending = until.formatted(date:.abbreviated,time:.shortened)
        let time = checked.formatted(date:.abbreviated,time:.shortened)
        let gap = max(0, missing ?? 0)
        var text: String
        if waiting {
            let why: String
            switch pause_reason {
            case "gap": why = "复核间隔已超过 4 天"
            case "settings": why = "观察条件已变"
            case "policy": why = "自动清理设置已变"
            default: why = "暂未取得完整证据"
            }
            let original = gap > 0 ? "原记录 \(gap.formatted()) 个文件，约 \(Fmt.bytes(trackedBytes))。" : ""
            text = original + why + "，等待重新核实。观察名单仍受保护。"
        } else {
            text = "核实了 \(watching.formatted()) 个文件，共 \(Fmt.bytes(observed_bytes))。"
            if gap > 0 { text += "另有 \(gap.formatted()) 个待复核，仍受保护。" }
            text += stable > 0 ? "\(Fmt.bytes(stable_bytes)) 已连续核实满 7 天。" : "还没有连续核实满 7 天的文件。"
        }
        return text + "上次检查 \(time)，到 \(ending) 自动停止，不会删除。"
    }
}

extension AppModel {
    func toggleWebObservation() {
        guard canAct, let s = status else { return }
        let stop = s.web_observation != nil || s.web_observation_blocked == true
        guard stop || (s.auto_web != true && s.auto_profile_scripts != true) else { return }
        observe("web",\.web_observation,stop:stop,stopped:"已停止观察，本轮没有删除文件。")
    }
}
