import AppKit
import QuartzCore

/// manifest.json of a sprite character: the full-body Q version in
/// whale-girl-q (AI-drawn derivative), or vlln/whale-girl's original set.
/// Both CC BY-NC-SA 4.0, see their CREDITS.md.
struct SpriteManifest: Decodable {
    struct State: Decodable {
        var sheet: String
        var frames: Int
        var fps: Double
        var playback: String?
        var motion: String?
        var frameMs: [Double]?
        /// "left" when the drawing faces left (side views); mirrored to go right.
        var facing: String?
        /// Her lowest point, 0...1 up from the bottom of a frame.
        var foot: Double?
        /// For poses that rest on something other than her feet: the line,
        /// 0...1 up from the bottom of a frame, that sits on the edge
        /// (her bottom when sitting, her hands when hanging).
        var seat: Double?
        /// Drawn in the air: no shadow under her.
        var air: Bool?
    }
    struct Meta: Decodable {
        var mouth: [Double]?
        var headTop: [Double]?
    }
    struct Character: Decodable {
        var name: String
        var credit: String?
        var meta: Meta?
        var states: [String: State]
    }
    var characters: [String: Character]
    var `default`: String
}

final class SpriteLibrary {
    let states: [String: SpriteManifest.State]
    let meta: SpriteManifest.Meta?
    /// The full-body Q version with its many poses (as opposed to the original 15).
    let isQ: Bool
    private var cache: [String: [CGImage]] = [:]
    private var used: [String] = []
    private var alpha: [ObjectIdentifier: [UInt8]] = [:]
    private let dir: URL

    init?() {
        var found: (dir: URL, ch: SpriteManifest.Character, q: Bool)?
        for folder in ["whale-girl-q", "whale-girl"] {
            guard let dir = Bundle.main.resourceURL?.appendingPathComponent(folder),
                  let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
                  let m = try? JSONDecoder().decode(SpriteManifest.self, from: data),
                  let ch = m.characters[m.default] else { continue }
            found = (dir, ch, folder == "whale-girl-q")
            break
        }
        guard let f = found else { return nil }
        dir = f.dir
        states = f.ch.states
        meta = f.ch.meta
        isQ = f.q
    }

    func has(_ state: String) -> Bool { states[state] != nil }

    func frames(for state: String) -> [CGImage] {
        if let f = cache[state] {
            used.removeAll { $0 == state }
            used.append(state)
            return f
        }
        guard let s = states[state],
              let src = CGImageSourceCreateWithURL(dir.appendingPathComponent(s.sheet) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return [] }
        let n = max(1, s.frames)
        let w = cg.width / n
        var out: [CGImage] = []
        for i in 0..<n {
            if let part = cg.cropping(to: CGRect(x: i * w, y: 0, width: w, height: cg.height)) { out.append(part) }
        }
        cache[state] = out
        used.append(state)
        // About fifty poses at 384 px would be a lot of memory; keep the recent ones.
        while used.count > 14 {
            let old = used.removeFirst()
            cache[old]?.forEach { alpha[ObjectIdentifier($0)] = nil }
            cache[old] = nil
        }
        return out
    }

    /// Alpha (0...255) of a frame at a point given in 0...1 from the top-left.
    func alphaAt(_ img: CGImage, u: CGFloat, v: CGFloat) -> UInt8 {
        let w = img.width, h = img.height
        let key = ObjectIdentifier(img)
        if alpha[key] == nil {
            var buf = [UInt8](repeating: 0, count: w * h)
            buf.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) {
                    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            alpha[key] = buf
        }
        let x = Int(u * CGFloat(w)), y = Int(v * CGFloat(h))
        guard x >= 0, y >= 0, x < w, y < h, let buf = alpha[key] else { return 0 }
        return buf[y * w + x]
    }
}

/// Draws a tinted SF Symbol into a CGImage (2x).
func symbolImage(_ name: String, size: CGFloat, color: NSColor, weight: NSFont.Weight = .bold) -> CGImage? {
    guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight)) else { return nil }
    let s = sym.size
    let img = NSImage(size: s, flipped: false) { rect in
        sym.draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        return true
    }
    var r = NSRect(origin: .zero, size: NSSize(width: s.width * 2, height: s.height * 2))
    return img.cgImage(forProposedRect: &r, context: nil, hints: nil)
}

