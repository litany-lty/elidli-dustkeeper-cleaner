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
        var poses = f.ch.states
        // In the four-cel Q set the files after "joy" are one name ahead
        // of their drawings. Keep the timing but use the art's own baseline.
        if f.q, poses["listen"]?.sheet == "listen.png", poses["dizzy"]?.sheet == "dizzy.png" {
            for (name, source) in ["shy": "scratch", "think": "shy", "listen": "think",
                                   "dizzy": "listen", "sulk": "dizzy"] {
                if let art = f.ch.states[source], art.frames == 4, poses[name]?.frames == 4 {
                    poses[name]?.sheet = art.sheet
                    poses[name]?.foot = art.foot
                }
            }
        }
        states = poses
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

/// Accumulate signed angle around her head in sprite units. A straight
/// crossing, a pause or a change of direction cannot count as two turns.
struct PointerOrbit {
    private var previous: CGPoint?
    private var last = 0.0
    private var start = 0.0
    private var angle: CGFloat = 0

    mutating func sample(_ offset: CGPoint, at now: Double) -> Bool {
        let radius = hypot(offset.x, offset.y)
        guard (0.17...1.25).contains(radius) else { previous = nil; return false }
        defer { previous = offset; last = now }
        guard let from = previous, now - last <= 0.44, now - start < 4.8 else {
            start = now
            angle = 0
            return false
        }
        let change = atan2(from.x * offset.y - from.y * offset.x, from.x * offset.x + from.y * offset.y)
        if abs(change) > 2.2 || (angle * change < 0 && abs(change) > 0.38) {
            start = now
            angle = 0
            return false
        }
        angle += change
        guard abs(angle) >= 3.85 * .pi else { return false }
        start = now
        angle = 0
        return true
    }
}

/// The pet on stage: the sprite character, shadow and little effects (Core Animation).
final class PetStage: NSView {
    let lib: SpriteLibrary
    let spriteSize: CGFloat
    static let footPad: CGFloat = 10

    private let shadowLayer = CAGradientLayer()
    private let weatherLayer = CALayer()
    private let flipLayer = CALayer()
    private let motionLayer = CALayer()
    private let imageLayer = CALayer()
    private let rig: SpriteRig
    private var departing: CALayer?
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
    /// A web link was dropped on her: she reads it (with her brain).
    var onLinkDropped: ((URL) -> Void)?
    /// A web link is being dragged over her.
    var onLinkDrag: ((Bool) -> Void)?
    /// Sprite only: the pose changed (her feet may now be at another height in the frame).
    var onPose: (() -> Void)?
    /// The mouse entered or left the thought bubble.
    var onThoughtHover: ((Bool) -> Void)?
    private var overThought = false
    private var hovering = false
    private var pressed = false
    var interacting: Bool { pressed || hovering || overThought || downOnThought }
    var onCrowded: ((CGFloat) -> Void)?
    var onCircles: (() -> Void)?
    private var orbit = PointerOrbit()
    private var tone = SpriteRig.Temperament.calm
    private var quiet = false
    private var lowPower = false
    private var reducedMotion = false
    private var chatRect: NSRect?
    private var pointerTimer: Timer?
    private var pointerPosition: NSPoint?
    private var pointerTime: TimeInterval = 0
    private var gaze = CGPoint.zero
    private var nearSince: TimeInterval = 0
    private var nearSide: CGFloat = 0
    private var lastWeather: (name: String, time: TimeInterval)?
    private var stopped = false
    private var occluded = false
    var savesEnergy: Bool { quiet || lowPower || reducedMotion || occluded }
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
        rig = SpriteRig(size: spriteSize)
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

        weatherLayer.frame = bounds
        layer?.addSublayer(weatherLayer)

        flipLayer.frame = r
        layer?.addSublayer(flipLayer)
        motionLayer.bounds = CGRect(x: 0, y: 0, width: S, height: S)
        motionLayer.anchorPoint = CGPoint(x: 0.47, y: 0.03)
        motionLayer.position = CGPoint(x: S * 0.47, y: S * 0.03)
        flipLayer.addSublayer(motionLayer)
        imageLayer.frame = motionLayer.bounds
        imageLayer.addSublayer(rig.surface)
        motionLayer.addSublayer(imageLayer)

