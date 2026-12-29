import AppKit
import SwiftUI

/// Borderless, transparent, always-on-top panel.
class FloatingPanel: NSPanel {
    init(size: NSSize, mouse: Bool) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = !mouse
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Store the sprite, not its larger transparent panel, relative to the usable display.
struct PetAnchor: Codable, Equatable {
    let display: UInt32
    let x, y: CGFloat

    var edge: Roamer.Edge? {
        if y == 1 { return .top }
        if x == 0 { return .left }
        if x == 1 { return .right }
        return nil
    }

    init?(sprite: CGRect, area: CGRect, display: UInt32, edgesOnly: Bool) {
        let snap = min(22, max(12, sprite.width * 0.12))
        func fraction(_ offset: CGFloat, _ span: CGFloat) -> CGFloat {
            guard span > 0 else { return 0.5 }
            if edgesOnly, offset <= snap { return 0 }
            if edgesOnly, span - offset <= snap { return 1 }
            return min(1, max(0, offset / span))
        }
        self.display = display
        x = fraction(sprite.minX - area.minX, area.width - sprite.width)
        y = fraction(sprite.minY - area.minY, area.height - sprite.height)
        if edgesOnly && x > 0 && x < 1 && y > 0 && y < 1 { return nil }
    }

    func origin(in area: CGRect, sprite: CGRect) -> CGPoint {
        CGPoint(x: area.minX + (area.width - sprite.width) * min(1, max(0, x)) - sprite.minX,
                y: area.minY + (area.height - sprite.height) * min(1, max(0, y)) - sprite.minY)
    }
}

/// A quick drop still uses gravity. Waiting for the small acknowledgement or
/// holding Shift lets the user choose an exact spot without opening a menu.
struct DropPause {
    private var anchor: CGPoint?
    private var since: TimeInterval = 0
    static let delay: TimeInterval = 0.42

    @discardableResult
    mutating func moved(to point: CGPoint, at time: TimeInterval) -> Bool {
        if let anchor, hypot(point.x - anchor.x, point.y - anchor.y) <= 6 { return false }
        anchor = point
        since = time
        return true
    }

    func ready(at time: TimeInterval) -> Bool { anchor != nil && time - since >= Self.delay }
}

extension NSScreen {
    var petDisplayID: UInt32 { (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
}

final class PetWindow: FloatingPanel {
    var pin: PetAnchor? {
        didSet {
            UserDefaults.standard.set(pin.flatMap { try? JSONEncoder().encode($0) }, forKey: "petAnchor")
        }
    }
    init(stageSize: NSSize) { super.init(size: stageSize, mouse: true) }

    // A point outside cannot be intercepted by this window. Re-arm there
    // so a direct move and click on the sprite in one frame is not lost.
    // The clear margin stays pass-through, including the thought bubble gap.
    static func receivesPointer(visible:Bool,held:Bool,moving:Bool,in frame:CGRect,at cursor:CGPoint,
                                hit:@autoclosure ()->Bool)->Bool {
        visible && (held || !moving && (!frame.contains(cursor) || hit()))
    }
    // Hanging from the top of the screen, her window reaches up under the menu
    // bar; macOS would otherwise push it back down below it.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    // A context menu needs a window that can take focus, or it closes at once.
    override var canBecomeKey: Bool { true }
}

/// Fades a panel in or out.
func fade(_ w: NSWindow, in show: Bool, duration: TimeInterval = 0.18) {
    if show {
        if !w.isVisible { w.alphaValue = 0 }
        w.orderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            w.animator().alphaValue = 1
        }
    } else {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            w.animator().alphaValue = 0
        }, completionHandler: {
            if w.alphaValue < 0.01 { w.orderOut(nil) }
        })
    }
}

// MARK: - speech bubble

final class BubbleText: ObservableObject {
    @Published var shown = ""
    @Published var tailX: CGFloat = 0.5 // 0...1 along the bottom edge
    @Published var below = false
}

enum BubbleStyle { case speech, thought }

