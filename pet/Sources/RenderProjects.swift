import AppKit
import SwiftUI

extension AppModel {
    func confirmFrames(_ item: DiskItem, video: RenderSequence.Video, comparison: FrameComparison) {
        guard canAct, let current = disk.report?.items.first(where: { $0.id == item.id }),
              let frames = current.frames, current.isSequence, let ticket = video.ticket,
              comparison.canStage(frames, video: video) else { return }
        let prompt = NSAlert(review: "把「\(frames.project)」的 \(frames.count) 帧放进胃里？",
            action: "放进胃里", risk: .warning)
        prompt.informativeText = """
        \(current.path.compactPath)

        参考视频「\(video.name)」会保留。抽样画面和帧数只能辅助核对，压缩视频可能丢失原帧细节。

        这组帧会放进胃里并暂停自动消化，仍占用 \(Fmt.bytes(current.bytes))。你可以放回原处，或手动消化后永久删除。
        """
        let scanned=disk.report?.scanned_at
        stage(.frames(prompt,ticket,frames.count),paths:[current.path],dishes:[current.dish],valid:{
            guard let report=self.disk.report,report.scanned_at==scanned,report.valid(at:Date()),
                  let live=report.items.first(where:{$0.id==current.id}),live.isSequence,live.path==current.path,
                  let seq=live.frames,comparison.canStage(seq,video:video) else{return false}
            return !self.objectives.denyFiles([current.path,video.path])
        }){done in
            let args=["stage-frames","--path",current.path,"--id",ticket,"--confirm"]
            ForageCLI.shared.run(args,as:EatResult.self,done:done)
        }
    }
}

struct RenderProjects: View {
    @ObservedObject var model: AppModel
    let rows: [DiskItem]
    @Binding var selection: String?

