import AppKit
import ServiceManagement
import SwiftUI

/// Sound on or off. Her sounds are made by Voice (no system beeps).
enum SFX {
    static var on: Bool {
        get { UserDefaults.standard.object(forKey: "sound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sound") }
    }

    /// Old system-sound names, mapped to her own sounds.
    static func play(_ name: String, volume: Float = 0.22) {
        let map = ["Pop": "pop", "Purr": "kyu", "Funk": "hmph", "Glass": "ding", "Tink": "pi"]
        Voice.shared.sound(map[name] ?? name)
    }
}

enum PetPrefs {
    static var size: CGFloat {
        let v = UserDefaults.standard.double(forKey: "petSize")
        return v > 0 ? CGFloat(v) : 128
    }

    static var fallToGround: Bool {
        get { UserDefaults.standard.object(forKey: "fallToGround") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "fallToGround") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = AppModel()
    let brain = Brain()
    let brainSettings = BrainSettings()
    var pet: PetController?
    var statusItem: NSStatusItem!
    var tickTimer: Timer?
    var debugTimer: Timer?
    var windows: [String: NSWindow] = [:]
    /// Say hello once the brain is up (after you saved a key).
    private var greetWhenBrainReady = false

    private var showPet: Bool {
        get { UserDefaults.standard.object(forKey: "showPet") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showPet") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = Bundle.main.image(forResource: "menubar") {
            img.size = NSSize(width: 18, height: 18)
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "鲸"
        }
        statusItem.button?.imagePosition = .imageLeft
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        wireBrain()
        makePet()
        model.onChange = { [weak self] in self?.updateStatusItem() }
        model.refreshAll()
        if BrainConfig.enabled && BrainConfig.hasKey { brain.start() }

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.pet?.systemWoke()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.model.tick() }
        }

