import AppKit

/// The pet on the desktop: her body, her day, and how she reacts to you.
///
/// What makes her feel like a creature rather than a program (DESIGN.md has the details):
/// - needs: hunger (the forage state), energy and mood (Life) change on their own and change her
/// - she notices you: whether you are at the computer, the time of day, what kind of app is in front
/// - where you touch her matters (head, tummy, tail, the parfait and the icons on her desk)
/// - she gets closer to you over days, and talks a little differently as she does
/// - one voice everywhere: Persona lines, or DeepSeek through Pi when you give her a brain
/// - with a brain that leads, it decides what she does and says; her body keeps
///   only its reflexes (see "the AI in charge")
final class PetController {
    private let model: AppModel
    let window: PetWindow
    let stage: PetStage
    let bubble = BubblePanel()
    let card: CardPanel
    let chat = ChatPanel()
    let confirm = ConfirmPanel()
    let size: CGFloat
    private let life = Life.shared
    private let presence = Presence.shared
    /// Her AI brain, when you gave her one (the app owns it).
    private(set) weak var brain: Brain?

    var menuProvider: (() -> NSMenu)?
    var onOpenMenu: (() -> Void)?
    var menuOpen = false

    var isShown: Bool { window.isVisible }

    // What she is doing.
    private var transientUntil = Date.distantPast
    private(set) var sleeping = false
    private var sleepReason = ""
    private var sleptAt = Date()
    private var dragging = false
    private var falling = false
    private var fileHover = false
    private var thinking = false { didSet { if thinking { thinkingSince = Date() } } }
    private var thinkingSince = Date()
    /// A full-screen app (a film, a slideshow, a game) is in front: keep still and quiet.
    private var quiet = false

    // When things last happened.
    private var lastLive = Date()
    private var lastTouch = Date()
    private var lastSpoke = Date.distantPast
    private var lastFidget = Date()
    private var nextFidgetGap: TimeInterval = 90
    private var lastThought = Date()
    private var lastHungerCue = Date()
    private var lastNightLine = Date.distantPast
    private var lastAppLine = Date.distantPast
    private var lastBored = Date()
    private var lastDoze = Date.distantPast
    private var lastBrainEvent = Date.distantPast
    private var lastDizzy = Date.distantPast
    private var lastShy = Date.distantPast
    private var lastChargeLine = Date.distantPast
    private var lastNowWrite = Date.distantPast
    private var appKind: Presence.AppKind = .other
    private var appSince = Date()
    private var batteryWarned = false
    private var wasOnBattery: Bool?
    private var diskWarnedDay = ""
    private var overBudgetToldDay = ""
    private var lastAct = ""
    /// What happened lately, for the AI brain's "此刻".
    private var recent: [String] = []

    // Touching.
    private var pats: [Date] = []
    private var pendingClick: DispatchWorkItem?
    private var longPress: DispatchWorkItem?
    private var meltWork: DispatchWorkItem?
    private var dwellWork: DispatchWorkItem?
    private var thoughtHoverWork: DispatchWorkItem?
    private var longPressed = false
    private var awake: NSObjectProtocol?
    private var thoughtShown: String?
    private var nextTreatLine: String?

    // Dragging and falling.
    private var downMouse = NSPoint.zero
    private var downOrigin = NSPoint.zero
    private var lastDrag = (point: NSPoint.zero, time: Date())
    private var leanAngle: CGFloat = 0
    private var shakeTurns: [Date] = []
    private var lastSignX: CGFloat = 0
    private var lastSignY: CGFloat = 0
    private var shaken = false
    private var vy: CGFloat = 0
    private var fallLast = Date()
    private var groundY: CGFloat = 0

    // Her voice while the bubble types.
    private var parenDepth = 0
    private var aloud = true
    private var tone: Voice.Tone = .normal
    /// Menu items the AI brain asked to eat; eaten only if you say yes.
    private var pendingEat: [String] = []

    // Her AI brain in charge (see "the AI in charge").
    private var mindQueue: [MindEvent] = []
    /// What the reply now arriving answers (nil: no reply under way).
    private var mindRun: MindEvent.Kind?
    /// After a failure of something she started herself, she runs on her own for a while.
    private var mindPausedUntil = Date.distantPast
    private var mindAborting = false
    private var mindPumpWork: DispatchWorkItem?
    private var lastTick = Date()
    private var nextTickGap: TimeInterval = 120
    private var lastTouchAsk = Date.distantPast
    private var tagStream = TagStream()
    /// The reply arriving has started speaking / is to stay silent.
    private var replySpoken = false
    private var replyMuted = false
    /// Her body doing what her brain wrote, one step at a time.
    private enum BodyStep {
        case pose(String, Double)
        case move(String, String?)
        case fx(String)
        case sound(String)
        case thought(String)
        case wait(Double)
        case hop
    }
    private var bodyQueue: [BodyStep] = []
    private var bodyBusy = false
    private var bodyToken = 0
    private var recentActs: [String] = []
    private var diaryAskedDay = ""
    /// Sticky notes she leaves on your desktop.
    let notes = NoteBoard()

    /// Her body on the desktop, for the full-body Q sprite: she stands on the
    /// bottom of the screen and on your windows, walks, hops and swims about.
    private var roamer: Roamer?
    /// The full-body Q sprite (many poses, roams the desktop).
    private var isQ: Bool { roamer != nil }
    private var lastCompanion = Date.distantPast
    private var lastShow = Date.distantPast

    // Sprite-only walking (the original sprite set).
    private var walkTimer: Timer?
    private var walkFrom = NSPoint.zero
    private var walkToX: CGFloat = 0
    private var walkStep = 0
    private static let walkSteps = 75

    private var lifeTimer: Timer?
    private var forageTimer: Timer?
    private var eatTimer: Timer?
    private var fallTimer: Timer?

