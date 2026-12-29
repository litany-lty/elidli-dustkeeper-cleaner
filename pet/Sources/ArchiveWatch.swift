import SwiftUI

struct ArchiveSummary: Codable,ObservationReport {
    struct Group: Codable {
        let kind: String
        let earliest: Date
        let checks: Int
        let protected: Bool
        let bytes: Int64
    }
    var groups: [Group]?
    let checked: Date
    let until: Date?
    let watching, skipped: Int
    let observed_bytes, protected_bytes, deleted_bytes: Int64
    let limited: Bool

    var line: String {
        guard watching > 0 else { return limited ? "本次核验受限，暂时保留" : "本次没有符合条件的旧缓存" }
        let candidate = max(0, observed_bytes - protected_bytes)
        let protected = protected_bytes > 0 ? "，其中 \(Fmt.bytes(protected_bytes)) 受保护" : ""
        let scope = candidate > 0 && protected_bytes > 0 ? "，其余 \(Fmt.bytes(candidate)) 待复核" : ""
        return "\(watching) 组共 \(Fmt.bytes(observed_bytes))\(protected)\(scope)" + (limited ? "，本次核验受限" : "")
    }
}

struct ArchiveAdvice: Decodable {
    let kind, label, basis: String
    let bytes: Int64
    let records, days: Int
    let protected: Bool
    var mode: String
    var checks: Int
    var first, earliest: Date?

    var line: String {
        if protected { return "你曾跳过，\(Fmt.bytes(bytes)) 不会自动删除" }
        if mode == "off" { return "可单独观察 \(days) 天 · 未开启" }
        let note = mode == "auto" ? "授权后观察" : "仅观察，不删除"
        if checks == 0 { return "\(note) · 至少 \(days) 天 · 等待首次核验" }
        let when = earliest.map { " · 最早 " + $0.formatted(date:.abbreviated,time:.shortened) + " 再评估" } ?? ""
        return "\(note) · \(days) 天 · 已核验 \(checks) 次" + when
    }
}

extension PetStatus {
    func archiveReply(for kind: String, now: Date) -> String {
        if auto_archives == true {
            let coverage=CleanupCoverage(self)
            if (coverage.approved ?? 0)==0 { return coverage.archiveNote }
        }
        let name = ["metal":"Blender","gradle":"Gradle","go":"Go","browser":"浏览器"][kind] ?? ""
        let list = archives?.groups?.filter { $0.kind == kind } ?? []
        guard !list.isEmpty else {
            if auto_archives == true {
                let state = archives == nil ? "等待首次核对" : "本轮未确认有符合条件的 \(name) 旧缓存"
                return "\(state)。仅逐组授权的旧暂存会自动复核。可在「胃里与恢复」核对 \(name) 的授权。"
            }
            return "\(name) 旧缓存未开启自动清理。本轮没有正在观察的匹配项。"
        }
        guard let next = list.filter({ !$0.protected }).min(by:{ $0.earliest < $1.earliest }) else {
            return "\(name) 旧缓存受跳过记录保护，我不会自动删除。"
        }
        let when = next.earliest > now ? "最早 " + next.earliest.formatted(date:.abbreviated,time:.shortened) + " 复核。" : "已到复核期，还需检查变化和占用。"
        let mode = auto_archives == true ? "仅逐组授权且复核通过的旧缓存会自动清理。" : "我只观察，不会删除。"
        return "\(name) 旧缓存 \(Fmt.bytes(next.bytes)) 已核验 \(next.checks) 次。" + when + mode
    }
    var archiveReply: String {
        let auto = auto_archives == true
        if auto_archives == true {
            let coverage=CleanupCoverage(self)
            if (coverage.approved ?? 0)==0 { return coverage.archiveNote }
        }
        guard let r = archives else {
            return auto ? "旧暂存只处理单独同意的组。可在「胃里与恢复」核对。" : "旧暂存缓存自动清理已关。可以在「清理空间 → 自动清理与观察」先仅观察 30 天。"
        }
        let until = r.until.map { "到" + $0.formatted(date:.abbreviated,time:.omitted) } ?? ""
        let policy = auto ? "自动清理已开，到期还要复核。" : "仅观察\(until)，不会删除。"
        let next=r.groups?.filter{!$0.protected}.map(\.earliest).min()
        let when=next.map{"最早 " + $0.formatted(date:.abbreviated,time:.shortened) + " 复核。"} ?? ""
        return "\(policy)\(r.line)。\(when)浏览器和 Gradle 至少 7 天，Blender 和 Go 至少 14 天。"
    }
}

