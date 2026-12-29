import AppKit

/// All coordinates are in the clicked display's global, bottom-up point space.
/// Keep each visible column stationary while the pointer crosses into the next.
enum PetMenuLayout {
    static let pad: CGFloat = 6
    static let row: CGFloat = 32
    static let separator: CGFloat = 9
    static let gap: CGFloat = 2
    static let font = NSFont.systemFont(ofSize: 14)
    struct Metrics {
        let root: NSSize
        let child: NSSize
    }

    static func size(_ menu: NSMenu, depth: Int, limit: CGFloat) -> NSSize {
        var width: CGFloat = depth == 0 ? 162 : depth == 1 ? 194 : 128
        var height = 2 * pad
        for item in menu.items where !item.isHidden {
            if !item.isSeparatorItem {
                let w = (item.title as NSString).size(withAttributes: [.font: font]).width
                width = max(width, ceil(w) + 72)
            }
        }
        width = min(width, limit)
        for item in menu.items where !item.isHidden {
            height += rowHeight(item, width: width)
        }
        return NSSize(width: width, height: height)
    }

    static func rowHeight(_ item: NSMenuItem, width: CGFloat) -> CGFloat {
        if item.isSeparatorItem { return separator }
        let box = NSSize(width: max(1, width - 72), height: .greatestFiniteMagnitude)
        let line = (item.title as NSString).boundingRect(with: box, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                         attributes: [.font: font])
        return max(row, ceil(line.height) + 10)
    }

    static func metrics(_ root: NSMenu, limit: CGFloat) -> Metrics {
        let children = root.items.compactMap { $0.submenu }.map { size($0, depth: 1, limit: limit) }
        return Metrics(root: size(root, depth: 0, limit: limit),
                       child: NSSize(width: children.map(\.width).max() ?? 0, height: children.map(\.height).max() ?? 0))
    }

    // An NSPanel can snap a half-point origin down. Round both edges
    // inward first, including on displays with negative origins, so the
    // complete root or replacement page remains inside the usable area.
    static func safeArea(_ visible:NSRect)->NSRect {
        let x=ceil(visible.minX+8), y=ceil(visible.minY+8)
        return NSRect(x:x,y:y,width:max(0,floor(visible.maxX-8)-x),
                      height:max(0,floor(visible.maxY-8)-y))
    }

    static func anchor(near point: NSPoint, visible: NSRect, metrics: Metrics) -> NSPoint {
        guard visible.width > 16, visible.height > 16 else { return point }
        let safe = safeArea(visible)
        let width = min(safe.width, metrics.root.width)
        let height = min(safe.height, metrics.root.height)
        let room = metrics.child.width + 8
        let last = safe.maxX - width
        var x = min(max(point.x, safe.minX), last)
        if last - x < room, x - safe.minX < room, last - safe.minX >= room {
            let right = last - room, left = safe.minX + room
            x = abs(x - right) <= abs(x - left) ? right : left
        }
        let y = min(safe.maxY, max(safe.minY + height, point.y))
        return NSPoint(x:x.rounded(), y:y.rounded())
    }

    struct Placement {
        let frame: NSRect
        let right: Bool
        let replacing: Bool
    }

    static func root(near point: NSPoint, visible: NSRect, metrics: Metrics) -> Placement {
        let top = anchor(near: point, visible: visible, metrics: metrics)
        let safe = safeArea(visible)
        let height = min(metrics.root.height, safe.height)
        let frame = NSRect(x: top.x, y: top.y - height, width: min(metrics.root.width,safe.width), height: height)
        return Placement(frame: frame, right: safe.maxX - frame.maxX >= frame.minX - safe.minX, replacing: false)
    }

    /// If no side fits, the next page gets a back row and the full display
    /// width to work with. Keep the previous page intact for exact restoration.
    static func next(_ size: NSSize, after parent: Placement, top: CGFloat, safe: NSRect) -> Placement {
        let width = min(size.width, safe.width)
        let edge = parent.right ? parent.frame.maxX + gap : parent.frame.minX - gap - width
        let replacing = edge < safe.minX || edge + width > safe.maxX
        let x = replacing ? min(max(parent.frame.minX, safe.minX), safe.maxX - width) : edge
        let height = min(size.height + (replacing ? row : 0), safe.height)
        let y = min(max((top-height).rounded(),safe.minY),safe.maxY-height)
        let frame = NSRect(x: x, y: y, width: width, height: height)
        return Placement(frame: frame, right: parent.right, replacing: replacing)
    }
}

private final class PetMenuCanvas: NSView {
    override var isFlipped: Bool { true }
}

