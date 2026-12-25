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

    static var breakMinutes: Int {
        get { UserDefaults.standard.object(forKey: "pet.breakMinutes") as? Int ?? 90 }
        set { UserDefaults.standard.set(newValue, forKey: "pet.breakMinutes") }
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
    private var diskTimer: Timer?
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
        MemoryBook.shared.onRevision = { [weak self] in self?.brain.forgetContext() }
        makePet()
        model.onChange = { [weak self] in
            self?.updateStatusItem()
            self?.pet?.refresh()
        }
        model.onOpenStomach = { [weak self] in self?.openStomach() }
        model.onReviewNeeded = { [weak self] in self?.showReview(automatic: true) }
        sampleDisk()
        diskTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.sampleDisk(automatic: true)
        }
        diskTimer?.tolerance = 3
        model.refreshAll { [weak self] in self?.sampleDisk(automatic: true) }
        if BrainConfig.enabled { brain.start() }

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sampleDisk(automatic: true)
            self?.pet?.systemWoke()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.model.tick() }
        }

        if !CommandLine.arguments.contains("--resume-after-upgrade") {
            pet?.greetOnLaunch()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.model.tick() }
        }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in self?.model.tick() }
        updateDebugTimer()
        tickTimer?.tolerance = 60
    }

    private func sampleDisk(automatic: Bool = false) {
        guard let reading = DiskReading.current() else { return }
        model.diskPulse.record(reading)
        if automatic { model.checkForRelief() }
        updateStatusItem()
    }

    func applicationWillTerminate(_ n: Notification) {
        diskTimer?.invalidate()
        pet?.teardown()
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
        pet?.onOpenDisk = { [weak self] filter in
            self?.model.diskFilter = filter
            self?.openDisk()
        }
        pet?.onMeetingTask = { [weak self] meeting in self?.showMemories(meeting: meeting) }
        pet?.startAgenda()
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
        brainSettings.onConnect = { [weak self] in
            self?.brain.start(allowInteraction: true)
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
        if let free = model.diskFree, model.diskPulse.pressure != .normal {
            statusItem.button?.title = " ⚠︎ \(Fmt.bytes(free))"
            statusItem.button?.toolTip = "\(model.diskPulse.pressure.label) · 打开磁盘急救"
        } else {
            statusItem.button?.title = meals > 0 ? " \(meals)" : ""
            statusItem.button?.toolTip = model.diskFree.map { "鲸鱼娘 · 磁盘可用 \(Fmt.bytes($0))" }
        }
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
        if let line = pet?.agendaLine() { info(line) }
        m.addItem(.separator())

        // Two kinds of food, kept apart so they do not read as the same thing:
        // treats from your hand (just for her, no files touched), and the junk
        // she eats off your disk (the real cleaning).
        func header(_ t: String) {
            if #available(macOS 14.0, *) { m.addItem(NSMenuItem.sectionHeader(title: t)) } else { info(t) }
        }

        action("说话给她听（双击她）", #selector(listen), symbol: "mic")
        action("打字跟她说…（点她三下）", #selector(talk), symbol: "keyboard")
        action("摸摸头", #selector(pat), symbol: "hand.wave")
        let foods = submenu("喂她点心", symbol: "fork.knife")
        for (title, kind) in [("🍚 白米饭（最爱）", "rice"), ("🍳 蛋包饭", "omurice"), ("🐟 小鱼干", "fish"), ("🍓 草莓巴菲", "parfait")] {
            action(title, #selector(feedTreat(_:)), enabled: model.canAct, to: foods).representedObject = kind
        }
        foods.addItem(.separator())
        info("今天 \(s?.treats_today ?? 0)/6 份 · 只是哄她开心，不动电脑里的文件", to: foods)
        action("她现在怎么样…", #selector(showCard), symbol: "heart.text.square")
        action("今天的日程…", #selector(showToday), symbol: "calendar")
        action("记忆与待办…", #selector(openMemories), symbol: "checklist")
        action("她的日记…", #selector(openDiary), symbol: "book.closed")
        m.addItem(.separator())

        header("腾出磁盘空间")
        let free = model.diskFree.map { "（可用 \(Fmt.bytes($0))）" } ?? ""
        action("磁盘急救…" + free, #selector(openDisk), symbol: "internaldrive")
        if model.reliefRunning {
            info("正在核对并清理可再生缓存…")
        } else if let summary = model.reliefSummary {
            info(summary)
        }
        let count = model.reviewItems.count
        action(count == 0 ? "待确认…" : "待确认…（\(count) 项）", #selector(openReview), symbol: "checklist")
        switch model.busy {
        case .foraging: action("正在找吃的…", #selector(scan), enabled: false, symbol: "magnifyingglass")
        case .eating: action("正在吃…", #selector(scan), enabled: false, symbol: "magnifyingglass")
        case .none: action("去电脑里找吃的", #selector(scan), enabled: model.canAct, symbol: "magnifyingglass")
        }
        let tot = ["snack", "meal", "maybe"].compactMap { s?.totals($0) }
        let menuCount = tot.reduce(0) { $0 + $1.count }, menuBytes = tot.reduce(Int64(0)) { $0 + $1.bytes }
        action(menuCount > 0 ? "菜单…（\(menuCount) 样，\(Fmt.bytes(menuBytes))）" : "菜单…", #selector(openMenu), symbol: "list.bullet.rectangle")
        action("空间分析…", #selector(openSpace), symbol: "chart.bar")
        var stomachTitle = "胃里…"
        if let st = s?.stomach, st.count > 0 {
            let paused = (st.paused ?? 0) > 0 ? "，\(st.paused ?? 0) 样暂停删除" : ""
            stomachTitle += "（暂存 \(st.count) 样，\(Fmt.bytes(st.bytes))\(paused)）"
        }
        action(stomachTitle, #selector(openStomach), symbol: "takeoutbag.and.cup.and.straw")
        if let last = model.newestEntry {
            action(model.undoLabel, #selector(undoBatch(_:)), enabled: model.canAct, symbol: "arrow.uturn.backward").representedObject = last
        }
        m.addItem(.separator())
        action("显示鲸鱼娘", #selector(togglePet), on: showPet)
        let settings = submenu("设置", symbol: "gearshape")
        let sizes = submenu("大小", to: settings)
        for (name, v) in [("小", 96), ("中", 128), ("大", 160)] {
            action(name, #selector(setSize(_:)), on: Int(PetPrefs.size) == v, to: sizes).tag = v
        }
        action("声音（音效和她说话）", #selector(toggleSound), on: SFX.on, to: settings)
        action("语音聊天时，她答完接着听 3 秒", #selector(toggleFollowUp), on: PetController.followUpOn, to: settings)
        let mouth = submenu("她的声音（开口说话）", to: settings)
        if !Mouth.available {
            info("这次构建没带上语音合成", to: mouth)
        } else if Mouth.shared.downloading {
            info("正在下载声音模型…", to: mouth)
        } else if !Mouth.shared.modelReady {
            action("让她开口说话…（下载约 140 MB）", #selector(installMouth), to: mouth)
        } else {
            for (title, mode) in [("不出声（只有小音效）", Mouth.Mode.off), ("回你话、提醒你的时候说出来", .replies), ("她说的话都念出来", .all)] {
                action(title, #selector(setMouthMode(_:)), on: Mouth.mode == mode, to: mouth).representedObject = mode.rawValue
            }
            mouth.addItem(.separator())
            let n = (Mouth.voices.firstIndex(of: Mouth.voice) ?? 0) + 1
            let now = Mouth.mix == nil ? "\(n) 号" : "自己调的"
            action("挑声音、调音调、自己调一个…（现在是\(now)）", #selector(openVoiceStudio), to: mouth)
            action("换下一个声音试听", #selector(nextVoice), to: mouth)
            action("声音软萌一点", #selector(toggleMouthCute), on: Mouth.cute, to: mouth)
            info("在这台 Mac 上合成（Kokoro），不上传；点她一下就停", to: mouth)
        }
        action("松手后落下来（落到窗口上或屏幕底部）", #selector(toggleFall), on: PetPrefs.fallToGround, to: settings)
        action("空间不足时自动清理可再生缓存", #selector(toggleRelief), enabled: model.canAct && s != nil,
               on: model.autoRelief, to: settings)
        action("平时自动暂存零食", #selector(toggleSnacks), on: s?.auto_snacks ?? true, to: settings)
        if #available(macOS 13.0, *) {
            action("登录时启动", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled, to: settings)
        }
        action("主动闲聊", #selector(toggleProactive), on: BrainConfig.proactive, to: settings)
        let rest = submenu("专注休息提醒", to: settings)
        for minutes in [0, 45, 60, 90, 120] {
            action(minutes == 0 ? "关闭" : "\(minutes) 分钟", #selector(setBreak(_:)),
                   on: PetPrefs.breakMinutes == minutes, to: rest).tag = minutes
        }
        let cal = submenu("日程", to: settings)
        let agenda = Agenda.shared
        switch agenda.access {
        case .granted:
            let g = agenda.googleCalendars.count, all = agenda.calendars.count
            info(g > 0 ? "已连上谷歌日历（一共看得到 \(all) 个日历）" : "看得到 \(all) 个日历，还没有谷歌的", to: cal)
            if g == 0 { action("接上谷歌日历…", #selector(openInternetAccounts), to: cal) }
        case .notAsked:
            action("连接日历…", #selector(connectCalendar), to: cal)
        case .denied:
            action("允许她看日历…", #selector(connectCalendar), to: cal)
        }
        cal.addItem(.separator())
        action("日程提醒", #selector(toggleAgenda), on: AgendaPrefs.enabled, to: cal)
        let lead = submenu("提前多久提醒", to: cal)
        for v in [5, 10, 15, 30] {
            action("\(v) 分钟", #selector(setAgendaLead(_:)), enabled: AgendaPrefs.enabled, on: AgendaPrefs.lead == v, to: lead).tag = v
        }
        action("开始时再叫我一次", #selector(toggleAgendaStart), enabled: AgendaPrefs.enabled, on: AgendaPrefs.atStart, to: cal)
        action("做事时安静陪着，快结束提醒收尾", #selector(toggleAgendaCompany), enabled: AgendaPrefs.enabled, on: AgendaPrefs.company, to: cal)
        action("每天第一次见面说今天的安排", #selector(toggleAgendaBriefing), enabled: AgendaPrefs.enabled, on: AgendaPrefs.briefing, to: cal)
        info("询问日程时，AI 会收到相应日期的时间和标题", to: cal)
        let weather = submenu("天气", to: settings)
        if let c = WeatherPrefs.city, WeatherPrefs.hasCity {
            info("城市：\(c)" + (Weather.shared.todayLine().map { " · " + $0.replacingOccurrences(of: c + "今天", with: "") } ?? ""), to: weather)
            action("换个城市…", #selector(setWeatherCity), to: weather)
        } else {
            action("告诉她你在哪个城市…", #selector(setWeatherCity), to: weather)
        }
        action("每天第一次见面说今天的天气", #selector(toggleWeather), enabled: WeatherPrefs.hasCity, on: WeatherPrefs.on, to: weather)
        info("天气来自 Open-Meteo（免费、不用账号），只发城市的经纬度", to: weather)
        settings.addItem(.separator())
        let brainTitle: String
        switch brain.status {
        case .ready, .busy: brainTitle = "大脑（DeepSeek，已接上）…"
        case .starting: brainTitle = "大脑（正在启动）…"
        case .failed: brainTitle = "大脑（出问题了）…"
        case .locked: brainTitle = "大脑（需要钥匙串授权）…"
        case .off: brainTitle = "大脑（接上 DeepSeek）…"
        }
        action(brainTitle, #selector(openBrainSettings), symbol: "brain", to: settings)
        m.addItem(.separator())
        action("素材来源与许可…", #selector(openCredits))
        action("退出", #selector(quit))
        return m
    }

    @objc func talk() { pet?.openChat() }
    @objc func installMouth() { pet?.installMouth() }
    @objc func toggleFollowUp() {
        PetController.followUpOn.toggle()
        if !PetController.followUpOn { pet?.cancelConversation() }
    }
    @objc func toggleWeather() {
        WeatherPrefs.on.toggle()
        if WeatherPrefs.on { Weather.shared.refreshIfStale() }
    }
    @objc func setWeatherCity() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "你在哪个城市？"
        a.informativeText = "她每天第一次见到你时会说今天的天气。天气来自 Open-Meteo（免费、不用账号），只发城市的经纬度。"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        f.stringValue = WeatherPrefs.city ?? ""
        f.placeholderString = "比如：上海、杭州、北京朝阳"
        a.accessoryView = f
        a.addButton(withTitle: "好")
        a.addButton(withTitle: "取消")
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        pet?.setCity(f.stringValue)
    }
    @objc func setMouthMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mouth.Mode(rawValue: raw) else { return }
        Mouth.mode = m
        if m == .off { pet?.cancelConversation() } else { pet?.tryVoice(next: false) }
    }
    @objc func nextVoice() {
        Mouth.mix = nil
        pet?.tryVoice(next: true)
    }
    @objc func openVoiceStudio() {
        show("voice", title: "她的声音", view: VoiceStudioView())
    }
    @objc func sameVoice() { pet?.tryVoice(next: false) }
    @objc func toggleMouthCute() {
        Mouth.cute.toggle()
        pet?.tryVoice(next: false)
    }
    @objc func toggleMouthFast() {
        Mouth.fast.toggle()
        pet?.tryVoice(next: false)
    }
    @objc func listen() { pet?.voiceInput() }
    @objc func pat() { pet?.touch("head") }
    @objc func scan() { model.scan() }
    @objc func showCard() { pet?.showCard() }
    @objc func showToday() { pet?.showToday() }
    @objc func connectCalendar() { pet?.connectCalendar() }
    @objc func openInternetAccounts() {
        // System Settings → Internet Accounts, where a Google account (with 日历 on) is added.
        let u = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")
            ?? URL(fileURLWithPath: "/System/Applications/System Settings.app")
        NSWorkspace.shared.open(u)
        pet?.say("在这里点「添加账户 → Google」，登录后把「日历」打开就好～", seconds: 6, force: true)
    }
    @objc func toggleProactive() {
        BrainConfig.proactive.toggle()
        brainSettings.proactive = BrainConfig.proactive
    }

    @objc func setBreak(_ sender: NSMenuItem) { PetPrefs.breakMinutes = sender.tag }

    @objc func toggleAgenda() {
        AgendaPrefs.enabled.toggle()
        if AgendaPrefs.enabled { pet?.connectCalendar() } else { pet?.agendaTick() }
    }
    @objc func setAgendaLead(_ sender: NSMenuItem) { AgendaPrefs.lead = sender.tag }
    @objc func toggleAgendaStart() { AgendaPrefs.atStart.toggle() }
    @objc func toggleAgendaCompany() {
        AgendaPrefs.company.toggle()
        pet?.agendaTick()
    }
    @objc func toggleAgendaBriefing() { AgendaPrefs.briefing.toggle() }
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
    @objc func toggleSound() {
        SFX.on.toggle()
        if !SFX.on { pet?.cancelConversation() }
    }

    @objc func toggleRelief() {
        model.setAutoRelief(!model.autoRelief)
        sampleDisk(automatic: true)
    }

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
        model.pane = .menu
        model.loadMenu()
        model.loadProtected()
        show("menu", title: "鲸鱼娘的菜单", view: MenuView(model: model))
    }

    @objc func openDisk() {
        sampleDisk()
        let alreadyOpen = windows["menu"]?.isVisible == true && model.pane == .disk
        model.pane = .disk
        show("menu", title: "鲸鱼娘的菜单", view: MenuView(model: model))
        if !alreadyOpen { model.inspectDisk() }
    }

    @objc func openSpace() {
        openMenu()
        model.pane = .space
    }

    @objc func openMemories() { showMemories(meeting: nil) }

    private func showMemories(meeting: String?) {
        let book = MemoryBook.shared
        if windows["memory"]?.isVisible != true {
            book.reload()
            windows["memory"]?.contentViewController = NSHostingController(rootView: MemoryView(book: book))
        }
        book.showingTasks = meeting != nil
        if let meeting, book.draft.isEmpty { book.draft = "「" + meeting + "」 " }
        show("memory", title: "记忆与待办", view: MemoryView(book: book))
    }

    @objc func undoBatch(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? StomachEntry { model.spit(entry, batch: true) }
    }

    @objc func openReview() {
        showReview(automatic: false)
    }

    private func showReview(automatic: Bool) {
        model.reviewPending = false
        if windows["review"]?.isVisible != true {
            model.reviewPicks = []
        }
        let view = ReliefReviewView(model: model) { [weak self] in
            self?.model.reviewPicks = []
            self?.windows["review"]?.close()
        }
        show("review", title: "鲸鱼娘 · 待确认", view: view, activate: !automatic)
    }

    @objc func openStomach() {
        model.loadStomach()
        show("stomach", title: "胃里", view: StomachView(model: model))
    }

    @objc func openCredits() {
        show("credits", title: "鲸鱼娘素材：来源与许可", view: CreditsView())
    }

    private func show<V: View>(_ key: String, title: String, view: V, activate: Bool = true) {
        let window: NSWindow
        if let existing = windows[key] {
            window = existing
        } else {
            window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = title
            window.isReleasedWhenClosed = false
            window.center()
            windows[key] = window
        }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    // MARK: debug channel
    // Only active while ~/.dustkeeper-pet/debug exists. Each line of
    // debug/cmd is "<command> <argument>"; "snapshot <name>" writes PNGs of
    // the pet, the bubble, the card and any open window next to it.

    private var debugDir: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dustkeeper-pet/debug") }

    private func updateDebugTimer() {
        let watching = FileManager.default.fileExists(atPath: debugDir.path)
        let interval: TimeInterval = watching ? 1 : 15
        guard debugTimer?.timeInterval != interval else { return }
        debugTimer?.invalidate()
        debugTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.updateDebugTimer()
            self?.pollDebug()
        }
        debugTimer?.tolerance = watching ? 0.2 : 2
    }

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
        case "disk": openDisk()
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
        case "speakable":
            try? (Mouth.speakable(arg) + "\n").write(to: debugDir.appendingPathComponent("speakable.txt"), atomically: true, encoding: .utf8)
        case "mouthsay": Mouth.shared.say(arg, anyway: true)
        case "city": pet?.setCity(arg)
        case "weatherprobe":
            // Finds the city and its weather without remembering it.
            let out = debugDir.appendingPathComponent("weatherprobe.txt")
            Weather.shared.probe(arg) { t in
                try? "\(arg): \(t ?? "failed")\nspoken=\(Mouth.speakable(t ?? ""))\n".write(to: out, atomically: true, encoding: .utf8)
            }
        case "readlink":
            if let u = URL(string: arg) { pet?.readLink(u) }
        case "weather":
            let out = debugDir.appendingPathComponent("weather.txt")
            Weather.shared.refresh { t in
                try? "city=\(WeatherPrefs.city ?? "-") lat=\(WeatherPrefs.lat) lon=\(WeatherPrefs.lon)\n\(t ?? "failed")\nspoken=\(Mouth.speakable(t ?? ""))\n".write(to: out, atomically: true, encoding: .utf8)
            }
        case "mouthcheck":
            // Round trip: her voice → her ears. Shows whether what she says can be understood.
            let out = debugDir.appendingPathComponent("mouthcheck.txt")
            let t0 = Date()
            Mouth.shared.render16k(arg) { samples in
                guard let samples = samples else {
                    try? "no audio (installed=\(Mouth.shared.installed))\n".write(to: out, atomically: true, encoding: .utf8)
                    return
                }
                let synth = Date().timeIntervalSince(t0)
                Ears.shared.transcribe(samples) { heard in
                    let txt = "voice=\(Mouth.voice) seconds=\(String(format: "%.2f", Double(samples.count) / 16_000)) synth=\(String(format: "%.2f", synth))\nsaid=\(Mouth.speakable(arg))\nheard=\(heard ?? "-")\n"
                    try? txt.write(to: out, atomically: true, encoding: .utf8)
                }
            }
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
                frames["clickThrough"] = p.window.ignoresMouseEvents ? "ignores" : "interactive"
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
            frames["visibleWindows"] = NSApp.windows.filter(\.isVisible).map {
                "\(type(of: $0)) frame=\(NSStringFromRect($0.frame)) ignores=\($0.ignoresMouseEvents)"
            }.joined(separator: " | ")
            if let d = try? JSONSerialization.data(withJSONObject: frames, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: debugDir.appendingPathComponent("\(name)-frames.json"))
            }
        default: pet?.debug(cmd, arg)
        }
    }
}
