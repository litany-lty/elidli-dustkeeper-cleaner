import AppKit
import ServiceManagement
import SwiftUI

/// Device preferences shared by the menu, the pet and the agent settings.
@propertyWrapper struct PetPreference<Value> {
    private let key:String
    private let fallback:Value
    init(wrappedValue:Value,_ key:String) {
        self.key=key
        fallback=wrappedValue
    }
    var wrappedValue:Value {
        get { UserDefaults.standard.object(forKey:key) as? Value ?? fallback }
        nonmutating set { UserDefaults.standard.set(newValue,forKey:key) }
    }
}

/// Sound on or off. Her sounds are made by Voice (no system beeps).
enum SFX {
    // A session-only interruption must not change the saved sound preference.
    static var quietUntil=Date.distantPast
    static var meeting:Bool {Date() < quietUntil}
    @PetPreference("sound") static var on = true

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

    @PetPreference("pet.breakMinutes") static var breakMinutes = 90

    @PetPreference("fallToGround") static var fallToGround = true

    @PetPreference("pet.makeWay") static var makeWay = true
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model = AppModel()
    private var cleanupCoach:CleanupCoach{model.cleanupCoach}
    let brain = Brain(session:.live)
    let brainSettings = BrainSettings()
    var pet: PetController?
    var statusItem: NSStatusItem!
    var tickTimer: Timer?
    private var diskTimer: Timer?
    #if CLOSEOUT_TESTS
    private var debugTimer:Timer?
    #endif
    enum Page:String,CaseIterable {
        case menu = "鲸鱼娘的菜单"
        case resources = "鲸鱼娘 · 资源体检"
        case goalMode = "鲸鱼娘 · 目标模式"
        case spaceReview = "鲸鱼娘 · 智能复核"
        case spaceCare = "鲸鱼娘 · 空间管家"
        case diary = "鲸鱼娘的日记"
        case brain = "鲸鱼娘的大脑"
        case voice = "她的声音"
        case cleanupHome = "鲸鱼娘 · 清理空间"
        case memory = "记忆与待办"
        case review = "鲸鱼娘 · 待确认"
        case guide = "鲸鱼娘 · 1.0 预览版"
        case policies = "鲸鱼娘 · 自动清理与观察"
        case pantry = "鲸鱼娘 · 食物图鉴"
        case closeout = "鲸鱼娘 · 任务收尾"
        case stomach = "胃里"
        case credits = "鲸鱼娘 · 代码与素材许可"
        // These editors have view-owned drafts or unfinished review sessions.
        var keepsDraft:Bool {
            switch self {
            case .menu,.brain,.voice,.goalMode,.cleanupHome,.stomach:return true
            default:return false
            }
        }
    }
    private(set) var windows=[Page:NSWindow]()
    private var frames=[Page:NSRect]()
    /// Say hello once the brain is up (after you saved a key).
    private var greetWhenBrainReady = false

    @PetPreference("showPet") private var showPet = true

