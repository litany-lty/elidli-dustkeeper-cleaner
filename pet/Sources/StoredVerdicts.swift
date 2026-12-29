import SwiftUI

struct ReviewDepth: Decodable {
    let kind, note: String
    let bytes: Int64
}

extension LocalSpaceReview {
    var depthItems: [StoredAssessment] { stored.filter { $0.depth != nil } }
    var depthHeading: String {
        let rows=depthItems
        guard !rows.isEmpty else {return limited ? "尚未查到可深入复核的暂存" : "没有剩余暂存需要深入复核"}
        let duplicates=rows.filter{$0.depth?.kind=="duplicate"}
        let total=Fmt.bytes(rows.reduce(Int64(0)){$0+$1.bytes})
        let title="\(rows.count) 组暂存 · \(total)"
        if duplicates.isEmpty {return title}
        return title + "，\(duplicates.count) 组有独立副本"
    }
    var depthAnswer: String {
        let items = depthItems
        guard !items.isEmpty else { return "没有可逐组深入复核的剩余暂存。当前没有清理。" }
        let text = "本轮\(limited ? "部分" : "")复核 \(items.count) 组，共 \(Fmt.bytes(items.reduce(Int64(0)){$0+$1.bytes}))。"
        return text + depthBreakdown
    }
    /// Only explicitly classified cache fragments can follow archive policy.
    /// Describing an independent copy never places it on the observation list.
    var depthAutoCandidates:[ArchiveAdvice] {
        depthItems.compactMap { item -> ArchiveAdvice? in
            guard item.depth?.kind=="renewed",let a=item.archive,!a.protected,a.mode=="auto",
                  a.bytes>0,a.bytes <= (item.depth?.bytes ?? 0) else {return nil}
            return a
        }
    }
    var depthAutomation:String {
        let candidates=depthAutoCandidates
        guard !candidates.isEmpty else {return "这批没有已核实可进入自动复核的缓存。"}
        let labels=candidates.prefix(2).map { a in
            let time=a.earliest.map{"最早 "+$0.formatted(date:.abbreviated,time:.omitted)+" 复核"} ?? "待复核"
            return "\(a.label) \(Fmt.bytes(a.bytes))，\(time)"
        }
        let tail=candidates.count > labels.count ? "等 \(candidates.count) 组" : ""
        return labels.joined(separator:"。") + tail + "。到时仍须通过核验，独立副本不会因此自动删除。"
    }

    var depthBreakdown: String {
        let items = depthItems
        guard !items.isEmpty else {return limited ? "未核实的暂存继续保留。" : "本次未删除文件。"}
        let sums = Dictionary(grouping:items){$0.depth?.kind ?? "hold"}.mapValues{ $0.reduce(Int64(0)){$0 + ($1.depth?.bytes ?? 0)} }
        var text = ""
        if let amount = sums["duplicate"] {text += "\(Fmt.bytes(amount)) 内容重复，独立保留件仍在。"}
        if let amount = sums["renewed"] { text += "\(Fmt.bytes(amount)) 可再生成。" }
        if let amount = sums["purpose"] {text += "\(Fmt.bytes(amount)) 内容一致，路径或用途待确认。"}
        if limited {return text + "本轮覆盖不全，未核实的继续保留。"}
        return text + "其余按用途保留，本次未删除。"
    }
}

struct StoredVerdict: Decodable {
    let kind, label, note: String
    let evidence_bytes: Int64
}

struct VerdictGroup: Identifiable {
    let id, name: String
    let items: [StoredAssessment]
    var bytes: Int64 { items.reduce(0){$0 + $1.bytes} }
}

extension LocalSpaceReview {
    var depthGroups: [VerdictGroup] {
        let labels = [("duplicate","有独立保留件"),("renewed","其中有可再生缓存"),("purpose","内容相同，用途待定"),
                      ("installer","安装和重装凭据"),("partial","原环境已恢复部分组件"),("internal","仅暂存之间吻合"),
                      ("project","项目与构建版本"),("personal","作品、报告和脚本"),("protected","已保护"),("hold","仍需保留")]
        let items = depthItems
        return labels.compactMap { id,label -> VerdictGroup? in
            let rows = items.filter{$0.depth?.kind == id}
            return rows.isEmpty ? nil : VerdictGroup(id:id,name:label,items:rows)
        }
    }

    var verdictGroups: [VerdictGroup] {
        guard !stored.isEmpty,stored.allSatisfy({ $0.verdict != nil }) else { return [] }
        let labels = [("missing","原保留件缺失"),("check","状态有变化"),("redundant","已确认的重复下载"),
                      ("superseded","已被取代的更新"),("installed","本机已有相同版本"),
                      ("rollback","可能用于回退"),("equivalent","内容相同，仍需保留路径"),
                      ("rebuild","有可再生成分"),("protected","已保护的旧缓存"),
                      ("matched_parts","部分组件已重建"),("peer","相同组件也在暂存中"),
                      ("shared","共享磁盘块"),("keep","证据不足，保留整组")]
        return labels.compactMap { id,label -> VerdictGroup? in
            let items = stored.filter { $0.verdict?.kind == id }
            return items.isEmpty ? nil : VerdictGroup(id:id,name:label,items:items)
        }
    }

