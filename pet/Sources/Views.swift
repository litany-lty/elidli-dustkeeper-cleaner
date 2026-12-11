import AppKit
import SwiftUI

struct TierDot: View {
    let tier: String
    var color: Color {
        switch tier {
        case "snack": return Color(red: 0.3, green: 0.78, blue: 0.62)
        case "meal": return Color(red: 1, green: 0.58, blue: 0.25)
        default: return Color.gray
        }
    }
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

struct MenuView: View {
    @ObservedObject var model: AppModel

    private let tiers = ["snack", "meal", "maybe"]

    private func items(_ tier: String) -> [Candidate] {
        model.candidates.filter { $0.tier == tier }.sorted { $0.bytes > $1.bytes }
    }

    private func sectionTitle(_ tier: String) -> String {
        let list = items(tier)
        let sum = list.reduce(Int64(0)) { $0 + $1.bytes }
        switch tier {
        case "snack": return "零食 · 会自动重新生成的缓存 · \(list.count) 样 \(Fmt.bytes(sum))"
        case "meal": return "正餐 · 很可能没用了 · \(list.count) 样 \(Fmt.bytes(sum))"
        default: return "看不准 · 你自己看清楚再点 · \(list.count) 样 \(Fmt.bytes(sum))"
        }
    }

    private func allOn(_ tier: String) -> Bool { items(tier).allSatisfy { model.selected.contains($0.id) } }

    private func toggleAll(_ tier: String) {
        let ids = items(tier).map { $0.id }
        if allOn(tier) { ids.forEach { model.selected.remove($0) } } else { ids.forEach { model.selected.insert($0) } }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.selected.contains(id) },
                set: { on in if on { model.selected.insert(id) } else { model.selected.remove(id) } })
    }

    private var subtitle: String {
        guard let m = model.menu else { return "还没有找过吃的" }
        let total = model.candidates.reduce(Int64(0)) { $0 + $1.bytes }
        return "\(Fmt.when(m.scanned_at))找的 · 共 \(model.candidates.count) 样，最多能腾出 \(Fmt.bytes(total))"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                if let img = Bundle.main.image(forResource: "menubar") {
                    Image(nsImage: img).resizable().interpolation(.high).frame(width: 40, height: 40)
                        .clipShape(Circle()).overlay(Circle().stroke(Color.white, lineWidth: 2)).shadow(radius: 1)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("鲸鱼娘的菜单").font(.system(size: 18, weight: .bold, design: .rounded))
                    Text(subtitle).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                if model.busy == .foraging {
                    ProgressView().controlSize(.small)
                    Text("正在找吃的…").foregroundColor(.secondary)
                }
                Button { model.scan() } label: { Label("重新找", systemImage: "magnifyingglass") }
                    .disabled(model.busy != .none)
            }
            .padding(14)
            Divider()
            if model.candidates.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "sparkles").font(.system(size: 30)).foregroundColor(.secondary)
                    Text(model.menu == nil ? "还没找过，点「重新找」" : "没找到能吃的。电脑挺干净的～")
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List {
                    ForEach(tiers, id: \.self) { tier in
                        if !items(tier).isEmpty {
                            Section(header: HStack(spacing: 6) {
                                TierDot(tier: tier)
                                Text(sectionTitle(tier))
                                Spacer()
                                Button(allOn(tier) ? "全不选" : "全选") { toggleAll(tier) }
                                    .buttonStyle(.link).font(.caption)
                            }) {
                                ForEach(items(tier)) { c in
                                    CandidateRow(c: c, isOn: binding(c.id))
                                }
                            }
                        }
                    }
                    if let notes = model.menu?.notes, !notes.isEmpty {
                        Section(header: Text("这些没吃，原因")) {
                            ForEach(notes, id: \.self) { n in
                                Label(n, systemImage: "shield.lefthalf.filled").font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            Divider()
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.selected.isEmpty ? "还没点菜：勾上想喂她的" : "点了 \(model.selected.count) 样 · \(Fmt.bytes(model.selectedBytes))").font(.system(size: 13, weight: .semibold))
                    Text("先放进胃里：零食 1 天、其他 7 天后才真正删除，这期间都能吐出来。右键某一项可以在访达中查看。")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button { model.eatSelected() } label: { Label("点好了，开吃", systemImage: "fork.knife") }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
                    .disabled(model.selected.isEmpty || model.busy != .none)
            }
            .padding(14)
        }
        .frame(minWidth: 720, minHeight: 540)
    }
}