        fxLayer.frame = bounds
        layer?.addSublayer(fxLayer)

        registerForDraggedTypes([.fileURL, .URL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }

    func stop() {
        stopped = true
        frameTimer?.invalidate()
        pointerTimer?.invalidate()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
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
        guard !stopped, name != state || restart, lib.states[name] != nil else { return }
        let next = lib.frames(for: name)
        guard !next.isEmpty else { return }
        let oldName = state
        let oldImage = images.indices.contains(index) ? images[index] : nil
        let oldY = window?.frame.minY
        let mirrored = facingRight != reversedCel
        state = name
        images = next
        index = 0
        direction = 1
        onceDone = then
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        departing?.removeFromSuperlayer()
        if lastWeather?.name != state { weatherLayer.sublayers = nil }
        motionLayer.removeAnimation(forKey: "settle")
        imageLayer.removeAnimation(forKey: "posture")
        if lib.isQ {
            let anchor = CGPoint(x: 0.48, y: (support() - Self.footPad) / spriteSize)
            for layer in [motionLayer, imageLayer, rig.surface] {
                layer.anchorPoint = anchor
                layer.position = CGPoint(x: anchor.x * spriteSize, y: anchor.y * spriteSize)
            }
            if spec?.facing != "left" { face(right: false) }
            shadowLayer.opacity = spec?.air == true || spec?.seat != nil ? 0 : 1
            shadowLayer.position.y = support()
            onPose?()
        } else if name != "walk" && name != "drag" {
            face(right: false)
        }
        applyMotion()
        updateRig()
        let settlingToSleep = state == "sleep" && !lowPower && !occluded && !reducedMotion
        if name != oldName, let oldImage, !savesEnergy || settlingToSleep {
            let shift = (oldY ?? 0) - (window?.frame.minY ?? 0)
            transition(from: oldName, image: oldImage, mirrored: mirrored, shift: shift)
        }
        CATransaction.commit()
        scheduleNext()
        observePointer()
    }

    private var spec: SpriteManifest.State? { lib.states[state] }
    /// One kick in the Q strip was drawn with both the hair bow and fin on the other side.
    private var reversedCel: Bool { lib.isQ && state == "sit" && index == 1 }

    private func scheduleNext() {
        frameTimer?.invalidate()
        frameTimer = nil
        guard !stopped, let s = spec, images.count > 1 || s.playback == "once" else { return }
        if s.playback != "once", occluded || (quiet && ["idle", "hum", "sleep", "sit", "breathe"].contains(state)) { return }
        var interval = 1.0 / max(0.5, s.fps)
        if let ms = s.frameMs, index < ms.count { interval = ms[index] / 1000 }
        if s.playback == "blink" {
            interval = index == 0 ? Double.random(in: 2.5...5.0) : tone == .sleepy ? 0.24 : 0.12
        }
        let timer = Timer(timeInterval: max(0.016, interval), repeats: false) { [weak self] _ in self?.advance() }
        timer.tolerance = min(0.08, interval * 0.04)
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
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
        displayFrame(index)
        scheduleNext()
    }

    private func displayFrame(_ frame: Int) {
        guard images.indices.contains(frame) else { return }
        index = frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: spriteSize * (1 - 2 * imageLayer.anchorPoint.x), ty: 0)
        imageLayer.setAffineTransform(reversedCel ? mirror : .identity)
        rig.draw(images[frame], state: state, frame: frame)
        CATransaction.commit()
    }