struct BubbleShape: Shape {
    var tailX: CGFloat
    func path(in r: CGRect) -> Path {
        let tail: CGFloat = 8
        let body = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height - tail)
        var p = Path(roundedRect: body, cornerRadius: 13, style: .continuous)
        let x = min(max(r.minX + 18, r.minX + r.width * tailX), r.maxX - 18)
        p.move(to: CGPoint(x: x - 8, y: body.maxY - 0.5))
        p.addQuadCurve(to: CGPoint(x: x + 2, y: r.maxY), control: CGPoint(x: x - 1, y: body.maxY + 3))
        p.addQuadCurve(to: CGPoint(x: x + 8, y: body.maxY - 0.5), control: CGPoint(x: x + 3, y: body.maxY + 2))
        p.closeSubpath()
        return p
    }
}

/// A thought: a soft cloud with two little dots trailing down to her head.
struct ThoughtShape: Shape {
    var tailX: CGFloat
    func path(in r: CGRect) -> Path {
        let tail: CGFloat = 8
        let body = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height - tail)
        var p = Path(roundedRect: body, cornerRadius: min(18, body.height / 2), style: .continuous)
        let x = min(max(r.minX + 16, r.minX + r.width * tailX), r.maxX - 16)
        p.addEllipse(in: CGRect(x: x - 5, y: body.maxY + 0.5, width: 7, height: 5))
        p.addEllipse(in: CGRect(x: x - 1, y: body.maxY + 5.5, width: 3.5, height: 2.5))
        return p
    }
}

