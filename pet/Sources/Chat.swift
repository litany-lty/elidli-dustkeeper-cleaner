import AppKit
import SwiftUI

/// A small bubble you type into to talk to her (double-click her to open it).
final class ChatPanel: NSObject, NSTextFieldDelegate {
    final class Window: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    let panel: Window
    private let field = NSTextField()
    private let box = NSView()
    var onSend: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onTyping: (() -> Void)?
    private var resignObserver: NSObjectProtocol?
    private(set) var isOpen = false

    override init() {
        panel = Window(contentRect: NSRect(x: 0, y: 0, width: 260, height: 44),
                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        box.frame = NSRect(x: 0, y: 0, width: 260, height: 44)
        box.wantsLayer = true
        box.layer?.cornerRadius = 15
        box.layer?.backgroundColor = NSColor(calibratedRed: 0.98, green: 0.99, blue: 1, alpha: 0.97).cgColor
        box.layer?.borderColor = NSColor(calibratedRed: 0.55, green: 0.66, blue: 0.9, alpha: 0.9).cgColor
        box.layer?.borderWidth = 1.2
        panel.contentView = box

        field.frame = NSRect(x: 12, y: 11, width: 236, height: 22)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        field.textColor = NSColor(calibratedRed: 0.13, green: 0.18, blue: 0.36, alpha: 1)
        field.placeholderString = "跟鲸鱼娘说点什么…（回车发送）"
        field.delegate = self
        field.target = self
        field.action = #selector(enter)
        field.cell?.sendsActionOnEndEditing = false
        box.addSubview(field)
    }

    /// Opens next to her, on whichever side has room.
    func show(beside pet: NSRect, screen: NSScreen?) {
        let w: CGFloat = 260, h: CGFloat = 44
        var x = pet.minX - w - 6
        if let vf = screen?.visibleFrame, x < vf.minX + 4 { x = pet.maxX + 6 }
        var y = pet.midY - h / 2
        if let vf = screen?.visibleFrame { y = min(max(vf.minY + 4, y), vf.maxY - h) }
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        isOpen = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            // Clicking somewhere else closes it, like a real text bubble.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.close() }
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
        field.stringValue = ""
        panel.orderOut(nil)
        onClose?()
    }

    /// While she answers, the field waits.
    func setWaiting(_ on: Bool) {
        field.isEditable = !on
        field.placeholderString = on ? "她在想……" : "跟鲸鱼娘说点什么…（回车发送）"
        if !on, isOpen { panel.makeFirstResponder(field) }
    }

    @objc private func enter() {
        let t = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, field.isEditable else { return }
        field.stringValue = ""
        onSend?(String(t.prefix(500)))
    }

    func controlTextDidChange(_ obj: Notification) { onTyping?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        return false
    }
}

/// "可以吃这些吗？" — she asks before eating what the AI brain picked. Also
/// her calendar reminders (other buttons, and without taking the keyboard).
final class ConfirmPanel: NSObject {
    final class Window: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    let panel: Window
    private let title = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let yes = NSButton(title: "好呀，吃吧", target: nil, action: nil)
    private let no = NSButton(title: "先别吃", target: nil, action: nil)
    private var answer: ((Bool) -> Void)?
    private var timeout: DispatchWorkItem?
    /// The last answer came from a button (not from waiting too long or being put away).
    private(set) var tapped = false