    init?(model: AppModel) {
        guard let lib = SpriteLibrary() else { return nil }
        self.model = model
        size = PetPrefs.size
        let stageSize = PetStage.stageSize(for: size)
        window = PetWindow(stageSize: stageSize)
        stage = PetStage(library: lib, spriteSize: size, frame: NSRect(origin: .zero, size: stageSize))
        card = CardPanel(model: model)
        window.contentView = stage
        // While the app was closed she was resting.
        life.tick(asleep: true)
        appKind = presence.kind(of: presence.frontApp)
        placeInitially()
        wire()
        lifeTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.live() }
        stage.play("welcome")
        if lib.isQ {
            let r = Roamer(window: window, stage: stage)
            r.gravity = PetPrefs.fallToGround
            r.onMove = { [weak self] in
                guard let self = self else { return }
                self.bubble.follow(headTop: self.headOnScreen, screen: self.screen)
            }
            r.onSettle = { [weak self] in
                self?.savePosition()
                self?.refresh()
            }
            r.onLand = { [weak self] s in self?.land(strength: s) }
            r.onEdge = { [weak self] e, placed in self?.atEdge(e, placed: placed) }
            roamer = r
            r.settle()
        }
        stage.hop()
        transientUntil = Date().addingTimeInterval(3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.1) { [weak self] in self?.refresh() }
    }

    func teardown() {
        [lifeTimer, walkTimer, forageTimer, eatTimer, fallTimer].forEach { $0?.invalidate() }
        roamer?.shutdown()
        roamer = nil
        [pendingClick, longPress, meltWork, dwellWork, thoughtHoverWork, mindPumpWork].forEach { $0?.cancel() }
        bodyQueue.removeAll()
        notes.clear()
        chat.onClose = nil
        chat.close()
        if confirm.isVisible { confirm.dismiss() }
        stage.stop()
        stayAwake(false)
        bubble.hide()
        card.panel.orderOut(nil)
        window.orderOut(nil)
        life.save()
    }

    private func wire() {
        stage.onMouseDown = { [weak self] e in self?.mouseDown(e) }
        stage.onMouseDragged = { [weak self] e in self?.mouseDragged(e) }
        stage.onMouseUp = { [weak self] e in self?.mouseUp(e) }
        stage.onRightClick = { [weak self] e in self?.showMenu(e) }
        stage.onHover = { [weak self] on in self?.hover(on) }
        stage.onBadgeClick = { [weak self] in self?.thoughtClicked() }
        stage.onThoughtHover = { [weak self] on in self?.thoughtHover(on) }
        stage.onFileDrag = { [weak self] on in self?.fileDrag(on) }
        stage.onFilesDropped = { [weak self] urls in self?.model.feed(urls) }
        bubble.onChar = { [weak self] ch in self?.voiced(ch) }
        chat.onSend = { [weak self] text in self?.heard(text) }
        chat.onClose = { [weak self] in self?.chatClosed() }
    }

    // MARK: - showing

    func show() {
        window.orderFrontRegardless()
        stayAwake(true)
    }

    func hide() {
        window.orderOut(nil)
        bubble.hide()
        card.panel.orderOut(nil)
        chat.close()
        stayAwake(false)
    }

    /// Without this, App Nap can slow her down while nobody touches her.
    private func stayAwake(_ on: Bool) {
        // The roaming Q sprite moves on timers that App Nap would slow down.
        guard isQ || !on else { return }
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "鲸鱼娘在桌面上动")
        } else if !on, let a = awake {
            ProcessInfo.processInfo.endActivity(a)
            awake = nil
        }
    }

    private var screen: NSScreen? { window.screen ?? NSScreen.main }

    private func placeInitially() {
        let d = UserDefaults.standard
        if d.object(forKey: "petX") != nil {
            let p = NSPoint(x: d.double(forKey: "petX"), y: d.double(forKey: "petY"))
            if let sc = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -40, dy: -40).contains(p) }) {
                let ground = sc.visibleFrame.minY - PetStage.footPad + 3
                window.setFrameOrigin(NSPoint(x: p.x, y: PetPrefs.fallToGround ? ground : p.y))
                return
            }
        }
        if let vf = NSScreen.main?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: vf.maxX - window.frame.width - 20, y: vf.minY - PetStage.footPad + 3))
        }
    }

    private func savePosition() {
        UserDefaults.standard.set(window.frame.origin.x, forKey: "petX")
        UserDefaults.standard.set(window.frame.origin.y, forKey: "petY")
    }

    private var headOnScreen: NSPoint { window.convertPoint(toScreen: stage.convert(stage.headTop, to: nil)) }
    private var spriteOnScreen: NSRect { window.convertToScreen(stage.convert(stage.spriteRect, to: nil)) }

    /// The status card, for a few seconds (from the menu).
    func showCard(seconds: TimeInterval = 6) {
        card.show(beside: spriteOnScreen, screen: screen)
        thoughtHoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.card.hide() }
        thoughtHoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: - talking

    /// Says a line. A line wholly in （） is something she does or thinks: it
    /// shows as a thought cloud, without her voice. `force` interrupts an AI
    /// reply that is still arriving.
    func say(_ text: String, seconds: TimeInterval? = nil, force: Bool = false) {
        guard isShown, !text.isEmpty else { return }
        if bubble.isStreaming && !force { return }
        let thought = Persona.isThought(text)
        aloud = !thought
        parenDepth = 0
        tone = currentTone()
        lastSpoke = Date()
        let hold = seconds ?? min(9, max(2.6, 1.6 + Double(text.count) * 0.09))
        bubble.say(text, at: headOnScreen, screen: screen, seconds: hold, style: thought ? .thought : .speech)
        if !thought {
            talkAlong(text)
        }
    }

    /// Something worth mentioning but not worth interrupting for (a digest
    /// finished): said only if you are around and she is not busy talking.
    func mention(_ text: String) {
        guard !quiet, !sleeping, presence.idle < 120, !bubble.isVisible, !chat.isOpen else { return }
        say(text)
    }

    /// One soft syllable per character while the bubble types; nothing for
    /// what is inside （） (actions are not spoken).
    private func voiced(_ ch: Character) {
        if ch == "（" || ch == "(" { parenDepth += 1; return }
        if ch == "）" || ch == ")" { parenDepth = max(0, parenDepth - 1); return }
        guard aloud, parenDepth == 0 else { return }
        Voice.shared.blip(ch, tone: tone)
    }

    private func currentTone() -> Voice.Tone {
        if sleeping || life.energy < 22 { return .sleepy }
        if life.mood < -30 { return .angry }
        if model.status?.mood == "starving" || life.mood < -10 { return .sad }
        if life.mood > 30 { return .happy }
        return .normal
    }

    /// Whether she may start talking on her own (not an answer to you): only
    /// when you are at the computer, nothing full-screen is in front, she is
    /// not in the middle of something, and she has been quiet for a while.
    private func mayChat(gap: TimeInterval = 90) -> Bool {
        guard isShown, !quiet, !sleeping, !chat.isOpen, !confirm.isVisible, !menuOpen,
              !bubble.isVisible, !dragging, !falling, model.busy == .none,
              presence.idle < 120, Date() >= transientUntil else { return false }
        return Date().timeIntervalSince(lastSpoke) > gap
    }

    // MARK: - states

    private func transient(_ state: String, seconds: TimeInterval) {
        // Peeking from behind a side or hanging from the top: she keeps at it.
        if let e = roamer?.edge, state != (e == .top ? "hang" : "peek") { return }
        if let r = roamer, r.moving {
            guard r.platform != nil else { return } // in the air: let her land first
            r.stop() // walking: she stops to do it
        }
        transientUntil = Date().addingTimeInterval(seconds)
        stage.play(state, restart: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) { [weak self] in self?.refresh() }
    }

    /// A short act on top of her current state: the Q sprite has a pose for nearly
    /// everything; the old sprite shows the nearest state instead (or nothing).
    private func perform(_ act: String, seconds: TimeInterval = 2.4, sprite: String? = nil) {
        if isQ {
            // The Q set has a pose for nearly everything; the stage maps the rest.
            if roamer?.moving == true { return }
            roamer?.standUp()
            transient(act, seconds: seconds)
        } else if let s = sprite {
            transient(s, seconds: seconds)
        }
    }

    /// Picks the resting state from her situation. It changes only when her
    /// situation does, so her face does not flip back and forth on a timer.
    func refresh() {
        updateThought()
        guard !dragging, !falling, !fileHover, Date() >= transientUntil, roamer?.moving != true else { return }
        stage.play(baseState())
    }

    private func baseState() -> String {
        if let r = roamer {
            if let e = r.edge { return e == .top ? "hang" : "peek" }
            switch model.busy {
            case .foraging: return "search"
            case .eating: return eatingBowl
            case .none: break
            }
            if sleeping { return "sleep" }
            if r.hanging { return "hang" }
            if chat.isOpen { return "listen" }
            if r.sitting { return "sit" }
            if life.mood < -35 { return "sulk" }
            if model.status?.mood == "starving" { return "hungry" }
            if life.mood > 45 { return "hum" }
            return "idle"
        }
        switch model.busy {
        case .foraging: return "walk"
        case .eating: return "eat"
        case .none: break
        }
        if sleeping { return "sleep" }
        if chat.isOpen { return "listen" }
        if life.mood < -35 { return "sulk" }
        if model.status?.mood == "starving" { return "disappointed" }
        if life.mood > 45 { return "joy" }
        return "idle"
    }

    /// The thought cloud by her head shows only when she is hungry: 🍚, she
    /// would love some rice (click it to give her a bowl). Food waiting on the
    /// menu is counted in the menu bar instead, so the cloud is not always there.
    private func updateThought(force: Bool = false) {
        var e: String?
        if !sleeping, !dragging, !chat.isOpen, model.busy == .none, model.status?.isHungry == true {
            e = "🍚"
        }
        if force { stage.thought(nil) }
        stage.thought(e)
        thoughtShown = e
    }

    // MARK: - mouse

    private func mouseDown(_ e: NSEvent) {
        downMouse = NSEvent.mouseLocation
        downOrigin = window.frame.origin
        lastDrag = (downMouse, Date())
        fallTimer?.invalidate()
        falling = false
        longPressed = false
        longPress?.cancel()
        meltWork?.cancel()
        dwellWork?.cancel()
        shaken = false
        shakeTurns = []
        lastSignX = 0
        lastSignY = 0
        if e.clickCount == 1, stage.downRegion == "head" {
            // Holding the mouse on her head is a long head pat; holding on and on melts her.
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.dragging else { return }
                self.longPressed = true
                self.pendingClick?.cancel()
                self.headPat()
                let melt = DispatchWorkItem { [weak self] in
                    guard let self = self, self.longPressed, !self.dragging, NSEvent.pressedMouseButtons & 1 == 1 else { return }
                    self.melt()
                }
                self.meltWork = melt
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: melt)
            }
            longPress = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
        }
    }

    private func mouseDragged(_ e: NSEvent) {
        let now = NSEvent.mouseLocation
        let dx = now.x - downMouse.x, dy = now.y - downMouse.y
        if !dragging {
            guard hypot(dx, dy) > 3 else { return }
            dragging = true
            pendingClick?.cancel()
            longPress?.cancel()
            meltWork?.cancel()
            walkTimer?.invalidate()
            roamer?.lift()
            if sleeping { wakeUp() } // picked up in her sleep: wide awake at once
            noteTouch()
            card.hide()
            stage.thought(nil)
            stage.play("drag")
            Voice.shared.sound("pi")
            if Int.random(in: 0..<100) < 30 { say(Persona.line("drag"), seconds: 1.8) }
        }
        window.setFrameOrigin(NSPoint(x: downOrigin.x + dx, y: downOrigin.y + dy))
        let t = Date()
        let dt = max(0.008, t.timeIntervalSince(lastDrag.time))
        let vx = (now.x - lastDrag.point.x) / CGFloat(dt)
        let vyNow = (now.y - lastDrag.point.y) / CGFloat(dt)
        lastDrag = (now, t)
        detectShake(vx: vx, vy: vyNow, at: t)
        let target = max(-0.4, min(0.4, vx / 2500))
        leanAngle += (target - leanAngle) * 0.35
        stage.lean(leanAngle)
        bubble.follow(headTop: headOnScreen, screen: screen)
    }

    /// Being shaken back and forth (four quick turns within 1.2 s) makes her dizzy.
    private func detectShake(vx: CGFloat, vy: CGFloat, at t: Date) {
        if abs(vx) > 450 {
            let s: CGFloat = vx > 0 ? 1 : -1
            if lastSignX != 0 && s != lastSignX { shakeTurns.append(t) }
            lastSignX = s
        }
        if abs(vy) > 450 {
            let s: CGFloat = vy > 0 ? 1 : -1
            if lastSignY != 0 && s != lastSignY { shakeTurns.append(t) }
            lastSignY = s
        }
        shakeTurns = shakeTurns.filter { t.timeIntervalSince($0) < 1.2 }
        if shakeTurns.count >= 4 && !shaken {
            shaken = true
            Voice.shared.sound("hmph")
        }
    }

    private func mouseUp(_ e: NSEvent) {
        longPress?.cancel()
        meltWork?.cancel()
        if longPressed {
            longPressed = false
            return
        }
        if dragging {
            dragging = false
            leanAngle = 0
            stage.unlean()
            if let r = roamer {
                r.gravity = PetPrefs.fallToGround
                r.drop()
                if !r.gravity { land(strength: 0.6) }
                return
            }
            if PetPrefs.fallToGround { fall() } else { land(strength: 0.6) }
            return
        }
        if e.clickCount >= 2 {
            pendingClick?.cancel()
            pendingClick = nil
            openChat()
            return
        }
        let region = stage.downRegion
        let work = DispatchWorkItem { [weak self] in self?.touch(region) }
        pendingClick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    private func showMenu(_ e: NSEvent) {
        dwellWork?.cancel()
        card.panel.orderOut(nil)
        guard let menu = menuProvider?() else { return }
        menuOpen = true
        NSApp.activate(ignoringOtherApps: true)
        window.makeKey()
        NSMenu.popUpContextMenu(menu, with: e, for: stage)
    }

    /// Resting the mouse on her for a while: she notices you staring.
    private func hover(_ on: Bool) {
        dwellWork?.cancel()
        guard on else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Peeking from a side and you come close: she ducks back, then peeks again.
            if let r = self.roamer, let e = r.edge {
                if e != .top, !self.dragging, NSEvent.pressedMouseButtons == 0 { r.duck() }
                return
            }
            guard !self.sleeping, !self.dragging, !self.falling, !self.menuOpen, !self.chat.isOpen,
                  NSEvent.pressedMouseButtons == 0, Date() >= self.transientUntil,
                  Date().timeIntervalSince(self.lastShy) > 90 else { return }
            self.lastShy = Date()
            self.perform("shy", seconds: 2.6, sprite: "joy")
            if self.life.tier >= 2 { self.stage.hearts(2) }
            self.react("stare", "主人把鼠标停在你身上，一直盯着你看") {
                self.say(Persona.line("shy.dwell"), seconds: 2.8)
            }
        }
        dwellWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (roamer?.edge == nil ? 2.6 : 0.6), execute: work)
    }

    private func thoughtHover(_ on: Bool) {
        thoughtHoverWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if on, !self.dragging, !self.menuOpen {
                self.card.show(beside: self.spriteOnScreen, screen: self.screen)
            } else if !on {
                self.card.hide()
            }
        }
        thoughtHoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (on ? 0.35 : 0.25), execute: work)
    }

    private func thoughtClicked() {
        card.hide()
        noteTouch()
        if thoughtShown == "🍚" {
            model.treat("rice")
        } else {
            updateThought(force: true) // a passing thought: clicked away
        }
    }

    private func fileDrag(_ on: Bool) {
        fileHover = on
        if on {
            if sleeping { wakeUp() }
            noteTouch()
            card.hide()
            if roamer?.edge != nil {
                roamer?.leaveEdge()
            } else {
                roamer?.standUp()
                stage.play(isQ ? "aah" : "welcome", restart: true)
            }
            stage.hop()
            say(Persona.line("feed.hover"), seconds: 3)
        } else {
            refresh()
        }
    }

    private func dizzyFromCircles() {
        transient(isQ ? "dizzy" : "error", seconds: 2.6)
        Voice.shared.sound("hmph")
        life.feel(-4)
        react("dizzy.circle", "主人的鼠标绕着你的头一直转圈，把你转晕了") {
            say(Persona.line("dizzy.circle"), seconds: 2.8)
        }
    }

    // MARK: - falling and landing

    private func fall() {
        guard let vf = screen?.visibleFrame else { land(strength: 0.6); return }
        groundY = vf.minY - PetStage.footPad + 3
        var f = window.frame
        f.origin.x = min(max(vf.minX - f.width * 0.25, f.origin.x), vf.maxX - f.width * 0.75)
        window.setFrameOrigin(f.origin)
        if f.origin.y - groundY < 6 {
            window.setFrameOrigin(NSPoint(x: f.origin.x, y: max(groundY, f.origin.y)))
            land(strength: 0.5)
            return
        }
        falling = true
        vy = 0
        fallLast = Date()
        fallTimer?.invalidate()
        fallTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            let now = Date()
            let dt = CGFloat(now.timeIntervalSince(self.fallLast))
            self.fallLast = now
            self.fallStep(t, dt: dt)
        }
    }

    private func fallStep(_ t: Timer, dt: CGFloat) {
        vy += 3200 * dt
        var o = window.frame.origin
        o.y -= vy * dt
        if o.y <= groundY {
            o.y = groundY
            window.setFrameOrigin(o)
            t.invalidate()
            falling = false
            land(strength: min(1.5, 0.4 + vy / 1400))
            return
        }
        window.setFrameOrigin(o)
        bubble.follow(headTop: headOnScreen, screen: screen)
    }

    private func land(strength: CGFloat) {
        savePosition()
        stage.bounce(strength: strength)
        Voice.shared.sound("pop")
        if shaken {
            shaken = false
            lastDizzy = Date()
            life.feel(-12)
            life.tired(by: 3)
            bond(-0.6, "rough")
            transient(isQ ? "dizzy" : "error", seconds: isQ ? 2.6 : 1.0)
            noteEvent("被主人拎起来晃晕了")
            react("dizzy.shake", "主人把你拎起来晃来晃去，你被晃晕了") {
                say(Persona.line("dizzy.shake"), seconds: 3)
            }
        } else if strength > 1.1 {
            life.feel(-6)
            transient(isQ ? "dizzy" : "error", seconds: isQ ? 2.2 : 1.0)
            noteEvent("从高处摔下来了")
            react("fall", "你从高处摔了下来，有点晕") {
                say(Persona.line("dizzy.fall"), seconds: 2.5)
            }
        } else if !isQ {
            transient("joy", seconds: 1.4)
        }
    }

    // MARK: - at the edges of the screen

    private var edgeWork: DispatchWorkItem?

    /// She took hold of an edge (or let go: nil).
    private func atEdge(_ e: Roamer.Edge?, placed: Bool) {
        edgeWork?.cancel()
        edgeWork = nil
        guard let e = e else { return }
        transientUntil = .distantPast
        if e == .top {
            noteEvent("被主人拎到屏幕最上边，抓着边吊着")
            if placed {
                react("edge.top", "主人把你拎到了屏幕最上边，你抓着边吊在那儿，腿悬空在晃，有点怕高") {
                    say(["哇！好高……主人放我下来嘛～", "（抓紧）这里风好大……", "本鲸挂、挂在这里了！"].randomElement()!, seconds: 2.6, force: true)
                }
            }
            // Her arms tire: a word, then she lets go.
            let w = DispatchWorkItem { [weak self] in
                guard let self = self, self.roamer?.edge == .top, !self.dragging else { return }
                self.stage.crumbs(3, symbols: ["💦"])
                self.say(["手、手好酸……", "抓不住了——", "要掉下去了！"].randomElement()!, seconds: 1.6, force: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self = self, self.roamer?.edge == .top, !self.dragging else { return }
                    Voice.shared.sound("pi")
                    self.roamer?.leaveEdge()
                }
            }
            edgeWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 7...12), execute: w)
        } else {
            noteEvent("躲在屏幕\(e == .left ? "左" : "右")边上探头偷看")
            if placed {
                react("edge.side", "主人把你放到了屏幕边上，你躲到边后面，只探出头偷看主人") {
                    say(["（躲在边上偷看）", "嘿嘿，看不见我～", "（探头）……主人在干嘛呀？"].randomElement()!, seconds: 2.4, force: true)
                }
            }
            // After a while she gets bored of hiding and comes out by herself.
            let w = DispatchWorkItem { [weak self] in
                guard let self = self, let r = self.roamer, r.edge == e, !self.dragging, !r.moving else { return }
                if !self.quiet { self.say(["不躲啦～", "躲累了，出来透透气"].randomElement()!, seconds: 2) }
                r.leaveEdge()
            }
            edgeWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 60...150), execute: w)
        }
    }

    /// Clicked while at an edge: found out (she pops out), or she lets go of the top.
    private func edgeTouched(_ r: Roamer, _ e: Roamer.Edge) {
        if e == .top {
            Voice.shared.sound("pi")
            say(["哇啊——", "我松手啦！"].randomElement()!, seconds: 1.6, force: true)
            r.leaveEdge()
        } else {
            Voice.shared.sound("kyu")
            stage.hop()
            say(["被、被发现了！", "嘿嘿，被你抓到了～"].randomElement()!, seconds: 2, force: true)
            bond(0.3, "peek", cap: 2)
            r.leaveEdge()
        }
    }

    // MARK: - touching

    /// A click on her (after the double-click wait). What happens depends on where.
    func touch(_ region: String) {
        if sleeping { wakeByTouch(); return }
        noteTouch()
        if let r = roamer, let e = r.edge {
            edgeTouched(r, e)
            return
        }
        let now = Date()
        pats = pats.filter { now.timeIntervalSince($0) < 4 } + [now]
        if pats.count >= 6 {
            pats = []
            annoyed()
            return
        }
        stage.bounce(strength: region == "head" ? 0.55 : 0.4)
        switch region {
        case "head": pat()
        case "parfait": parfait()
        case "undo": desk("undo", line: "poke.undo")
        case "pencil": desk("write", line: "poke.pencil")
        case "eraser": desk("eraser", line: "poke.eraser")
        case "tail": tail()
        default: poke()
        }
    }

    private func pat() {
        roamer?.standUp()
        // Before she knows you well, she sometimes pretends not to like it.
        let tsun = life.tier == 0 && Int.random(in: 0..<10) < 4
        transient(isQ ? (tsun ? "pout" : "headpat") : "joy", seconds: 2.2)
        stage.hearts(pats.count >= 3 ? 6 : 3)
        Voice.shared.sound("kyu")
        life.feel(6)
        bond(0.5, "pat", cap: 5)
        let first = pats.count == 1
        react("pat", "主人摸了摸你的头", invented: first ? "pat" : nil) {
            guard first else { return }
            var key = "pat.head"
            if model.status?.isHungry == true, Bool.random() {
                key = "pat.hungry"
            } else if presence.isNight || presence.isLateEvening, Int.random(in: 0..<3) == 0 {
                key = "pat.night"
            }
            say(Persona.line(key, tier: key == "pat.head" ? life.tier : nil), seconds: 3)
        }
    }

    /// Clicked too many times too fast.
    private func annoyed() {
        transient(isQ ? "angry" : "error", seconds: isQ ? 2.4 : 1.2)
        Voice.shared.sound("hmph")
        life.feel(-12)
        bond(-0.3, "rough")
        noteEvent("被主人连着戳了好多下，有点生气")
        mindQueue.removeAll { $0.key == "pat" || $0.key == "poke" }
        react("annoyed", "主人一下子连着戳了你好多下") {
            say(Persona.line("pat.angry"), seconds: 2.5)
        }
    }

    /// Her tummy or arms.
    private func poke() {
        if mindTakes(.touch) {
            // Her body flinches at once; her brain decides the rest.
            perform(isQ ? "tickle" : "squeeze", seconds: 2.2, sprite: "joy")
            Voice.shared.sound("pi")
            mindAsk(MindEvent(key: "poke", text: "主人戳了戳你的身子（肚子那一块）", kind: .touch))
            return
        }
        if let made = inventedFor("poke") { playScript(made.script, inReply: false); return }
        let r = Int.random(in: 0..<100)
        if r < 35 {
            perform("squeeze", seconds: 2.4, sprite: "joy")
            Voice.shared.sound("pi")
            say(Persona.line("poke.squeeze"), seconds: 2.5)
        } else if r < 60 {
            perform("tongue", seconds: 2.2, sprite: "joy")
            Voice.shared.sound("pi")
            say(Persona.line("poke.tongue"), seconds: 2.5)
        } else if r < 75 {
            perform("splash", seconds: 2.2, sprite: "joy")
            Voice.shared.sound("splash")
            say(Persona.line("poke.splash"), seconds: 2.5)
        } else {
            perform("sweat", seconds: 2.2, sprite: "error")
            Voice.shared.sound("hmph")
            life.feel(-3)
            say(Persona.line("poke.belly"), seconds: 3)
        }
    }

    /// Her strawberry parfait. Hungry, she sneaks a spoonful (a real treat).
    private func parfait() {
        if model.status?.isHungry == true, model.busy == .none {
            nextTreatLine = Persona.line("poke.parfait.hungry")
            model.treat("parfait")
            return
        }
        perform("pout", seconds: 2.4)
        Voice.shared.sound("hmph")
        react("parfait", "主人戳了戳你桌上的草莓巴菲") {
            say(Persona.line("poke.parfait"), seconds: 3)
        }
    }

    /// The undo, pencil and eraser icons on her desk mat.
    private func desk(_ act: String, line: String) {
        perform(act, seconds: 2.6, sprite: "think")
        Voice.shared.sound("pi")
        react("desk", "主人点了点你书桌上的小东西") {
            say(Persona.line(line), seconds: 2.6)
        }
    }

    private func tail() {
        perform(isQ ? "tail" : "alert", seconds: isQ ? 2.6 : 1.6, sprite: "error")
        Voice.shared.sound("pi")
        life.feel(-2)
        react("tail", "主人碰了你的尾巴", invented: "tail") {
            say(Persona.line("poke.tail"), seconds: 2.4)
        }
    }

    /// Holding the mouse on her head.
    func headPat() {
        pendingClick?.cancel()
        if sleeping {
            // Stroked in her sleep: she nuzzles your hand and sleeps on.
            stage.hearts(3)
            Voice.shared.sound("kyu")
            bond(0.3, "headpat", cap: 6)
            say("（睡梦中蹭了蹭主人的手）", seconds: 2.6)
            return
        }
        noteTouch()
        transientUntil = Date().addingTimeInterval(3.4)
        roamer?.standUp()
        stage.play(isQ ? "headpat" : "joy", restart: true)
        stage.hearts(6)
        stage.bounce(strength: 0.35)
        Voice.shared.sound("kyu")
        life.feel(10)
        bond(1, "headpat", cap: 6)
        react("headpat", "主人按住你的头，摸了好一会儿", invented: "pat") {
            say(Persona.line("headpat"), seconds: 3)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in self?.refresh() }
    }

    /// Head pats that go on and on.
    private func melt() {
        guard !sleeping else { return }
        perform("love", seconds: 3.6, sprite: "joy")
        stage.hearts(8)
        Voice.shared.sound("kyu")
        life.feel(8)
        bond(0.8, "melt", cap: 3)
        react("melt", "主人一直摸你的头，你被摸得快化了") {
            say(Persona.line("headpat.melt"), seconds: 3)
        }
        // Sleepy and stroked for a long time: she dozes off under your hand.
        guard life.energy < 35 || presence.isNight else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) { [weak self] in
            guard let self = self, !self.sleeping, !self.dragging, !self.chat.isOpen, self.model.busy == .none else { return }
            self.fallAsleep("petted")
        }
    }

    private func noteTouch() {
        lastTouch = Date()
        quiet = false
    }

    // MARK: - sleeping

    private func fallAsleep(_ reason: String) {
        guard !sleeping else { return }
        if let r = roamer {
            if r.moving && r.platform == nil { return } // not in mid-air
            if r.edge != nil { r.leaveEdge(); return } // comes out first; sleeps a bit later
            r.stop()
            r.standUp()
        }
        sleeping = true
        sleepReason = reason
        sleptAt = Date()
        pats = []
        if !bubble.isStreaming { bubble.hide() }
        card.hide()
        transientUntil = .distantPast
        stage.play("sleep")
        updateThought()
        switch reason {
        case "night": noteEvent("夜深了，睡着了")
        case "away": noteEvent("主人不在，趴在桌上睡着了")
        default: noteEvent("困得睡着了")
        }
    }

    /// Yawns, then nods off (unless you touch her in the meantime).
    private func yawnThenSleep(_ reason: String) {
        let talk = reason == "night" && mayChat(gap: 30)
        perform("yawn", seconds: 2)
        Voice.shared.sound("yawn")
        if talk { say(Persona.line("night.late"), seconds: 2.5) }
        transientUntil = Date().addingTimeInterval(2.6)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            guard let self = self, !self.dragging, !self.chat.isOpen, self.model.busy == .none,
                  Date().timeIntervalSince(self.lastTouch) > 3 else { return }
            self.fallAsleep(reason)
        }
    }

    /// Wakes up; `line` is what she says once her eyes are open.
    private func wakeUp(line key: String? = nil) {
        guard sleeping else { return }
        sleeping = false
        sleepReason = ""
        stage.play("wake", restart: true) { [weak self] in self?.refresh() }
        transientUntil = Date().addingTimeInterval(1.4)
        Voice.shared.sound("yawn")
        updateThought()
        if let k = key {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.say(Persona.line(k), seconds: 3) }
        }
    }

    /// You woke her with a click.
    private func wakeByTouch() {
        let slept = Date().timeIntervalSince(sleptAt)
        let key: String
        if presence.isNight {
            key = "wake.night"
        } else if life.energy < 25 || slept < 60 {
            key = "wake.grumpy"
            life.feel(-4)
        } else {
            key = "wake"
        }
        noteTouch()
        if mindTakes(.touch) {
            wakeUp()
            let night = presence.isNight ? "，现在是半夜" : ""
            mindAsk(MindEvent(key: "wake", text: "你在睡觉（睡了 \(Fmt.duration(slept))），被主人戳醒了\(night)", kind: .touch))
            return
        }
        wakeUp(line: key)
    }

    /// The Mac woke from sleep.
    func systemWoke() {
        let gap = Date().timeIntervalSince(lastLive)
        lastLive = Date()
        life.tick(asleep: true)
        _ = presence.sampleReturn() // the away time is counted here, not again on the next tick
        if gap > 20 * 60 { cameBack(after: gap) }
    }

    // MARK: - her day

    /// Every 10 seconds: time passes for her, and she looks around.
    private func live() {
        let now = Date()
        let gap = now.timeIntervalSince(lastLive)
        lastLive = now
        // A long gap means the Mac was asleep: that counts as rest too.
        life.tick(asleep: sleeping || gap > 90, now: now)
        if Int(now.timeIntervalSince1970) % 60 < 10 { life.save() }
        guard isShown else { return }
        let idle = presence.idle
        quiet = presence.frontIsFullscreen
        let returned = presence.sampleReturn(threshold: 20 * 60) ?? (gap > 20 * 60 ? gap : nil)
        trackApp(now)
        if brain?.isReady == true, now.timeIntervalSince(lastNowWrite) > 60 { writeNow() }
        if thinking, !confirm.isVisible, now.timeIntervalSince(thinkingSince) > 120 {
            // The brain never answered: give up on that reply.
            thinking = false
            chat.setWaiting(false)
            brain?.abort()
        }
        if dragging || falling || fileHover || model.busy != .none || chat.isOpen || confirm.isVisible || menuOpen || thinking { return }
        if roamer?.moving == true { return }
        if let t = returned { cameBack(after: t); return }
        if sleeping { sleepTick(idle: idle, now: now); return }

        // Nodding off: you are away, it is the middle of the night, or she is worn out.
        if idle > 8 * 60 { fallAsleep("away"); return }
        if presence.isNight && idle > 90 { yawnThenSleep("night"); return }
        if life.energy < 12 && idle > 45 { yawnThenSleep("tired"); return }
        guard now >= transientUntil else { return }

        if idle < 60 && morningDue() { greetMorning(); return }
        if idle < 60 && mealReminder() { return }
        if idle < 30 && nightReminder(now) { return }
        if hungerCue(now) { return }
        if idle < 60 && batteryCue(now) { return }
        if diskCue() { return }
        if mindInCharge {
            // Her brain decides what to do with a quiet moment (and, late in the evening, writes her diary).
            guard !bodyBusy, mindRun == nil, mindQueue.isEmpty else { return }
            if diaryDue() { return }
            if idle < 90, !quiet, now.timeIntervalSince(lastTick) > nextTickGap { mindTick(); return }
            refresh()
            return
        }
        if idle < 60 && appCue(now) { return }
        if idle < 180 && now.timeIntervalSince(lastFidget) > nextFidgetGap { fidget(); return }
        if thoughtCue(now) { return }
        refresh()
    }

    private func sleepTick(idle: TimeInterval, now: Date) {
        switch sleepReason {
        case "away":
            if idle < 10 {
                // Back after a short while (a long absence is handled by cameBack).
                if appKind != .video, mindTakes(.life) {
                    wakeUp()
                    mindAsk(MindEvent(key: "back", text: "你趴着睡着了，主人回到电脑前，你醒了过来", kind: .life))
                } else {
                    wakeUp(line: appKind == .video ? nil : "greet.back.short")
                }
                return
            }
        case "night":
            // Morning, and you are at the computer: she wakes by herself.
            if !presence.isNight && idle < 10 {
                wakeUp()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                    guard let self = self, self.morningDue() else { return }
                    self.greetMorning()
                }
                return
            }
        default: // tired, petted
            if life.energy >= 55 && idle < 30 { wakeUp(); return }
        }
        // Talking in her sleep now and then, if you are there to hear it.
        if idle < 60, !quiet, !bubble.isVisible, now.timeIntervalSince(lastDoze) > 9 * 60, Int.random(in: 0..<100) < 25 {
            lastDoze = now
            say(Persona.line("doze"), seconds: 3)
        }
    }

    /// You came back after being away a while (or the Mac woke up).
    private func cameBack(after t: TimeInterval) {
        noteEvent("主人离开了 \(Fmt.duration(t)) 后回来了")
        // In the middle of the night she sleeps on; she will see you in the morning.
        if sleeping && sleepReason == "night" && presence.isNight { return }
        let wasAsleep = sleeping
        if sleeping { wakeUp() }
        life.feel(4)
        if morningDue() {
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasAsleep ? 1.6 : 0.2)) { [weak self] in self?.greetMorning() }
            return
        }
        // Watching a film without touching anything is not being away.
        if quiet || (appKind == .video && t < 3 * 3600) { return }
        if mindTakes(.life) {
            stage.hop()
            mindAsk(MindEvent(key: "back", text: "主人离开电脑 \(Fmt.duration(t))，刚刚回来了", kind: .life))
            return
        }
        let key = t >= 8 * 3600 ? "greet.back.day" : t >= 2 * 3600 ? "greet.back.long" : "greet.back.short"
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasAsleep ? 1.5 : 0.2)) { [weak self] in
            guard let self = self else { return }
            self.stage.hop()
            let back = t >= 2 * 3600 || Bool.random() ? "curtsy" : "wave"
            self.perform(self.isQ ? back : (self.life.tier >= 2 ? "catPaw" : "happy"), seconds: 2.6, sprite: "welcome")
            self.say(Persona.line(key), seconds: 4)
        }
    }

    /// Called once when the app starts.
    func greetOnLaunch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self else { return }
            let d = UserDefaults.standard
            if d.object(forKey: "welcomed") == nil {
                d.set(true, forKey: "welcomed")
                self.life.greetedDay = Life.today()
                self.say(Persona.line("greet.first"), seconds: 10)
                return
            }
            if self.morningDue() { self.greetMorning(); return }
            self.say(Persona.line("greet.back.short"), seconds: 3)
        }
    }

    private func morningDue() -> Bool {
        presence.hour >= 5 && presence.hour < 11 && life.greetedDay != Life.today()
    }

    private func greetMorning() {
        life.greetedDay = Life.today()
        life.save()
        if sleeping { wakeUp() }
        stage.hop()
        noteEvent("早上和主人打了招呼")
        react("morning", "早上了，主人今天第一次来到电脑前", kind: .life, invented: "morning") {
            perform(isQ ? (Bool.random() ? "curtsy" : "wave") : "happy", seconds: 2.4, sprite: "welcome")
            say(Persona.line("greet.morning", tier: life.tier), seconds: 4.5)
        }
    }

    /// Lunch around noon, dinner around six: she reminds you once each day.
    private func mealReminder() -> Bool {
        let c = presence.clock
        var slot = ""
        if c >= 11.67 && c < 12.67 { slot = "lunch" } else if c >= 17.83 && c < 19 { slot = "dinner" }
        guard !slot.isEmpty else { return false }
        let tag = "\(Life.today()) \(slot)"
        guard !life.reminded.contains(tag), mayChat(gap: 60) else { return false }
        life.reminded.append(tag)
        life.save()
        noteEvent(slot == "lunch" ? "提醒主人吃午饭" : "提醒主人吃晚饭")
        let full = model.status?.fullness ?? 100
        react("meal", "到\(slot == "lunch" ? "午饭" : "晚饭")时间了，提醒主人去吃饭（你自己的饱腹度 \(full)）", kind: .life) {
            var text = Persona.line("meal.\(slot)")
            if full < 70 { text += "\n" + Persona.line("meal.ask") }
            perform(isQ ? "eat" : "excited", seconds: isQ ? 3 : 2.2, sprite: "wait")
            say(text, seconds: 6)
        }
        return true
    }

    private func nightReminder(_ now: Date) -> Bool {
        guard presence.isLateEvening || presence.isNight, now.timeIntervalSince(lastNightLine) > 45 * 60,
              mayChat(gap: 60) else { return false }
        lastNightLine = now
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        react("night", "已经 \(f.string(from: now)) 了，主人还在电脑前", kind: .life, invented: "night") {
            perform(isQ && presence.isNight ? "pillow" : "yawn", seconds: isQ ? 3 : 1.8)
            Voice.shared.sound("yawn")
            say(Persona.line(presence.isNight ? "night.late" : "night.remind"), seconds: 4)
        }
        return true
    }

    /// Hungry: now and then she eyes her parfait or the menu (the thought
    /// cloud already shows it all the time).
    private func hungerCue(_ now: Date) -> Bool {
        guard let s = model.status, s.isHungry else { return false }
        let starving = s.mood == "starving"
        guard now.timeIntervalSince(lastHungerCue) > (starving ? 8 : 15) * 60, mayChat(gap: 90) else { return false }
        lastHungerCue = now
        let menu = s.totals("meal").count > 0 ? "，菜单上有能吃的（要主人点头）" : (s.last_scan_empty ? "，电脑里也没什么可吃的" : "")
        react("hungry", "你\(starving ? "饿坏了" : "饿了")（饱腹度 \(s.fullness)）\(menu)", kind: .life, invented: "hungry") {
            if starving {
                roamer?.standUp()
                transient(isQ ? "hungry" : "disappointed", seconds: 3.5)
                say(Persona.line("starving"), seconds: 3.5)
            } else {
                perform(isQ ? "aah" : (Bool.random() ? "drool" : "lookParfait"), seconds: 2.4)
                let key = s.totals("meal").count > 0 ? "hungry.menu" : (s.last_scan_empty ? "hungry.clean" : "hungry")
                say(Persona.line(key), seconds: 3.5)
            }
        }
        return true
    }

    private func batteryCue(_ now: Date) -> Bool {
        guard let b = presence.battery else { return false }
        defer { wasOnBattery = b.onBattery }
        if !b.onBattery { batteryWarned = false }
        if b.onBattery, b.percent <= 15, !batteryWarned, mayChat(gap: 30) {
            batteryWarned = true
            react("battery", "电脑电量只剩 \(b.percent)%，还没插电", kind: .life) {
                perform("sweat", seconds: 2.2, sprite: "error")
                say(Persona.line("battery.low"), seconds: 4)
            }
            return true
        }
        if wasOnBattery == true, !b.onBattery, now.timeIntervalSince(lastChargeLine) > 30 * 60, mayChat(gap: 30) {
            lastChargeLine = now
            react("charging", "主人给电脑插上了电源", kind: .life) {
                perform("happy", seconds: 2)
                say(Persona.line("battery.charging"), seconds: 3)
            }
            return true
        }
        return false
    }

    private func diskCue() -> Bool {
        guard let s = model.status, s.disk.total > 0, diskWarnedDay != Life.today() else { return false }
        let low = s.disk.free < 10 * 1_073_741_824 || Double(s.disk.free) / Double(s.disk.total) < 0.05
        guard low, mayChat(gap: 120) else { return false }
        diskWarnedDay = Life.today()
        react("disk", "磁盘快满了，只剩 \(Fmt.bytes(s.disk.free))", kind: .life) {
            perform(isQ ? "surprise" : "glasses", seconds: isQ ? 2.6 : 3.6)
            say(Persona.line("disk.low"), seconds: 4)
        }
        return true
    }

    /// The kind of app you are using (never sent anywhere by name).
    private func trackApp(_ now: Date) {
        guard let app = presence.frontApp, app.processIdentifier != getpid() else { return }
        let k = presence.kind(of: app)
        if k != appKind {
            appKind = k
            appSince = now
        }
    }

    /// Now and then a remark about what you are doing (at most every 45 minutes).
    private func appCue(_ now: Date) -> Bool {
        let talky: [Presence.AppKind] = [.code, .terminal, .video, .music, .chat, .design, .office, .game]
        guard talky.contains(appKind), now.timeIntervalSince(appSince) > 60, now.timeIntervalSince(lastAppLine) > 45 * 60,
              Int.random(in: 0..<100) < 8, mayChat(gap: 180) else { return false }
        lastAppLine = now
        if isQ {
            let scene: [Presence.AppKind: (String, Double)] = [.video: ("tea", 5), .music: ("music", 5), .code: ("typing", 5),
                                                                .terminal: ("typing", 5), .game: ("gaming", 5), .office: ("typing", 4),
                                                                .design: ("think", 3), .chat: ("listen", 3)]
            let s = scene[appKind] ?? ("think", 3)
            lastCompanion = now
            perform(s.0, seconds: s.1)
            say(Persona.line("app.\(appKind.rawValue)"), seconds: 3.5)
            return true
        }
        switch appKind {
        case .video:
            perform("excited", seconds: 2.2)
        case .music:
            perform("happy", seconds: 2.4)
            stage.bounce(strength: 0.3)
        case .code, .terminal: perform("glasses", seconds: 3.6)
        case .game: perform("excited", seconds: 2.2)
        default: perform("think", seconds: 3)
        }
        say(Persona.line("app.\(appKind.rawValue)"), seconds: 3.5)
        return true
    }

    /// A little thing she does by herself, shaped by how she feels.
    private func fidget() {
        lastFidget = Date()
        let range: ClosedRange<Double> = life.mood > 30 ? 50...110 : 80...170
        nextFidgetGap = Double.random(in: range)
        let talk = Int.random(in: 0..<100) < 30 && mayChat(gap: 120)
        spriteFidget(talk: talk)
    }

    private func spriteFidget(talk: Bool) {
        if roamer != nil { qFidget(talk: talk); return }
        switch Int.random(in: 0..<100) {
        case 0..<45: stroll(by: CGFloat.random(in: -140...140))
        case 45..<70:
            transient("play", seconds: 3.6)
            if talk { say(["自己玩一会儿～", "看我抛球！"].randomElement()!, seconds: 2.5) }
        default: transient("think", seconds: 2.5)
        }
    }

    /// The full-body Q sprite on her own: she gets about the desktop, keeps you
    /// company in what you are doing, and has little moods of her own.
    private func qFidget(talk: Bool) {
        guard let r = roamer, !r.moving, r.edge == nil else { return }
        let now = Date()
        // Now and then a little thing she made up herself (with her brain, some other day).
        if Int.random(in: 0..<100) < 20, let made = Repertoire.pick(for: idleWhens()) {
            r.standUp()
            playScript(made.script, inReply: false, talk: talk)
            return
        }
        let night = presence.isNight || presence.isLateEvening
        let tired = life.energy < 30
        let happy = life.mood > 30
        // Keeping you company in what you are doing (now and then, not all the time).
        if now.timeIntervalSince(lastCompanion) > 6 * 60, presence.idle < 60, Int.random(in: 0..<100) < 45,
           let scene = companionScene() {
            lastCompanion = now
            r.standUp()
            transient(scene.state, seconds: scene.seconds)
            if talk, let line = scene.line { say(line, seconds: 2.8) }
            return
        }
        // Getting about: along the bottom of the screen, up onto your windows and down again.
        let roll = Int.random(in: 0..<100)
        if roll < (tired ? 22 : 50) {
            let what = r.wander(lively: happy && !tired)
            if talk, what == "up" { say(["上去看看～", "嘿咻！", "这里视野好～"].randomElement()!, seconds: 2) }
            if talk, what == "sit" { say(["坐这儿陪你一会儿～", "晃晃脚～"].randomElement()!, seconds: 2.4) }
            if what != nil { return }
        }
        // Now and then a little show: swimming through the air, or peeking in from the edge.
        if roll >= 50, roll < 57, !tired, now.timeIntervalSince(lastShow) > 10 * 60 {
            lastShow = now
            if r.platform?.isGround == true, Bool.random() {
                r.peek()
            } else {
                r.swimSomewhere()
                if talk { say(["我可是鲸鱼，会在空气里游泳的～", "咕噜咕噜～游过去！"].randomElement()!, seconds: 2.6) }
            }
            return
        }
        // Sitting on a window edge, she mostly stays put.
        if r.sitting, Int.random(in: 0..<100) < 70 { return }
        var pool: [(String, Double, Int)] = [("hum", 3.2, 4), ("think", 3.2, 2), ("stretch", 2.8, 2), ("peace", 2.6, 2),
                                             ("read", 6, 2), ("tea", 6, 2), ("search", 4, 1), ("lookaround", 3.4, 3),
                                             ("write", 4, 1), ("lounge", 6, night ? 1 : 2)]
        if happy { pool += [("dance", 4, 3), ("spin", 2.2, 2), ("spout", 3, 2), ("joy", 2.4, 2), ("love", 3, 1), ("tailwag", 3, 3)] }
        if tired || night { pool += [("yawn", 3, 4), ("pillow", 5, night ? 3 : 1)] }
        if model.status?.isHungry == true { pool += [("aah", 3, 3)] }
        if Int.random(in: 0..<100) < 6 { pool += [("sneeze", 2.6, 4)] }
        if life.mood < -15 { pool = [("sulk", 4, 3), ("cry", 3, 1), ("think", 3, 1)] }
        pool = pool.filter { $0.0 != lastAct }
        let total = pool.reduce(0) { $0 + $1.2 }
        var pick = Int.random(in: 0..<max(1, total))
        var chosen = pool.first ?? ("hum", 3, 1)
        for p in pool {
            if pick < p.2 { chosen = p; break }
            pick -= p.2
        }
        lastAct = chosen.0
        r.standUp()
        transient(chosen.0, seconds: chosen.1)
        switch chosen.0 {
        case "spout": Voice.shared.sound("splash")
        case "yawn", "pillow": Voice.shared.sound("yawn")
        case "sneeze": Voice.shared.sound("pi")
        case "spin", "dance", "joy": stage.hearts(2)
        default: break
        }
        guard talk else { return }
        let lines: [String: [String]] = [
            "hum": ["哼～哼哼～♪", "啦啦啦～"], "dance": ["跳个舞给你看！", "一起跳嘛～"],
            "spout": ["噗——喷水！", "鲸鱼的特技～"], "read": ["这本书讲的是深海的故事～"],
            "tea": ["喝口茶，歇一歇～"], "sneeze": ["阿嚏！……谁在想我？"], "spin": ["转个圈圈～"],
            "yawn": ["呼啊……有点困了"], "pillow": ["困困……抱着枕头陪你"], "aah": ["啊——想吃东西……"],
            "stretch": ["伸个懒腰～"], "peace": ["耶～"], "sulk": ["哼……"],
            "lookaround": ["咦？刚才是什么声音……", "东看看，西看看～"], "write": ["记一下：今天要吃白饭", "（在小本子上写写画画）"],
            "lounge": ["趴一会儿～", "（晃着小脚丫）"], "tailwag": ["（尾巴摇来摇去）", "嘿嘿～"],
        ]
        if let l = lines[chosen.0]?.randomElement() { say(l, seconds: 2.6) }
    }

    /// What she does next to you, given the kind of app in front and the hour.
    private func companionScene() -> (state: String, seconds: Double, line: String?)? {
        let late = presence.isLateEvening || presence.isNight
        switch appKind {
        case .code, .terminal:
            if late { return ("coffee", 4, "这么晚还在写代码……给你一杯咖啡") }
            return ("typing", 6, ["我也在敲代码哦（假装的）", "嗒嗒嗒嗒～"].randomElement())
        case .office, .design, .chat:
            if late { return ("coffee", 4, "辛苦啦，喝口咖啡吧") }
            return ("typing", 5, nil)
        case .game: return ("gaming", 6, ["我也来！冲冲冲～", "左边左边！"].randomElement())
        case .music: return ("music", 7, ["这首好好听～", "跟着节奏晃～"].randomElement())
        case .video: return ("tea", 7, nil)
        case .browser: if Int.random(in: 0..<3) == 0 { return ("read", 6, nil) }
        case .other: break
        }
        if presence.idle < 30, Date().timeIntervalSince(appSince) > 90 * 60 {
            return ("cheer", 3.2, "主人好努力！加油加油～")
        }
        return nil
    }

    /// Now and then a passing thought (or, left alone for long, a sigh).
    private func thoughtCue(_ now: Date) -> Bool {
        guard now.timeIntervalSince(lastThought) > 7 * 60, Int.random(in: 0..<100) < 20, mayChat(gap: 150) else { return false }
        lastThought = now
        if now.timeIntervalSince(lastTouch) > 40 * 60, now.timeIntervalSince(lastBored) > 60 * 60 {
            lastBored = now
            perform(isQ ? "sigh" : "pout", seconds: isQ ? 2.8 : 2.2)
            say(Persona.line("bored"), seconds: 3)
            return true
        }
        if let s = model.status, s.last_scan_empty, s.totals("meal").count == 0, Int.random(in: 0..<4) == 0 {
            perform("proud", seconds: 2.4)
            say(Persona.line("proud"), seconds: 3)
            return true
        }
        say(Persona.line("thought"), seconds: 3.5)
        return true
    }

    /// Affection, with a little moment when she feels closer to you.
    private func bond(_ d: Double, _ source: String, cap: Double = 8) {
        let before = life.tier
        life.bond(d, source: source, dailyCap: cap)
        let after = life.tier
        guard after > before else { return }
        noteEvent("和主人的关系变成了「\(life.tierName)」")
        let lines = ["", "（好像……和主人熟一点了）", "主人……我好像越来越喜欢待在你身边了", "最喜欢主人了！以后也要一直摸我的头哦"]
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.4) { [weak self] in
            guard let self = self, !self.sleeping else { return }
            self.stage.hearts(10)
            self.perform("love", seconds: 3.6, sprite: "joy")
            Voice.shared.sound("ding")
            self.say(lines[after], seconds: 4.5, force: true)
        }
    }

    // MARK: - events from the model

    func startForaging() {
        if sleeping { wakeUp() }
        roamer?.leaveEdge()
        card.hide()
        stage.searching(true)
        if !mindInCharge { say(Persona.line("forage.start"), seconds: 3) }
        transientUntil = .distantPast
        refresh()
        forageTimer?.invalidate()
        forageTimer = Timer.scheduledTimer(withTimeInterval: 3.6, repeats: true) { [weak self] _ in
            self?.stroll(by: CGFloat.random(in: -110...110))
        }
    }

    func stopForaging() {
        forageTimer?.invalidate()
        forageTimer = nil
        stage.searching(false)
        refresh()
    }

    /// The eat pose for a meal of this size: the bowl grows with it (the Q set
    /// has three bowls; the original set has one).
    static func bowl(for bytes: Int64) -> String {
        bytes >= 1 << 30 ? "eat3" : bytes >= 100 << 20 ? "eat2" : "eat"
    }

    /// The bowl she is eating from right now.
    private var eatingBowl = "eat"

    /// How much she is eating turned out (a dragged-in folder is measured after she starts).
    func mealSize(_ bytes: Int64) {
        let b = Self.bowl(for: bytes)
        guard b != eatingBowl else { return }
        eatingBowl = b
        if model.busy == .eating, Date() >= transientUntil { refresh() }
    }

    func startEating(bytes: Int64 = 0) {
        eatingBowl = Self.bowl(for: bytes)
        if sleeping { wakeUp() }
        roamer?.leaveEdge()
        card.hide()
        transientUntil = .distantPast
        refresh()
        stage.crumbs(6)
        Voice.shared.sound("nom")
        if !bubble.isVisible, Bool.random() { say(Persona.line("eat.start"), seconds: 2) }
        eatTimer?.invalidate()
        eatTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in
            self?.stage.crumbs(4)
            Voice.shared.sound("nom")
        }
    }

    func stopEating() {
        eatTimer?.invalidate()
        eatTimer = nil
        refresh()
    }

    func ate(bytes: Int64, count: Int, snacks: Bool) {
        eatTimer?.invalidate()
        eatTimer = nil
        if sleeping { wakeUp() }
        roamer?.standUp()
        // The bigger the meal, the bigger her bowl and the higher the rice.
        eatingBowl = Self.bowl(for: bytes)
        stage.play(isQ ? eatingBowl : "eat", restart: true)
        transientUntil = Date().addingTimeInterval(isQ ? 2.6 : 1.8)
        stage.crumbs(8)
        Voice.shared.sound("nom")
        life.feel(8)
        life.rest(4)
        bond(0.6, "eat", cap: 2)
        noteEvent("吃掉了 \(count) 样\(snacks ? "零食（缓存）" : "东西")，腾出 \(Fmt.bytes(bytes))")
        DispatchQueue.main.asyncAfter(deadline: .now() + (isQ ? 2.5 : 1.6)) { [weak self] in
            guard let self = self else { return }
            self.stage.floatText("+\(Fmt.bytes(bytes))")
            self.stage.hearts(4)
            self.transient(bytes > 1 << 30 ? "celebrate" : (self.isQ ? "proud" : "joy"), seconds: 2.6)
            Voice.shared.sound("ding")
        }
        // Snacks she ate by herself are not news if you are not around.
        if snacks && (quiet || presence.idle > 300) { return }
        react("ate", "你吃掉了 \(count) 样\(snacks ? "零食（缓存）" : "东西")，腾出了 \(Fmt.bytes(bytes))", kind: .feed) {
            say("啊呜～吃掉了 \(count) 样\(snacks ? "零食" : "东西")，腾出 \(Fmt.bytes(bytes))！", seconds: 5, force: true)
        }
    }

    /// A search finished (by you, by her brain, or by the daily check).
    func found(meal: Totals, snack: Totals, maybe: Totals) {
        if meal.count + snack.count + maybe.count == 0 { foundNothing(); return }
        noteEvent("找到了吃的：正餐 \(meal.count) 样（\(Fmt.bytes(meal.bytes))）、零食 \(snack.count) 样、看不准的 \(maybe.count) 样")
        if sleeping { refresh(); return } // the menu bar count shows what she found
        stage.hop()
        transient("celebrate", seconds: 2)
        Voice.shared.sound("ding")
        if quiet || presence.idle > 300 { return }
        if mindTakes(meal.count > 0 ? .feed : .life) {
            var what: [String] = []
            if meal.count > 0 { what.append("正餐 \(meal.count) 样（\(Fmt.bytes(meal.bytes))，要主人点头才能吃）") }
            if snack.count > 0 { what.append("零食 \(snack.count) 样（缓存）") }
            if maybe.count > 0 { what.append("看不准的 \(maybe.count) 样") }
            mindAsk(MindEvent(key: "found", text: "你刚在电脑里找到了吃的：" + what.joined(separator: "、") + "。想知道是什么可以用 pet_menu 看", kind: .feed))
            return
        }
        var parts: [String] = []
        if meal.count > 0 { parts.append("正餐 \(meal.count) 样（\(Fmt.bytes(meal.bytes))）") }
        if snack.count > 0 { parts.append("零食 \(snack.count) 样（\(Fmt.bytes(snack.bytes))）") }
        if maybe.count > 0 { parts.append("看不准的 \(maybe.count) 样") }
        let tail: String
        if meal.count > 0 {
            tail = "右键点我、选「菜单…」看看，主人点头了我才吃～"
        } else if snack.count > 0 {
            tail = (model.status?.auto_snacks ?? true) ? "零食我自己吃掉就好～" : "零食要不要也给我吃？"
        } else {
            tail = "要不要看看菜单？"
        }
        say("找到吃的了！" + parts.joined(separator: "、") + "。\n" + tail, seconds: 7)
    }

    func foundNothing() {
        if model.status?.isHungry == true {
            transient("disappointed", seconds: 4)
            react("found.none", "你去电脑里找吃的，什么都没找到，肚子还饿着", kind: .feed) {
                say(Persona.line("forage.nothing.hungry"), seconds: 4)
            }
        } else {
            react("found.none", "你去电脑里找吃的，什么都没找到（电脑很干净）", kind: .feed) {
                perform("proud", seconds: 2.4, sprite: "joy")
                say(Persona.line("forage.nothing"), seconds: 4)
            }
        }
    }

    func refused(_ text: String) {
        stopEating()
        stage.play("disappointed", restart: true)
        transientUntil = Date().addingTimeInterval(2.5)
        Voice.shared.sound("hmph")
        say(text, seconds: 5, force: true)
    }

    func oops(_ message: String) {
        stopEating()
        stage.play(isQ ? "scratch" : "error", restart: true) { [weak self] in self?.refresh() }
        transientUntil = Date().addingTimeInterval(1.5)
        say("（挠头）出错了：\(message)", seconds: 7, force: true)
    }

    /// A treat from your hand (from the menu, the 🍚 cloud or her parfait).
    func treated(_ t: TreatResult) {
        if sleeping { wakeUp() }
        noteTouch()
        let custom = nextTreatLine
        nextTreatLine = nil
        guard t.eaten else {
            let full = t.refused == "full"
            react("treat.no", "主人想喂你\(t.name)，可是\(full ? "你已经吃饱了" : "今天的点心已经吃够了（每天最多 6 份）")", kind: .feed) {
                if full {
                    perform("sweat", seconds: 2.2, sprite: "error")
                    say(Persona.line("treat.full"), seconds: 3)
                } else {
                    perform("pout", seconds: 2.4, sprite: "disappointed")
                    say(Persona.line("treat.limit"), seconds: 3.5)
                }
            }
            return
        }
        let food: [String: (act: String, crumbs: [String])] = [
            "rice": ("happy", ["🍚"]), "omurice": ("omurice", ["🍳", "🍅"]),
            "fish": ("catPaw", ["🐟"]), "parfait": ("happy", ["🍓", "🍨"]),
        ]
        let f = food[t.kind] ?? (act: "happy", crumbs: ["🍚"])
        let busyFor: TimeInterval = t.kind == "omurice" ? 6.2 : 3
        transientUntil = Date().addingTimeInterval(busyFor)
        stage.play("eat", restart: true)
        stage.crumbs(5, symbols: f.crumbs)
        Voice.shared.sound("nom")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { Voice.shared.sound("nom") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { Voice.shared.sound("nom") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.stage.hearts(t.kind == "rice" ? 6 : 4)
            Voice.shared.sound("ding")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + busyFor + 0.1) { [weak self] in self?.refresh() }
        life.feel(t.kind == "rice" ? 14 : 10)
        life.rest(5)
        bond(1.2, "treat", cap: 4)
        noteEvent("主人喂了\(t.name)（饱腹度 \(t.fullness)）")
        react("treat", "主人亲手喂了你\(t.name)（饱腹度现在 \(t.fullness)）", kind: .feed, invented: "fed") {
            say(custom ?? Persona.line("treat.\(t.kind)"), seconds: 3.5, force: true)
        }
        // A full tummy makes her sleepy.
        if t.fullness >= 85 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in
                guard let self = self, !self.sleeping, !self.dragging, Date() >= self.transientUntil else { return }
                self.perform("yawn", seconds: 1.8)
                Voice.shared.sound("yawn")
                self.life.tired(by: 6)
            }
        }
    }

    // MARK: - chatting

    /// Double-click: a little box to type into. She turns to look at it.
    func openChat() {
        guard isShown, !chat.isOpen else { return }
        if sleeping { wakeByTouch() }
        noteTouch()
        card.hide()
        dwellWork?.cancel()
        chat.show(beside: spriteOnScreen, screen: screen)
        updateThought()
        stage.hop()
        Voice.shared.sound("pi")
        if Date() >= transientUntil { refresh() }
    }

    private func chatClosed() {
        if Date() >= transientUntil { refresh() } else { updateThought() }
    }

    /// You said something to her.
    private func heard(_ text: String) {
        noteTouch()
        life.feel(2)
        bond(0.4, "chat", cap: 4)
        if let b = brain, b.status == .starting {
            say("（大脑还在启动，等我一下下……）", seconds: 3)
            return
        }
        if mindTakes(.chat) {
            // Into her brain's queue: before anything she would do by herself.
            chat.setWaiting(true)
            perform("think", seconds: 3.2)
            mindAsk(MindEvent(key: "chat-\(UUID().uuidString)", text: text, kind: .chat))
            return
        }
        localReply(text)
    }

    /// No brain (or it is resting): she answers from what she knows.
    private func localReply(_ text: String) {
        let r = LocalChat.reply(to: text, tier: life.tier, hungry: model.status?.isHungry ?? false,
                                brainOff: brain?.isReady != true)
        var reply = r.text
        if brain?.isReady == true, BrainConfig.overBudget, overBudgetToldDay != Life.today() {
            overBudgetToldDay = Life.today()
            reply += "\n（今天的脑力用完啦，明天再陪主人好好聊）"
        }
        if let a = r.act { emote(a) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.say(reply, seconds: 5, force: true) }
    }

    /// A face or small action, by name (from her brain or her own replies).
    func emote(_ e: String) {
        switch e {
        case "hearts":
            stage.hearts(6)
            perform("love", seconds: 3.6, sprite: "joy")
        case "surprised": perform("alert", seconds: 1.6, sprite: "wait")
        case "sleepy":
            perform("yawn", seconds: 1.8, sprite: "think")
            Voice.shared.sound("yawn")
        case "peace": perform("doubleV", seconds: 2.8, sprite: "joy")
        case "catpaw": perform("catPaw", seconds: 4, sprite: "joy")
        case "splash":
            perform("splash", seconds: 2.2, sprite: "joy")
            Voice.shared.sound("splash")
        case "dizzy": perform("dizzy", seconds: 2.6, sprite: "error")
        case "grumpy", "pout":
            perform(e, seconds: 2.6, sprite: "disappointed")
            Voice.shared.sound("hmph")
        case "sad", "cry", "gloomy": perform(e, seconds: 3, sprite: "disappointed")
        case "love", "shy", "happy", "excited", "proud": perform(e, seconds: 2.6, sprite: "joy")
        case "drool": perform("drool", seconds: 2.4, sprite: "wait")
        case "whale", "glasses": perform(e, seconds: 4.2, sprite: "think")
        default: perform(e, seconds: 2.6)
        }
    }

    // MARK: - the AI brain

    func attach(brain b: Brain?) {
        brain = b
        guard let b = b else { return }
        b.onReplyStart = { [weak self] in self?.replyStarted() }
        b.onText = { [weak self] d in self?.replyText(d) }
        b.onReplyEnd = { [weak self] err in self?.replyEnded(err) }
        b.onTool = { [weak self] name, args in self?.brainTool(name, args) }
        b.onConfirm = { [weak self] id, title, msg in self?.brainAsks(id: id, title: title, message: msg) }
    }

    /// Her brain just came online (after you gave it a key).
    func brainConnected() {
        if sleeping { wakeUp() }
        stage.hop()
        perform("whale", seconds: 4.2, sprite: "celebrate")
        Voice.shared.sound("ding")
        say("（脑袋里好像多了点什么）……主人，我能好好聊天啦！双击我试试～", seconds: 5, force: true)
    }

    private func replyStarted() {
        thinking = false
        tagStream = TagStream()
        replySpoken = false
        // Musing by herself while you are busy (or writing her diary): she acts, but says nothing.
        replyMuted = !isShown || (mindRun == .tick && !speechWelcome()) || mindRun == .diary
    }

    /// A piece of her reply: body tags go to her body, words to the bubble.
    private func replyText(_ d: String) {
        thinkingSince = Date()
        for piece in tagStream.feed(d) { replyPiece(piece) }
    }

    private func replyPiece(_ p: TagStream.Piece) {
        switch p {
        case .tag(let name, let arg): bodyDo(name, arg)
        case .text(let t): speak(t)
        }
    }

    /// Her words as they arrive: the bubble opens with the first real word
    /// (a reply of only tags is silent).
    private func speak(_ t: String) {
        guard !replyMuted, isShown else { return }
        guard replySpoken else {
            let s = String(t.drop(while: { $0.isWhitespace || $0.isNewline }))
            guard !s.isEmpty else { return }
            replySpoken = true
            aloud = true
            parenDepth = 0
            tone = currentTone()
            lastSpoke = Date()
            bubble.beginStream(at: headOnScreen, screen: screen)
            bubble.append(s)
            talkAlong(s)
            return
        }
        bubble.append(t)
        talkAlong(t)
    }

    /// While she speaks with nothing else to do, her body talks along (the
    /// full-body set): only from a calm pose, never over one she was given.
    private func talkAlong(_ text: String) {
        guard isQ, let r = roamer, !r.moving, !r.sitting, !r.hanging, r.edge == nil, !sleeping, !dragging, !falling else { return }
        let secs = min(6, BubblePanel.typingTime(text) + 0.7)
        if stage.state == "talk" {
            // More words arrived: keep talking a little longer.
            let until = Date().addingTimeInterval(secs)
            guard until > transientUntil else { return }
            transientUntil = until
            DispatchQueue.main.asyncAfter(deadline: .now() + secs + 0.05) { [weak self] in self?.refresh() }
            return
        }
        guard Date() >= transientUntil, ["idle", "hum", "listen", "breathe"].contains(stage.state) else { return }
        transient("talk", seconds: secs)
    }

    private func replyEnded(_ err: String?) {
        for p in tagStream.finish() { replyPiece(p) }
        let kind = mindRun
        mindRun = nil
        thinking = false
        pendingEat = []
        if kind == .chat || kind == nil { chat.setWaiting(false) }
        let aborted = mindAborting
        mindAborting = false
        if let e = err, !e.isEmpty, !aborted {
            if replySpoken { bubble.endStream(seconds: 1) }
            if kind == .chat || kind == nil {
                perform("confused", seconds: 2.2, sprite: "error")
                say("（脑袋卡住了……）" + (e.count <= 40 ? "\n\(e)" : ""), seconds: 4, force: true)
            } else {
                // Something she began by herself went wrong: she carries on by herself for a while.
                mindPausedUntil = Date().addingTimeInterval(180)
                BrainLog.write("mind pauses 3 min after: \(e)")
            }
        } else if replySpoken {
            bubble.endStream(seconds: 6)
        }
        replySpoken = false
        DispatchQueue.main.async { [weak self] in self?.pumpMind() }
    }

    private func brainTool(_ name: String, _ args: [String: Any]) {
        thinkingSince = Date()
        switch name {
        case "pet_emote":
            if let a = args["action"] as? String { emote(a) }
        case "pet_scan":
            if model.busy == .none { model.scan() }
        case "pet_menu", "pet_status":
            perform("think", seconds: 2.4)
        case "pet_remember":
            perform("write", seconds: 2.8) // she writes it down on her order board
        case "pet_note":
            let text = String((args["text"] as? String ?? "").prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
            let minutes = min(240, max(1, (args["minutes"] as? NSNumber)?.doubleValue ?? 30))
            guard !text.isEmpty, isShown else { break }
            perform("write", seconds: 2.2, sprite: "think")
            Voice.shared.sound("pi")
            notes.add(text, minutes: minutes, near: headOnScreen, screen: screen)
            noteEvent("给主人贴了一张便利贴：\(text)")
        case "pet_diary":
            perform("write", seconds: 3, sprite: "think")
            noteEvent("写了今天的日记")
        case "pet_invent":
            perform("think", seconds: 2.4)
            if let n = args["name"] as? String { noteEvent("发明了一个新反应「\(String(n.prefix(16)))」") }
        case "pet_eat_request":
            let onMenu = Set(model.candidates.map { $0.id })
            let ids = (args["ids"] as? [Any] ?? []).map { "\($0)".replacingOccurrences(of: "#", with: "") }
            pendingEat = ids.filter { onMenu.contains($0) }
            perform("drool", seconds: 2.4, sprite: "wait")
        default:
            break
        }
    }

    /// Her brain wants to eat something from the menu: you decide.
    private func brainAsks(id: String, title: String, message: String) {
        guard let b = brain else { return }
        let ids = pendingEat
        confirm.ask(title: title.isEmpty ? "可以吃这些吗？" : title, message: message,
                    beside: spriteOnScreen, screen: screen) { [weak self] yes in
            let ok = yes && !ids.isEmpty
            b.answerConfirm(id: id, yes: ok)
            guard let self = self else { return }
            if ok {
                self.noteEvent("主人同意吃菜单里的 \(ids.count) 样")
                self.model.eat(ids: ids)
            } else {
                self.perform("pout", seconds: 2.4, sprite: "disappointed")
                self.life.feel(-3)
            }
        }
    }

    // MARK: - the AI in charge
    //
    // With a brain that leads (the default once you give her one), her brain
    // decides what she does: how she answers a pat, what she does with a quiet
    // moment, what she says when you come back. Her body keeps its reflexes
    // (a pat makes her close her eyes at once; the brain's answer follows a
    // second later) and its own physiology (hunger, sleep when you are away).
    // Everything goes through one queue, most important first; a burst of
    // pats becomes one "patted 3 times". She can also make things: new
    // reactions (kept, and used even when the brain is off), sticky notes,
    // a diary. Without a brain, or when today's budget is spent, she runs on
    // her built-in reactions (and the ones she made up).

    /// Her brain is running (ready, or thinking).
    private var brainAlive: Bool {
        guard let b = brain else { return false }
        return b.status == .ready || b.status == .busy
    }

    /// Whether her brain decides what she does now: you gave her one, let it
    /// lead, today's budget is not spent, and nothing she began by herself just failed.
    var mindInCharge: Bool {
        BrainConfig.enabled && BrainConfig.autonomy && brainAlive && !BrainConfig.overBudget && Date() >= mindPausedUntil
    }

    /// Whether her brain takes this moment. Leading, it takes them all;
    /// otherwise only your chats and, now and then, a big moment.
    private func mindTakes(_ kind: MindEvent.Kind) -> Bool {
        guard BrainConfig.enabled, brainAlive, !BrainConfig.overBudget else { return false }
        if kind == .chat { return true }
        guard Date() >= mindPausedUntil else { return false }
        if kind == .life && !BrainConfig.proactive { return false }
        if BrainConfig.autonomy { return true }
        guard kind == .life, !quiet, !chat.isOpen, Date().timeIntervalSince(lastBrainEvent) > 20 * 60 else { return false }
        lastBrainEvent = Date()
        return true
    }

    /// Something happened that she may react to. Leading, her brain decides
    /// what she says and does next (whatever her body did at once has already
    /// happened); otherwise `local` is her built-in reaction, or sometimes one
    /// she made up for this kind of moment (`invented`).
    private func react(_ key: String, _ text: String, kind: MindEvent.Kind = .touch, invented: String? = nil,
                       local: () -> Void) {
        if mindTakes(kind) {
            mindAsk(MindEvent(key: key, text: text, kind: kind))
        } else if let w = invented, let made = inventedFor(w) {
            playScript(made.script, inReply: false)
        } else {
            local()
        }
    }

    /// Sometimes a reaction she made up herself instead of a built-in one.
    private func inventedFor(_ when: String) -> Reaction? {
        Int.random(in: 0..<100) < 30 ? Repertoire.pick(for: [when]) : nil
    }

    /// The kinds of quiet moment this is, for picking a reaction she made up.
    private func idleWhens() -> [String] {
        var w = ["idle"]
        if life.mood > 30 { w.append("happy") }
        if Date().timeIntervalSince(lastTouch) > 30 * 60 { w.append("bored") }
        if life.energy < 30 || presence.isNight || presence.isLateEvening { w.append("sleepy") }
        if model.status?.isHungry == true { w.append("hungry") }
        switch appKind {
        case .code, .terminal, .office, .design: w.append("working")
        case .game: w.append("gaming")
        case .music: w.append("music")
        case .video: w.append("video")
        default: break
        }
        return w
    }

    /// Queues something for her brain (merged with one of the same kind already waiting).
    private func mindAsk(_ e: MindEvent) {
        if let i = mindQueue.firstIndex(where: { $0.key == e.key }) {
            mindQueue[i].count += e.count
            mindQueue[i].text = e.text
        } else {
            mindQueue.append(e)
        }
        pumpMind()
    }

    /// Sends her brain the next thing to react to, once it is free.
    private func pumpMind() {
        mindPumpWork?.cancel()
        guard let b = brain else { mindQueue.removeAll(); return }
        let now = Date()
        mindQueue.removeAll { now.timeIntervalSince($0.at) > $0.ttl }
        guard !mindQueue.isEmpty else { return }
        if b.status == .busy {
            // You said something while she was musing by herself: she stops to listen to you.
            if mindQueue.contains(where: { $0.kind == .chat }), let r = mindRun, r == .tick || r == .diary, !mindAborting {
                mindAborting = true
                b.abort()
            }
            return
        }
        guard b.isReady else {
            if !brainAlive { mindQueue.removeAll() } // stopped or failed: her own reactions take over
            return
        }
        // The most important first; among equals, the oldest.
        guard let i = mindQueue.indices.max(by: { a, c in
            let x = mindQueue[a], y = mindQueue[c]
            return x.kind.rawValue != y.kind.rawValue ? x.kind.rawValue < y.kind.rawValue : x.at > y.at
        }) else { return }
        let e = mindQueue[i]
        // Touches get an answer at most every few seconds: her body has already reacted to each one.
        let sinceTouch = now.timeIntervalSince(lastTouchAsk)
        if e.kind == .touch, sinceTouch < 3.5 {
            let work = DispatchWorkItem { [weak self] in self?.pumpMind() }
            mindPumpWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.6 - sinceTouch, execute: work)
            return
        }
        mindQueue.remove(at: i)
        writeNow()
        guard b.ask(e.message) else {
            if e.kind == .chat { chat.setWaiting(false); localReply(e.text) }
            return
        }
        mindRun = e.kind
        if e.kind == .touch { lastTouchAsk = now }
        thinking = true
    }

    /// Whether she may speak up by herself right now (not when you are
    /// typing this very moment, not twice in quick succession).
    private func speechWelcome() -> Bool {
        BrainConfig.proactive && isShown && !quiet && !sleeping && !chat.isOpen && !confirm.isVisible && !menuOpen
            && !bubble.isVisible && presence.idle < 120 && presence.idle > 2 && Date().timeIntervalSince(lastSpoke) > 100
    }

    /// A quiet moment: her brain picks what she does with it (or nothing).
    private func mindTick() {
        lastTick = Date()
        let ranges: [ClosedRange<Double>] = [6...9, 3...5, 1.5...3]
        var gap = Double.random(in: ranges[min(2, max(0, BrainConfig.liveliness))]) * 60
        if BrainConfig.spentToday > BrainConfig.dailyBudget * 0.7 { gap *= 2 } // keep some for talking with you
        nextTickGap = gap
        mindAsk(MindEvent(key: "tick", text: speechWelcome() ? "（可以说一句）" : "（别说话）", kind: .tick))
    }

    /// Late in the evening she writes the day down, once.
    private func diaryDue() -> Bool {
        guard presence.hour >= 21, diaryAskedDay != Life.today(), !Diary.writtenToday, recent.count >= 2,
              !chat.isOpen, !sleeping else { return false }
        diaryAskedDay = Life.today()
        mindAsk(MindEvent(key: "diary", text: "今天快结束了，用 pet_diary 写一篇今天的日记。", kind: .diary))
        return true
    }

    // MARK: her body doing what her brain wrote

    /// One body tag (from her brain, or from a reaction she made up).
    private func bodyDo(_ name: String, _ arg: String?) {
        guard bodyQueue.count < 10 else { return }
        if let base = BodyTag.poses[name] {
            let secs = arg.flatMap { Double($0) }.map { min(10, max(1, $0)) } ?? base
            bodyQueue.append(.pose(name, secs))
        } else if BodyTag.moves.contains(name) {
            bodyQueue.append(.move(name, arg))
        } else {
            switch name {
            case "fx": bodyQueue.append(.fx(arg ?? "hearts"))
            case "hop": bodyQueue.append(.hop)
            case "sound":
                if let a = arg, BodyTag.sounds.contains(a) { bodyQueue.append(.sound(a)) }
            case "thought":
                if let a = arg, !a.isEmpty { bodyQueue.append(.thought(String(a.prefix(3)))) }
            case "wait": bodyQueue.append(.wait(min(6, max(0.3, arg.flatMap { Double($0) } ?? 1.5))))
            case "do":
                // A reaction she made up: its tags join the queue, its words are said with hers.
                if let a = arg, let made = Repertoire.named(a) {
                    noteAct("do:\(a)")
                    playScript(made.script, inReply: mindRun != nil)
                }
            default: break
            }
        }
        if !bodyBusy { runBody() }
    }

    /// Does the next step, then the one after.
    private func runBody() {
        guard !bodyQueue.isEmpty else { bodyBusy = false; return }
        // Picked up, asleep or eating: whatever was planned no longer fits.
        if dragging || falling || sleeping || model.busy != .none {
            bodyQueue.removeAll()
            bodyBusy = false
            return
        }
        bodyBusy = true
        bodyToken += 1
        let token = bodyToken
        let next: (Double) -> Void = { [weak self] delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard let self = self, self.bodyToken == token else { return }
                self.runBody()
            }
        }
        if let r = roamer, r.edge != nil, !r.moving {
            switch bodyQueue.first {
            case .pose?:
                bodyQueue.removeFirst() // she stays peeking (or hanging); the words are still said
                next(0)
                return
            case .move?:
                r.leaveEdge { next(0.2) }
                return
            default: break
            }
        }
        switch bodyQueue.removeFirst() {
        case .pose(let name, let secs):
            noteAct(name)
            if let r = roamer, !r.moving { r.standUp() }
            transient(name, seconds: secs)
            next(secs * 0.92)
        case .move(let kind, let arg):
            noteAct(arg.map { "\(kind):\($0)" } ?? kind)
            guard let r = roamer, !r.moving else { next(0); return }
            move(r, kind, arg) { next(kind == "go" || kind == "swim" ? 0.8 : 0.15) }
            next(15) // a move that never reports back must not hold her up
        case .fx(let e):
            switch e {
            case "hearts", "love": stage.hearts(5)
            case "stars", "sparkles": stage.crumbs(6, symbols: ["✨"])
            case "notes", "music": stage.crumbs(5, symbols: ["♪", "♫"])
            case "sweat": stage.crumbs(3, symbols: ["💦"])
            case "zzz", "sleepy": stage.crumbs(3, symbols: ["💤"])
            default:
                let sym = String(e.prefix(2))
                if sym.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || $0.value > 0x2100 }) {
                    stage.crumbs(6, symbols: [sym])
                }
            }
            next(0)
        case .sound(let s):
            Voice.shared.sound(s)
            next(0)
        case .thought(let e):
            stage.thought(e)
            thoughtShown = e
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.thoughtShown == e else { return }
                self.updateThought(force: true)
            }
            next(0)
        case .wait(let s):
            next(s)
        case .hop:
            stage.hop()
            next(0.3)
        }
    }

    /// Getting about, for a body tag.
    private func move(_ r: Roamer, _ kind: String, _ arg: String?, then: @escaping () -> Void) {
        let settled: () -> Void = { [weak self] in
            self?.savePosition()
            then()
        }
        switch kind {
        case "walk", "run":
            r.standUp()
            let dir: CGFloat = arg == "left" ? -1 : arg == "right" ? 1 : (Bool.random() ? 1 : -1)
            let dist = CGFloat.random(in: 90...220) * (kind == "run" ? 1.6 : 1)
            r.walk(to: r.pos.x + dir * dist, fast: kind == "run", then: settled)
        case "come":
            // Over to where your mouse is, along what she stands on.
            r.standUp()
            let m = NSEvent.mouseLocation
            r.walk(to: m.x, fast: abs(m.x - r.pos.x) > 420, then: settled)
        case "go":
            let all = r.platforms()
            let here = r.platform
            let choices: [Platform]
            switch arg {
            case "up": choices = all.filter { !$0.same(here) && $0.y > (here?.y ?? 0) + 20 }
            case "down": choices = all.filter { $0.isGround && !$0.same(here) }
            default: choices = all.filter { !$0.same(here) }
            }
            guard let q = choices.randomElement() else { then(); return }
            r.standUp()
            r.go(to: q, x: q.x0 + CGFloat.random(in: 0.25...0.75) * q.width, then: settled)
        case "swim":
            r.standUp()
            r.swimSomewhere(then: settled)
        case "peek":
            r.peek(seconds: 5, then: settled)
        case "sit":
            if r.platform?.isGround == false {
                r.sit()
                refresh()
            }
            then()
        case "nap":
            if life.energy < 45 || presence.isNight || presence.isLateEvening { yawnThenSleep("tired") }
            then()
        default:
            then()
        }
    }

    /// Plays a script of tags and words (a reaction she made up). In a reply,
    /// its words join the reply; otherwise she says them (if she may talk).
    private func playScript(_ script: String, inReply: Bool, talk: Bool = true) {
        var s = TagStream()
        var words = ""
        for p in s.feed(script) + s.finish() {
            switch p {
            case .tag(let n, let a): if n != "do" { bodyDo(n, a) }
            case .text(let t): if inReply { speak(t) } else { words += t }
            }
        }
        let w = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if talk, !w.isEmpty { say(w, seconds: 3) }
    }

    private func noteAct(_ a: String) {
        recentActs.append(a)
        if recentActs.count > 8 { recentActs.removeFirst(recentActs.count - 8) }
    }

    /// Where she is, for her brain (no app names).
    private func whereText() -> String {
        guard let r = roamer else { return "在屏幕上" }
        switch r.edge {
        case .top?: return "抓着屏幕最上边吊着，腿在晃"
        case .left?: return "躲在屏幕左边边上，只探出头偷看"
        case .right?: return "躲在屏幕右边边上，只探出头偷看"
        case nil: break
        }
        guard let p = r.platform else { return "在空中" }
        let others = r.platforms().filter { !$0.same(p) }.count
        if p.isGround { return "站在屏幕底边" + (others > 0 ? "，上面有 \(others) 个窗口可以跳上去" : "") }
        if r.hanging { return "挂在一个窗口的边上" }
        return (r.sitting ? "坐在一个窗口的顶边上晃腿" : "站在一个窗口的顶上") + "（下面是屏幕底边）"
    }

    private func noteEvent(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        recent.append("\(f.string(from: Date())) \(s)")
        if recent.count > 8 { recent.removeFirst(recent.count - 8) }
    }

    /// ~/.dustkeeper-pet/brain/now.json: how she is right now, read by her
    /// brain before every reply. The app you use goes in only as a kind.
    func writeNow() {
        lastNowWrite = Date()
        let s = model.status
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE HH:mm"
        let part: String
        switch presence.hour {
        case 5..<8: part = "清晨"
        case 8..<11: part = "上午"
        case 11..<13: part = "中午"
        case 13..<17: part = "下午"
        case 17..<19: part = "傍晚"
        case 19..<23: part = "晚上"
        default: part = "深夜"
        }
        let e = life.energy, m = life.mood
        let energyText: String
        if e < 20 { energyText = "很困" } else if e < 40 { energyText = "有点困" } else if e < 70 { energyText = "还行" } else { energyText = "精神" }
        let moodText: String
        if m > 40 { moodText = "很开心" } else if m > 10 { moodText = "不错" } else if m > -10 { moodText = "平静" } else if m > -40 { moodText = "有点不高兴" } else { moodText = "在闹别扭" }
        let idle = presence.idle
        var master = kindText(appKind)
        if idle > 300 { master += "，已经 \(Fmt.duration(idle)) 没碰电脑了" } else if idle < 4 { master += "，正在打字或操作" }
        if quiet { master += "（全屏）" }
        var menuText = "还没找过"
        var stomachText = "空的"
        var diskFree = "?"
        if let s = s {
            if s.menu.exists {
                let meal = s.totals("meal"), snack = s.totals("snack"), maybe = s.totals("maybe")
                if meal.count + snack.count + maybe.count == 0 {
                    menuText = "空的（电脑很干净）"
                } else {
                    menuText = "正餐 \(meal.count) 样（\(Fmt.bytes(meal.bytes))）、零食 \(snack.count) 样、看不准的 \(maybe.count) 样"
                }
            }
            if s.stomach.count > 0 { stomachText = "\(s.stomach.count) 样（\(Fmt.bytes(s.stomach.bytes))）" }
            diskFree = Fmt.bytes(s.disk.free)
        }
        var obj: [String: Any] = [:]
        obj["time"] = f.string(from: Date())
        obj["partOfDay"] = part
        obj["fullness"] = s?.fullness ?? 50
        obj["hunger"] = s?.mood_text ?? ""
        obj["energy"] = Int(e)
        obj["energyText"] = energyText
        obj["moodText"] = moodText
        obj["treatsToday"] = s?.treats_today ?? 0
        obj["relation"] = life.tierName
        obj["daysTogether"] = life.daysTogether
        obj["masterText"] = master
        obj["menuText"] = menuText
        obj["stomachText"] = stomachText
        obj["diskFree"] = diskFree
        obj["recent"] = recent
        obj["look"] = "全身，在桌面上到处走"
        obj["where"] = whereText()
        obj["recentActs"] = recentActs
        obj["inventions"] = Repertoire.names()
        obj["notes"] = notes.texts
        obj["inCharge"] = mindInCharge
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: BrainConfig.dir, withIntermediateDirectories: true)
        try? d.write(to: BrainConfig.dir.appendingPathComponent("now.json"), options: .atomic)
    }

    private func kindText(_ k: Presence.AppKind) -> String {
        switch k {
        case .code: return "在写代码"
        case .terminal: return "在用终端"
        case .video: return "在看视频"
        case .music: return "在听歌"
        case .chat: return "在和别人聊天"
        case .design: return "在画图、做设计"
        case .office: return "在写文档"
        case .game: return "在打游戏"
        case .browser: return "在上网"
        case .other: return "在用电脑"
        }
    }

    // MARK: - sprite walking

    /// Walks sideways a little, facing the way she goes, staying on screen.
    private func stroll(by dx: CGFloat) {
        if let r = roamer {
            guard !dragging, !r.moving, !sleeping else { return }
            card.hide()
            r.standUp()
            // Out looking for snacks, she carries her finds about in a box.
            let foraging = model.busy == .foraging
            r.walk(to: r.pos.x + dx, gait: foraging ? "carry" : nil) { [weak self] in
                self?.savePosition()
                self?.refresh()
            }
            return
        }
        guard let vf = screen?.visibleFrame, !dragging, !falling else { return }
        walkFrom = window.frame.origin
        let w = window.frame.width
        walkToX = min(max(vf.minX - w * 0.2, walkFrom.x + dx), vf.maxX - w * 0.8)
        guard abs(walkToX - walkFrom.x) > 10 else { return }
        walkStep = 0
        card.hide()
        stage.play("walk")
        stage.face(right: walkToX > walkFrom.x)
        transientUntil = Date().addingTimeInterval(3.2)
        walkTimer?.invalidate()
        walkTimer = Timer.scheduledTimer(withTimeInterval: 3.0 / Double(Self.walkSteps), repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.walkTick(t)
        }
    }

    private func walkTick(_ t: Timer) {
        walkStep += 1
        let k = CGFloat(walkStep) / CGFloat(Self.walkSteps)
        let eased = k < 0.5 ? 2 * k * k : 1 - pow(-2 * k + 2, 2) / 2
        window.setFrameOrigin(NSPoint(x: walkFrom.x + (walkToX - walkFrom.x) * eased, y: walkFrom.y))
        bubble.follow(headTop: headOnScreen, screen: screen)
        if walkStep >= Self.walkSteps {
            t.invalidate()
            savePosition()
            stage.face(right: false)
            refresh()
        }
    }

    // MARK: - debug

    /// Facts for the debug channel's snapshot.
    var debugInfo: [String: String] {
        var d: [String: String] = [:]
        d["sleeping"] = sleeping ? sleepReason : "no"
        d["energy"] = String(format: "%.1f", life.energy)
        d["mood"] = String(format: "%.1f", life.mood)
        d["affection"] = String(format: "%.1f", life.affection)
        d["tier"] = life.tierName
        d["thought"] = thoughtShown ?? ""
        d["app"] = appKind.rawValue
        d["quiet"] = quiet ? "yes" : "no"
        d["idle"] = String(format: "%.0f", presence.idle)
        d["chat"] = chat.isOpen ? NSStringFromRect(chat.panel.frame) : "closed"
        d["confirm"] = confirm.isVisible ? NSStringFromRect(confirm.panel.frame) : "hidden"
        if let b = brain { d["brain"] = "\(b.status)" } else { d["brain"] = "none" }
        d["recent"] = recent.joined(separator: " | ")
        d["mind"] = "inCharge=\(mindInCharge) run=\(mindRun.map { "\($0)" } ?? "-") queue=\(mindQueue.map { $0.key }.joined(separator: ",")) body=\(bodyBusy ? "busy" : "-") acts=\(recentActs.joined(separator: ","))"
        d["notes"] = notes.texts.joined(separator: " | ")
        d["state"] = stage.state
        if let r = roamer {
            let p = r.platform
            d["roam"] = String(format: "pos=(%.0f,%.0f) on=%@ moving=%@ sitting=%@ hanging=%@", r.pos.x, r.pos.y,
                               p == nil ? "air" : (p!.isGround ? "ground" : "\(p!.owner)#\(p!.window ?? 0) y=\(Int(p!.y)) x=\(Int(p!.x0))..\(Int(p!.x1))"),
                               r.moving ? "yes" : "no", r.sitting ? "yes" : "no", r.hanging ? "yes" : "no")
        }
        return d
    }

    func debug(_ cmd: String, _ arg: String) {
        switch cmd {
        case "state": transient(arg, seconds: 30)
        case "bowl": transient(Self.bowl(for: Int64((Double(arg) ?? 0) * 1_048_576)), seconds: 8) // size in MB
        case "mindtick":
            lastTick = .distantPast
            mindTick()
        case "body": playScript(arg, inReply: false)
        case "note": notes.add(arg.isEmpty ? "记得喝水哦！" : arg, minutes: 2, near: headOnScreen, screen: screen)
        case "event": mindAsk(MindEvent(key: "debug", text: arg, kind: .life))
        case "say": say(arg, seconds: 30, force: true)
        case "hearts": stage.hearts(6)
        case "crumbs": stage.crumbs(8, symbols: arg.isEmpty ? nil : arg.split(separator: ",").map(String.init))
        case "plus": stage.floatText(arg.isEmpty ? "+2.6 GB" : arg)
        case "thought": stage.thought(arg.isEmpty ? nil : arg)
        case "badge": stage.badge(Int(arg) ?? 3)
        case "search": stage.searching(arg != "off")
        case "card": showCard(seconds: 30)
        case "pat", "touch": touch(arg.isEmpty ? "head" : arg)
        case "headpat": headPat()
        case "melt": melt()
        case "emote": emote(arg)
        case "fidget": fidget()
        case "walk": stroll(by: CGFloat(Double(arg) ?? 120))
        case "roam": roamer?.wander(lively: arg == "lively")
        case "swim": roamer?.swimSomewhere()
        case "peek": roamer?.peek(seconds: 8)
        case "edge":
            switch arg {
            case "top": roamer?.hangFromTop(placed: true)
            case "left": roamer?.peekFrom(.left, placed: true)
            case "off": roamer?.leaveEdge()
            default: roamer?.peekFrom(.right, placed: true)
            }
        case "sit":
            roamer?.sit()
            refresh()
        case "fall": roamer?.fall()
        case "companion":
            lastCompanion = .distantPast
            if let s = companionScene() { transient(s.state, seconds: s.seconds) } else { say("（\(appKind.rawValue) 没有陪伴动作）", seconds: 3, force: true) }
        case "goto":
            // goto up|down|any: hop onto another place to stand
            guard let r = roamer else { break }
            let all = r.platforms()
            let here = r.platform
            let others = all.filter { !$0.same(here) && (arg == "up" ? $0.y > (here?.y ?? 0) : arg == "down" ? $0.y < (here?.y ?? 0) : true) }
            if let q = others.randomElement() { r.go(to: q, x: (q.x0 + q.x1) / 2) }
        case "ledge":
            // ledge Y X0 X1 (screen points) adds a make-believe window top; "ledge off" removes it
            let n = arg.split(separator: " ").compactMap { Double($0) }
            roamer?.testLedge = n.count == 3 ? Platform(y: CGFloat(n[0]), x0: CGFloat(n[1]), x1: CGFloat(n[2]), window: 0, owner: "test") : nil
        case "platforms":
            guard let all = roamer?.platforms() else { break }
            say(all.map { $0.isGround ? "地面 y=\(Int($0.y))" : "\($0.owner) y=\(Int($0.y)) \(Int($0.x0))..\(Int($0.x1))" }.joined(separator: "\n"), seconds: 20, force: true)
        case "face": stage.face(right: arg == "right")
        case "sleep": fallAsleep(arg.isEmpty ? "tired" : arg)
        case "wake": wakeByTouch()
        case "back": cameBack(after: (Double(arg) ?? 60) * 60)
        case "morning":
            life.greetedDay = ""
            greetMorning()
        case "dizzy": dizzyFromCircles()
        case "shake":
            shaken = true
            land(strength: 0.5)
        case "chat": openChat()
        case "hear": heard(arg)
        case "closechat": chat.close()
        case "confirm": confirm.respond(arg != "no")
        case "now": writeNow()
        case "energy": life.debugSet(energy: Double(arg)); refresh()
        case "mood": life.debugSet(mood: Double(arg)); refresh()
        case "affection": life.debugSet(affection: Double(arg)); refresh()
        case "live": live()
        case "remind":
            life.reminded = []
            _ = mealReminder()
        case "hungercue":
            lastHungerCue = .distantPast
            lastSpoke = .distantPast
            _ = hungerCue(Date())
        default: break
        }
    }
}