extension AppModel {
    func clearArchiveForecasts() {
        func update(_ review: inout LocalSpaceReview) {
            for i in review.stored.indices {
                guard var a = review.stored[i].archive else { continue }
                let id = review.stored[i].entry_id
                let approved = stomach.contains { $0.id == id && $0.archive_active == true }
                a.mode = status?.auto_archives == true && approved ? "auto" : (status?.archives?.until != nil ? "observe" : "off")
                a.checks = 0
                a.first = nil
                a.earliest = nil
                review.stored[i].archive = a
            }
        }
        if var p = care.plan { update(&p.report); care.plan = p }
        if var r = spaceReview { update(&r); spaceReview = r }
    }

    func toggleArchiveWatch() {
        guard canAct, let s = status, s.auto_archives != true else { return }
        let stop = s.archives?.until != nil
        observe("archive",\.archives,stop:stop,stopped:"已停止观察旧暂存缓存。")
    }
}

struct ArchiveSection: View {
    @ObservedObject var model: AppModel
    let plan: CarePlan
    let readOnly: Bool
    @State private var expanded = false
    var body: some View {
        let list = plan.report.stored.filter { $0.archive != nil }
        let total = list.compactMap(\.archive).reduce(Int64(0)) { $0 + ($1.protected ? 0 : $1.bytes) }
        let automatic = model.status?.auto_archives == true
        let watching = model.status?.archives?.until != nil
        if !list.isEmpty || automatic || watching {
            DisclosureGroup(isExpanded:$expanded) {
                VStack(alignment:.leading,spacing:10) {
                    ForEach(list) { item in
                        if let a = item.archive {
                            VStack(alignment:.leading,spacing:3) {
                                ReviewRow(Text(a.label).fontWeight(.medium),
                                    Text(Fmt.bytes(a.bytes)).monospacedDigit())
                                Text(a.line).font(.callout)
                                Text(a.basis).reviewNote(.caption)
                            }.fixedSize(horizontal:false,vertical:true)
                        }
                    }
                    if list.isEmpty { Text("本次没有通过核验的旧缓存。").foregroundStyle(.secondary) }
                    HStack {
                        if !automatic && !readOnly {
                            Button(watching ? "停止观察" : "仅观察 30 天") { model.toggleArchiveWatch() }
                                .disabled(model.status == nil || !model.canAct)
                        }
                        Spacer()
                        if !readOnly {
                            Button(automatic ? "停用旧暂存缓存自动清理" : "设置自动清理…") { model.toggleCleanup(.archives) }
                                .disabled(model.status == nil || (!automatic && !model.canAct))
                        }
                    }
                }.padding(.top,8)
            } label: {
                HStack {
                    Text("旧暂存缓存").fontWeight(.medium)
                    Text(automatic ? "逐组授权" : (watching ? "仅观察" : "未开启")).foregroundStyle(.secondary)
                    Spacer()
                    if total > 0 {
                        let overlaps=list.contains{$0.depth?.kind=="renewed" && $0.archive?.protected == false}
                        Text("待复核 " + Fmt.bytes(total) + (overlaps ? " · 与上方暂存重叠" : "")).monospacedDigit()
                    }
                }
            }
        }
    }
}
