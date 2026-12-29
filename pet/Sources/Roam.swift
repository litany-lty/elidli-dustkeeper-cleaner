import AppKit
import QuartzCore

/// Somewhere she can stand: the bottom of the screen (just above the Dock)
/// or the top edge of another app's window. Screen coordinates.
struct Platform {
    var y: CGFloat
    var x0: CGFloat
    var x1: CGFloat
    /// The window whose top edge this is; nil for the bottom of the screen.
    var window: CGWindowID?
    var owner = ""

    var isGround: Bool { window == nil }
    var width: CGFloat { x1 - x0 }
    func clamp(_ x: CGFloat, margin: CGFloat = 0) -> CGFloat {
        let m = min(margin, width / 2)
        return min(max(x, x0 + m), x1 - m)
    }
    func contains(_ x: CGFloat, slack: CGFloat = 0) -> Bool { x >= x0 - slack && x <= x1 + slack }
    func same(_ other: Platform?) -> Bool {
        guard let other, other.window == window else { return false }
        return window != nil || abs(other.y - y) < 1
    }

    /// Translate the rider and the supporting segment together. A resize
    /// may actually remove the section beneath her feet.
    func following(_ old: CGRect, to frame: CGRect, rider: CGFloat) -> (ledge: Platform, x: CGFloat)? {
        let dx = frame.minX - old.minX
        let x = rider + dx
        var ledge = self
        ledge.y = frame.maxY
        ledge.x0 += dx
        ledge.x1 += dx
        if abs(frame.width - old.width) > 0.5 {
            ledge.x0 = frame.minX + 16
            ledge.x1 = frame.maxX - 16
        }
        guard ledge.width > 0, ledge.contains(x, slack: 4) else { return nil }
        return (ledge, ledge.clamp(x))
    }
}

/// Remember only three horizontal zones. Never record window identities,
/// titles, owners or pointer history. A single drop does not form a habit.
struct PerchHabit {
    private(set) var weights: [Int]
    init(_ saved: [Int] = []) {
        weights = saved.count == 3 && saved.allSatisfy({ (0...8).contains($0) }) ? saved : [0, 0, 0]
    }
    mutating func note(x: CGFloat, in frame: CGRect) {
        guard frame.width > 0, (frame.minX...frame.maxX).contains(x) else { return }
        let bin = min(2, Int(3 * (x - frame.minX) / frame.width))
        for i in weights.indices {
            weights[i] = i == bin ? min(8, weights[i]+2) : max(0,weights[i]-1)
        }
    }
    var preferred: Int? {
        guard let high = weights.max(), high >= 4 else { return nil }
        return weights.firstIndex(of: high)
    }

    /// Favour a short reachable hop and leave the window buttons and pointer clear.
    func seat(_ surfaces: [Platform], frame: CGRect, feet: CGPoint, pointer: CGPoint, size: CGFloat) -> (Platform, CGFloat)? {
        let daySide = preferred ?? (feet.x > frame.midX ? 2 : 0)
        let target = frame.minX + frame.width * (CGFloat(daySide)+0.5)/3
        var best: (Platform, CGFloat)?
        var distance = CGFloat.infinity
        for p in surfaces where !p.isGround && p.width >= max(185,size*1.55) {
            let dy = p.y - feet.y
            guard dy > 12, dy <= 2.05*size, p.y+size <= frame.maxY else {continue}
            let lo = max(frame.minX+size*0.5,p.x0+max(88,size*0.55))
            let hi = min(frame.maxX-size*0.5,p.x1-max(46,size*0.46))
            guard lo <= hi else {continue}
            for x in [min(hi,max(lo,target)),lo,hi] {
                let dx = abs(feet.x-x)
                guard dx <= size*3.2, hypot(x-pointer.x,p.y+0.27*size-pointer.y)>size*1.65 else {continue}
                let cost = dx*0.5 + dy*0.85 + abs(x-target)*(preferred == nil ? 0.20 : 1.0)
                if cost < distance {best=(p,x);distance=cost}
            }
        }
        return best
    }
}

/// The other apps' windows, as places to stand. Window positions are
/// readable without any permission (titles are not, and are not needed).
enum Desk {
    struct Win {
        var id: CGWindowID
        var frame: CGRect
        var owner: String
        var pid: pid_t
    }