struct CandidateRow: View {
    let c: Candidate
    @Binding var isOn: Bool

    private var pathLine: String {
        let home = NSHomeDirectory()
        var first = c.paths.first ?? ""
        if first.hasPrefix(home) { first = "~" + String(first.dropFirst(home.count)) }
        return c.paths.count > 1 ? "\(first) 等 \(c.paths.count) 个" : first
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.checkbox).padding(.top, 6)
            Image(nsImage: NSWorkspace.shared.icon(forFile: c.paths.first ?? "/"))
                .resizable().interpolation(.high).frame(width: 30, height: 30)
                .opacity(isOn ? 1 : 0.55)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(c.title).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text((c.size_exact ? "" : "≥") + Fmt.bytes(c.bytes)).monospacedDigit()
                        .fontWeight(c.bytes > 500 << 20 ? .semibold : .regular)
                        .foregroundColor(c.bytes > 500 << 20 ? .primary : .secondary)
                }
                Text(c.reason).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(pathLine).font(.caption2).foregroundColor(.secondary.opacity(0.8)).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting(c.paths.map { URL(fileURLWithPath: $0) })
            }
        }
    }
}

struct StomachView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("胃里").font(.title2).bold()
                    Text("还没消化的都能吐出来，放回原来的位置").font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Text(Fmt.bytes(model.stomach.reduce(Int64(0)) { $0 + $1.bytes })).foregroundColor(.secondary)
            }
            .padding(14)
            Divider()
            if model.stomach.isEmpty {
                VStack { Spacer(); Text("胃里空空的").foregroundColor(.secondary); Spacer() }.frame(maxWidth: .infinity)
            } else {
                List(model.stomach) { e in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(e.title).fontWeight(.medium).lineLimit(1)
                            Text("\(Fmt.tierName(e.tier)) · \(Fmt.when(e.eaten_at))吃的 · \(Fmt.when(e.digest_at))消化")
                                .font(.caption).foregroundColor(.secondary)
                            if let n = e.note { Text(n).font(.caption2).foregroundColor(.orange) }
                        }
                        Spacer()
                        Text(Fmt.bytes(e.bytes)).monospacedDigit().foregroundColor(.secondary)
                        Button("吐出来") { model.spit(e) }
                        Button("现在消化") { model.digestNow(e) }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 380)
    }
}

struct CreditsView: View {
    private var text: String {
        let parts = ["whale-girl-q", "whale-girl"].compactMap { dir -> String? in
            guard let u = Bundle.main.url(forResource: "CREDITS", withExtension: "md", subdirectory: dir) else { return nil }
            return try? String(contentsOf: u, encoding: .utf8)
        }
        return parts.isEmpty ? "找不到 CREDITS.md" : parts.joined(separator: "\n\n———\n\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                Text(text).font(.system(size: 12)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Link("上善（Bilibili）", destination: URL(string: "https://space.bilibili.com/4456176")!)
                    Link("ZipZipPipe（Bilibili）", destination: URL(string: "https://space.bilibili.com/4168597")!)
                    Link("CC BY-NC-SA 4.0", destination: URL(string: "https://creativecommons.org/licenses/by-nc-sa/4.0/deed.zh-hans")!)
                }
                HStack {
                    Link("vlln/whale-girl", destination: URL(string: "https://github.com/vlln/whale-girl")!)
                }
            }
            .font(.caption)
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 420)
    }
}
