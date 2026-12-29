import SwiftUI

/// This inventory can overlap a frame set or a large file. It has no cleanup
/// tickets and stays out of the selectable item totals.
struct RecentWorkList: View {
    let rows: [WorkActivity]

    var body: some View {
        if rows.isEmpty {
            EmptyList(icon: "clock", text: "近 24 小时未发现变动文件达到 16 MiB 的工作目录")
        } else {
            AgentPreview(side:18,vertical:7,alignment:.center){
                ForEach(rows) { row in
                    entry(row)
                    if row.id != rows.last?.id { Divider().padding(.leading, 48) }
                }
            }
        }
    }

    private func entry(_ row: WorkActivity) -> some View {
        let largest = URL(fileURLWithPath: row.largest_path)
        let peak = max(rows.first?.bytes ?? 0, 1)
        return HStack(spacing: 16) {
            Image(systemName: "folder.fill")
                .font(.system(size: 23)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    Text(row.folder.lastPathComponent).font(.headline)
                        .lineLimit(1).truncationMode(.middle).help(row.path)
                    Text("\(row.files) 个文件 · \(Fmt.when(row.latest))")
                        .reviewNote().fixedSize()
                }
                Text(row.folder.deletingLastPathComponent().path.compactPath)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).font(.caption)
                Button { reveal([row.largest_path]) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                        Text("最大文件").fixedSize()
                        Text(largest.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(Fmt.bytes(row.largest_bytes)).fixedSize().monospacedDigit()
                    }.font(.callout)
                }.buttonStyle(.link).help("在访达中显示 \(row.largest_path)")
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 7) {
                Text(Fmt.bytes(row.bytes)).font(.title3.weight(.semibold)).monospacedDigit()
                AgentBar(value:row.bytes,peak:peak,ink:Color.accentColor.opacity(0.8)).frame(height:5)
            }.frame(width: 120)
            Button { reveal([row.path]) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("在访达中显示目录")
                .accessibilityLabel("在访达中显示 \(row.folder.lastPathComponent)")
        }.padding(.horizontal, 6).padding(.vertical, 12)
    }
}