struct BubbleView: View {
    var full: String
    var width: CGFloat
    var style: BubbleStyle
    @ObservedObject var text: BubbleText
    var body: some View {
        BubbleCore(full: full, width: width, style: style, text: text)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

struct BubbleCore: View {
    var full: String
    var width: CGFloat
    var style: BubbleStyle
    @ObservedObject var text: BubbleText
    var body: some View {
        let thought = style == .thought
        ZStack(alignment: .topLeading) {
            Text(full).opacity(0) // fixes the size while typing
            Text(text.shown)
        }
        .font(.system(size: 13, weight: .medium, design: .rounded))
        .italic(thought)
        .foregroundColor(thought ? Color(red: 0.38, green: 0.42, blue: 0.55) : Color(red: 0.13, green: 0.18, blue: 0.36))
        .lineSpacing(2)
        .frame(width: width, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 13)
        .padding(.top, text.below ? 17 : 9)
        .padding(.bottom, text.below ? 9 : 17)
        .background(
            Group {
                if thought {
                    ThoughtShape(tailX: text.tailX)
                        .fill(Color(red: 0.95, green: 0.96, blue: 0.99).opacity(0.96))
                        .shadow(color: Color(red: 0.1, green: 0.15, blue: 0.4).opacity(0.14), radius: 4, y: 1)
                } else {
                    BubbleShape(tailX: text.tailX)
                        .fill(LinearGradient(colors: [Color.white, Color(red: 0.94, green: 0.96, blue: 1)], startPoint: .top, endPoint: .bottom))
                        .shadow(color: Color(red: 0.1, green: 0.15, blue: 0.4).opacity(0.22), radius: 5, y: 2)
                }
            }.scaleEffect(x: 1, y: text.below ? -1 : 1)
        )
        .overlay(
            Group {
                if thought {
                    ThoughtShape(tailX: text.tailX).stroke(Color(red: 0.7, green: 0.75, blue: 0.88).opacity(0.8), lineWidth: 1)
                } else {
                    BubbleShape(tailX: text.tailX).stroke(Color(red: 0.55, green: 0.66, blue: 0.9).opacity(0.9), lineWidth: 1.2)
                }
            }.scaleEffect(x: 1, y: text.below ? -1 : 1)
        )
        .padding(8)
    }
}

final class BubblePanel {
    var spriteBottom: (() -> CGFloat)?
    let panel = FloatingPanel(size: NSSize(width: 260, height: 80), mouse: false)
    private let model = BubbleText()
    private let host: NSHostingView<BubbleView>
    private var typeTimer: Timer?
    private var hideWork: DispatchWorkItem?
    private(set) var anchor: NSPoint = .zero
    private var screen: NSScreen?
    private var style: BubbleStyle = .speech
    private var full = ""
    private var chars: [Character] = []
    private var typed = 0
    private var streaming = false
    private var hold: TimeInterval = 4.5

    /// Each character as it appears (for her voice).
    var onChar: ((Character) -> Void)?
    var onLineEnd: (() -> Void)?

    private func endLine() {
        let action = onLineEnd
        onLineEnd = nil
        action?()
    }

    init() {
        host = NSHostingView(rootView: BubbleView(full: "", width: 10, style: .speech, text: model))
        panel.contentView = host
    }

    var isVisible: Bool { panel.isVisible && panel.alphaValue > 0.01 }
    var isStreaming: Bool { streaming }

    /// Shows a whole line, typed out.
    func say(_ text: String, at headTop: NSPoint, screen: NSScreen?, seconds: TimeInterval, style: BubbleStyle = .speech) {
        streaming = false
        start(style: style, at: headTop, screen: screen)
        hold = seconds
        full = text
        chars = Array(text)
        layout()
        startTyping()
    }

    /// Starts a reply that arrives in pieces (from the AI brain).
    func beginStream(at headTop: NSPoint, screen: NSScreen?) {
        streaming = true
        start(style: .speech, at: headTop, screen: screen)
        full = ""
        chars = []
        layout()
    }

    func append(_ delta: String) {
        guard streaming else { return }
        full += delta
        // Very long answers keep only their end on screen.
        if full.count > 240 { full = "…" + String(full.suffix(220)) }
        let shownPrefix = String(chars.prefix(typed))
        chars = Array(full)
        typed = full.hasPrefix(shownPrefix) ? typed : min(typed, chars.count)
        layout()
        startTyping()
    }

    func endStream(seconds: TimeInterval) {
        guard streaming else { return }
        streaming = false
        hold = seconds
        if full.isEmpty { hide(); return }
        if typed >= chars.count { scheduleHide() }
    }

    private func start(style: BubbleStyle, at headTop: NSPoint, screen: NSScreen?) {
        endLine()
        self.style = style
        self.screen = screen
        anchor = headTop
        model.shown = ""
        typed = 0
        hideWork?.cancel()
        typeTimer?.invalidate()
    }

    /// Measures with AppKit text metrics: SwiftUI measuring off-screen is unreliable.
    private func layout() {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2
        let shownText = full.isEmpty ? "……" : full
        let attr = NSAttributedString(string: shownText, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .paragraphStyle: para])
        let r = attr.boundingRect(with: NSSize(width: 230, height: 2000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let textW = min(230, ceil(r.width) + 4), textH = ceil(r.height) + 3
        host.rootView = BubbleView(full: shownText, width: textW, style: style, text: model)
        let size = NSSize(width: textW + 26 + 16, height: textH + 26 + 16)
        place(size: size)
        if !panel.isVisible || panel.alphaValue < 1 { fade(panel, in: true) }
    }

    private func startTyping() {
        guard typeTimer == nil || !(typeTimer!.isValid) else { return }
        typeTimer = Timer.scheduledTimer(withTimeInterval: 0.028, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.typeOne(t)
        }
    }

    private func typeOne(_ t: Timer) {
        guard typed < chars.count else {
            t.invalidate()
            if !streaming { scheduleHide() }
            return
        }
        typed += 1
        model.shown = String(chars[0..<typed])
        onChar?(chars[typed - 1])
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.endLine()
            fade(self.panel, in: false, duration: 0.3)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: work)
    }

    func hide() {
        endLine()
        hideWork?.cancel()
        typeTimer?.invalidate()
        streaming = false
        panel.orderOut(nil)
    }

    func follow(headTop: NSPoint, screen: NSScreen?) {
        guard panel.isVisible else { return }
        anchor = headTop
        self.screen = screen
        place(size: panel.frame.size)
    }

    private func place(size: NSSize) {
        var x = anchor.x - size.width / 2
        var y = anchor.y + 2
        if let vf = screen?.visibleFrame {
            x = min(max(vf.minX + 2, x), vf.maxX - size.width - 2)
            let below = y + size.height > vf.maxY && (spriteBottom?() ?? anchor.y) - vf.minY > vf.maxY - anchor.y
            if below != model.below { model.below = below }
            if below { y = (spriteBottom?() ?? anchor.y) - size.height - 2 }
            y = max(vf.minY, min(y, vf.maxY - size.height))
        }
        model.tailX = (anchor.x - x) / max(1, size.width)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    /// How long the bubble needs to finish typing a line.
    static func typingTime(_ text: String) -> Double { Double(text.count) * 0.028 }

    func snapshotPNG() -> Data? { pngOf(host) }
}

func pngOf(_ view: NSView) -> Data? {
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep.representation(using: .png, properties: [:])
}

// MARK: - companion status card

struct FullnessBar: View {
    var value: Int
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: value < 35 ? [Color(red: 1, green: 0.55, blue: 0.35), Color(red: 1, green: 0.4, blue: 0.5)]
                                                            : [Color(red: 0.35, green: 0.6, blue: 1), Color(red: 0.3, green: 0.82, blue: 0.85)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(8, g.size.width * CGFloat(value) / 100))
            }
        }
        .frame(height: 8)
    }
}

