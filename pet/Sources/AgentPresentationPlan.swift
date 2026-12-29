import SwiftUI

/// The plan is a read-only projection. The local controller retains the
/// original typed decision and the authority to accept or withdraw it.
struct AgentPlan<Item: Identifiable, Detail: View>: View {
    let total, effect, boundary: String
    var warning: String?
    var keep: String?
    var height: CGFloat?
    let items: [Item]
    let location: (Item) -> String
    @ViewBuilder var detail: (Item) -> Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(total).font(.title2.bold().monospacedDigit())
            Text(effect).fixedSize(horizontal: false, vertical: true)
            if let warning { Text(warning).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true) }
            if let keep, !keep.isEmpty {
                Label("保留 " + (keep as NSString).lastPathComponent, systemImage: "checkmark.shield")
                    .lineLimit(2).help(keep).textSelection(.enabled)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background((warning == nil ? Color.accentColor : .orange).opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        AgentPreview(spacing: 10, trailing: 8) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: location(item)).fontWeight(.medium).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    detail(item)
                }
            }
        }.frame(maxHeight: height)
        Text(boundary).reviewExplanation()
    }
}