    private static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    private static func cocoa(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// Normal windows of other apps that are on screen, front to back.
    static func windows(excluding pid: pid_t) -> [Win] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var out: [Win] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let p = w[kCGWindowOwnerPID as String] as? Int32, p != pid,
                  let n = w[kCGWindowNumber as String] as? Int,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary) else { continue }
            if let a = w[kCGWindowAlpha as String] as? Double, a < 0.3 { continue }
            out.append(Win(id: CGWindowID(n), frame: cocoa(r), owner: w[kCGWindowOwnerName as String] as? String ?? "", pid: p))
        }
        return out
    }

    /// Where a window is now, or nil once it is closed, hidden or minimized.
    static func frame(of id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let w = list.first,
              (w[kCGWindowIsOnscreen as String] as? Bool) == true,
              let bd = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: bd as CFDictionary) else { return nil }
        return cocoa(r)
    }

    /// For the debug channel: every on-screen window as the system reports it, and the places to stand.
    static func dump(screen: NSScreen?, excluding pid: pid_t, headroom: CGFloat) -> String {
        var s = "screens: " + NSScreen.screens.map { "\($0.frame) visible=\($0.visibleFrame)" }.joined(separator: " | ") + "\n"
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        s += "raw windows: \(raw.count)\n"
        for w in raw.prefix(60) {
            let layer = w[kCGWindowLayer as String] as? Int ?? -99
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            let p = w[kCGWindowOwnerPID as String] as? Int32 ?? -1
            var r = CGRect.zero
            if let bd = w[kCGWindowBounds as String] as? NSDictionary, let rr = CGRect(dictionaryRepresentation: bd as CFDictionary) { r = rr }
            let a = w[kCGWindowAlpha as String] as? Double ?? -1
            s += "  layer=\(layer) pid=\(p) \(owner) \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)) alpha=\(a)\n"
        }
        if let sc = screen {
            s += "platforms:\n" + platforms(on: sc, excluding: pid, headroom: headroom)
                .map { "  \($0.isGround ? "ground" : $0.owner) y=\(Int($0.y)) x=\(Int($0.x0))..\(Int($0.x1))" }.joined(separator: "\n")
        }
        return s
    }

    /// The bottom of the screen and the visible stretches of window tops on it.
    static func platforms(on screen: NSScreen, excluding pid: pid_t, headroom: CGFloat, near x: CGFloat? = nil) -> [Platform] {
        let vf = screen.visibleFrame
        // Kept in from the sides of the screen far enough that she is never cut off by them.
        let inset = min(vf.width / 2, max(8, headroom * 0.4))
        var out = [Platform(y: vf.minY, x0: vf.minX + inset, x1: vf.maxX - inset, window: nil)]
        let wins = windows(excluding: pid)
        for (i, w) in wins.enumerated() {
            let f = w.frame
            guard f.width >= 220, f.height >= 110 else { continue }
            let y = f.maxY
            // On this screen, with room above it for her.
            guard y > vf.minY + 70, y + headroom < vf.maxY, f.maxX > vf.minX + 60, f.minX < vf.maxX - 60 else { continue }
            var segs: [(CGFloat, CGFloat)] = [(max(f.minX + 16, vf.minX + inset), min(f.maxX - 16, vf.maxX - inset))]
            // A stretch hidden behind a window in front of it is not somewhere to stand.
            for front in wins[..<i] where front.frame.minY < y + 3 && front.frame.maxY > y - 3 {
                let a = front.frame.minX - 8, b = front.frame.maxX + 8
                segs = segs.flatMap { s -> [(CGFloat, CGFloat)] in
                    if b <= s.0 || a >= s.1 { return [s] }
                    var r: [(CGFloat, CGFloat)] = []
                    if a > s.0 { r.append((s.0, a)) }
                    if b < s.1 { r.append((b, s.1)) }
                    return r
                }
            }
            let useful = segs.filter { $0.1 - $0.0 >= 100 }
            let beneath = x.flatMap { x in useful.first { x >= $0.0 && x <= $0.1 } }
            if let best = beneath ?? useful.max(by: { ($0.1 - $0.0) < ($1.1 - $1.0) }) {
                out.append(Platform(y: y, x0: best.0, x1: best.1, window: w.id, owner: w.owner))
            }
        }
        return out
    }
}

/// Her body on the desktop (the full-body sprite only): she stands on the
/// bottom of the screen or on top of your windows, walks, runs, hops up,
/// jumps down, swims through the air to a far window, sits with her legs
/// dangling over an edge, holds on when you drag the window she is on, and
/// falls when it goes away.
final class Roamer {
    private let window: PetWindow
    private let stage: PetStage
    private let pid = ProcessInfo.processInfo.processIdentifier