    // Finder and Spotlight are a reliable route when the pet is tucked
    // behind the screen edge. Reopening never queues a disk inspection.
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool{
        if model.canAct {talk()}
        else if let window=windows[.goalMode] {window.makeKeyAndOrderFront(nil)}
        return true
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
        model.onOpenProtection = { [weak self] in
            guard let self else {return}
            self.model.pane = .protected
            self.model.loadProtected()
            self.show(.menu,MenuView(model:self.model))
        }
        model.onOpenStomach = { [weak self] in self?.openStomach() }
        model.onSpaceReview = { [weak self] in self?.openSpaceReview() }
        model.onBackgroundInspection = { [weak self] in self?.backgroundInspection() }
        model.onRecoveryPreview = { [weak self] focus in
            self?.showStomach(focus)
        }
        model.onCreatorInventory = { [weak self] scope in
            guard let self, self.model.canAct else {return}
            self.model.diskCriteria=DiskQuery()
            self.model.disk.picks=[]
            self.model.diskFilter=scope
            self.openDisk()
        }
        model.resources.permitsExit = { [weak self] row,reading in
            guard let m=self?.model else{return false}
            guard !m.closeout.keeps(row.id) else{return false}
            return m.objectives.allowsExit(row,sample:reading)
        }
        model.onCloseout = { [weak self] in self?.openCloseout() }
        model.resources.onExitSent = { [weak self] row in self?.model.closeout.afterExit(row) }
        model.closeout.onNotice = { [weak self] count in
            guard let self, self.model.canAct,let pet=self.pet,pet.isShown,!pet.focusing,!SFX.meeting else{return false}
            pet.say("有 \(count) 项资源需要你核对。打开「任务收尾」看看吧。",voice:.never)
            return true
        }
        model.closeout.start(model)
        model.onResources = { [weak self] section in
            guard let self else{return}
            self.show(.resources,ResourceCenter(model:self.model).withAgent(self.model,.memory))
            if let panel=self.windows[.resources]{self.model.resources.open(panel,section:section)}
        }
        model.onGoal = { [weak self] goal,scan in
            guard let self else{return}
            self.model.objectives.simple = !scan
            self.model.objectives.page = scan ? 1:0
            let making=self.windows[.goalMode]==nil
            self.show(.goalMode,GoalModeView(model:self.model))
            if making,let window=self.windows[.goalMode]{
                let viewport=window.screen?.visibleFrame.size ?? NSSize(width:900,height:802)
                window.setContentSize(NSSize(width:min(790,max(715,viewport.width-68)),height:min(680,max(410,viewport.height-104))))
                window.center()
            }
            if let window=self.windows[.goalMode]{self.model.resources.observeGoal(window)}
            if scan && self.model.canAct {self.model.inspectGoal(goal)}
        }
        model.onCare = { [weak self] request, refresh in self?.showCare(request,refresh:refresh) }
        model.onShowReview = { [weak self] in
            guard let self else {return}
            self.show(.spaceReview,SpaceReviewView(model:self.model))
        }
        model.onShowCare = { [weak self] in
            guard let self else { return }
            self.show(.spaceCare,SpaceCareView(model:self.model))
        }
        model.onCareDetail = { [weak self] scope, focus in
            guard let self, let report = self.model.care.plan?.report, self.model.canAct else { return }
            self.model.evidenceFilter = focus
            self.model.reviewFocus = scope
            self.model.spaceReview = report
            self.model.spaceReviewError = nil
            self.show(.spaceReview,SpaceReviewView(model:self.model))
        }
        model.onReviewNeeded = { [weak self] in self?.showReview(automatic: true) }
        model.growth.monitor.start()
        sampleDisk()
        diskTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.sampleDisk(automatic: true)
        }
        diskTimer?.tolerance = 3
        model.refreshAll { [weak self] in self?.sampleDisk(automatic: true) }
        brain.resumeIfApproved(enabled:BrainConfig.enabled,build:BrainConfig.build,
            approved:BrainConfig.autoBuild,afterUpgrade:CommandLine.arguments.contains("--resume-after-upgrade"))

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.pet?.restorePin()
        }

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object:nil,queue:.main){[weak self] _ in
            self?.model.growth.monitor.sleep()
            self?.model.closeout.revoke()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.model.growth.monitor.wake()
            self?.model.keeper.discontinuity(Date())
            self?.model.closeout.revoke()
            self?.sampleDisk(automatic: true)
            self?.pet?.systemWoke()
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.model.tick() }
        }

        if !CommandLine.arguments.contains("--resume-after-upgrade") {
            if showPet && UserDefaults.standard.object(forKey:"welcomed") == nil {
                talk()
                UserDefaults.standard.set(true,forKey:"welcomed")
            } else {
                pet?.greetOnLaunch()
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.model.tick() }
            }
        }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in self?.model.tick() }
        #if CLOSEOUT_TESTS
        if let home=ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
           home.hasPrefix("/private/tmp/whale-"),ProcessInfo.processInfo.environment["WHALE_ISOLATED_DEBUG"]=="1",
           URL(fileURLWithPath:home).resolvingSymlinksInPath()==URL(fileURLWithPath:NSHomeDirectory()).resolvingSymlinksInPath(){
            updateDebugTimer()
        }
        #endif
        tickTimer?.tolerance = 60
        if CommandLine.arguments.contains("--open-closeout") {openCloseout()}
        if CommandLine.arguments.contains("--open-brain-settings") {
            openBrainSettings()
        }
    }

    private func sampleDisk(automatic: Bool = false) {
        guard let reading = DiskReading.current() else {
            model.stopKeeper("可用空间读数中断，自动守护已停止。")
            return
        }
        model.diskPulse.record(reading)
        let ram=MemoryReading.current(disk:reading)
        model.resources.record(ram)
        model.resources.check(reading)
        model.objectives.sample(reading,model:model)
        if ram.elevated || model.releaseOwnIdleAudio {
            Ears.releaseIdleModel()
            Mouth.releaseIdleModel()
        }
        if automatic {
            model.watchGoal(reading)
            model.checkForRelief()
            model.checkCarePressure(reading, visible:windows[.spaceCare]?.isVisible == true)
        }
        updateStatusItem()
    }

    func applicationWillTerminate(_ n: Notification) {
        model.growth.monitor.shutdown()
        diskTimer?.invalidate()
        model.stopKeeper("鲸鱼娘退出，自动守护已停止。")
        model.stopGoalWork()
        model.stopCaches()
        model.closeout.stop()
        model.resources.close()
        pet?.teardown()
        model.objectives.invalidate()
        brain.shutdown()
        Life.shared.save()
    }

    private func makePet() {
        pet?.teardown()
        pet = PetController(model: model)
        model.pet = pet
        pet?.attach(brain: brain)
        pet?.menuProvider = { [weak self] in self?.buildMenu(forPet: true) ?? NSMenu() }
        pet?.onFocusUpdate = { [weak self] in self?.updateStatusItem() }
        pet?.onOpenMenu = { [weak self] filter, reuse in self?.reviewFiles(filter, reuseRecent: reuse) }
        model.onCoachBrain = { [weak self] in self?.openBrainSettings() }
        pet?.onWorkspace = { [weak self] page in self?.preview(page) }
        pet?.onOpenCoach = { [weak self] in self?.openCoach() }
        pet?.onOpenDisk = { [weak self] filter in
            self?.model.disk.picks = []
            self?.model.diskFilter = filter
            self?.openDisk()
        }
        pet?.onMeetingTask = { [weak self] meeting in self?.showMemories(meeting: meeting) }
        pet?.startAgenda()
        if showPet { pet?.show() }
        pet?.refresh()
        updateStatusItem()
    }

    // MARK: brain

    private func wireBrain() {
        brain.onStatus = { [weak self] st in
            self?.pet?.refreshBrainLabel()
            guard let self = self else { return }
            if st == .locked || st == .keyTimeout || st == .missing {
                // A refusal or a missing item is never retried at the next launch.
                if BrainConfig.autoConnect { BrainConfig.autoConnect=false }
            }
            if self.brain.storage != nil, !BrainConfig.enabled {BrainConfig.enabled=true}
            self.brainSettings.refresh(brain: self.brain)
            if st == .ready, self.greetWhenBrainReady {
                self.greetWhenBrainReady = false
                self.pet?.brainConnected()
            }
        }
        brainSettings.onConnect = { [weak self] in
            guard let self,!self.brainSettings.savingKey,self.brainSettings.needsAccess else{return}
            self.brain.connectSaved()
        }
        brainSettings.onDisconnect = { [weak self] in
            guard let self,!self.brainSettings.savingKey else{return}
            self.greetWhenBrainReady=false
            self.brainSettings.savedLocally=false
            BrainConfig.autoConnect=false
            BrainConfig.enabled=false
            self.model.objectives.invalidate()
            self.model.personal.forgetAnalysis()
            self.brain.stop()
            self.brainSettings.refresh(brain:self.brain)
        }
        brainSettings.onUseOnce = { [weak self] key in
            guard let self,self.brainSettings.needsAccess,!self.brainSettings.savingKey,
                  BrainConfig.acceptsInput(key) else{return}
            self.model.objectives.invalidate()
            BrainConfig.autoConnect=false
            BrainConfig.enabled=true
            BrainConfig.manualUncapped=false
            self.model.personal.forgetAnalysis()
            self.brain.connectInput(key,save:false)
            self.brainSettings.refresh(brain:self.brain)
        }
        brainSettings.onSave = { [weak self] key in
            guard let self,self.brainSettings.needsAccess,!self.brainSettings.savingKey,
                  BrainConfig.acceptsInput(key) else{return}
            self.brainSettings.savingKey=true
            DispatchQueue.global(qos:.userInitiated).async{
                let saved=BrainConfig.saveKey(key)
                DispatchQueue.main.async{[weak self] in
                    guard let self else{return}
                    self.brainSettings.savingKey=false
                    guard saved else{
                        self.model.alert("没有保存密钥","请检查本机安全隔区可用性和凭据目录权限。不会写入明文或覆盖损坏的文件。可先用「仅本次连接」。")
                        return
                    }
                    self.model.objectives.invalidate()
                    self.model.personal.savedForAnalysis(key)
                    self.brainSettings.hasFile=true
                    self.brainSettings.savedLocally=true
                    // Saving is local. The user separately decides whether
                    // to start chat and whether chat may reconnect on launch.
                    self.brainSettings.refresh(brain:self.brain)
                }
            }
        }
        brainSettings.onRemove = { [weak self] in
            guard let self,!self.brainSettings.savingKey,self.brainSettings.hasFile else{return}
            let prompt = NSAlert(review: "移除本机的 DeepSeek 加密文件？",
                action: "移除密钥", risk: .destructive)
            prompt.informativeText="只移除鲸鱼娘保存的加密文件，同时断开聊天和分析。要重新使用需再填一次。旧版钥匙串条目不受影响。"
            guard prompt.confirmed(),!self.brainSettings.savingKey else{return}
            self.brainSettings.savingKey=true
            DispatchQueue.global(qos:.userInitiated).async{
                let removed=BrainConfig.deleteKey()
                DispatchQueue.main.async{[weak self] in
                    guard let self else{return}
                    self.brainSettings.savingKey=false
                    guard removed else{
                        self.model.alert("密钥没有移除","没有通过文件检查。请检查凭据目录权限。")
                        return
                    }
                    self.brainSettings.hasFile=false
                    self.brainSettings.savedLocally=false
                    self.model.personal.forgetAnalysis()
                    BrainConfig.manualUncapped=false
                    BrainConfig.autoConnect=false
                    BrainConfig.enabled=false
                    self.greetWhenBrainReady=false
                    self.brain.stop()
                    self.model.objectives.invalidate()
                    self.brainSettings.refresh(brain:self.brain)
                }
            }
        }
        brainSettings.onTry = { [weak self] in
            guard let self = self else { return }
            guard self.brain.isReady else {
                self.brainSettings.refresh(brain: self.brain)
                self.pet?.say("我的大脑还没接上……", seconds: 3)
                return
            }
            self.pet?.writeNow()
            self.brain.ask("【事件】主人刚在设置里点了「让她说句话试试」，跟主人打个招呼吧。",userRequested:true)
        }
    }

    @objc func openDiary() {
        // Fresh each time: she may have written since.
        windows[.diary]?.close()
        show(.diary,DiaryView(entries: Diary.entries()) {
            try? FileManager.default.createDirectory(at: Diary.dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(Diary.dir)
        })
    }

    @objc func openBrainSettings() {
        brainSettings.hasFile=LocalCredential.current.exists
        brainSettings.refresh(brain: brain)
        show(.brain,BrainSettingsView(s: brainSettings))
    }

    private var statusUpdatePending = false

    func menuWillOpen(_ menu: NSMenu) {
        pet?.menuOpen = true
        pet?.card.panel.orderOut(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        pet?.menuOpen = false
        if menu === statusItem?.menu { pet?.updateClickThrough() }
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
        let countdown = pet?.focusCountdown.map { " \($0)" } ?? ""
        if let free=model.diskFree, free<model.reserveBytes, !model.diskPulse.pressure.needsAttention {
            statusItem.button?.title=" ⚠︎ "+Fmt.bytes(free)+countdown
            statusItem.button?.toolTip="低于预留目标 "+Fmt.bytes(model.reserveBytes)+" · 只提醒"
        } else if let free = model.diskFree, model.diskPulse.pressure != .normal {
            statusItem.button?.title = " ⚠︎ \(Fmt.bytes(free))" + countdown
            statusItem.button?.toolTip = "\(model.diskPulse.pressure.label) · 清理空间 → 智能扫描"
        } else if !countdown.isEmpty {
            statusItem.button?.title = countdown
            statusItem.button?.toolTip = "专注剩余" + countdown
        } else {
            statusItem.button?.title = meals > 0 ? " \(meals)" : ""
            statusItem.button?.toolTip = model.diskFree.map { "鲸鱼娘 · 磁盘可用 \(Fmt.bytes($0))" }
        }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        menu.removeAllItems()
        for item in buildMenu(forPet: false).items {
            item.menu?.removeItem(item)
            menu.addItem(item)
        }
    }

    func buildMenu(forPet: Bool) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        if forPet { m.delegate = self }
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
            let sub = NSMenu(title: t)
            sub.autoenablesItems = false
            i.submenu = sub
            i.isEnabled = true
            (menu ?? m).addItem(i)
            return sub
        }

        action("告诉鲸鱼娘…",#selector(talk),symbol:"bubble.left")
        let pending=model.closeout.pending
        let tools=submenu("工具",symbol:"wrench.and.screwdriver")
        action("清理空间…",#selector(openCoach),symbol:"sparkles",to:tools)
        action(pending>0 ? "任务收尾 · \(pending) 项待核对…":"任务收尾…",#selector(openCloseout),symbol:"checklist",to:pending>0 ? m:tools)
        action(SpaceSteps.menuTitle(hasChoice:!model.selected.isEmpty),#selector(findFood),enabled:model.canAct,symbol:"fork.knife",to:tools)
        action("胃里与恢复…",#selector(openStomach),symbol:"takeoutbag.and.cup.and.straw",to:tools)
        let play = submenu("陪伴", symbol:"heart")
        action("语音聊天",#selector(listen),symbol:"mic",to:play)
        action("猜拳", #selector(playWithPet(_:)),symbol:"hand.raised",to:play).representedObject = CompanionRequest.play
        let focusing = pet?.focusing == true
        action(pet?.focusCountdown.map { "结束专注（\($0)）" } ?? "陪我专注 25 分钟",#selector(playWithPet(_:)),symbol:"timer",to:play)
            .representedObject = focusing ? CompanionRequest.endFocus : CompanionRequest.focus(25)
        play.addItem(.separator())
        action("今天的日程…", #selector(showToday),symbol:"calendar",to:play)
        action("记忆与待办…", #selector(openMemories),symbol:"checklist",to:play)
        action("她的日记…", #selector(openDiary),symbol:"book.closed",to:play)
        action("相伴第 \(life.daysTogether) 天…", #selector(showCard),symbol:"heart.text.square",to:play)
        action("食物图鉴…", #selector(openTasting), symbol: "book", to: play)
        let settings = submenu("设置", symbol: "gearshape")
        let pinned = pet?.isPinned == true
        action(pinned ? "解除固定" : "固定在这里",#selector(togglePin),symbol:pinned ? "pin.slash":"pin",to:settings)
        action(showPet ? "隐藏鲸鱼娘":"显示鲸鱼娘", #selector(togglePet),to:settings)
        let sizes = submenu("大小", to: settings)
        for (name, v) in [("小", 96), ("中", 128), ("大", 160)] {
            action(name, #selector(setSize(_:)), on: Int(PetPrefs.size) == v, to: sizes).tag = v
        }
        let mouth = submenu("声音与语音", to: settings)
        action("声音",#selector(toggleSound),on:SFX.on,to:mouth)
        action("接着听 3 秒",#selector(toggleFollowUp),on:PetController.followUpOn,to:mouth)
        mouth.addItem(.separator())
        if !Mouth.available {
            info("这次构建没带上语音合成", to: mouth)
        } else if Mouth.shared.installer.downloading {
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
            action("调声音 · 当前\(now)…", #selector(openVoiceStudio), to: mouth)
            action("声音软萌一点", #selector(toggleMouthCute), on: Mouth.cute, to: mouth)
            info("本机合成，不上传。轻点她就停。", to: mouth)
        }
        action("松手后落下", #selector(toggleFall), on: PetPrefs.fallToGround, to: settings)
        action("挡住按钮时让开", #selector(toggleMakeWay), on: PetPrefs.makeWay, to: settings)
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
        info("问日程时，AI 会收到相关日期的时间和标题", to: cal)
        let weather = submenu("天气", to: settings)
        if let c = WeatherPrefs.city, WeatherPrefs.hasCity {
            info("城市：\(c)" + (Weather.shared.todayLine().map { " · " + $0.replacingOccurrences(of: c + "今天", with: "") } ?? ""), to: weather)
            action("换个城市…", #selector(setWeatherCity), to: weather)
        } else {
            action("告诉她你在哪个城市…", #selector(setWeatherCity), to: weather)
        }
        action("每天第一次见面说今天的天气", #selector(toggleWeather), enabled: WeatherPrefs.hasCity, on: WeatherPrefs.on, to: weather)
        info("只向 Open-Meteo 发送城市经纬度", to: weather)
        settings.addItem(.separator())
        let brainTitle: String
        switch brain.status {
        case .ready, .busy: brainTitle = "大脑 · 已连接 DeepSeek…"
        case .starting: brainTitle = "大脑 · 正在连接…"
        case .failed: brainTitle = "大脑 · 连接失败…"
        case .off,.missing,.locked,.keyTimeout: brainTitle = "大脑 · 仅本机…"
        }
        action(brainTitle, #selector(openBrainSettings), symbol: "brain", to: settings)
        settings.addItem(.separator())
        action("使用指南…", #selector(openGuide), symbol:"book",to:settings)
        action("代码与素材许可…", #selector(openCredits), to:settings)
        action("退出", #selector(quit),symbol:"power")
        return m
    }

    @objc func talk() {
        if !showPet { togglePet() }
        pet?.openChat()
    }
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
        show(.voice,VoiceStudioView())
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
    @objc func listen() {
        if !showPet { togglePet() }
        pet?.voiceInput()
    }
    @objc func pat() {
        if !showPet { togglePet() }
        pet?.touch("head")
    }
    @objc func playWithPet(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? CompanionRequest else { return }
        if !showPet { togglePet() }
        pet?.handle(request)
    }
    @objc func togglePin() {
        guard let pet else { return }
        pet.setPinned(!pet.isPinned)
    }
    @objc func scan() { reviewFiles(.recommended) }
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
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply{
        if model.personal.applying {
            model.alert("正在处理已确认的文件","请等本批结束后再退出。")
            return .terminateCancel
        }
        return .terminateNow
    }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func findFood() {
        guard model.canAct else{return}
        if !model.selected.isEmpty {pet?.endPlay();showCoachDraft(.menu);return}
        reviewFiles(.recommended, reuseRecent:true)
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
    @objc func toggleMakeWay() {
        PetPrefs.makeWay.toggle()
        pet?.makeWay = PetPrefs.makeWay
    }
    @objc func toggleSound() {
        SFX.on.toggle()
        if !SFX.on { pet?.cancelConversation() }
    }

    @objc func toggleRelief() { model.toggleCleanup(.pressure) }
    @objc func toggleArchiveWatch() { model.toggleArchiveWatch() }
    @objc func toggleUpdateObservation() { model.toggleUpdateObservation() }
    @objc func toggleWebObservation() { model.toggleWebObservation() }
    @objc func toggleWeb() { model.toggleCleanup(.web) }
    @objc func toggleArchives() { model.toggleCleanup(.archives) }
    @objc func toggleRenewable() { model.toggleCleanup(.renewable) }
    @objc func toggleSnacks() { model.toggleCleanup(.daily) }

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
        if windows[.menu]?.isVisible != true {
            model.selected = []
            model.coachSource=nil
            model.foodFilter = .all
        }
        model.pane = .menu
        model.loadMenu()
        model.loadProtected()
        show(.menu,MenuView(model: model))
    }

    private func reviewFiles(_ filter: FoodFilter, reuseRecent: Bool = false, source:CoachSource?=nil) {
        guard model.canAct else {
            pet?.say("我还在核对文件，等这一轮结束再叫我吧。", force: true, voice: .reply)
            return
        }
        pet?.endPlay()
        if !model.selected.isEmpty{showCoachDraft(.menu);return}
        model.foodFilter = filter
        model.coachSource=source
        model.pane = .menu
        show(.menu,MenuView(model: model))
        if reuseRecent, let menu = model.menu, menu.isRecent(at: Date()) {
            if source==nil{pet?.reviewed(menu, filter: filter)}
        } else {
            model.selected = []
            model.scan(review: filter)
        }
        model.loadProtected()
    }

    private func preview(_ page:WorkspaceRequest){
        guard page.open,page.allowed(model) else{return}
        if let choice=page.suggestion {
            guard choice.live(model),choice.work.phase == .preview else{return}
        }
        model.recommendation=page.suggestion
        if let observer=proposalClose {NotificationCenter.default.removeObserver(observer);proposalClose=nil}
        switch page.topic {
        case .tasks:
            openCloseout()
            if let choice=page.suggestion,let id=choice.focus {
                model.closeout.tab=choice.work.target.effect == .observe ? 0:1
                model.closeout.selection=id
            }
        case .memory:model.onResources?(0)
        case .policies:openPolicies()
        case .restore:openStomach()
        case .inventory:
            if let scope=page.scope {
                model.diskCriteria=DiskQuery()
                model.diskFilter=scope
                openDisk()
            }
        case .goal:
            let goal=page.draft
            if goal.hasAmounts{_=model.objectives.present(goal,model:model){_ in}}else{openGoal()}
        case .growth,.works,.archive:
            model.workspacePage=page
            openCoach()
        case .overview:model.onResources?(1)
        case .cleanup:openCoach()
        }
        guard let choice=page.suggestion else{return}
        let key:[WorkTopic:Page]=[.tasks:.closeout,.memory:.resources,.restore:.stomach,.cleanup:.cleanupHome,.archive:.cleanupHome]
        guard let panel=key[page.topic].flatMap({windows[$0]}) else{model.recommendation=nil;return}
        let id=choice.work.id
        proposalClose=NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:panel,queue:.main){ [weak self] _ in
            if self?.model.recommendation?.work.id==id {self?.model.recommendation=nil}
        }
    }
    private var proposalClose:NSObjectProtocol?

    @objc private func openCoach() {
        pet?.endPlay()
        let key=Page.cleanupHome
        let creating=windows[key]==nil
        let home=CleanupHome(model:model,guide:cleanupCoach){ [weak self] route in
            guard let self else{return}
            switch route {
            case .overview:
                if self.model.disk.picks.isEmpty {self.openDisk()}
                else {self.showCoachDraft(.disk)}
            case .files:
                if !self.model.selected.isEmpty {self.showCoachDraft(.menu)}
                else {self.openFileReview()}
            case .source(let folder):
                guard self.model.coachResume==nil,folder.priority>0,
                      self.cleanupCoach.rows(in:self.model,at:Date()).contains(folder) else{return}
                self.reviewFiles(folder.kind=="cache" ? .cache:.development,reuseRecent:true,source:folder)
            case .goal:self.openGoal()
            case .resources:self.openResources()
            case .policies:self.openPolicies()
            case .review:self.showReview(automatic:false,preserve:true)
            case .care:
                if !self.model.care.picks.isEmpty {self.model.onShowCare?()}else{self.openCare()}
            case .protection:self.model.onOpenProtection?()
            case .stomach:self.openStomach()
            case .brain:self.openBrainSettings()

            }
        }
        show(.cleanupHome,home.withAgent(model,.cleanup))
        if let window=windows[key],creating {
            window.identifier=NSUserInterfaceItemIdentifier("whale-cleanup-home")
            window.setContentSize(NSSize(width:690,height:min(636,max(375,(window.screen?.visibleFrame.height ?? 768)-108))))
            window.center()
            NotificationCenter.default.addObserver(self, selector:#selector(cleanupClosed(_:)), name:NSWindow.willCloseNotification, object:window)
        }
        if !creating,model.workspacePage==nil {cleanupCoach.enter(model)}
    }
    private func showCoachDraft(_ pane: CleanerPane){
        model.pane = pane
        show(.menu,MenuView(model:model))
    }
    @objc private func cleanupClosed(_ note:Notification) {cleanupCoach.leave(model)}

    @objc func openOverview() {
        model.diskCriteria = DiskQuery()
        model.diskFilter = .all
        model.disk.picks.removeAll()
        openDisk()
    }

    @objc func openFileReview() { reviewFiles(.all,reuseRecent:true) }

    @objc func openDisk() {
        pet?.endPlay()
        sampleDisk()
        let alreadyOpen = windows[.menu]?.isVisible == true && model.pane == .disk
        if !alreadyOpen {
            model.disk.picks.removeAll()
            if model.disk.report?.workspace != nil && model.disk.phase == .idle {model.disk.report=nil}
        }
        model.pane = .disk
        show(.menu,MenuView(model: model))
        if model.diskFilter == .duplicates && model.disk.report?.models_checked != true {model.inspectDisk(force:true,workspace:model.disk.report?.workspace)}
        else if !alreadyOpen || model.disk.error != nil || model.disk.report?.valid(at:Date(),for:300) == false { model.inspectDisk() }
    }

    @objc func openSpace() {
        openMenu()
        model.pane = .space
    }

    @objc func openMemories() { showMemories(meeting: nil) }

    private func showMemories(meeting: String?) {
        let book = MemoryBook.shared
        if windows[.memory]?.isVisible != true {
            book.reload()
        }
        book.showingTasks = meeting != nil
        if let meeting, book.draft.isEmpty { book.draft = "「" + meeting + "」 " }
        show(.memory,MemoryView(book: book))
    }

    @objc func undoBatch(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? StomachEntry { model.spit(entry, batch: true) }
    }

    @objc func openReview() {
        showReview(automatic: false)
    }

    private func showReview(automatic: Bool,preserve:Bool=false) {
        model.reviewPending = false
        if !preserve && windows[.review]?.isVisible != true {
            model.reviewPicks = []
        }
        let view = ReliefReviewView(model: model) { [weak self] in
            self?.model.reviewPicks = []
            self?.windows[.review]?.close()
        }
        show(.review,view, activate: !automatic)
    }

    @objc private func openGuide() {
        let view = FirstMeet(inspect:{ [weak self] in
            guard let self else {return}
            guard self.model.canAct else {
                self.model.alert("正在处理其他任务","等当前任务完成后，可从这里重新发起只读检查。")
                return
            }
            self.windows[.guide]?.close()
            self.showCare(CareRequest(goal:.explore,readOnly:true),refresh:true)
        }, openGoals:{ [weak self] in
            guard let self else{return}
            self.windows[.guide]?.close()
            self.model.onGoal?(nil,false)
        }, close:{ [weak self] in self?.windows[.guide]?.close() })
        show(.guide,view)
        windows[.guide]?.styleMask.remove(.resizable)
    }

    @objc private func openPolicies() {
        show(.policies,PantryPolicies(model:model,watch:{[weak self] in self?.toggleCareWatch()},restore:{[weak self] in self?.openStomach()}))
    }

    @objc private func openTasting() {
        show(.pantry,TastingRoom(close:{[weak self] in self?.windows[.pantry]?.close()}))
        windows[.pantry]?.styleMask.remove(.resizable)
    }

    @objc private func openCloseout(){
        let fresh=windows[.closeout]==nil && frames[.closeout]==nil
        show(.closeout,CloseoutView(model:model).withAgent(model,.tasks))
        if let w=windows[.closeout] {
            if fresh {
                let room=w.screen?.visibleFrame.size ?? NSSize(width:1024,height:740)
                w.setContentSize(NSSize(width:min(920,max(740,room.width-60)),height:min(650,max(504,room.height-76))))
                w.center()
            }
            model.closeout.open(w)
        }
    }
    @objc private func openResources() {model.onResources?(0)}
    @objc private func openGoal() { model.onGoal?(nil,false) }

    @objc private func openCare() {
        if windows[.spaceCare]?.isVisible == true, model.canAct, model.care.request.readOnly {
            if !model.care.prepareForReview(at:Date()) {
                showCare(CareRequest(goal:model.care.request.goal),refresh:true)
                return
            }
        }
        if windows[.spaceCare]?.isVisible == true || model.care.phase != .idle {
            show(.spaceCare,SpaceCareView(model:model))
        } else {
            showCare(CareRequest(goal:.explore),refresh:false)
        }
    }

    private func showCare(_ request: CareRequest, refresh: Bool) {
        show(.spaceCare,SpaceCareView(model:model))
        model.startCare(request,refresh:refresh)
    }

    @objc private func toggleCareWatch() {
        if model.careWatching {
            model.careWatching = false
            model.careSchedule = CareSchedule()
            return
        }
        let dialog = NSAlert(review: "空间持续偏低时，提前准备一份方案？",
            action: "开启只读巡检")
        dialog.informativeText = "仅在本机核对缓存、暂存、临时目录、进程占用和文件副本。可能通过索引读取文稿目录里的同大小视频。通常每 6 小时最多检查一次，空间骤减时可提前。此开关不会授权暂存或删除。"
        if dialog.confirmed() { model.careWatching = true }
    }

    @objc func openSpaceReview() {
        show(.spaceReview,SpaceReviewView(model: model))
        model.reviewLocalSpace()
    }

    @objc func openStomach() { showStomach(nil) }
    private func showStomach(_ focus:EvidenceFilter?) {
        model.recoveryFilter=focus
        if focus?.ids.isSubset(of:Set(model.stomach.map(\.id))) != true { model.loadStomach() }
        show(.stomach,StomachView(model: model).withAgent(model,.restore))
    }

    @objc func openCredits() {
        show(.credits,CreditsView())
    }

    func backgroundInspection() {
        guard model.inspectionTask != nil else{return}
        if model.disk.phase == .scanning {windows[.menu]?.orderOut(nil)}
        else if model.spaceChecking {windows[.spaceReview]?.close()}
        else if model.care.phase == .checking || model.care.phase == .checkingAgain {windows[.spaceCare]?.close()}
    }

    // Model-owned scans outlive their viewers. Only a window with an editable
    // draft needs to keep its SwiftUI hierarchy after a close.
    func windowWillClose(_ event:Notification) {
        guard let panel=event.object as? NSWindow,let key=windows.first(where:{$0.value===panel})?.key,
              !key.keepsDraft else{return}
        frames[key]=panel.frame
        windows[key]=nil
    }
    func prepareWindow<V:View>(_ key:Page,_ view:V)->NSWindow {
        if let existing=windows[key]{return existing}
        let window=NSWindow(contentViewController:NSHostingController(rootView:view))
        window.title=key.rawValue
        window.isReleasedWhenClosed=false
        window.delegate=self
        if let frame=frames[key],let screen=NSScreen.screens.first(where:{$0.visibleFrame.intersects(frame)}) {
            window.setFrame(window.constrainFrameRect(frame,to:screen),display:false)
        }else{window.center()}
        windows[key]=window
        return window
    }

    private func show<V:View>(_ key:Page,_ view:V,activate:Bool=true) {
        let window=prepareWindow(key,view)
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    #if CLOSEOUT_TESTS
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
                if let v = w.contentView { write(pngOf(v), String(describing:k)) }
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
    #endif
}