    private func updateRig() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rig.configure(state: state, tone: tone, enabled: lib.isQ && !savesEnergy)
        displayFrame(index)
        startBreathing()
        CATransaction.commit()
    }

    private func applyMotion() {
        motionLayer.removeAnimation(forKey: "motion")
        guard !savesEnergy, let m = spec?.motion else { return }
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
        motionLayer.removeAnimation(forKey: "breath")
        guard !savesEnergy, spec?.air != true, state != "hang" else { return }
        let b = CABasicAnimation(keyPath: "transform.scale.y")
        b.fromValue = 1.0
        b.toValue = tone == .sleepy ? 1.009 : tone == .bright ? 1.019 : 1.014
        b.duration = tone.inhale
        b.autoreverses = true; b.repeatCount = .infinity
        b.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        motionLayer.add(b, forKey: "breath")
    }

    private func gesture(_ layer: CALayer, _ key: String, _ path: String, _ values: [CGFloat],
                         _ duration: Double, times: [NSNumber]? = nil) {
        let animation = CAKeyframeAnimation(keyPath: path)
        animation.values = values
        animation.duration = duration
        animation.keyTimes = times
        animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: values.count - 1)
        layer.add(animation, forKey: key)
    }

    /// Keep the old cel facing the way it was drawn, even when the next
    /// one turns. Compensate for the window moving from feet to seat.
    private func transition(from old: String, image: CGImage, mirrored: Bool, shift: CGFloat) {
        let low = ["sit", "wake", "tea", "read", "typing", "gaming", "sleep", "lounge"]
        let sitting = low.contains(state)
        let rising = low.contains(old) && !sitting
        let duration = sitting || rising ? 0.15 : 0.085
        if abs(shift) < spriteSize * 0.32 {
            let previous = CALayer()
            previous.frame = spriteRect
            previous.contents = image
            previous.contentsGravity = .resizeAspect
            previous.minificationFilter = .trilinear
            previous.opacity = 0
            if mirrored { previous.transform = CATransform3DMakeScale(-1, 1, 1) }
            layer?.insertSublayer(previous, above: flipLayer)
            gesture(previous, "fade", "opacity", [1, 0], duration)
            departing = previous
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.03) { [weak previous] in
                previous?.removeFromSuperlayer()
            }
            if abs(shift) > 1 {
                let path = [shift, -shift * 0.055, 0]
                for layer in [previous, motionLayer] {
                    gesture(layer, "settle", "transform.translation.y", path, 0.34, times: [0, 0.7, 1])
                }
            }
        }
        if sitting {
            let start: CGFloat = state == "wake" ? 0.93 : 1.02
            gesture(imageLayer, "posture", "transform.scale.y", [start, 0.968, 1.008, 1], 0.43)
        } else if rising {
            gesture(imageLayer, "posture", "transform.scale.y", [0.92, 1.018, 1], 0.35, times: [0, 0.7, 1])
        }
    }

    /// Never interpolate the reflection itself: at its midpoint she would
    /// be a line one pixel wide. A small weight shift carries the turn.
    func face(right: Bool) {
        guard right != facingRight else { return }
        facingRight = right
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flipLayer.transform = right ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        if !savesEnergy, state != "peek", state != "drag" {
            gesture(motionLayer, "turn", "transform.scale.x", [0.945, 1.012, 1], 0.19)
        }
        CATransaction.commit()
    }

    /// Lean while being dragged (radians, + = clockwise).
    func lean(_ angle: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flipLayer.removeAnimation(forKey: "unlean")
        flipLayer.setAffineTransform(CGAffineTransform(rotationAngle: -angle).scaledBy(x: facingRight ? -1 : 1, y: 1))
        CATransaction.commit()
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.16)
        rig.drag(angle)
        CATransaction.commit()
    }

    func unlean() {
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: flipLayer.transform)
        let rest = facingRight ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        spring.toValue = NSValue(caTransform3D: rest)
        spring.damping = 9; spring.stiffness = 220
        spring.duration = spring.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flipLayer.transform = rest
        rig.drag(0)
        if !reducedMotion { flipLayer.add(spring, forKey: "unlean") }
        CATransaction.commit()
    }

    /// Squash and stretch, for landing and being patted.
    func bounce(strength: CGFloat = 1) {
        guard !reducedMotion, !occluded else { return }
        let weight = min(1.5, max(0, strength))
        let depth = (state == "land" ? 0.066 : 0.11) * weight
        let times: [NSNumber] = [0, 0.19, 0.5, 0.78, 1]
        gesture(imageLayer, "bounce", "transform.scale.y", [1, 1 - depth, 1 + depth * 0.5, 1 - depth * 0.12, 1], 0.5, times: times)
        gesture(imageLayer, "width", "transform.scale.x", [1, 1 + depth * 0.58, 1 - depth * 0.2, 1, 1], 0.5, times: times)
        rig.catchUp(strength: weight)
    }

    func hop() {
        guard !savesEnergy else { return }
        let height = spriteSize * 0.105
        gesture(imageLayer, "posture", "transform.scale.y", [1, 0.946, 1.034, 1, 0.958, 1.015, 1],
                0.64, times: [0, 0.13, 0.26, 0.5, 0.73, 0.87, 1])
        let k = CAKeyframeAnimation(keyPath: "transform.translation.y")
        k.values = [0, 0, height, 0, height * 0.16, 0]
        k.keyTimes = [0, 0.13, 0.41, 0.71, 0.85, 1]
        k.duration = 0.64
        k.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn),
                             CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
        imageLayer.add(k, forKey: "hop")
        rig.catchUp(strength: 0.7)
    }

    /// The travel clock owns the four jump cels, including the crouch.
    func launch(right: Bool, crouch: Double, flight: Double) {
        play("jump", restart: true)
        face(right: right)
        guard state == "jump" else { return }
        frameTimer?.invalidate()
        guard !savesEnergy else { return }
        gesture(imageLayer, "posture", "transform.scale.y", [1, 0.938, 1.037, 1],
                crouch + 0.17, times: [0, 0.38, 0.64, 1])
        gesture(shadowLayer, "takeoff", "opacity", [1, 0.78, 0], crouch + 0.05, times: [0, 0.7, 1])
        rig.takeOff(crouch: crouch, flight: flight)
    }

    func fly(progress: CGFloat, apex: CGFloat) {
        guard state == "jump" else { return }
        let frame = progress < apex * 0.66 ? 1 : progress < apex + (1 - apex) * 0.42 ? 2 : 3
        if frame != index { displayFrame(frame) }
    }

    // MARK: attention

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window, !stopped {
            center.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        visibilityChanged()
    }

    @objc private func visibilityChanged() {
        let hidden = window?.occlusionState.contains(.visible) != true
        guard !stopped, hidden != occluded else { return }
        occluded = hidden
        updateActivity()
    }

    func setPresence(mood: Double, energy: Double, quiet: Bool, chat: NSRect?) {
        guard !stopped else { return }
        let newTone = SpriteRig.Temperament(mood: mood, energy: energy)
        let low = ProcessInfo.processInfo.isLowPowerModeEnabled
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let changed = newTone != tone || quiet != self.quiet || low != lowPower || reduced != reducedMotion
        let refocus = chat != chatRect
        tone = newTone
        self.quiet = quiet
        lowPower = low
        reducedMotion = reduced
        chatRect = chat
        if changed { updateActivity() }
        else if refocus { observePointer() }
    }

    private func updateActivity() {
        if savesEnergy {
            weatherLayer.sublayers = nil
            if spec?.playback == "blink" { index = 0 }
        }
        badgeLayer?.speed = savesEnergy ? 0 : 1
        searchLayer?.speed = savesEnergy ? 0 : 1
        applyMotion()
        updateRig()
        if spec?.playback != "once" { scheduleNext() }
        observePointer()
    }

    private func observePointer() {
        pointerTimer?.invalidate()
        pointerTimer = nil
        pointerPosition = nil
        orbit = PointerOrbit()
        nearSide = 0
        guard !stopped, !savesEnergy, lib.isQ, let window,
              ["idle", "hum", "sit", "listen", "breathe", "talk"].contains(state) else {
            aim(at: .zero)
            return
        }
        if let chat = chatRect {
            aim(at: direction(to: NSPoint(x: chat.midX, y: chat.midY)))
            return
        }
        guard window.isVisible else { return }
        samplePointer(near: true)
    }

    private func samplePointer(near: Bool) {
        let interval = near ? 1.0 / 15 : 0.32
        guard pointerTimer?.timeInterval != interval else { return }
        pointerTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.noticePointer() }
        timer.tolerance = interval * 0.14
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func direction(to point: NSPoint) -> CGPoint {
        guard let window else { return .zero }
        let origin = window.convertPoint(toScreen: convert(mouthPoint, to: nil))
        let x = (point.x - origin.x) / spriteSize
        let y = (point.y - origin.y) / spriteSize - 0.05
        return CGPoint(x: tanh(x * 1.6), y: tanh(y * 1.25))
    }

    private func aim(at direction: CGPoint) {
        guard direction != gaze else { return }
        gaze = direction
        CATransaction.begin()
        CATransaction.setDisableActions(savesEnergy)
        CATransaction.setAnimationDuration(direction == .zero ? 0.35 : 0.145)
        rig.aim(direction)
        let turn = CGAffineTransform(rotationAngle: -direction.x * 0.029)
        rig.surface.setAffineTransform(turn.scaledBy(x: 1 - abs(direction.x) * 0.012, y: 1 + direction.y * 0.009))
        CATransaction.commit()
    }

    private func noticePointer() {
        guard let window else { return }
        let now = CACurrentMediaTime()
        let mouse = NSEvent.mouseLocation
        guard let previous = pointerPosition else {
            pointerPosition = mouse
            pointerTime = now
            return
        }
        let moved = hypot(mouse.x - previous.x, mouse.y - previous.y)
        let elapsed = now - pointerTime
        guard moved >= 1 else {
            if elapsed > 2.5 {
                aim(at: .zero)
                samplePointer(near: false)
            }
            if elapsed > 0.5 { nearSide = 0 }
            return
        }
        pointerPosition = mouse
        pointerTime = now
        let local = convert(window.convertPoint(fromScreen: mouse), from: nil)
        let dx = local.x - spriteRect.midX
        let distance = hypot(dx, local.y - mouthPoint.y)
        let rushed = moved > 900 * elapsed && distance < 680
        samplePointer(near: distance < 420 || rushed)
        aim(at: distance < 420 || rushed ? direction(to: mouse) : .zero)
        guard NSEvent.pressedMouseButtons == 0, !pressed, !downOnThought, !overThought else {
            orbit = PointerOrbit()
            nearSide = 0
            return
        }
        let head = CGPoint(x: (local.x - mouthPoint.x) / spriteSize, y: (local.y - mouthPoint.y) / spriteSize - 0.09)
        if orbit.sample(head, at: now) {
            nearSide = 0
            onCircles?()
            return
        }

        // Several small movements beside one shoulder suggest work there.
        // A touch, a still pointer, a fast crossing or a drag never counts.
        let height = (local.y - spriteRect.minY) / spriteSize
        guard state == "idle" || state == "hum", !interacting, moved < 0.16 * spriteSize,
              (0.2...0.82).contains(height), (0.39...0.68).contains(abs(dx) / spriteSize),
              !badgeRect.insetBy(dx: -10, dy: -10).contains(local), !isOnCharacter(local) else {
            nearSide = 0
            return
        }
        let side: CGFloat = dx > 0 ? 1 : -1
        if nearSide != side || elapsed > 0.5 {
            nearSince = now
            nearSide = side
        } else if now - nearSince > 1.6 {
            nearSide = 0
            onCrowded?(side)
        }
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
        case "hungry": return -spriteSize * 0.45
        case "sleep": return -spriteSize * 0.11
        case "tea", "read", "typing", "gaming", "wake": return -spriteSize * 0.14
        default: return 0
        }
    }

    /// Whether the character (not empty space) is under a view point.
    func isOnCharacter(_ p: NSPoint) -> Bool {
        guard images.indices.contains(index) else { return false }
        let point = rig.sourcePoint(p, from: layer)
        return lib.alphaAt(images[index], u: point.x, v: 1 - point.y) > 24
    }

    // MARK: effects

    /// A short silent response to the last current observation. Forecasts
    /// for later in the day never trigger rain or snow on the desktop.
    func weatherScene(code: Int, temperature: Double) -> (state: String, seconds: Double)? {
        guard lib.isQ, !savesEnergy, !interacting, NSEvent.pressedMouseButtons == 0, chatRect == nil, temperature.isFinite,
              state == "idle" || state == "hum" else { return nil }
        let now = CACurrentMediaTime()
        let pose: String
        let seconds: Double
        var snow: Bool?
        switch code {
        case 71...77, 85, 86:
            (pose, seconds, snow) = ("lookaround", 3.4, true)
        case 51...67, 80...82, 95, 96, 99:
            (pose, seconds, snow) = ("tea", 5.7, false)
        default:
            if temperature <= 5 { (pose, seconds) = ("coffee", 5.7) }
            else if temperature >= 31 { (pose, seconds) = ("spout", 2.9) }
            else if (0...1).contains(code), (7...17).contains(Calendar.current.component(.hour, from: Date())) {
                (pose, seconds) = ("stretch", 2.7)
            } else { return nil }
        }
        if let last = lastWeather, now - last.time < (last.name == pose ? 75 : 15) * 60 { return nil }
        guard lib.has(pose) else { return nil }
        lastWeather = (pose, now)
        if let snow { precipitation(snow: snow) }
        return (pose, seconds)
    }

    private func precipitation(snow: Bool) {
        let name = snow ? "snowflake" : "drop.fill"
        let tint = snow ? NSColor(calibratedRed: 0.84, green: 0.94, blue: 1, alpha: 1)
                        : NSColor(calibratedRed: 0.38, green: 0.71, blue: 0.93, alpha: 1)
        guard let symbol = symbolImage(name, size: 10, color: tint, weight: .medium) else { return }
        for i in 0..<7 {
            let drop = CALayer()
            let side: CGFloat = i.isMultiple(of: 2) ? -1 : 1
            let span = spriteSize * (snow ? 0.072 : 0.049)
            drop.bounds = CGRect(x: 0, y: 0, width: span, height: span)
            drop.contentsGravity = .resizeAspect
            drop.contents = symbol
            drop.opacity = 0
            let x = spriteRect.midX + spriteSize * side * CGFloat.random(in: 0.28...0.47)
            drop.position = CGPoint(x: x, y: spriteRect.minY + spriteSize * 1.03)
            let fall = CABasicAnimation(keyPath: "transform.translation.y")
            fall.fromValue = 0
            fall.toValue = -spriteSize * 0.7
            let drift = CAKeyframeAnimation(keyPath: "transform.translation.x")
            drift.values = snow ? [0, side * span, -side * span, 0] : [0, -span * 2]
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0.9, 0.8, 0]
            fade.keyTimes = [0, 0.18, 0.68, 1]
            let group = CAAnimationGroup()
            group.animations = [fall, drift, fade]
            group.duration = snow ? 1.85 : 0.82
            let delay = Double(i) * (snow ? 0.24 : 0.38)
            group.beginTime = CACurrentMediaTime() + delay
            weatherLayer.addSublayer(drop)
            drop.add(group, forKey: "fall")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + group.duration + 0.05) { [weak drop] in
                drop?.removeFromSuperlayer()
            }
        }
    }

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
        if savesEnergy { holder.speed = 0 } else { holder.add(pop, forKey: "pop") }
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
        if savesEnergy { l.speed = 0 }
        fxLayer.addSublayer(l)
        searchLayer = l
    }

    // MARK: mouse

    /// Whether a point in this view's coordinates is on something clickable.
    func acceptsPointer(_ p: NSPoint) -> Bool {
        badgeRect.contains(p) || isOnCharacter(p)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        acceptsPointer(convert(point, from: superview)) ? self : nil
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
        if let timer = pointerTimer, timer.timeInterval > 0.1 { noticePointer() }
        if on || badgeRect.contains(p) { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
    }

    override func mouseExited(with event: NSEvent) {
        if hovering { hovering = false; onHover?(false) }
        if overThought { overThought = false; onThoughtHover?(false) }
        NSCursor.arrow.set()
    }

    /// The window is about to stop taking mouse events: clear the hover state
    /// here because the pointer can leave without another mouse event.
    func releasePointer() {
        if hovering { hovering = false; onHover?(false) }
        if overThought { overThought = false; onThoughtHover?(false) }
        downOnThought = false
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
            let art = rig.sourcePoint(p, from: layer)
            let u = reversedCel ? 1 - art.x : art.x, v = art.y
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

    /// A web page dragged from the browser (not a file).
    private func webLink(_ sender: NSDraggingInfo) -> URL? {
        let pb = sender.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return nil }
        let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        return urls.first { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if webLink(sender) != nil { // a link to read, not food
            onLinkDrag?(true)
            return .copy
        }
        onFileDrag?(true)
        return .generic
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { webLink(sender) != nil ? .copy : .generic }

    override func draggingExited(_ sender: NSDraggingInfo?) { onFileDrag?(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let link = webLink(sender) {
            onFileDrag?(false)
            onLinkDropped?(link)
            return true
        }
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