/// Draws an emoji into a CGImage (2x).
func emojiImage(_ s: String, size: CGFloat) -> CGImage? {
    let attr = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size)])
    let b = attr.size()
    guard b.width > 0, b.height > 0 else { return nil }
    let img = NSImage(size: b, flipped: false) { _ in
        attr.draw(at: .zero)
        return true
    }
    var r = NSRect(origin: .zero, size: NSSize(width: b.width * 2, height: b.height * 2))
    return img.cgImage(forProposedRect: &r, context: nil, hints: nil)
}

/// A view that never takes mouse events (decor above or below the character).
final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }
}

/// The pet on stage: the sprite character, shadow and little effects (Core Animation).
final class PetStage: NSView {
    let lib: SpriteLibrary
    let spriteSize: CGFloat
    static let footPad: CGFloat = 10

    private let shadowLayer = CAGradientLayer()
    private let flipLayer = CALayer()
    private let motionLayer = CALayer()
    private let imageLayer = CALayer()
    private let fxLayer = CALayer()
    private var badgeLayer: CALayer?
    private var searchLayer: CALayer?

    private(set) var state = ""
    private var images: [CGImage] = []
    private var index = 0
    private var direction = 1
    private var frameTimer: Timer?
    private var onceDone: (() -> Void)?
    private(set) var facingRight = false
    private(set) var badgeRect: NSRect = .zero