    override init() {
        panel = Window(contentRect: NSRect(x: 0, y: 0, width: 280, height: 140),
                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 14
        box.layer?.backgroundColor = NSColor(calibratedRed: 1, green: 0.985, blue: 0.95, alpha: 0.98).cgColor
        box.layer?.borderColor = NSColor(calibratedRed: 0.95, green: 0.7, blue: 0.4, alpha: 0.9).cgColor
        box.layer?.borderWidth = 1.3
        panel.contentView = box
        title.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        title.textColor = NSColor(calibratedRed: 0.35, green: 0.22, blue: 0.1, alpha: 1)
        body.font = NSFont.systemFont(ofSize: 12)
        body.textColor = NSColor(calibratedRed: 0.3, green: 0.25, blue: 0.2, alpha: 1)
        yes.bezelStyle = .rounded
        no.bezelStyle = .rounded
        yes.keyEquivalent = "\r"
        yes.target = self
        yes.action = #selector(tapYes)
        no.target = self
        no.action = #selector(tapNo)
        for v in [title, body, yes, no] as [NSView] { box.addSubview(v) }
    }

    var isVisible: Bool { panel.isVisible }

    /// `no: nil` shows one button. `focus: false` leaves the keyboard where it is
    /// (a reminder must not take your typing).
    func ask(title t: String, message: String, beside pet: NSRect, screen: NSScreen?, seconds: TimeInterval = 115,
             yes yesTitle: String = "好呀，吃吧", no noTitle: String? = "先别吃", focus: Bool = true,
             answer: @escaping (Bool) -> Void) {
        let before = self.answer
        self.answer = nil
        tapped = false
        before?(false)
        self.answer = answer
        title.stringValue = t
        body.stringValue = message
        yes.title = yesTitle
        no.title = noTitle ?? ""
        no.isHidden = noTitle == nil
        let w: CGFloat = 280
        title.lineBreakMode = .byTruncatingTail
        let titleH: CGFloat = 18
        let bodySize = body.sizeThatFits(NSSize(width: w - 28, height: 400))
        let h = 14 + titleH + 6 + bodySize.height + 12 + 28 + 12
        title.frame = NSRect(x: 14, y: h - 14 - titleH, width: w - 28, height: titleH)
        body.frame = NSRect(x: 14, y: h - 14 - titleH - 6 - bodySize.height, width: w - 28, height: bodySize.height)
        let yw = max(100, yes.intrinsicContentSize.width + 16), nw = max(80, no.intrinsicContentSize.width + 16)
        yes.frame = NSRect(x: w - 14 - yw, y: 12, width: yw, height: 28)
        no.frame = NSRect(x: w - 14 - yw - 8 - nw, y: 12, width: nw, height: 28)
        var x = pet.minX - w - 6
        if let vf = screen?.visibleFrame, x < vf.minX + 4 { x = pet.maxX + 6 }
        var y = pet.maxY - h
        if let vf = screen?.visibleFrame { y = min(max(vf.minY + 4, y), vf.maxY - h) }
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        if focus {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish(false) }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func dismiss() { finish(false) }

    /// Debug channel: answer as if a button was clicked.
    func respond(_ ok: Bool) { tapped = true; finish(ok) }

    @objc private func tapYes() { tapped = true; finish(true) }
    @objc private func tapNo() { tapped = true; finish(false) }

    private func finish(_ ok: Bool) {
        timeout?.cancel()
        timeout = nil
        panel.orderOut(nil)
        let a = answer
        answer = nil
        a?(ok)
    }
}

// MARK: - brain settings window

final class BrainSettings: ObservableObject {
    @Published var status = ""
    @Published var keyHint = ""
    @Published var needsAccess = false
    @Published var piPath = ""
    @Published var spent = ""
    @Published var budget: Double = BrainConfig.dailyBudget
    @Published var proactive = BrainConfig.proactive
    @Published var autonomy = BrainConfig.autonomy
    @Published var liveliness = BrainConfig.liveliness
    var onConnect: (() -> Void)?
    var onSave: ((String) -> Void)?
    var onRemove: (() -> Void)?
    var onTry: (() -> Void)?

    func refresh(brain: Brain) {
        switch brain.status {
        case .off: status = "还没接上（需要 DeepSeek API key）"
        case .locked: status = "需要授权才能读取钥匙串里的 DeepSeek key"
        case .starting: status = "正在启动……"
        case .ready: status = "已接上，正在用 DeepSeek（deepseek-flash）"
        case .busy: status = "正在想……"
        case .failed(let e): status = "出问题了：\(e)"
        }
        needsAccess = brain.status == .locked
        keyHint = brain.keyHint
        piPath = BrainConfig.findPi()?.path ?? ""
        spent = String(format: "今天花了 $%.4f（约 ¥%.2f），上限 $%.2f", BrainConfig.spentToday, BrainConfig.spentToday * 7.2, BrainConfig.dailyBudget)
    }
}

struct BrainSettingsView: View {
    @ObservedObject var s: BrainSettings
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("给鲸鱼娘接上大脑").font(.system(size: 16, weight: .bold, design: .rounded))
            Text("接上之后，她用 DeepSeek 想事情：和你聊天，被摸、被喂、闲着的时候自己决定做什么、说什么，还会自己发明新动作、给你贴便利贴、每晚写日记。没接（或者当天额度用完）的时候，她照样会动、会说本地写好的话。")
                .font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Circle().fill(s.status.hasPrefix("已接上") ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(s.status).font(.system(size: 12, weight: .medium))
                if s.needsAccess {
                    Button("重新连接") { s.onConnect?() }
                }
            }
            if s.piPath.isEmpty {
                Text("没找到 pi。她的大脑是 Pi（@earendil-works/pi-coding-agent），先用 npm 装上它。")
                    .font(.system(size: 12)).foregroundColor(.red)
            } else {
                Text("Pi：\(s.piPath)").font(.system(size: 11)).foregroundColor(.secondary)
            }
            Divider()
            if !s.keyHint.isEmpty {
                HStack {
                    Text(s.keyHint).font(.system(size: 12))
                    Spacer()
                    Button("删除 key") { s.onRemove?() }
                }
            }
            HStack {
                SecureField(s.keyHint.isEmpty ? "粘贴 DeepSeek API key（sk-…）" : "换一个 key", text: $key)
                    .textFieldStyle(.roundedBorder)
                Button("保存并接上") {
                    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !k.isEmpty else { return }
                    s.onSave?(k)
                    key = ""
                }
            }
            Text("key 只存在这台 Mac 的钥匙串里，启动大脑时交给 Pi，不写进任何文件。")
                .font(.system(size: 11)).foregroundColor(.secondary)
            Divider()
            HStack {
                Text("每天最多花")
                Picker("", selection: $s.budget) {
                    Text("约 ¥0.5").tag(0.07)
                    Text("约 ¥1").tag(0.15)
                    Text("约 ¥3").tag(0.42)
                    Text("约 ¥10").tag(1.4)
                }
                .labelsHidden()
                .frame(width: 110)
                .onChange(of: s.budget) { BrainConfig.dailyBudget = $0 }
                Spacer()
            }
            Text(s.spent).font(.system(size: 11)).foregroundColor(.secondary)
            Toggle("让 AI 决定她的一举一动（摸她、喂她、她闲着时做什么，都由 AI 来想）", isOn: $s.autonomy)
                .onChange(of: s.autonomy) { BrainConfig.autonomy = $0 }
                .font(.system(size: 12))
            HStack {
                Text("她自己找事做").font(.system(size: 12))
                Picker("", selection: $s.liveliness) {
                    Text("安静（6–9 分钟一次）").tag(0)
                    Text("适中（3–5 分钟一次）").tag(1)
                    Text("活泼（1.5–3 分钟一次）").tag(2)
                }
                .labelsHidden()
                .frame(width: 190)
                .onChange(of: s.liveliness) { BrainConfig.liveliness = $0 }
                .disabled(!s.autonomy)
                Spacer()
            }
            Toggle("让她主动找你说话（回来时打招呼、提醒吃饭睡觉、闲着时偶尔搭话）", isOn: $s.proactive)
                .onChange(of: s.proactive) { BrainConfig.proactive = $0 }
                .font(.system(size: 12))
            Text("发给 DeepSeek 的：你对她说的话、刚发生的事（比如你摸了她的头）、她此刻的状态（饱腹度、时间、你大概在做什么，比如写代码、看视频）、她记得的事；她看菜单时还有菜单里的名字和大小。不发文件内容，也不发 App 名字。花多少看上面：超过每天的上限，她就自动换回本地反应。")
                .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("让她说句话试试") { s.onTry?() }
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}