        pet?.greetOnLaunch()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.model.tick() }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in self?.model.tick() }
        debugTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.pollDebug() }
    }

    func applicationWillTerminate(_ n: Notification) {
        brain.shutdown()
        Life.shared.save()
    }

    private func makePet() {
        pet?.teardown()
        pet = PetController(model: model)
        model.pet = pet
        pet?.attach(brain: brain)
        pet?.menuProvider = { [weak self] in self?.buildMenu(forPet: true) ?? NSMenu() }
        pet?.onOpenMenu = { [weak self] in self?.openMenu() }
        if showPet { pet?.show() }
        pet?.refresh()
    }

    // MARK: brain

    private func wireBrain() {
        brain.onStatus = { [weak self] st in
            guard let self = self else { return }
            self.brainSettings.refresh(brain: self.brain)
            if st == .ready, self.greetWhenBrainReady {
                self.greetWhenBrainReady = false
                self.pet?.brainConnected()
            }
        }
        brainSettings.onSave = { [weak self] key in
            guard let self = self else { return }
            guard BrainConfig.saveKey(key) else {
                self.model.alert("没保存成功", "钥匙串没有接受这个 key。")
                return
            }
            BrainConfig.enabled = true
            self.greetWhenBrainReady = true
            self.brain.restart()
            self.brainSettings.refresh(brain: self.brain)
        }
        brainSettings.onRemove = { [weak self] in
            guard let self = self else { return }
            BrainConfig.deleteKey()
            BrainConfig.enabled = false
            self.brain.stop()
            self.brainSettings.refresh(brain: self.brain)
        }
        brainSettings.onTry = { [weak self] in
            guard let self = self else { return }
            guard self.brain.isReady else {
                self.brainSettings.refresh(brain: self.brain)
                self.pet?.say("我的大脑还没接上……", seconds: 3)
                return
            }
            self.pet?.writeNow()
            self.brain.ask("【事件】主人刚在设置里点了「让她说句话试试」，跟主人打个招呼吧。")
        }
    }

    @objc func openDiary() {
        // Fresh each time: she may have written since.
        windows["diary"]?.close()
        windows["diary"] = nil
        show("diary", title: "鲸鱼娘的日记", view: DiaryView(entries: Diary.entries()) {
            try? FileManager.default.createDirectory(at: Diary.dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(Diary.dir)
        })
    }

    @objc func openBrainSettings() {
        brainSettings.refresh(brain: brain)
        show("brain", title: "鲸鱼娘的大脑", view: BrainSettingsView(s: brainSettings))
    }

    private var statusUpdatePending = false

    func menuWillOpen(_ menu: NSMenu) {
        pet?.menuOpen = true
        pet?.card.panel.orderOut(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        pet?.menuOpen = false
        if statusUpdatePending {
            statusUpdatePending = false
            DispatchQueue.main.async { self.updateStatusItem() }
        }
    }

    func updateStatusItem() {
        // Changing the menu bar item while a menu is open makes the menu close.
        if pet?.menuOpen == true {
            statusUpdatePending = true
            return
        }
        let meals = model.status?.totals("meal").count ?? 0
        statusItem.button?.title = meals > 0 ? " \(meals)" : ""
        pet?.refresh()
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for item in buildMenu(forPet: false).items {
            item.menu?.removeItem(item)
            menu.addItem(item)
        }
    }

    func buildMenu(forPet: Bool) -> NSMenu {
        let m = NSMenu()
        if forPet { m.delegate = self }
        let s = model.status
        let life = Life.shared
        func info(_ t: String, to menu: NSMenu? = nil) {
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            i.isEnabled = false
            (menu ?? m).addItem(i)
        }
        @discardableResult
        func action(_ t: String, _ sel: Selector, enabled: Bool = true, on: Bool? = nil, symbol: String? = nil, to menu: NSMenu? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: enabled ? sel : nil, keyEquivalent: "")
            i.target = self
            i.isEnabled = enabled
            if let on = on { i.state = on ? .on : .off }
            if let symbol = symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            (menu ?? m).addItem(i)
            return i
        }
        func submenu(_ t: String, symbol: String? = nil, to menu: NSMenu? = nil) -> NSMenu {
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            if let symbol = symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            let sub = NSMenu()
            i.submenu = sub
            (menu ?? m).addItem(i)
            return sub
        }

        if let s = s {
            info("鲸鱼娘：\(s.mood_text) · 饱腹度 \(s.fullness)")
        } else {
            info("鲸鱼娘")
        }
        info("和你：\(life.tierName) · 第 \(life.daysTogether) 天")
        m.addItem(.separator())

        // Two kinds of food, kept apart so they do not read as the same thing:
        // treats from your hand (just for her, no files touched), and the junk
        // she eats off your disk (the real cleaning).
        func header(_ t: String) {
            if #available(macOS 14.0, *) { m.addItem(NSMenuItem.sectionHeader(title: t)) } else { info(t) }
        }

        action("跟她说话…", #selector(talk), symbol: "bubble.left.and.bubble.right")
        action("摸摸头", #selector(pat), symbol: "hand.wave")
        let foods = submenu("喂她点心", symbol: "fork.knife")
        for (title, kind) in [("🍚 白米饭（最爱）", "rice"), ("🍳 蛋包饭", "omurice"), ("🐟 小鱼干", "fish"), ("🍓 草莓巴菲", "parfait")] {
            action(title, #selector(feedTreat(_:)), enabled: model.busy == .none, to: foods).representedObject = kind
        }
        foods.addItem(.separator())
        info("今天 \(s?.treats_today ?? 0)/6 份 · 只是哄她开心，不动电脑里的文件", to: foods)
        action("她现在怎么样…", #selector(showCard), symbol: "heart.text.square")
        action("她的日记…", #selector(openDiary), symbol: "book.closed")
        m.addItem(.separator())

        header("帮电脑腾空间（她吃的是电脑里的文件）")
        switch model.busy {
        case .foraging: action("正在找吃的…", #selector(scan), enabled: false, symbol: "magnifyingglass")
        case .eating: action("正在吃…", #selector(scan), enabled: false, symbol: "magnifyingglass")
        case .none: action("去电脑里找吃的", #selector(scan), symbol: "magnifyingglass")
        }
        let tot = ["snack", "meal", "maybe"].compactMap { s?.totals($0) }
        let menuCount = tot.reduce(0) { $0 + $1.count }, menuBytes = tot.reduce(Int64(0)) { $0 + $1.bytes }
        action(menuCount > 0 ? "菜单…（\(menuCount) 样，\(Fmt.bytes(menuBytes))）" : "菜单…", #selector(openMenu), symbol: "list.bullet.rectangle")
        let st = s?.stomach
        action((st?.count ?? 0) > 0 ? "胃里…（\(st!.count) 样，\(Fmt.bytes(st!.bytes))，7 天内能吐回）" : "胃里…", #selector(openStomach), symbol: "takeoutbag.and.cup.and.straw")
        m.addItem(.separator())

        action("显示鲸鱼娘", #selector(togglePet), on: showPet)
        let settings = submenu("设置", symbol: "gearshape")
        let sizes = submenu("大小", to: settings)
        for (name, v) in [("小", 96), ("中", 128), ("大", 160)] {
            action(name, #selector(setSize(_:)), on: Int(PetPrefs.size) == v, to: sizes).tag = v
        }
        action("声音", #selector(toggleSound), on: SFX.on, to: settings)
        action("松手后落下来（落到窗口上或屏幕底部）", #selector(toggleFall), on: PetPrefs.fallToGround, to: settings)
        action("自动吃零食（可再生缓存）", #selector(toggleSnacks), on: s?.auto_snacks ?? true, to: settings)
        if #available(macOS 13.0, *) {
            action("登录时启动", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled, to: settings)
        }
        settings.addItem(.separator())
        let brainTitle: String
        switch brain.status {
        case .ready, .busy: brainTitle = "大脑（DeepSeek，已接上）…"
        case .starting: brainTitle = "大脑（正在启动）…"
        case .failed: brainTitle = "大脑（出问题了）…"
        case .off: brainTitle = BrainConfig.hasKey ? "大脑（没在运行）…" : "大脑（接上 DeepSeek）…"
        }
        action(brainTitle, #selector(openBrainSettings), symbol: "brain", to: settings)
        m.addItem(.separator())
        action("素材来源与许可…", #selector(openCredits))
        action("退出", #selector(quit))
        return m
    }

    @objc func talk() { pet?.openChat() }
    @objc func pat() { pet?.touch("head") }
    @objc func scan() { model.scan() }
    @objc func showCard() { pet?.showCard() }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func feedTreat(_ sender: NSMenuItem) {
        guard let kind = sender.representedObject as? String else { return }
        model.treat(kind)
    }

    @objc func togglePet() {
        showPet.toggle()
        if showPet { pet?.show() } else { pet?.hide() }
    }

    @objc func setSize(_ sender: NSMenuItem) {
        UserDefaults.standard.set(Double(sender.tag), forKey: "petSize")
        makePet()
    }

    @objc func toggleFall() { PetPrefs.fallToGround.toggle() }
    @objc func toggleSound() { SFX.on.toggle() }

    @objc func toggleSnacks() {
        model.setAutoSnacks(!(model.status?.auto_snacks ?? true))
    }

    @objc func toggleLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            model.alert("设置登录启动失败", error.localizedDescription)
        }
    }

    @objc func openMenu() {
        // Every time you open it you order afresh: nothing is ticked.
        if windows["menu"]?.isVisible != true { model.selected = [] }
        model.loadMenu()
        show("menu", title: "鲸鱼娘的菜单", view: MenuView(model: model))
    }

    @objc func openStomach() {
        model.loadStomach()
        show("stomach", title: "胃里", view: StomachView(model: model))
    }

    @objc func openCredits() {
        show("credits", title: "鲸鱼娘素材：来源与许可", view: CreditsView())
    }

    private func show<V: View>(_ key: String, title: String, view: V) {
        if let w = windows[key] {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = title
        w.isReleasedWhenClosed = false
        w.center()
        windows[key] = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    // MARK: debug channel
    // Only active while ~/.dustkeeper-pet/debug exists. Each line of
    // debug/cmd is "<command> <argument>"; "snapshot <name>" writes PNGs of
    // the pet, the bubble, the card and any open window next to it.

    private var debugDir: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/debug") }

    private func pollDebug() {
        let cmdFile = debugDir.appendingPathComponent("cmd")
        guard let text = try? String(contentsOf: cmdFile, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: cmdFile)
        var delay = 0.0
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard let cmd = parts.first else { continue }
            let arg = parts.count > 1 ? parts[1] : ""
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.runDebug(cmd, arg) }
            delay += cmd == "wait" ? (Double(arg) ?? 1) : 0.05
        }
    }

    private func runDebug(_ cmd: String, _ arg: String) {
        switch cmd {
        case "wait": break
        case "menu": openMenu()
        case "stomach": openStomach()
        case "credits": openCredits()
        case "brainsettings": openBrainSettings()
        case "diary": openDiary()
        case "closewindows": windows.values.forEach { $0.orderOut(nil) }
        case "size": UserDefaults.standard.set(Double(arg) ?? 128, forKey: "petSize"); makePet()
        case "windows":
            let txt = Desk.dump(screen: pet?.window.screen ?? NSScreen.main, excluding: getpid(), headroom: pet?.stage.spriteSize ?? 128)
            try? txt.write(to: debugDir.appendingPathComponent("windows.txt"), atomically: true, encoding: .utf8)
        case "brainfake": brain.restart(fake: true)
        case "brainstop": brain.stop()
        case "brainstate":
            let info = "status=\(brain.status) pid=\(brain.pid) bytesIn=\(brain.bytesIn) pi=\(BrainConfig.findPi()?.path ?? "none") spent=\(BrainConfig.spentToday)\n"
            try? info.write(to: debugDir.appendingPathComponent("brain-state.txt"), atomically: true, encoding: .utf8)
        case "brainask": _ = brain.ask(arg)
        case "treat": model.treat(arg.isEmpty ? "rice" : arg)
        case "scan": model.scan()
        case "tick": model.tick()
        case "idle": Presence.shared.debugIdle = arg == "off" ? nil : (Double(arg) ?? 0)
        case "snapshot":
            let name = arg.isEmpty ? "snap" : arg
            func write(_ d: Data?, _ suffix: String) {
                if let d = d { try? d.write(to: debugDir.appendingPathComponent("\(name)-\(suffix).png")) }
            }
            let petFile = debugDir.appendingPathComponent("\(name)-pet.png")
            pet?.stage.snapshotPNG { d in if let d = d { try? d.write(to: petFile) } }
            if pet?.bubble.isVisible == true { write(pet?.bubble.snapshotPNG(), "bubble") }
            if pet?.card.panel.isVisible == true { write(pet?.card.snapshotPNG(), "card") }
            for (i, d) in (pet?.notes.snapshots() ?? []).enumerated() { write(d, "note\(i)") }
            if let p = pet, p.chat.panel.isVisible, let v = p.chat.panel.contentView { write(pngOf(v), "chat") }
            if let p = pet, p.confirm.panel.isVisible, let v = p.confirm.panel.contentView { write(pngOf(v), "confirm") }
            for (k, w) in windows where w.isVisible {
                if let v = w.contentView { write(pngOf(v), k) }
            }
            var frames: [String: String] = [:]
            if let p = pet {
                frames["pet"] = NSStringFromRect(p.window.frame)
                frames["bubble"] = p.bubble.panel.isVisible ? NSStringFromRect(p.bubble.panel.frame) : "hidden"
                frames["card"] = p.card.panel.isVisible ? NSStringFromRect(p.card.panel.frame) : "hidden"
                frames["sprite"] = NSStringFromRect(p.window.convertToScreen(p.stage.convert(p.stage.spriteRect, to: nil)))
                frames["head"] = NSStringFromPoint(p.window.convertPoint(toScreen: p.stage.convert(p.stage.headTop, to: nil)))
                frames["state"] = p.stage.state
                frames["mouth"] = NSStringFromPoint(p.window.convertPoint(toScreen: p.stage.convert(p.stage.mouthPoint, to: nil)))
                frames["badge"] = NSStringFromRect(p.stage.badgeRect)
                for (k, v) in p.debugInfo { frames[k] = v }
            }
            frames["screen"] = NSStringFromRect(NSScreen.main?.visibleFrame ?? .zero)
            if let d = try? JSONSerialization.data(withJSONObject: frames, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: debugDir.appendingPathComponent("\(name)-frames.json"))
            }
        default: pet?.debug(cmd, arg)
        }
    }
}