    /// What she is standing on; nil while in the air (or held).
    private(set) var platform: Platform? {
        didSet {
            if oldValue?.window != platform?.window { stopRiding() }
        }
    }
    /// Where her feet are (or her bottom, sitting), in screen coordinates.
    private(set) var pos = NSPoint.zero
    private(set) var moving = false
    private(set) var sitting = false
    /// Hanging from the edge of a window you are dragging.
    private(set) var hanging = false
    /// Off for "stay where I drop her".
    var gravity = true

    /// While she moves (so the speech bubble follows her head).
    var onMove: (() -> Void)?
    /// A move ended; the controller picks how she stands now.
    var onSettle: (() -> Void)?
    /// She landed, this hard (0.3 a hop ... 1.5 a long fall).
    var onLand: ((CGFloat) -> Void)?
    /// A seat chosen by the user stays with this window until it disappears
    /// or she is picked up. Never persist a window ID across launches.
    private(set) var chosenSeat = false
    var courtesyX: CGFloat = 0
    private var habit = PerchHabit(UserDefaults.standard.array(forKey:"perchZones") as? [Int] ?? [])
    private var lastPerch = -Double.infinity

    func rememberSpot() {
        guard let area = window.screen?.visibleFrame else {return}
        habit.note(x:window.frame.midX,in:area)
        UserDefaults.standard.set(habit.weights,forKey:"perchZones")
    }

    private var timer: Timer?
    private var tick: ((CGFloat) -> Bool)?
    private var finish: (() -> Void)?
    private var last = CACurrentMediaTime()
    private var rideTimer: Timer?
    private var rideFrame: CGRect?
    private var stillSince = CACurrentMediaTime()
    private var checkedLedge = CACurrentMediaTime()

    private var scale: CGFloat { stage.spriteSize / 128 }

    init(window: PetWindow, stage: PetStage) {
        self.window = window
        self.stage = stage
        stage.onPose = { [weak self] in self?.replace() }
        sync()
    }

    deinit {
        timer?.invalidate()
        rideTimer?.invalidate()
    }

    func shutdown() {
        stop()
        stopRiding()
        stage.onPose = nil
        stage.onCrowded = nil
    }

    private var screen: NSScreen? {
        let c = NSPoint(x: pos.x, y: pos.y + 20)
        return NSScreen.screens.first { $0.frame.contains(c) } ?? window.screen ?? NSScreen.main
    }

    /// Debug: a make-believe ledge (window id 0) to try hops and sitting on.
    var testLedge: Platform?

    func platforms() -> [Platform] {
        guard let s = screen else { return [] }
        var all = Desk.platforms(on: s, excluding: pid, headroom: stage.spriteSize * 1.05, near: pos.x)
        if let t = testLedge { all.append(t) }
        return all
    }

    // MARK: placing

    /// Put her feet (or seat) at a point.
    private func put(_ p: NSPoint) {
        guard window.pin == nil else { return }
        pos = p
        window.setFrameOrigin(NSPoint(x: p.x + courtesyX - window.frame.width / 2, y: p.y - stage.support()))
    }

    /// The pose changed: keep the same point on the edge (in your hand or in
    /// the air her window is moved by whoever holds her).
    func replace() {
        if let pin = window.pin {
            stage.alignWithEdge(pin.edge)
            return
        }
        if edge == .left, stage.state == "peek" { stage.face(right: true) }
        guard platform != nil else { return }
        put(pos)
    }

    /// Read her position back from the window (after you dragged her).
    func sync() {
        pos = NSPoint(x: window.frame.midX, y: window.frame.minY + stage.support())
    }

    /// The highest place to stand under a point (with a little slack above it,
    /// so dropping her near an edge puts her on it).
    func below(_ p: NSPoint, slack: CGFloat = 26) -> Platform? {
        let all = platforms()
        return all.filter { $0.contains(p.x, slack: 6) && $0.y <= p.y + slack }.max { $0.y < $1.y }
            ?? all.first
    }

    /// After launch: stand on whatever is under her (or on the bottom of the screen).
    func settle() {
        sync()
        guard gravity, window.pin == nil else { platform = nil; return }
        guard let p = below(pos, slack: 40) else { return }
        platform = p
        put(NSPoint(x: p.clamp(pos.x, margin: 10), y: p.y))
        startRiding()
    }

    // MARK: motion