struct StatusCardView: View {
    @ObservedObject var model: AppModel

    private func row(_ icon: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 16).foregroundColor(Color(red: 0.3, green: 0.45, blue: 0.85))
            Text(title).foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(value).fontWeight(.medium)
        }
        .font(.system(size: 12))
    }

    var body: some View {
        let s = model.status
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("鲸鱼娘").font(.system(size: 14, weight: .bold, design: .rounded))
                Spacer()
                Text(model.busy == .foraging ? "找吃的中…" : model.busy == .eating ? "正在吃…" : (s?.mood_text ?? "…"))
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill((s?.isHungry ?? false) ? Color.orange.opacity(0.18) : Color.blue.opacity(0.12)))
            }
            VStack(alignment: .leading, spacing: 4) {
                ReviewRow(Text("饱腹度").font(.system(size: 11)).foregroundColor(.secondary),
                    Text("\(s?.fullness ?? 0)").font(.system(size: 11, weight: .semibold)).monospacedDigit())
                FullnessBar(value: s?.fullness ?? 0)
            }
            let life = Life.shared
            VStack(alignment: .leading, spacing: 4) {
                ReviewRow(Text("精力").font(.system(size: 11)).foregroundColor(.secondary),
                    Text(life.energy < 25 ? "困了" : life.energy < 55 ? "还行" : "精神").font(.system(size: 11, weight: .semibold)))
                FullnessBar(value: Int(life.energy))
            }
            row("heart.fill", "和你", "\(life.tierName) · 第 \(life.daysTogether) 天")
            Divider()
            if case .review(let dish) = model.mealPrompt() {
                row("fork.knife", "菜单", dish.name)
            }
            row("takeoutbag.and.cup.and.straw", "胃里", (s?.stomach.count ?? 0) > 0 ? "\(s!.stomach.count) 样 · \(Fmt.bytes(s!.stomach.bytes))" : "空的")
            if let next = s?.stomach.next_digest_at {
                row("clock", "下次消化", Fmt.when(next))
            }
            row("internaldrive", "磁盘剩余", model.diskFree.map { Fmt.bytes($0) } ?? "—")
            if let t = s?.last_meal_at { row("sparkles", "上一顿", Fmt.when(t)) }
            if (s?.total_eaten_bytes ?? 0) > 0 { row("chart.bar.fill", "一共吃掉", Fmt.bytes(s!.total_eaten_bytes)) }
        }
        .padding(14)
        .frame(width: 250)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        )
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.5), lineWidth: 0.8))
        .padding(10)
    }
}

final class CardPanel {
    let panel = FloatingPanel(size: NSSize(width: 270, height: 300), mouse: false)
    private let host: NSHostingView<StatusCardView>

    init(model: AppModel) {
        host = NSHostingView(rootView: StatusCardView(model: model))
        panel.contentView = host
    }

    func show(beside pet: NSRect, screen: NSScreen?) {
        host.rootView = StatusCardView(model: host.rootView.model) // energy and closeness are not observed; redraw
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        var x = pet.maxX - 6
        if let vf = screen?.visibleFrame, x + size.width > vf.maxX { x = pet.minX - size.width + 6 }
        var y = pet.minY + 4
        if let vf = screen?.visibleFrame { y = min(max(vf.minY, y), vf.maxY - size.height) }
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        fade(panel, in: true)
    }

    func hide() { fade(panel, in: false, duration: 0.15) }

    func snapshotPNG() -> Data? { pngOf(host) }
}