private final class PetMenuButton: NSButton {
    let item: NSMenuItem
    let back: Bool
    let right: Bool
    weak var owner: PetMenuPanel?
    var current = false { didSet { needsDisplay = true } }

    init(_ item: NSMenuItem, frame: NSRect, owner: PetMenuPanel, back: Bool, right: Bool) {
        self.item = item
        self.back = back
        self.right = right
        self.owner = owner
        super.init(frame: frame)
        isBordered = false
        focusRingType = .none
        title = item.title
        isEnabled = back || item.isEnabled
        target = self
        action = #selector(chosen)
        setAccessibilityLabel(item.title + (item.state == .on ? "，已选中" : "") + (item.submenu == nil ? "" : "，子菜单"))
        if let selector = item.action, item.submenu == nil { setAccessibilityIdentifier(NSStringFromSelector(selector)) }
        toolTip = item.toolTip
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func chosen() { owner?.choose(self) }

    override func draw(_ dirtyRect: NSRect) {
        let selected = isEnabled && (current || isHighlighted)
        if selected {
            NSColor(srgbRed:0.035, green:0.405, blue:0.45, alpha:1).setFill()
            NSBezierPath(roundedRect:bounds, xRadius:8, yRadius:8).fill()
        }
        let ink: NSColor = selected ? .white : isEnabled ? .labelColor : .secondaryLabelColor
        func symbol(_ name: String, x: CGFloat, size: CGFloat) {
            guard let image = NSImage(systemSymbolName:name, accessibilityDescription:nil) else { return }
            drawIcon(image, x:x, size:size)
        }
        func drawIcon(_ source: NSImage, x: CGFloat, size: CGFloat) {
            let config = NSImage.SymbolConfiguration(pointSize:size, weight:.medium)
                .applying(NSImage.SymbolConfiguration(hierarchicalColor: ink))
            let image = source.isTemplate ? (source.withSymbolConfiguration(config) ?? source) : source
            let scale = size / max(1,max(image.size.width,image.size.height))
            let w = image.size.width*scale, h = image.size.height*scale
            let rect = NSRect(x:x-w/2, y:bounds.midY-h/2, width:w, height:h)
            image.draw(in:rect, from:.zero, operation:.sourceOver, fraction:isEnabled ? 1 : 0.58,
                       respectFlipped:true, hints:nil)
        }
        if back {
            symbol(right ? "chevron.left" : "chevron.right", x:18, size:12)
        } else if item.state == .on {
            symbol("checkmark", x:18, size:13)
        } else if let image = item.image {
            drawIcon(image, x:18, size:image.isTemplate ? 16 : 24)
        }
        if item.submenu != nil { symbol(right ? "chevron.right" : "chevron.left", x:bounds.maxX-14, size:11) }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key:Any] = [.font:PetMenuLayout.font, .foregroundColor:ink, .paragraphStyle:style]
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let text = item.title as NSString
        let width = max(1,bounds.width-60)
        let line = text.boundingRect(with:NSSize(width:width,height:.greatestFiniteMagnitude),options:options,attributes:attributes)
        text.draw(with:NSRect(x:35,y:floor((bounds.height-ceil(line.height))/2),width:width,height:ceil(line.height)+1),
                  options:options,attributes:attributes)
    }
}