    private func run(_ step: @escaping (CGFloat) -> Bool, then: (() -> Void)?) {
        timer?.invalidate()
        finish = then
        tick = step
        moving = true
        last = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / (stage.savesEnergy ? 30 : 60), repeats: true) { [weak self] t in
            guard let self = self, self.timer === t, let step = self.tick else { t.invalidate(); return }
            let now = CACurrentMediaTime()
            let dt = CGFloat(min(0.075, max(0, now - self.last)))
            self.last = now
            let done = step(dt)
            self.onMove?()
            if done, self.timer === t {
                t.invalidate()
                self.timer = nil
                self.tick = nil
                self.moving = false
                let f = self.finish
                self.finish = nil
                f?()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Stop moving (you picked her up, or she has something else to do).
    func stop() {
        timer?.invalidate()
        timer = nil
        tick = nil
        finish = nil
        moving = false
    }

    /// Picked up: she is in your hand, not on anything.
    func lift() {
        chosenSeat = false
        courtesyX = 0
        stop()
        platform = nil
        sitting = false
        hanging = false
        if edge != nil {
            edge = nil
            onEdge?(nil, false)
        }
    }

    /// Walk (or run) along what she is on. `gait` is another walking cycle
    /// to use, such as "carry" when she has something in her hands.
    func walk(to x: CGFloat, fast: Bool = false, gait: String? = nil, then: (() -> Void)? = nil) {
        guard let p = platform else { then?(); return }
        let target = p.clamp(x, margin: 8)
        guard abs(target - pos.x) > 4 else { then?(); return }
        standUp()
        let dir: CGFloat = target > pos.x ? 1 : -1
        stage.play(gait ?? (fast ? "run" : "walk"))
        stage.face(right: dir > 0)
        let base: CGFloat = gait != nil ? 54 : (fast ? 200 : 66)
        let speed = base * scale
        var remaining = abs(target - pos.x)
        var elapsed: CGFloat = 0
        run({ [weak self] dt in
            guard let self = self, let p = self.platform else { return true }
            elapsed += dt
            let pace = min(1, elapsed / 0.13, sqrt(remaining / (speed * 0.09)))
            let step = remaining < 0.35 ? remaining : min(remaining, speed * pace * dt)
            remaining -= step
            let proposed = self.pos.x + dir * step
            let x = p.clamp(proposed, margin: 8)
            self.put(NSPoint(x: x, y: p.y))
            return remaining <= 0 || dir * (proposed - x) > 0
        }, then: then)
    }

    /// A hop through the air onto a place to stand.
    func jump(to q: Platform, x: CGFloat, then: (() -> Void)? = nil) {
        sitting = false
        hanging = false
        let s = pos, t = NSPoint(x: q.clamp(x, margin: 14), y: q.y)
        let dist = hypot(t.x - s.x, t.y - s.y)
        let high = max(s.y, t.y)
        let ceiling = (screen?.visibleFrame.maxY ?? .greatestFiniteMagnitude) - stage.spriteSize
        let top = max(high, min(ceiling, high + (46 + dist * 0.12) * scale))
        let up = sqrt(top - s.y), down = sqrt(top - t.y)
        let apex = up + down > 0 ? up / (up + down) : 0.5
        let flight = 0.42 + Double(dist) / 1500
        let crouch = 0.16
        stage.launch(right: t.x > s.x, crouch: crouch, flight: flight)
        platform = nil
        var time = -crouch
        run({ [weak self] dt in
            guard let self = self else { return true }
            time += Double(dt)
            guard time > 0 else { return false }
            let k = CGFloat(min(1, time / flight))
            let height = up - k * (up + down)
            self.stage.fly(progress: k, apex: apex)
            self.put(NSPoint(x: s.x + (t.x - s.x) * k, y: top - height * height))
            return k >= 1
        }, then: { [weak self] in
            guard let self = self else { return }
            self.touchDown(on: q, at: t, strength: t.y > s.y ? 0.35 : 0.6, then: then)
        })
    }

    /// Fall to whatever is under her (an edge up to `slack` above her feet counts:
    /// dropped a little low over a window, she lands on its top).
    func fall(slack: CGFloat = 0, then: (() -> Void)? = nil) {
        sitting = false
        hanging = false
        guard window.pin == nil, gravity, let p = below(pos, slack: slack) else { then?(); return }
        if pos.y - p.y < 4 {
            arrive(on: p, at: NSPoint(x: p.clamp(pos.x), y: p.y), strength: 0.3)
            then?()
            return
        }
        platform = nil
        stage.play("fall")
        var vy: CGFloat = 0
        let x = p.clamp(pos.x, margin: 6)
        run({ [weak self] dt in
            guard let self = self else { return true }
            vy += 2600 * self.scale * dt
            var y = self.pos.y - vy * dt
            let done = y <= p.y
            if done { y = p.y }
            self.put(NSPoint(x: self.pos.x + (x - self.pos.x) * min(1, 8 * dt), y: y))
            return done
        }, then: { [weak self] in
            guard let self = self else { return }
            let strength = min(1.5, 0.35 + vy / (1500 * self.scale))
            self.touchDown(on: p, at: NSPoint(x: x, y: p.y), strength: strength, then: then)
        })
    }

    /// Swim through the air (she is a whale, after all) to a far place to stand.
    func swim(to q: Platform, x: CGFloat, then: (() -> Void)? = nil) {
        guard window.pin == nil else { then?(); return }
        sitting = false
        hanging = false
        let s = pos, t = NSPoint(x: q.clamp(x, margin: 14), y: q.y)
        let dist = hypot(t.x - s.x, t.y - s.y)
        let time = max(1.2, Double(dist / (150 * scale)))
        let ceiling = max(s.y, t.y, (screen?.visibleFrame.maxY ?? .greatestFiniteMagnitude) - stage.spriteSize * 0.85)
        stage.play("swim")
        stage.face(right: t.x > s.x)
        platform = nil
        var e = 0.0
        run({ [weak self] dt in
            guard let self = self else { return true }
            e += Double(dt)
            let kd = min(1, e / time)
            let k = CGFloat(kd)
            let m = k * k * (3 - 2 * k)
            let wave = CGFloat(sin(kd * .pi * 4)) * 9 * (1 - k)
            let arc = CGFloat(sin(kd * .pi)) * 40
            let bob = (wave + arc) * self.scale
            self.put(NSPoint(x: s.x + (t.x - s.x) * m, y: min(ceiling, s.y + (t.y - s.y) * m + bob)))
            return kd >= 1
        }, then: { [weak self] in
            guard let self = self else { return }
            self.touchDown(on: q, at: t, strength: 0.3, then: then)
        })
    }

    /// A window may move, be covered or disappear during a long swim.
    /// Choose the surface actually beneath her before committing to a landing.
    private func touchDown(on target: Platform, at point: NSPoint, strength: CGFloat, then: (() -> Void)?) {
        if target.isGround {
            arrive(on: target, at: point, strength: strength)
        } else if let live = below(point, slack: 10), abs(live.y - point.y) <= 10 {
            arrive(on: live, at: NSPoint(x: live.clamp(point.x), y: live.y), strength: strength)
        } else if gravity {
            fall(then: then)
            return
        } else {
            onSettle?()
        }
        then?()
    }

    private func arrive(on q: Platform, at p: NSPoint, strength: CGFloat) {
        platform = q
        pos = p
        stage.play("land", restart: true) { [weak self] in self?.onSettle?() }
        onLand?(strength)
        startRiding()
    }

    /// Sit on the edge she is on, legs dangling (window tops only).
    func sit() {
        guard let p = platform, !p.isGround, !moving, !hanging else { return }
        sitting = true
        stage.play("sit")
        put(NSPoint(x: pos.x, y: p.y))
    }

    func standUp() {
        sitting = false
        hanging = false
    }

    // MARK: on her own

    /// Something to do by herself. Returns a word for what she did, or nil.
    @discardableResult
    func wander(lively: Bool) -> String? {
        guard window.pin == nil, !chosenSeat, !moving, gravity, !stage.savesEnergy,
              !stage.interacting, NSEvent.pressedMouseButtons == 0 else { return nil }
        let all = platforms()
        guard !all.isEmpty else { return nil }
        if platform == nil { settle() }
        guard let here = platform else { return nil }
        let others = all.filter { !$0.same(here) && $0.width > 120 }
        let r = Int.random(in: 0..<100)
        let now = CACurrentMediaTime()
        if here.isGround, now - lastPerch > 480, r < (habit.preferred == nil ? 35 : 65),
           let area = screen?.visibleFrame,
           let (ledge, x) = habit.seat(others,frame:area,feet:pos,pointer:NSEvent.mouseLocation,size:stage.spriteSize) {
            lastPerch = now
            go(to: ledge,x:x) { [weak self] in
                guard let self, self.window.pin == nil, !self.moving, self.platform?.same(ledge) == true,
                      !self.stage.interacting, self.stage.state == "land" else {return}
                self.sit()
                self.onSettle?()
            }
            return "perch"
        }
        if sitting {
            // Sitting is a nice place to stay a while.
            if r < 60 { return nil }
            standUp()
        }
        if r < (others.isEmpty ? 100 : (lively ? 38 : 52)) {
            let dx = CGFloat.random(in: 70...240) * scale * (Bool.random() ? 1 : -1)
            var x = here.clamp(pos.x + dx, margin: 20)
            if abs(x - pos.x) < 30 { x = here.clamp(pos.x - dx, margin: 20) }
            walk(to: x, fast: lively && Int.random(in: 0..<4) == 0) { [weak self] in self?.onSettle?() }
            return "stroll"
        }
        if !here.isGround, r < 60 {
            sit()
            onSettle?()
            return "sit"
        }
        // No cross-screen swims during a quiet idle moment.
        guard let q = others.filter({ abs($0.y-pos.y) <= 2.2*stage.spriteSize && abs($0.clamp(pos.x)-pos.x)<390 }).randomElement() else {return nil}
        let aim = q.clamp(pos.x + CGFloat.random(in: -120...120), margin: 65)
        guard abs(aim-pos.x)<min(640,stage.spriteSize*4.4),
              hypot(aim-NSEvent.mouseLocation.x,q.y-NSEvent.mouseLocation.y)>stage.spriteSize*1.4 else {return nil}
        go(to:q,x:aim)
        return q.isGround ? "down" : "up"
    }

    /// Get onto another place to stand: walk under it and hop up, hop down
    /// from the end of a window, or swim there when it is far.
    func go(to q: Platform, x: CGFloat, then: (() -> Void)? = nil) {
        guard let here = platform else { swim(to: q, x: x, then: then); return }
        let tx = q.clamp(x, margin: 20)
        let rise = q.y - here.y
        // Landing ends with onSettle (after the landing pose plays).
        let done: () -> Void = { then?() }
        if rise > 300 * scale || abs(tx - pos.x) > 700 * scale {
            swim(to: q, x: tx, then: done)
            return
        }
        // Take off from the nearest spot on this edge, then hop.
        let side: CGFloat = tx > pos.x ? 1 : -1
        let lead: CGFloat = rise > 0 ? -60 : 70
        let from = here.clamp(tx + lead * scale * side, margin: 10)
        walk(to: from) { [weak self] in self?.jump(to: q, x: tx, then: done) }
    }

    /// Swim to some other place on the screen (a little show).
    func swimSomewhere(then: (() -> Void)? = nil) {
        guard !moving, let q = platforms().filter({ !$0.same(platform) }).randomElement() else { then?(); return }
        swim(to: q, x: q.x0 + CGFloat.random(in: 0.2...0.8) * q.width, then: then)
    }

    // MARK: riding a window

    private func startRiding() {
        stopRiding()
        guard let id = platform?.window, id != 0 else { return }
        rideFrame = Desk.frame(of: id)
        stillSince = CACurrentMediaTime()
        checkedLedge = stillSince
        watchLedge(fast: false)
    }

    private func stopRiding() {
        rideTimer?.invalidate()
        rideTimer = nil
        rideFrame = nil
    }

    private func watchLedge(fast: Bool) {
        let interval = stage.savesEnergy ? 0.8 : fast ? 1.0 / 30 : 0.25
        guard rideTimer?.timeInterval != interval else { return }
        rideTimer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            guard let self, self.rideTimer === timer else { timer.invalidate(); return }
            self.ride()
        }
        t.tolerance = interval * 0.1
        RunLoop.main.add(t, forMode: .common)
        rideTimer = t
    }

    private func loseLedge() {
        chosenSeat = false
        courtesyX = 0
        stop()
        platform = nil
        // Keep her window still when changing from a hand/seat anchor to feet.
        if hanging || sitting {
            stage.play("fall")
            sync()
        }
        standUp()
        if gravity { fall() } else { onSettle?() }
    }

    private func climbBack() {
        hanging = false
        let hands = stage.support()
        stage.play("jump", restart: true)
        let distance = hands - stage.support()
        put(NSPoint(x: pos.x, y: pos.y - distance))
        var elapsed: CGFloat = 0
        run({ [weak self] dt in
            guard let self, let ledge = self.platform else { return true }
            elapsed += dt
            let t = min(1, elapsed / 0.38)
            let lift = t * t * (3 - 2 * t)
            self.put(NSPoint(x: self.pos.x, y: ledge.y - distance * (1 - lift)))
            return t >= 1
        }, then: { [weak self] in
            self?.stage.bounce(strength: 0.4)
            self?.onSettle?()
        })
    }

    /// The window under her moved, closed or was minimized.
    private func ride() {
        guard let p = platform, let id = p.window else { stopRiding(); return }
        guard window.isVisible, window.occlusionState.contains(.visible) else { watchLedge(fast: false); return }
        guard let f = Desk.frame(of: id) else { loseLedge(); return }
        guard let old = rideFrame else { rideFrame = f; return }
        let dx = f.minX - old.minX, dy = f.maxY - old.maxY
        let resized = abs(f.width - old.width) > 0.5
        let now = CACurrentMediaTime()
        rideFrame = f
        guard dx != 0 || dy != 0 || resized else {
            let still = now - stillSince
            watchLedge(fast: still < 0.48 && checkedLedge < stillSince)
            // Recheck visibility once after dragging and occasionally at rest,
            // never enumerate all the other windows on every motion frame.
            if still > 0.48, checkedLedge < stillSince || now - checkedLedge > (stage.savesEnergy ? 12 : 4) {
                checkedLedge = now
                guard let visible = platforms().first(where: { $0.window == id && $0.contains(pos.x, slack: 4) }) else {
                    loseLedge()
                    return
                }
                platform = visible
            }
            if hanging, !moving, still > 0.8 { climbBack() }
            return
        }
        stillSince = now
        guard let next = p.following(old, to: f, rider: pos.x),
              NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSPoint(x: next.x, y: next.ledge.y)) }) else {
            loseLedge()
            return
        }
        platform = next.ledge
        // Dragged about: she holds on to the edge.
        if !moving, !chosenSeat, courtesyX == 0, hypot(dx, dy) > 14, !hanging, !stage.savesEnergy, !stage.interacting {
            hanging = true
            sitting = false
            stage.play("hang")
        }
        put(NSPoint(x: next.x, y: next.ledge.y))
        onMove?()
        watchLedge(fast: true)
    }

    /// Match either her feet or the seat line to a nearby, visible window.
    /// Keep away from traffic lights and avoid pulling her sideways to a ledge.
    static func seat(in surfaces: [Platform], at body: CGRect, seatHeight: CGFloat) -> Platform? {
        let tolerance = min(23, max(12, body.height * 0.13))
        func distance(_ p: Platform) -> CGFloat {
            min(abs(p.y - body.minY), abs(p.y - (body.minY + seatHeight)))
        }
        return surfaces.filter {
            !$0.isGround && distance($0) <= tolerance &&
            $0.contains(body.midX, slack: -min(45, body.width * 0.29))
        }.min { distance($0) < distance($1) }
    }

    func sitIfNearWindow() -> Bool {
        guard window.pin == nil, !moving, !hanging else { return false }
        sync()
        let body = window.convertToScreen(stage.spriteRect)
        guard let seat = Self.seat(in: platforms(), at: body, seatHeight: stage.support("sit") - PetStage.footPad) else { return false }
        platform = seat
        pos = NSPoint(x: body.midX, y: seat.y)
        chosenSeat = true
        sit()
        startRiding()
        onSettle?()
        return true
    }

    /// A manual edge drop is pinned by PetController before gravity is considered.
    func drop() {
        sync()
        if gravity { fall(slack: 26) }
    }

    // MARK: edges of the screen

    enum Edge { case left, right, top }
    /// Hiding behind a side of the screen peeking out, or hanging from the top.
    private(set) var edge: Edge?
    /// She took hold of an edge (`placed`: because you put her there), or let go (nil).
    var onEdge: ((Edge?, Bool) -> Void)?

    /// An outer edge of this screen (not the seam to another display).
    private func isOuter(_ e: Edge, of s: NSScreen) -> Bool {
        let f = s.frame
        return !NSScreen.screens.contains { o in
            guard o != s else { return false }
            let g = o.frame
            switch e {
            case .right: return abs(g.minX - f.maxX) < 2 && g.maxY > f.minY && g.minY < f.maxY
            case .left: return abs(g.maxX - f.minX) < 2 && g.maxY > f.minY && g.minY < f.maxY
            case .top: return abs(g.minY - f.maxY) < 2 && g.maxX > f.minX && g.minX < f.maxX
            }
        }
    }

    /// Where her feet go when she peeks from that side: the drawing is cut
    /// straight down its right side, which goes against the side of the screen.
    private func peekSpot(_ side: Edge, on ground: Platform, in vf: NSRect) -> NSPoint {
        let half = stage.spriteSize / 2
        return NSPoint(x: side == .right ? vf.maxX - half : vf.minX + half, y: ground.y)
    }

    /// Hide behind a side of the screen, down on the floor, and peek out
    /// (slowly, from out of sight).
    func peekFrom(_ side: Edge, placed: Bool = false) {
        guard window.pin == nil, side != .top, let vf = (window.screen ?? screen)?.visibleFrame, let ground = platforms().first else { return }
        stop()
        sitting = false
        hanging = false
        platform = ground
        edge = side
        stage.play("peek", restart: true)
        stage.face(right: side == .left)
        let home = peekSpot(side, on: ground, in: vf)
        let away: CGFloat = (side == .right ? 1 : -1) * stage.spriteSize * 0.6
        put(NSPoint(x: home.x + away, y: home.y))
        var t: CGFloat = 0
        run({ [weak self] dt in
            guard let self = self else { return true }
            t += dt
            let k = min(1, t / 0.9)
            self.put(NSPoint(x: home.x + away * (1 - k * k * (3 - 2 * k)), y: home.y))
            return k >= 1
        }, then: nil)
        onEdge?(side, placed)
    }

    /// Shy: duck back behind the side, then peek out again, slowly.
    func duck() {
        guard let side = edge, side != .top, !moving, let vf = (window.screen ?? screen)?.visibleFrame,
              let ground = platform else { return }
        let home = peekSpot(side, on: ground, in: vf)
        let away: CGFloat = (side == .right ? 1 : -1) * stage.spriteSize * 0.42
        var t: CGFloat = 0
        run({ [weak self] dt in
            guard let self = self else { return true }
            t += dt
            let k: CGFloat
            if t < 0.15 { k = t / 0.15 } else if t < 1.5 { k = 1 } else { k = max(0, 1 - (t - 1.5) / 1.1) }
            self.put(NSPoint(x: home.x + away * k, y: home.y))
            return t >= 2.6
        }, then: nil)
    }

    /// Grab the top of the screen and hang there, legs kicking.
    func hangFromTop(placed: Bool = false) {
        guard window.pin == nil, let vf = (window.screen ?? screen)?.visibleFrame else { return }
        stop()
        sitting = false
        hanging = false
        platform = nil
        edge = .top
        stage.play("hang", restart: true)
        stage.face(right: false)
        let m = stage.spriteSize * 0.42 // arms up and legs kicking: she is wide
        // The hang pose rests on her hands: they go on the top edge.
        put(NSPoint(x: min(max(window.frame.midX, vf.minX + m), vf.maxX - m), y: vf.maxY))
        stage.bounce(strength: 0.5)
        onEdge?(.top, placed)
    }

    /// Come out from behind the side (and stand), or let go of the top (and
    /// fall, or float just below it without gravity).
    func leaveEdge(then: (() -> Void)? = nil) {
        guard let e = edge else { then?(); return }
        edge = nil
        onEdge?(nil, false)
        switch e {
        case .top:
            // Her window stays where it is while the pose changes, so she does not jump.
            stage.play("fall", restart: true)
            sync()
            if gravity {
                fall(then: then)
            } else {
                guard let vf = (window.screen ?? screen)?.visibleFrame else { then?(); return }
                put(NSPoint(x: pos.x, y: vf.maxY - stage.spriteSize * 1.05))
                onSettle?()
                then?()
            }
        case .left, .right:
            guard let ground = platform ?? platforms().first else { then?(); return }
            platform = ground
            stage.hop()
            stage.play("walk", restart: true)
            put(NSPoint(x: e == .right ? ground.x1 - stage.spriteSize * 0.3 : ground.x0 + stage.spriteSize * 0.3, y: ground.y))
            walk(to: e == .right ? ground.x1 - 110 * scale : ground.x0 + 110 * scale) { [weak self] in
                self?.onSettle?()
                then?()
            }
        }
    }

    /// Peek in from a side of the screen (the nearer one) for a while, then come back.
    func peek(seconds: Double = 6, then: (() -> Void)? = nil) {
        guard !moving, edge == nil, platform?.isGround == true, let vf = screen?.visibleFrame,
              let ground = platforms().first else { then?(); return }
        let side: Edge = pos.x > vf.midX ? .right : .left
        guard let sc = screen, isOuter(side, of: sc) else { then?(); return }
        platform = ground
        walk(to: side == .right ? ground.x1 : ground.x0) { [weak self] in
            guard let self = self else { return }
            self.peekFrom(side)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self = self, self.edge == side, !self.moving else { then?(); return }
                self.leaveEdge(then: then)
            }
        }
    }
}