    func verdictAnswer(_ question: CareQuestion) -> String {
        let list = verdictGroups
        guard !list.isEmpty else { return "本轮还没有逐组结论，请重新核对。" }
        if question == .lostKeeper {
            if let group = list.first(where:{$0.id=="missing"}) {
                return "\(group.items.count) 组暂存的保留件已不在原处，共 \(Fmt.bytes(group.bytes))。它们可能是最后的副本，我会优先保护。"
            }
            return limited ? "本轮只查到部分结果，暂时没有确认缺失的保留件。" : "没发现已能确认保留件缺失的组。"
        }
        var parts = [String]()
        for g in list {
            switch g.id {
            case "redundant" where question != .oldUpdates:
                parts.append("确认重复下载 \(g.items.count) 组，共 \(Fmt.bytes(g.bytes))。")
            case "superseded":
                parts.append("旧更新已被取代的有 \(g.items.count) 组，整组占 \(Fmt.bytes(g.bytes))。")
            case "installed" where question == .oldUpdates:
                parts.append("另有 \(g.items.count) 组和已装版本一致，可能还要重装。")
            case "missing" where question != .oldUpdates:
                parts.append("\(g.items.count) 组原保留件缺失，优先保护。")
            default:break
            }
        }
        let prefix = limited ? "本轮只核实了部分项目。" : "复核了 \(stored.count) 组。"
        return prefix + (parts.isEmpty ? "没找到足够证据。" : parts.joined()) + "这次没有清理。"
    }
}

struct StoredReviewLine: View {
    @ObservedObject var model:AppModel
    let report: LocalSpaceReview
    @State private var expanded = false
    @State private var remainingOnly = false

    init(model:AppModel,report: LocalSpaceReview, focusDepth: Bool = false) {
        self.model=model
        self.report = report
        _expanded = State(initialValue:focusDepth)
        _remainingOnly = State(initialValue:focusDepth && !report.depthItems.isEmpty)
    }
    var body: some View {
        let groups = report.verdictGroups
        if !groups.isEmpty {
            if let risk=groups.first(where:{$0.id=="missing"}) {
                Button {
                    model.onRecoveryPreview?(EvidenceFilter(items:risk.items))
                } label: {
                    HStack {
                        Label("\(risk.items.count) 组原保留件缺失",systemImage:"exclamationmark.triangle")
                            .fontWeight(.medium).foregroundStyle(.orange)
                        Text("可能是最后的副本").foregroundStyle(.secondary)
                        Spacer()
                        Text("查看恢复位置").foregroundStyle(Color.accentColor)
                        Image(systemName:"chevron.right").reviewNote(.caption)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!model.canAct)
            }
            DisclosureGroup(isExpanded:$expanded) {
                VStack(alignment:.leading,spacing:10) {
                    if !report.depthItems.isEmpty {
                        Picker("复核范围", selection:$remainingOnly) {
                            Text("全部 \(report.stored.count) 组").tag(false)
                            Text("深入复核 \(report.depthItems.count) 组").tag(true)
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                    if !remainingOnly {
                        Text("右侧为整组占用。展开查看核实范围和保留理由。")
                            .reviewNote()
                    } else if model.care.request.question != .deeperStored {
                        Text(report.depthAnswer).font(.callout).fixedSize(horizontal:false,vertical:true)
                    }
                    ForEach(remainingOnly ? report.depthGroups : groups) { group in
                        DisclosureGroup {
                            ForEach(group.items) { item in
                                if let verdict = item.verdict {
                                    VStack(alignment:.leading,spacing:4) {
                                        ReviewRow(Text(item.title).lineLimit(1).truncationMode(.middle).help(item.title),
                                            Text(Fmt.bytes(item.bytes)).monospacedDigit())
                                        if group.id=="missing" {
                                            Button("查看恢复位置…") {model.onRecoveryPreview?(EvidenceFilter(items:[item]))}
                                                .buttonStyle(.link)
                                        } else if let ref=item.reference, !ref.isEmpty, item.kind=="verified_copy" {
                                            Button("查看保留件  " + ref.compactPath) { reveal([ref]) }
                                                .lineLimit(1).truncationMode(.middle).buttonStyle(.link).help(ref)
                                        }
                                        Text(item.depth?.note ?? verdict.note).foregroundStyle(.secondary)
                                            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                                    }.font(.callout).padding(.vertical,5)
                                }
                            }
                        } label: {
                            HStack {
                                Text(group.name).foregroundColor(group.id == "missing" ? .orange : .primary)
                                Text("\(group.items.count) 组").foregroundStyle(.secondary)
                                Spacer()
                                if remainingOnly && group.id == "renewed" {
                                    let verified=group.items.reduce(Int64(0)){$0+($1.depth?.bytes ?? 0)}
                                    Text("已核实 \(Fmt.bytes(verified)) / 整组 \(Fmt.bytes(group.bytes))").monospacedDigit()
                                } else {
                                    Text("整组 " + Fmt.bytes(group.bytes)).monospacedDigit()
                                }
                            }.font(.callout)
                        }
                    }
                }.padding(.top,7)
            } label: {
                HStack {
                    let focused=expanded && remainingOnly && !report.depthItems.isEmpty
                    Text("暂存逐组判断").fontWeight(.medium)
                    Text("\(focused ? report.depthItems.count : report.stored.count) 组").foregroundStyle(.secondary)
                    Spacer()
                    Text(Fmt.bytes(focused ? report.depthItems.reduce(Int64(0)){$0+$1.bytes} : report.stored_bytes)).monospacedDigit()
                }
            }
        }
    }
}