    var body: some View {
        let selected = rows.first { $0.id == selection } ?? rows.first
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(rows) { item in
                            projectRow(item, selected: selected?.id == item.id)
                        }
                    }.padding(9)
                }
                .background(Color(nsColor: .controlBackgroundColor))
                .onAppear {
                    if let id = selection { proxy.scrollTo(id) }
                }
            }
            .frame(minWidth: 226, idealWidth: 248, maxWidth: 272)
            Divider()
            if let item = selected, let frames = item.frames {
                FrameDetail(model: model, item: item, frames: frames)
                    .id(item.id)
                    .frame(maxWidth: .infinity)
            }
        }
        .disabled(model.disk.phase != .idle)
    }

    @ViewBuilder private func projectRow(_ item: DiskItem, selected: Bool) -> some View {
        if let frames = item.frames {
            Button { selection = item.id } label: {
                VStack(alignment: .leading, spacing: 5) {
                    ReviewRow(Text(frames.project).fontWeight(.semibold).lineLimit(1).truncationMode(.middle),
                        Text(Fmt.bytes(item.bytes)).font(.callout).monospacedDigit().fixedSize(), spacing: 6, gap: 4)
                    let folder = frames.folder == "frames" ? "" : " · " + frames.folder
                    Text("\(frames.source) · \(frames.count) 帧" + folder)
                        .reviewNote(.caption).lineLimit(1).truncationMode(.middle)
                }
                .padding(.horizontal, 10).padding(.vertical, 9)
                .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(item.path.compactPath)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

private struct FrameDetail: View {
    @ObservedObject var model: AppModel
    let item: DiskItem
    let frames: RenderSequence
    @State private var videoID: String?
    @State private var comparison: FrameComparison?
    @State private var zoom: Int?

    private var video: RenderSequence.Video? {
        comparison?.video ?? frames.videos.first { $0.id == videoID } ?? frames.videos.first
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        Label("\(frames.count) 张渲染帧", systemImage: "photo.stack").font(.headline)
                        Text("·  \(Fmt.when(frames.newest))更新").reviewNote()
                        Spacer()
                        Button { reveal([item.path]) } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless).help("在访达中显示 \(item.path.compactPath)")
                    }.frame(height: 22)
                    strip(comparison?.originals ?? [])
                    if let video {
                        HStack(spacing: 8) {
                            Label("参考视频", systemImage: "film").font(.headline).fixedSize()
                            Picker("参考视频", selection: Binding(get: { video.id }, set: {
                                comparison = nil
                                videoID = $0
                            })) {
                                ForEach(frames.videos) { choice in Text(choice.name).tag(choice.id) }
                            }
                            .labelsHidden().lineLimit(1).help(video.path.compactPath)
                            Button { NSWorkspace.shared.open(URL(fileURLWithPath: video.path)) } label: {
                                Image(systemName: "play.circle").font(.system(size: 17))
                            }.buttonStyle(.borderless).help("播放参考视频")
                            Button { reveal([video.path]) } label: { Image(systemName: "folder") }
                                .buttonStyle(.borderless).help("在访达中显示参考视频")
                        }
                        strip(comparison?.decoded ?? [])
                    }
                    status.font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
            Divider()
            HStack(spacing: 10) {
                if model.disk.phase == .staging {
                    ProgressView().controlSize(.small)
                    Text("正在复核并放进胃里…")
                } else {
                    Text(item.title).lineLimit(1).truncationMode(.middle).help(item.path.compactPath)
                    Spacer(minLength: 6)
                    if let video, let comparison, comparison.canStage(frames, video: video) {
                        Button("放进胃里") { model.confirmFrames(item, video: video, comparison: comparison) }
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canAct)
                    } else {
                        Button("查看帧目录") { reveal([item.path]) }
                    }
                }
            }
            .padding(.horizontal, 18).frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        }
        .task(id: videoID) {
            let choice = frames.videos.first { $0.id == videoID }
            let result = await FrameComparison.read(frames, video: choice)
            if !Task.isCancelled { comparison = result }
        }
        .popover(isPresented: Binding(get: { zoom != nil }, set: { if !$0 { zoom = nil } })) {
            if let index = zoom, let comparison {
                VStack(spacing: 10) {
                    ReviewRow(Text(sampleLabel(index)).font(.headline),
                        Button("关闭") { zoom = nil }.keyboardShortcut(.cancelAction))
                    HStack(spacing: 10) {
                        if comparison.originals.indices.contains(index) {
                            enlarged(comparison.originals[index], title: "渲染帧")
                        }
                        if comparison.decoded.indices.contains(index) {
                            enlarged(comparison.decoded[index], title: "参考视频")
                        }
                    }
                }.padding(16)
            }
        }
    }

    private func sampleLabel(_ index: Int) -> String {
        ["首帧", "中段", "尾帧"][index]
    }

    private func enlarged(_ image: CGImage, title: String) -> some View {
        VStack {
            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 336, height: 288)
            Text(title).foregroundStyle(.secondary)
        }
    }

    private func strip(_ images: [CGImage]) -> some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { index in
                Button { zoom = index } label: {
                    ZStack {
                        Color.secondary.opacity(0.10)
                        if images.indices.contains(index) {
                            Image(decorative: images[index], scale: 1).resizable().scaledToFit()
                        } else {
                            Text(sampleLabel(index)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain).disabled(!images.indices.contains(index))
                .help("放大对照 · " + sampleLabel(index))
            }
        }
        .aspectRatio(4.9, contentMode: .fit)
        .frame(maxHeight: 160)
    }

    @ViewBuilder private var status: some View {
        if let comparison {
            if video?.ticket == nil {
                Label(item.reason, systemImage: "lock").foregroundStyle(.secondary)
            } else if let count = comparison.videoCount {
                if count != frames.count {
                    Label("视频 \(count) 帧，数量不符。请换一个版本核对。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                } else if comparison.originals.count != 3 || comparison.decoded.count != 3 {
                    Label("抽样画面不完整，已保留原帧。", systemImage: "lock").foregroundStyle(.secondary)
                } else if !comparison.similar {
                    Label("画面差异较大，请换一个视频版本核对。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                } else {
                    Label("视频共 \(count) 帧，首、中、尾画面相近。点击图片可放大。", systemImage: "film.stack")
                        .foregroundStyle(.secondary)
                }
            } else {
                Label("视频解码未完成，已保留原帧。", systemImage: "lock").foregroundStyle(.secondary)
            }
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text(video == nil ? "正在读取样片…" : "正在解码并核对视频帧数…").foregroundStyle(.secondary)
            }
        }
    }
}
