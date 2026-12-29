import AppKit
import ApplicationServices

struct GreetingSequence {
    enum Reply: String {case wave, love, clap}
    private var last = -Double.infinity
    private var count = 0
    mutating func respond(at now: TimeInterval) -> Reply {
        count = now > last && now - last < 6 ? (count + 1) % 3 : 0
        last = now
        return [Reply.wave,.love,.clap][count]
    }
}

/// Predict the part of a moving pointer's path that crosses the painted sprite.
struct PointerApproach {
    var mouse: CGPoint
    var velocity: CGVector
    var speed: CGFloat { hypot(velocity.dx, velocity.dy) }

    init?(from old: CGPoint, to mouse: CGPoint, elapsed: TimeInterval, body: CGRect) {
        guard elapsed > 0, elapsed < 0.2, body.insetBy(dx: -95, dy: -95).contains(mouse) else { return nil }
        self.mouse = mouse
        velocity = CGVector(dx: (mouse.x - old.x) / elapsed, dy: (mouse.y - old.y) / elapsed)
        guard speed >= 48, (body.midX - old.x) * velocity.dx + (body.midY - old.y) * velocity.dy > 0 else { return nil }
    }

    // A slow approach or a pointer already resting on a painted pixel belongs
    // to the pet, even if there is a button directly underneath.
    func canYield(onPet: Bool, size: CGFloat) -> Bool {
        !onPet && speed >= min(360, max(220, size * 1.8))
    }

    func targets(covered: (CGPoint) -> Bool) -> [CGPoint] {
        let unit = CGVector(dx: velocity.dx / speed, dy: velocity.dy / speed)
        let reach = min(130, max(42, speed * 0.17))
        var hits = [CGPoint]()
        for step in stride(from: CGFloat.zero, through: reach, by: 7) {
            let point = CGPoint(x: mouse.x + step * unit.dx, y: mouse.y + step * unit.dy)
            if covered(point) { hits.append(point) }
        }
        guard let first = hits.first else { return [] }
        if hits.count < 3 { return hits }
        return [hits[hits.count / 2], first, hits.last!]
    }

    /// Walk along the current support. The transparent padding under her feet
    /// can extend below the Dock, so a vertical bounds test is inappropriate.
    func sidestep(body: CGRect, area: CGRect, pin: PetAnchor?) -> CGVector? {
        Self.offset(body: body, area: area, pin: pin, avoiding: mouse, velocity: velocity)
    }

    static func offset(body: CGRect, area: CGRect, pin: PetAnchor?, avoiding mouse: CGPoint, velocity: CGVector = .zero) -> CGVector? {
        // A fixed peek retreats *behind* its own edge. The stage clips this
        // shift locally, even if there is a second display on that side.
        if let edge = pin?.edge, edge != .top {
            return CGVector(dx: body.width * (edge == .left ? -0.31 : 0.31), dy: 0)
        }
        let pad = min(22, max(10, body.width * 0.14))
        let step = body.width + pad
        let left = min(step, max(0, body.minX - area.minX))
        let right = min(step, max(0, area.maxX - body.maxX))
        let gap = body.midX - mouse.x
        let goRight: Bool
        if abs(gap) > body.width * 0.10 { goRight = gap > 0 }
        else if abs(velocity.dx) > abs(velocity.dy) * 0.25 { goRight = velocity.dx > 0 }
        else { goRight = right >= left }
        let options = goRight ? [right, -left] : [-left, right]
        for dx in options where abs(dx) >= body.width {
            let next = body.offsetBy(dx: dx, dy: 0)
            if next.minX >= area.minX, next.maxX <= area.maxX,
               !next.insetBy(dx: -pad / 2, dy: -pad / 2).contains(mouse) {
                return CGVector(dx: dx, dy: 0)
            }
        }
        return nil
    }

    // A hit-test of another process can finish after the pointer has escaped.
    func stillApproaching(_ current: CGPoint, body: CGRect) -> Bool {
        let delta = CGVector(dx: current.x - mouse.x, dy: current.y - mouse.y)
        return body.insetBy(dx: -95, dy: -95).contains(current) &&
            (body.contains(current) || (delta.dx * velocity.dx + delta.dy * velocity.dy >= -speed * 4 &&
             hypot(current.x - body.midX, current.y - body.midY) <= hypot(mouse.x - body.midX, mouse.y - body.midY) + 4))
    }

    func likelyControl(at target: CGPoint, in frame: CGRect) -> Bool {
        guard frame.contains(target) else { return false }
        let chrome = frame.maxY - target.y < 75 || frame.maxX - target.x < 20 ||
                     target.x - frame.minX < 20 || target.y - frame.minY < 36
        return speed >= (chrome ? 220 : 620)
    }
}

/// Only ask the covered application for control roles. Never read field contents,
/// titles or screen pixels. Unavailable accessibility falls back to geometry.
final class CoveredControls {
    private let queue = DispatchQueue(label: "pet.covered-controls", qos: .userInteractive)
    private var lastCheck = -Double.infinity
    private var pending = false

