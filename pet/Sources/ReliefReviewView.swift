import SwiftUI

struct ReliefReviewView: View {
    @ObservedObject var model: AppModel
    let close: () -> Void

    var body: some View {
        let items = model.reviewItems
        let chosen = items.filter { model.reviewPicks.contains($0.id) }
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    if let free = model.diskFree {
                        Text("磁盘可用 " + Fmt.bytes(free))
                            .font(.system(size: 22, weight: .semibold)).monospacedDigit()
                    }
                    Text(model.reliefSummary ?? "勾选需要删除的项目，再核对完整路径。")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                if !model.canAct { ProgressView().controlSize(.small) }
                Button("查看暂存记录") { model.onOpenStomach?() }
                Button { model.scan() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(!model.canAct).help("重新扫描候选文件").accessibilityLabel("重新扫描")
            }.padding(20)
            Divider()
            if let issue = model.issue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.callout)
                    .foregroundStyle(.secondary).lineLimit(2).help(issue).padding(10)
            }
            if items.isEmpty {
                EmptyList(icon: "checkmark.shield", text: "暂无待确认的清理项目")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            row(item)
                            if item.id != items.last?.id { Divider().padding(.leading, 34) }
                        }
                    }.padding(.horizontal, 20)
                }.disabled(!model.canAct)
            }
            Divider()
            HStack(spacing: 12) {
                Text(chosen.isEmpty ? "\(items.count) 项待确认" :
                        "已选 \(chosen.count) 项 · \(Fmt.bytes(chosen.reduce(0) { $0 + $1.bytes }))")
                    .fontWeight(.medium).monospacedDigit()
                Spacer()
                Button("稍后", action: close).keyboardShortcut(.cancelAction)
                Button("删除所选…", role: .destructive) { model.confirmReview() }
                    .disabled(!model.canAct || chosen.isEmpty)
            }.controlSize(.large).padding(16)
        }
        .frame(minWidth: 660, idealWidth: 750, minHeight: 420, idealHeight: 560)
        .onChange(of: items.map(\.id)) { model.reviewPicks.formIntersection($0) }
        .onDisappear { model.reviewPicks = [] }
    }

    private func row(_ item: ReviewItem) -> some View {
        HStack(spacing: 14) {
            Toggle(item.title, isOn: Binding(get: { model.reviewPicks.contains(item.id) }, set: { checked in
                if checked { model.reviewPicks.insert(item.id) } else { model.reviewPicks.remove(item.id) }
            })).labelsHidden().toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    Text(item.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    if item.staged {
                        Text("已暂存").foregroundStyle(.secondary).font(.caption).fixedSize()
                    }
                }
                Text(item.reason).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(item.reason)
                HStack(spacing: 6) {
                    Text(item.paths[0].compactPath).lineLimit(1).truncationMode(.middle)
                    if item.paths.count > 1 { Text("等 \(item.paths.count) 个路径").fixedSize() }
                }.font(.caption).foregroundStyle(.secondary).help(item.paths.joined(separator: "\n"))
            }
            Spacer(minLength: 6)
            Text(Fmt.bytes(item.bytes)).fontWeight(.semibold).monospacedDigit().fixedSize()
            Button { reveal(item.locations) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("在访达中显示").accessibilityLabel("在访达中显示 \(item.title)")
        }.padding(.vertical, 13)
    }
}