private final class PetMenuCard: NSVisualEffectView {
    let placement: PetMenuLayout.Placement
    let representedMenu: NSMenu
    var buttons = [PetMenuButton]()
    var active: PetMenuButton? {
        didSet { oldValue?.current = false; active?.current = true }
    }
    init(_ menu: NSMenu, owner: PetMenuPanel, placement: PetMenuLayout.Placement) {
        self.placement = placement
        self.representedMenu = menu
        let size = placement.frame.size
        super.init(frame:NSRect(origin:.zero,size:size))
        state = .active
        material = .menu
        blendingMode = .behindWindow
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.7
        layer?.borderColor = NSColor.separatorColor.cgColor
        let pad = PetMenuLayout.pad
        let backHeight = placement.replacing ? PetMenuLayout.row : 0
        var scrollFrame = bounds.insetBy(dx:0,dy:pad)
        scrollFrame.size.height -= backHeight
        if placement.replacing {
            let item = NSMenuItem(title:"返回上级",action:nil,keyEquivalent:"")
            let rect = NSRect(x:pad,y:scrollFrame.maxY,width:size.width-2*pad,height:backHeight)
            let back = PetMenuButton(item,frame:rect,owner:owner,back:true,right:placement.right)
            buttons.append(back)
            addSubview(back)
        }
        let scroll = NSScrollView(frame:scrollFrame)
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.scrollerStyle = .overlay
        let doc = PetMenuCanvas()
        var y: CGFloat = 0
        for item in menu.items where !item.isHidden {
            let height = PetMenuLayout.rowHeight(item,width:size.width)
            if item.isSeparatorItem {
                let line = NSBox(frame:NSRect(x:pad+8,y:floor(y+height/2),width:size.width-2*pad-16,height:1))
                line.boxType = .separator
                doc.addSubview(line)
            } else {
                let rect = NSRect(x:pad,y:y,width:size.width-2*pad,height:height)
                let row = PetMenuButton(item,frame:rect,owner:owner,back:false,right:placement.right)
                buttons.append(row)
                doc.addSubview(row)
            }
            y += height
        }
        doc.frame = NSRect(x:0,y:0,width:size.width,height:y)
        scroll.documentView = doc
        scroll.hasVerticalScroller = y > scroll.bounds.height
        scroll.autohidesScrollers = false
        scroll.hasHorizontalScroller = false
        if scroll.hasVerticalScroller {
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self,selector:#selector(scrolled),
                name:NSView.boundsDidChangeNotification,object:scroll.contentView)
        }
        addSubview(scroll)
        scroll.contentView.scroll(to:.zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    @objc private func scrolled() { (window as? PetMenuPanel)?.scrolled(self) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
}

/// A single window owns the complete cascade. It never inherits the clipped
/// edge of the sprite window. The system status item still uses NSMenu.
final class PetMenuPanel: NSPanel {
    private let source: NSMenu
    private let area: NSRect
    private var pages = [PetMenuCard]()
    private var pending: DispatchWorkItem?
    private weak var hovered: PetMenuButton?
    private var monitor: Any?
    private var onDismiss: (() -> Void)?
    private var lastSample = NSEvent.mouseLocation
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(menu: NSMenu, visible: NSRect, near point: NSPoint, onDismiss: @escaping ()->Void) {
        source = menu
        area = PetMenuLayout.safeArea(visible)
        self.onDismiss = onDismiss
        let metrics = PetMenuLayout.metrics(menu,limit:area.width)
        let root = PetMenuLayout.root(near:point,visible:visible,metrics:metrics)
        super.init(contentRect:root.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        collectionBehavior = [.moveToActiveSpace,.fullScreenAuxiliary,.ignoresCycle]
        setAccessibilityLabel("鲸鱼娘快捷菜单")
        pages = [PetMenuCard(menu,owner:self,placement:root)]
        arrange()
    }

    func present() {
        source.delegate?.menuWillOpen?(source)
        NotificationCenter.default.addObserver(self,selector:#selector(dismiss),
            name:NSApplication.didResignActiveNotification,object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(dismiss),
            name:NSApplication.didChangeScreenParametersNotification,object:nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.rightMouseDown,.otherMouseDown]) { [weak self] e in
            guard let self else { return e }
            if e.window !== self {
                self.dismiss()
            } else if !self.pages.contains(where:{ !$0.isHidden && $0.frame.contains(e.locationInWindow) }) {
                self.dismiss()
                return nil
            }
            return e
        }
        makeKeyAndOrderFront(nil)
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    @objc func dismiss() {
        guard let completion = onDismiss else { return }
        onDismiss = nil
        pending?.cancel()
        hovered = nil
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        orderOut(nil)
        source.delegate?.menuDidClose?(source)
        completion()
    }

    private func arrange() {
        let first = pages.lastIndex { $0.placement.replacing } ?? 0
        let union = pages[first...].reduce(NSRect.null) { $0.union($1.placement.frame) }
        setFrame(union,display:false)
        for (i,page) in pages.enumerated() {
            page.isHidden = i < first
            page.frame = page.placement.frame.offsetBy(dx:-union.minX,dy:-union.minY)
            if page.superview == nil { contentView?.addSubview(page) }
        }
        invalidateShadow()
    }

    private func trim(to index: Int) {
        guard pages.count > index + 1 else { return }
        while pages.count > index + 1 { pages.removeLast().removeFromSuperview() }
        arrange()
    }

    fileprivate func scrolled(_ page: PetMenuCard) {
        guard let i = pages.firstIndex(of:page) else { return }
        pending?.cancel()
        trim(to:i)
    }

    /// The pet already samples its pointer for click-through. While this menu
    /// is open the same sample covers fast crossings and missed enter events,
    /// without polling any other application or requesting Input Monitoring.
    func samplePointer(_ screenPoint: NSPoint) {
        guard screenPoint != lastSample else { return }
        lastSample = screenPoint
        track(convertPoint(fromScreen:screenPoint))
    }

    private func track(_ location: NSPoint, scrolling: Bool = false) {
        guard onDismiss != nil else { return }
        let page = pages.last { !$0.isHidden && $0.frame.contains(location) }
        // On newer AppKit, a non-clipping NSButton's visibleRect can
        // include the entire scroll view. A point must belong to the row too.
        let hit = page?.buttons.first { row in
            row.bounds.intersection(row.visibleRect).contains(row.convert(location,from:nil))
        }
        if scrolling, hit?.enclosingScrollView?.hasVerticalScroller == true { return }
        guard hovered !== hit else { return }
        if let previous = hovered { leave(previous) }
        guard let button = hit else { return }
        pending?.cancel()
        hovered = button
        guard let index = pages.firstIndex(where:{ !$0.isHidden && $0.buttons.contains(button) }) else { return }
        let current = pages[index]
        if current.active === button && pages.count > index+1 { return }
        let shifting = pages.count > index+1
        if !shifting { current.active = button.isEnabled ? button : nil }
        let work = DispatchWorkItem { [weak self,weak button] in
            guard let self,let button,self.hovered === button,self.onDismiss != nil else { return }
            self.focus(button, expand:true, keyboard:false)
        }
        pending = work
        // Crossing a neighbouring row diagonally must not steal the open menu.
        DispatchQueue.main.asyncAfter(deadline:.now() + (shifting ? 0.24 : 0.09), execute:work)
    }

    private func leave(_ button: PetMenuButton) {
        if hovered === button { pending?.cancel(); hovered = nil }
        if let last = pages.last, last.active === button { last.active = nil }
    }

    private func focus(_ button: PetMenuButton, expand: Bool, keyboard: Bool) {
        guard let index = pages.firstIndex(where:{ !$0.isHidden && $0.buttons.contains(button) }) else { return }
        let parent = pages[index]
        if expand, let child = button.item.submenu, pages.indices.contains(index+1), pages[index+1].representedMenu === child {
            if keyboard { move(in:pages[index+1],step:1) }
            return
        }
        trim(to:index)
        parent.active = button.isEnabled ? button : nil
        guard button.isEnabled else { return }
        if keyboard { button.scrollToVisible(button.bounds) }
        guard expand, let child = button.item.submenu else { return }
        let size = PetMenuLayout.size(child,depth:index+1,limit:area.width)
        let top = convertToScreen(button.convert(button.bounds,to:nil)).maxY + PetMenuLayout.pad
        let place = PetMenuLayout.next(size,after:parent.placement,top:top,safe:area)
        let page = PetMenuCard(child,owner:self,placement:place)
        pages.append(page)
        arrange()
        if keyboard, let first = page.buttons.first(where:{ !$0.back && $0.isEnabled }) {
            focus(first,expand:false,keyboard:true)
        }
    }

    fileprivate func choose(_ button: PetMenuButton) {
        guard onDismiss != nil, button.isEnabled, pages.contains(where:{ !$0.isHidden && $0.buttons.contains(button) }) else { return }
        pending?.cancel()
        hovered = nil
        if button.back { back(); return }
        let item = button.item
        if item.submenu != nil { focus(button,expand:true,keyboard:false); return }
        guard item.isEnabled, let action = item.action else { return }
        let receiver = item.target
        dismiss()
        NSApp.sendAction(action,to:receiver,from:item)
    }

    private func back() {
        if pages.count > 1 { trim(to:pages.count-2) } else { dismiss() }
    }

    private func move(in page: PetMenuCard, step: Int) {
        let list = page.buttons.filter { $0.isEnabled }
        guard !list.isEmpty else { return }
        let i = page.active.flatMap { list.firstIndex(of:$0) } ?? (step>0 ? -1 : 0)
        focus(list[(i+step+list.count)%list.count],expand:false,keyboard:true)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved || event.type == .scrollWheel {
            track(event.locationInWindow, scrolling:event.type == .scrollWheel)
        }
        guard event.type == .keyDown, let page = pages.last else { super.sendEvent(event); return }
        pending?.cancel()
        hovered = nil
        switch event.keyCode {
        case 53: dismiss()
        case 51: back()
        case 126: move(in:page,step:-1)
        case 125: move(in:page,step:1)
        case 48: move(in:page,step:event.modifierFlags.contains(.shift) ? -1 : 1)
        case 123,124:
            if (event.keyCode == 124) == page.placement.right || pages.count == 1 {
                if let row = page.active, row.item.submenu != nil { focus(row,expand:true,keyboard:true) }
                else if pages.count > 1 { back() }
            } else { back() }
        case 36,49,76:
            if let row = page.active {
                if row.item.submenu != nil { focus(row,expand:true,keyboard:true) }
                else { choose(row) }
            }
        default: super.sendEvent(event)
        }
    }
}