    func lookAhead(_ approach: PointerApproach, targets: [CGPoint], now: TimeInterval, found: @escaping () -> Void) {
        guard !pending, now - lastCheck >= 0.075, !targets.isEmpty else { return }
        lastCheck = now
        let windows = Desk.windows(excluding: -1)
        let points = targets.compactMap { point -> (CGPoint, Desk.Win)? in
            guard let win = windows.first(where: { $0.frame.contains(point) }) else { return nil }
            return (point, win)
        }
        guard !points.isEmpty else { return }
        for (point, win) in points where win.pid == getpid() {
            guard let window = NSApp.window(withWindowNumber: Int(win.id)), let view = window.contentView else { continue }
            let local = window.convertPoint(fromScreen: point)
            if view.hitTest(local) is NSControl {
                found()
                return
            }
        }
        let fallback = points.contains { approach.likelyControl(at: $0.0, in: $0.1.frame) }
        guard AXIsProcessTrusted() else {
            if fallback { found() }
            return
        }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        pending = true
        queue.async { [weak self] in
            let shouldMove = points.contains { point, win in
                let control = Self.actionable(pid: win.pid, at: CGPoint(x: point.x, y: top - point.y))
                return control ?? approach.likelyControl(at: point, in: win.frame)
            }
            DispatchQueue.main.async { [weak self] in
                self?.pending = false
                if shouldMove, CACurrentMediaTime() - now < 0.22 { found() }
            }
        }
    }

    private static let controls: Set<String> = [
        "AXButton", "AXLink", "AXMenuButton", "AXMenuItem", "AXPopUpButton", "AXCheckBox",
        "AXRadioButton", "AXComboBox", "AXTextField", "AXSearchField", "AXSlider", "AXTab",
        "AXDisclosureTriangle", "AXScrollBar", "AXIncrementor", "AXColorWell", "AXSwitch"
    ]

    private static func actionable(pid: pid_t, at point: CGPoint) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.035)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              var node = hit else { return nil }
        // Text and icons are commonly nested inside the clickable control.
        for _ in 0..<3 {
            AXUIElementSetMessagingTimeout(node, 0.035)
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &role) == .success,
                  let name = role as? String else { return nil }
            if controls.contains(name) { return true }
            if name == "AXWindow" || name == "AXApplication" || name == "AXWebArea" { return nil }
            var actions: CFArray?
            if AXUIElementCopyActionNames(node, &actions) == .success, (actions as? [String])?.contains("AXPress") == true {
                return true
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            node = parent as! AXUIElement
        }
        return false
    }
}

/// A temporary displacement, independent of the saved position and pin.
struct CourtesyMove {
    var origin: CGPoint
    var body: CGRect
    let offset: CGVector
    var blockedUntil: TimeInterval
    let retract: Bool
    private(set) var returning = false
    private(set) var progress: CGFloat = 0
    private var last: TimeInterval

    init(origin: CGPoint, body: CGRect, offset: CGVector, start: TimeInterval,
         blockedUntil: TimeInterval, retract: Bool = false) {
        self.origin = origin
        self.body = body
        self.offset = CGVector(dx: offset.dx, dy: 0)
        self.blockedUntil = blockedUntil
        self.retract = retract
        last = start
    }

    var destination: CGRect { body.offsetBy(dx: offset.dx, dy: 0) }

    mutating func comeBack() { returning = true }

    mutating func stayAside(until deadline: TimeInterval) {
        returning = false
        blockedUntil = deadline
    }

    /// If she has to turn around, continue from this very step. Completing
    /// the last leg immediately would teleport her across the button.
    mutating func frame(at now: TimeInterval, mouse: CGPoint, busy: Bool, reduced: Bool) -> (point: CGPoint, moving: Bool)? {
        let dt = min(0.075, max(0, now - last))
        last = now
        let homeOccupied = body.insetBy(dx: -26, dy: -26).contains(mouse)
        let staying = !returning && !retract && destination.insetBy(dx: -14, dy: -14).contains(mouse)
        if homeOccupied || staying || busy {
            blockedUntil = max(blockedUntil, now + 0.85)
            if homeOccupied { returning = false }
        } else if !returning && now >= blockedUntil {
            returning = true
        }
        if reduced || offset.dx == 0 {
            progress = returning ? 0 : 1
        } else if returning {
            if !busy { progress = max(0, progress - dt / (retract ? 0.42 : 0.61)) }
        } else {
            progress = min(1, progress + dt / (retract ? 0.23 : 0.37))
        }
        if returning && progress <= 0 { return nil }
        // Short acceleration and braking, almost constant stride in between.
        let ramp: CGFloat = 0.18
        let edge = min(progress, 1 - progress)
        let eased = (edge < ramp ? edge * edge / (2 * ramp) : edge - ramp / 2) / (1 - ramp)
        let fraction = progress <= 0.5 ? eased : 1 - eased
        return (CGPoint(x: origin.x + offset.dx * fraction, y: origin.y), returning || progress < 1)
    }
}