    // Mouse and drag-and-drop callbacks (wired by PetController).
    var onMouseDown: ((NSEvent) -> Void)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Void)?
    var onRightClick: ((NSEvent) -> Void)?
    var onHover: ((Bool) -> Void)?
    var onBadgeClick: (() -> Void)?
    var onFileDrag: ((Bool) -> Void)?
    var onFilesDropped: (([URL]) -> Void)?
    /// Sprite only: the pose changed (her feet may now be at another height in the frame).
    var onPose: (() -> Void)?
    /// The mouse entered or left the thought bubble.
    var onThoughtHover: ((Bool) -> Void)?
    private var overThought = false
    private var hovering = false
    private var pressed = false
    /// Where the last mouse-down landed: "head" or "body".
    private(set) var downRegion = "head"

    /// Window size for a character size.
    static func stageSize(for size: CGFloat) -> NSSize {
        NSSize(width: (size * 1.75).rounded(), height: (size * 1.5).rounded())
    }

    var spriteRect: NSRect {
        return NSRect(x: (bounds.width - spriteSize) / 2, y: Self.footPad, width: spriteSize, height: spriteSize)
    }

    init(library: SpriteLibrary, spriteSize: CGFloat, frame: NSRect) {
        lib = library
        self.spriteSize = spriteSize
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        let r = spriteRect
        let S = spriteSize

        shadowLayer.type = .radial
        shadowLayer.colors = [NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.2, alpha: 0.32).cgColor,
                              NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.2, alpha: 0).cgColor]
        shadowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        shadowLayer.endPoint = CGPoint(x: 1, y: 1)

        shadowLayer.frame = library.isQ
            ? CGRect(x: r.minX + S * 0.24, y: r.minY - S * 0.02, width: S * 0.52, height: S * 0.09)
            : CGRect(x: r.minX + S * 0.18, y: r.minY - S * 0.035, width: S * 0.58, height: S * 0.11)
        layer?.addSublayer(shadowLayer)

        flipLayer.frame = r
        layer?.addSublayer(flipLayer)
        motionLayer.bounds = CGRect(x: 0, y: 0, width: S, height: S)
        motionLayer.anchorPoint = CGPoint(x: 0.47, y: 0.03)
        motionLayer.position = CGPoint(x: S * 0.47, y: S * 0.03)
        flipLayer.addSublayer(motionLayer)
        imageLayer.frame = motionLayer.bounds
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear
        motionLayer.addSublayer(imageLayer)

        fxLayer.frame = bounds
        layer?.addSublayer(fxLayer)

        startBreathing()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }

    func stop() {
        frameTimer?.invalidate()
    }

    /// Sprite fallbacks for states the original 15-pose set does not have.
    private static let spriteFallback = ["dizzy": "error", "angry": "error", "shy": "joy", "starving": "disappointed",
                                         "listen": "idle", "sulk": "disappointed", "sit": "idle", "stretch": "wake",
                                         "headpat": "joy", "hungry": "disappointed", "search": "think", "sweep": "working",
                                         "gulp": "eat", "jump": "celebrate", "fall": "drag", "land": "joy", "run": "walk",
                                         "wave": "welcome", "hum": "idle", "aah": "wait", "tickle": "joy", "tail": "error",
                                         "love": "joy", "peace": "joy", "proud": "joy", "cry": "disappointed", "eat2": "eat", "eat3": "eat",
                                         "surprise": "error", "yawn": "wake", "hang": "drag", "swim": "drag"]
    /// The Q set's names for states the controller asks for by their old names.
    private static let qFallback = ["error": "dizzy", "disappointed": "hungry", "starving": "hungry", "welcome": "wave",
                                    "working": "sweep", "play": "dance", "wait": "listen", "melt": "headpat",
                                    "excited": "celebrate", "happy": "joy", "pout": "sulk", "alert": "surprise",
                                    "sweat": "surprise", "confused": "think", "write": "typing", "drool": "aah",
                                    "whale": "spout", "splash": "spout", "doubleV": "peace", "catPaw": "peace",
                                    "squeeze": "tickle", "tongue": "peace", "glasses": "typing", "gloomy": "cry",
                                    "sad": "cry", "pat": "headpat", "shy": "shy", "think": "think"]

    /// When a Q action has not been drawn (yet), the nearest one that has.
    private static let qChain = ["celebrate": "joy", "cheer": "joy", "love": "shy", "peace": "joy", "proud": "joy",
                                 "dance": "joy", "spin": "joy", "surprise": "dizzy", "angry": "sulk", "cry": "sulk",
                                 "sneeze": "dizzy", "yawn": "stretch", "pillow": "sleep", "carry": "walk", "tea": "eat",
                                 "coffee": "tea", "read": "think", "typing": "think", "gaming": "joy", "music": "hum",
                                 "spout": "joy", "gulp": "eat", "hungry": "aah", "aah": "listen", "tickle": "shy",
                                 "tail": "surprise", "headpat": "shy", "run": "walk", "hum": "idle", "wave": "joy",
                                 "talk": "idle", "nod": "joy", "shake": "pout", "pout": "sulk", "curtsy": "wave",
                                 "write": "typing", "lookaround": "think", "tailwag": "hum", "scratch": "shy",
                                 "clap": "celebrate", "lounge": "read", "hug": "love", "sigh": "sulk", "breathe": "idle",
                                 "eat3": "eat2", "eat2": "eat"]

    /// The state the sprite set will actually show for a name.
    func resolve(_ name: String) -> String {
        if lib.has(name) { return name }
        if lib.isQ {
            var n = name
            for _ in 0..<4 {
                guard let next = Self.qFallback[n] ?? Self.qChain[n], next != n else { break }
                if lib.has(next) { return next }
                n = next
            }
            return lib.has("idle") ? "idle" : name
        }
        return Self.spriteFallback[name] ?? name
    }

    /// From the bottom of the window to the line she rests on (her feet,
    /// or her bottom when sitting on an edge) for a state.
    func support(_ name: String? = nil) -> CGFloat {
        let s = lib.states[resolve(name ?? state)]
        guard let f = s?.seat ?? s?.foot else { return Self.footPad - 3 }
        return Self.footPad + CGFloat(f) * spriteSize
    }

    /// Whether a state is drawn facing left (a side view) and so can be mirrored.
    func facesSide(_ name: String) -> Bool { lib.states[resolve(name)]?.facing == "left" }

    // MARK: animation states

    /// Switch to a state. `then` runs when a "once" animation finishes.
    func play(_ name: String, restart: Bool = false, then: (() -> Void)? = nil) {
        let name = resolve(name)
        if name == state && !restart { return }
        guard lib.states[name] != nil else { return }
        let changed = name != state
        state = name
        images = lib.frames(for: name)
        index = 0
        direction = 1
        onceDone = then
        CATransaction.begin()
        if changed {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.14
            imageLayer.add(t, forKey: "fade")
        } else {
            CATransaction.setDisableActions(true)
        }
        imageLayer.contents = images.first
        CATransaction.commit()
        scheduleNext()
        applyMotion()
        if lib.isQ {
            // Front views are not mirrored (her bow and the whale on her apron have a side).
            if lib.states[name]?.facing != "left" { face(right: false) }
            let st = lib.states[name]
            shadowLayer.opacity = st?.air == true || st?.seat != nil ? 0 : 1
            onPose?()
        } else if name != "walk" && name != "drag" {
            face(right: false)
        }
    }

    private var spec: SpriteManifest.State? { lib.states[state] }

    private func scheduleNext() {
        frameTimer?.invalidate()
        guard let s = spec, images.count > 1 || s.playback == "once" else { return }
        var interval = 1.0 / max(0.5, s.fps)
        if let ms = s.frameMs, index < ms.count { interval = ms[index] / 1000 }
        if s.playback == "blink" { interval = index == 0 ? Double.random(in: 2.5...5.0) : 0.12 }
        frameTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in self?.advance() }
    }

    private func advance() {
        guard let s = spec else { return }
        let n = images.count
        switch s.playback ?? "loop" {
        case "once":
            if index + 1 >= n {
                let done = onceDone
                onceDone = nil
                done?()
                return
            }
            index += 1
        case "pingpong":
            if n > 1 {
                if index + direction >= n || index + direction < 0 { direction = -direction }
                index += direction
            }
        default:
            index = (index + 1) % max(1, n)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if index < images.count { imageLayer.contents = images[index] }
        CATransaction.commit()
        scheduleNext()
    }

    private func applyMotion() {
        motionLayer.removeAnimation(forKey: "motion")
        guard let m = spec?.motion else { return }
        let a: CAAnimation
        switch m {
        case "float":
            let b = CABasicAnimation(keyPath: "transform.translation.y")
            b.fromValue = -2.5; b.toValue = 3.5; b.duration = 1.3
            b.autoreverses = true; b.repeatCount = .infinity
            b.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a = b
        case "wiggle":
            let b = CABasicAnimation(keyPath: "transform.rotation.z")
            b.fromValue = -0.045; b.toValue = 0.045; b.duration = 0.45
            b.autoreverses = true; b.repeatCount = .infinity
            b.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a = b
        case "shake":
            let k = CAKeyframeAnimation(keyPath: "transform.translation.x")
            k.values = [0, -6, 6, -5, 5, -3, 3, 0]; k.duration = 0.5
            a = k
        default:
            return
        }
        motionLayer.add(a, forKey: "motion")
    }

    private func startBreathing() {
        let b = CABasicAnimation(keyPath: "transform.scale.y")
        b.fromValue = 1.0; b.toValue = 1.018; b.duration = 1.7
        b.autoreverses = true; b.repeatCount = .infinity
        b.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        motionLayer.add(b, forKey: "breath")
    }

    /// The walk frames face left; mirror them to face right.
    func face(right: Bool) {
        guard right != facingRight else { return }
        facingRight = right
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        flipLayer.transform = right ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        CATransaction.commit()
    }

    /// Lean while being dragged (radians, + = clockwise).
    func lean(_ angle: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flipLayer.setAffineTransform(CGAffineTransform(rotationAngle: -angle).scaledBy(x: facingRight ? -1 : 1, y: 1))
        CATransaction.commit()
    }

    func unlean() {
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: flipLayer.transform)
        let rest = facingRight ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        spring.toValue = NSValue(caTransform3D: rest)
        spring.damping = 9; spring.stiffness = 220
        spring.duration = spring.settlingDuration
        flipLayer.transform = rest
        flipLayer.add(spring, forKey: "unlean")
    }

    /// Squash and stretch, for landing and being patted.
    func bounce(strength: CGFloat = 1) {
        let y = CASpringAnimation(keyPath: "transform.scale.y")
        y.fromValue = 1 - 0.16 * strength; y.toValue = 1
        y.damping = 7; y.stiffness = 320; y.duration = y.settlingDuration
        y.isAdditive = false
        let x = CASpringAnimation(keyPath: "transform.scale.x")
        x.fromValue = 1 + 0.1 * strength; x.toValue = 1
        x.damping = 7; x.stiffness = 320; x.duration = x.settlingDuration
        imageLayer.add(y, forKey: "bounceY")
        imageLayer.add(x, forKey: "bounceX")
    }

    func hop() {
        let k = CAKeyframeAnimation(keyPath: "transform.translation.y")
        k.values = [0, 14, 0, 4, 0]
        k.keyTimes = [0, 0.35, 0.65, 0.82, 1]
        k.duration = 0.55
        k.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn),
                             CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
        imageLayer.add(k, forKey: "hop")
    }

    // MARK: geometry of the character

    /// Points on the character in view coordinates.
    var mouthPoint: NSPoint {
        let r = spriteRect
        let m = lib.meta?.mouth ?? [0.41, 0.6]
        var u = CGFloat(m.first ?? 0.41)
        if facingRight { u = 1 - u }
        return NSPoint(x: r.minX + r.width * u, y: r.minY + r.height * CGFloat(m.last ?? 0.6) + poseLift)
    }

    var headTop: NSPoint {
        let r = spriteRect
        var h = lib.meta?.headTop ?? [0.46, 0.9]
        // Peeking in from a corner, her head is low and to the side of the frame.
        if lib.isQ && state == "peek" { h = [0.7, 0.62] }
        var u = CGFloat(h.first ?? 0.46)
        if facingRight { u = 1 - u }
        return NSPoint(x: r.minX + r.width * u, y: r.minY + r.height * CGFloat(h.last ?? 0.9) + poseLift)
    }

    /// Lying and sitting poses put her head lower in the frame than standing ones.
    private var poseLift: CGFloat {
        guard lib.isQ else { return 0 }
        switch state {
        case "sleep", "hungry": return -spriteSize * 0.45
        case "tea", "read", "typing", "gaming", "wake": return -spriteSize * 0.22
        default: return 0
        }
    }

    /// Whether the character (not empty space) is under a view point.
    func isOnCharacter(_ p: NSPoint) -> Bool {
        let r = spriteRect.insetBy(dx: -2, dy: -2)
        guard r.contains(p), let c = imageLayer.contents else { return false }
        let img = c as! CGImage
        var u = (p.x - spriteRect.minX) / spriteRect.width
        if facingRight { u = 1 - u }
        let v = 1 - (p.y - spriteRect.minY) / spriteRect.height
        return lib.alphaAt(img, u: u, v: v) > 24
    }

    // MARK: effects

    private func addTemp(_ l: CALayer, life: CFTimeInterval) {
        fxLayer.addSublayer(l)
        DispatchQueue.main.asyncAfter(deadline: .now() + life + 0.05) { l.removeFromSuperlayer() }
    }

    func hearts(_ count: Int = 4) {
        guard let img = symbolImage("heart.fill", size: 13, color: NSColor(calibratedRed: 1, green: 0.42, blue: 0.6, alpha: 1)) else { return }
        let origin = headTop
        for i in 0..<count {
            let l = CALayer()
            let s = CGFloat.random(in: 11...17)
            l.contents = img
            l.bounds = CGRect(x: 0, y: 0, width: s, height: s)
            l.position = CGPoint(x: origin.x + CGFloat.random(in: -22...22), y: origin.y - 6)
            l.opacity = 0
            let dur = Double.random(in: 1.1...1.6)
            let move = CABasicAnimation(keyPath: "position")
            move.toValue = NSValue(point: NSPoint(x: l.position.x + CGFloat.random(in: -18...18), y: l.position.y + CGFloat.random(in: 40...70)))
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]; fade.keyTimes = [0, 0.15, 0.6, 1]
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.5; grow.toValue = 1.15
            let g = CAAnimationGroup()
            g.animations = [move, fade, grow]
            g.duration = dur
            g.beginTime = CACurrentMediaTime() + Double(i) * 0.12
            g.fillMode = .backwards
            g.timingFunction = CAMediaTimingFunction(name: .easeOut)
            l.add(g, forKey: "h")
            addTemp(l, life: dur + Double(i) * 0.12)
        }
    }

    /// Little files flying into her mouth.
    func crumbs(_ count: Int = 6, symbols: [String]? = nil) {
        let names = symbols ?? ["doc.fill", "doc.text.fill", "folder.fill", "photo.fill", "shippingbox.fill"]
        let colors = [NSColor(calibratedRed: 0.55, green: 0.7, blue: 0.95, alpha: 1), NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.4, alpha: 1),
                      NSColor(calibratedRed: 0.62, green: 0.85, blue: 0.75, alpha: 1), NSColor(calibratedRed: 0.85, green: 0.7, blue: 0.95, alpha: 1)]
        let mouth = mouthPoint
        for i in 0..<count {
            let name = names.randomElement()!
            // Emoji (🍚 🐟 🍓) are drawn as text; anything else is an SF Symbol name.
            let isEmoji = name.unicodeScalars.contains { $0.value > 0x2000 }
            guard let img = isEmoji ? emojiImage(name, size: 13) : symbolImage(name, size: 11, color: colors.randomElement()!) else { continue }
            let l = CALayer()
            l.contents = img
            l.bounds = CGRect(x: 0, y: 0, width: isEmoji ? 15 : 12, height: isEmoji ? 15 : 12)
            let side: CGFloat = Bool.random() ? -1 : 1
            let start = CGPoint(x: mouth.x + side * CGFloat.random(in: 45...75), y: mouth.y + CGFloat.random(in: -45...25))
            l.position = mouth
            l.opacity = 0
            let path = CGMutablePath()
            path.move(to: start)
            path.addQuadCurve(to: mouth, control: CGPoint(x: (start.x + mouth.x) / 2, y: max(start.y, mouth.y) + 30))
            let fly = CAKeyframeAnimation(keyPath: "position")
            fly.path = path
            fly.timingFunction = CAMediaTimingFunction(name: .easeIn)
            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.fromValue = 1.1; shrink.toValue = 0.2
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.toValue = side * CGFloat.pi
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]; fade.keyTimes = [0, 0.1, 0.85, 1]
            let g = CAAnimationGroup()
            g.animations = [fly, shrink, spin, fade]
            g.duration = 0.75
            g.beginTime = CACurrentMediaTime() + Double(i) * 0.13
            g.fillMode = .backwards
            l.add(g, forKey: "c")
            addTemp(l, life: 0.75 + Double(i) * 0.13)
        }
    }

    /// A short line of text that floats up and fades, e.g. "+2.6 GB".
    func floatText(_ text: String, color: NSColor = .white, size: CGFloat = 15) {
        let t = CATextLayer()
        t.string = text
        t.font = NSFont.systemFont(ofSize: size, weight: .heavy)
        t.fontSize = size
        t.foregroundColor = color.cgColor
        t.alignmentMode = .center
        t.contentsScale = window?.backingScaleFactor ?? 2
        t.shadowColor = NSColor(calibratedRed: 0.1, green: 0.16, blue: 0.4, alpha: 1).cgColor
        t.shadowOpacity = 0.9
        t.shadowRadius = 2
        t.shadowOffset = .zero
        t.bounds = CGRect(x: 0, y: 0, width: 140, height: size + 8)
        let top = headTop
        t.position = CGPoint(x: top.x, y: top.y + 4)
        let up = CABasicAnimation(keyPath: "position.y")
        up.toValue = top.y + 46
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]; fade.keyTimes = [0, 0.12, 0.7, 1]
        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.4; pop.toValue = 1; pop.damping = 8; pop.stiffness = 260
        let g = CAAnimationGroup()
        g.animations = [up, fade, pop]
        g.duration = 1.9
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        t.opacity = 0
        t.add(g, forKey: "f")
        addTemp(t, life: 1.9)
    }

    /// A little thought cloud next to her head with what she is thinking
    /// about (🍚 she is hungry and wants rice); nil hides it.
    private var thoughtEmoji: String?

    func thought(_ emoji: String?) {
        if emoji == thoughtEmoji && (emoji == nil || badgeLayer != nil) { return }
        thoughtEmoji = emoji
        badgeLayer?.removeFromSuperlayer()
        badgeLayer = nil
        badgeRect = .zero
        guard let e = emoji else { return }
        let r = spriteRect
        let w: CGFloat = 38, h: CGFloat = 30
        let origin = CGPoint(x: r.minX + r.width * (facingRight ? 0.08 : 0.7), y: r.minY + r.height * 0.78)
        let holder = CALayer()
        holder.frame = CGRect(x: origin.x - 8, y: origin.y - 10, width: w + 8, height: h + 10)
        let cloud = CAShapeLayer()
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: 8, y: 10, width: w, height: h), cornerWidth: 14, cornerHeight: 13)
        path.addEllipse(in: CGRect(x: 3, y: 4, width: 7, height: 6))
        path.addEllipse(in: CGRect(x: 0, y: 0, width: 4, height: 3.5))
        cloud.path = path
        cloud.fillColor = NSColor(calibratedWhite: 1, alpha: 0.96).cgColor
        cloud.strokeColor = NSColor(calibratedRed: 0.6, green: 0.68, blue: 0.9, alpha: 0.9).cgColor
        cloud.lineWidth = 1.2
        cloud.shadowColor = NSColor.black.cgColor
        cloud.shadowOpacity = 0.18
        cloud.shadowRadius = 2
        cloud.shadowOffset = CGSize(width: 0, height: -1)
        holder.addSublayer(cloud)
        if let img = emojiImage(e, size: 17) {
            // Drawn as an image: a text layer may not draw colour emoji.
            let icon = CALayer()
            let side: CGFloat = 20
            icon.contents = img
            icon.contentsGravity = .resizeAspect
            icon.frame = CGRect(x: 8 + (w - side) / 2, y: 10 + (h - side) / 2, width: side, height: side)
            holder.addSublayer(icon)
        }
        let bob = CABasicAnimation(keyPath: "transform.translation.y")
        bob.fromValue = 0; bob.toValue = 3; bob.duration = 1.1
        bob.autoreverses = true; bob.repeatCount = .infinity
        bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        holder.add(bob, forKey: "bob")
        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.3; pop.toValue = 1; pop.damping = 9; pop.stiffness = 240
        pop.duration = pop.settlingDuration
        holder.add(pop, forKey: "pop")
        fxLayer.addSublayer(holder)
        badgeLayer = holder
        badgeRect = holder.frame.insetBy(dx: -4, dy: -4)
    }

    /// Kept for older callers: a number shows as food on the menu.
    func badge(_ count: Int?) { thought((count ?? 0) > 0 ? "🍚" : nil) }

    /// A magnifying glass bobbing over her head while she looks for food.
    func searching(_ on: Bool) {
        searchLayer?.removeFromSuperlayer()
        searchLayer = nil
        guard on, let img = symbolImage("magnifyingglass", size: 16, color: NSColor(calibratedRed: 0.18, green: 0.3, blue: 0.62, alpha: 1)) else { return }
        let l = CALayer()
        l.contents = img
        let top = headTop
        l.frame = CGRect(x: top.x - 30, y: top.y, width: 20, height: 20)
        let k = CAKeyframeAnimation(keyPath: "position")
        let p = CGMutablePath()
        p.addEllipse(in: CGRect(x: top.x - 34, y: top.y + 2, width: 26, height: 12))
        k.path = p
        k.duration = 1.6
        k.repeatCount = .infinity
        l.add(k, forKey: "orbit")
        fxLayer.addSublayer(l)
        searchLayer = l
    }

    // MARK: mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        if badgeRect.contains(p) || isOnCharacter(p) { return self }
        return nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let on = isOnCharacter(p)
        if on != hovering { hovering = on; onHover?(on) }
        let onThought = badgeRect.contains(p)
        if onThought != overThought { overThought = onThought; onThoughtHover?(onThought) }
        if on || badgeRect.contains(p) { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
    }

    override func mouseExited(with event: NSEvent) {
        if hovering { hovering = false; onHover?(false) }
        if overThought { overThought = false; onThoughtHover?(false) }
        NSCursor.arrow.set()
    }

    /// The press started on the thought cloud, so it is not a touch on her.
    private var downOnThought = false

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if badgeRect.contains(p) {
            downOnThought = true
            onBadgeClick?()
            return
        }
        downOnThought = false
        pressed = true
        if lib.isQ {
            // Her head is the top half of the drawing; the tail sweeps out low on the right.
            let r = spriteRect
            var u = (p.x - r.minX) / r.width
            if facingRight { u = 1 - u }
            let v = (p.y - r.minY) / r.height
            downRegion = v > 0.55 ? "head" : (u > 0.66 && v < 0.5 ? "tail" : "body")
        }
        onMouseDown?(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if downOnThought { return }
        onMouseDragged?(event)
    }

    override func mouseUp(with event: NSEvent) {
        pressed = false
        if downOnThought {
            downOnThought = false
            return
        }
        onMouseUp?(event)
    }
    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }

    // MARK: drag and drop (feeding)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        onFileDrag?(true)
        return .generic
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .generic }

    override func draggingExited(_ sender: NSDraggingInfo?) { onFileDrag?(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        onFileDrag?(false)
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    // MARK: debug snapshot

    func snapshotPNG(_ done: @escaping (Data?) -> Void) {
        done(snapshotPNG())
    }

    func snapshotPNG() -> Data? {
        guard let root = layer else { return nil }
        let scale: CGFloat = 2
        let w = Int(bounds.width * scale), h = Int(bounds.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        root.render(in: ctx)
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }
}
