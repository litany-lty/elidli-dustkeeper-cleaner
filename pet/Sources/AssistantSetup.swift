import AppKit
import SwiftUI

/// Only produces a local configuration snippet when requested. No extension,
/// network, clipboard read, model registration or settings change on open.
struct AssistantSetup: View {
    let close: () -> Void
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme
    private var ink: Color { scheme == .dark ? .mint : Color(red:0.02,green:0.37,blue:0.4) }

    static func config(for binary:URL) -> String? {
        let launch: [String:Any] = ["command":binary.path, "args":["assist-mcp"]]
        let config = ["mcpServers":["whale":launch]]
        guard let data = try? JSONSerialization.data(withJSONObject:config,options:[.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]) else {return nil}
        return String(data:data,encoding:.utf8)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:17) {
            HStack {
                ReviewLabel(Text("AI 整理清单，你决定去留").font(.system(size:21,weight:.bold)),
                    Text("只查找和分组。这个接口不能勾选、移动或删除。").foregroundStyle(.secondary), spacing: 6)
                Spacer()
                PetPortrait(pose:"glasses").frame(width:74,height:74)
            }
            Divider()
            Text("先在本机试一试").font(.headline)
            Text("按住 ⌥ 点鲸鱼娘，输入「整理 大文件」或「查找 Blender」。在清单里核对原位置、用途和大小，选好后再确认。")
            Text("让其他 AI 帮忙查找").font(.headline)
            Text("点「复制 MCP 配置」，合并到可信客户端的 MCP 设置。只接入 assist-mcp，不授予命令行权限。客户端能看到分类、数量和大小，也可能通过关键词推测文件是否存在。")
            Text("请勿接入 Anthropic 旗下的模型或服务。移除该配置并断开连接即可停用。").foregroundStyle(.secondary)
            HStack {
                Button(copied ? "已复制 MCP 配置" : "复制 MCP 配置") {
                    if let config=Self.config(for:ForageCLI.shared.binary) {
                        let board=NSPasteboard.general
                        board.clearContents()
                        copied=board.setString(config,forType:.string)
                    }
                }
                Spacer()
                Button("完成",action:close).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }.controlSize(.large)
        }.font(.body).fixedSize(horizontal:false,vertical:true).padding(25).frame(width:505).tint(ink)
    }
}
