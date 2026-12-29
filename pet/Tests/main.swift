import AppKit
import LocalAuthentication
import Foundation
import CoreGraphics
import Security

// Build this file alongside pet/Sources/*.swift except the application's main.swift.
private var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ name: String, line:Int = #line) {
    guard condition() else {
        FileHandle.standardError.write(Data("Failed check at line \(line) after \(checks) checks: \(name)\n".utf8))
        exit(1)
    }
    checks += 1
}

// Optional view-level regression for a logged-in Mac. The ordinary
// suite below, including geometry on negative-origin screens, stays headless.
private func testMenuCascade() {
    func loop(_ seconds:TimeInterval) {RunLoop.current.run(until:Date().addingTimeInterval(seconds))}
    func visible(_ view:NSView)->[NSButton] {
        if view.isHidden{return []}
        if let b=view as? NSButton {return [b]}
        return view.subviews.flatMap(visible)
    }
    func sampleMenu()->NSMenu{
        let source=NSMenu()
        source.autoenablesItems=false
        for (t,titles) in [("陪伴",["文字聊天…","语音聊天…","食物图鉴…"]),("找吃的…",[]),("清理空间",["智能扫描…","查重与旧文件…","目标模式…","资源体检…","自动清理与观察…","待确认 28 项…"]),("胃里与恢复…",[]),("设置",["固定在这里","隐藏鲸鱼娘","大小","声音与语音","松手后落下","挡住按钮时让开","登录时启动","主动闲聊","专注休息提醒","日程","天气","大脑 · 仅本机…","使用指南…","代码与素材许可…"]),("退出",[])] {
            if t=="清理空间" || t=="设置"{source.addItem(.separator())}
            let control=source.addItem(withTitle:t,action:nil,keyEquivalent:"")
            control.isEnabled=true
            if titles.isEmpty{continue}
            let menu=NSMenu(title:t);menu.autoenablesItems=false
            control.submenu=menu
            for t in titles {
                let row=menu.addItem(withTitle:t,action:nil,keyEquivalent:"")
                row.isEnabled = t != "语音聊天…"
                if t=="大小" {
                    let leaf=NSMenu(title:t);leaf.autoenablesItems=false
                    for value in ["小","中","大"] {leaf.addItem(withTitle:value,action:nil,keyEquivalent:"").isEnabled=true}
                    row.submenu=leaf
                }
            }
        }
        return source
    }
    // Non-presented view instances only. Supply the pointer sampler's input as
    // ordinary point arguments. This test never posts events or moves a cursor.
    let app=NSApplication.shared
    app.setActivationPolicy(.prohibited)
    guard let frame=NSScreen.main?.visibleFrame,frame.width>=800,frame.height>=540 else {
        FileHandle.standardError.write(Data("Menu view checks need a Mac display with at least 800 x 540 usable points.\n".utf8))
        exit(2)
    }
    for i in 0..<5{
        let display=i==4 ? NSRect(x:frame.midX-162,y:frame.midY-120,width:324,height:240):frame
        let safe=display.insetBy(dx:8,dy:8)
        let start=NSPoint(x:i%2==0 ? display.maxX-5:display.minX+5,y:i<2 ? display.minY-8:display.maxY+5)
        var closes=0
        let panel=PetMenuPanel(menu:sampleMenu(),visible:display,near:start){closes+=1}
        let view=panel.contentView!
        func title(_ s:String)->NSButton{
            guard let b=visible(view).first(where:{$0.title==s}) else{print("missing",s,visible(view).map{$0.title});exit(4)}
            return b
        }
        func middle(_ s:String)->NSPoint{
            view.layoutSubtreeIfNeeded()
            let b=title(s)
            let r=panel.convertToScreen(b.convert(b.bounds,to:nil))
            return NSPoint(x:r.midX,y:r.midY)
        }
        func hover(_ s:String,for t:TimeInterval=0.32){
            panel.samplePointer(middle(s))
            loop(t)
            check(safe.contains(panel.frame),"outside bounds")
        }
        check(!panel.isVisible && visible(view).count==6,"invisible root")
        let base=middle("清理空间")
        hover("清理空间",for:0.18)
        check(visible(view).contains(where:{$0.title=="待确认 28 项…"}),"cleanup last item")
        if i==4{
            check(visible(view).contains(where:{$0.title=="返回上级"}),"return control")
            check(middle("返回上级").y > middle("智能扫描…").y,"back row above scroll content")
        }else{
            check(middle("清理空间")==base,"parent anchored on hover")
            check((middle("目标模式…").x<base.x) == (i%2==0),"correct direction")
            panel.samplePointer(middle("设置"))
            hover("目标模式…")
            check(visible(view).contains(where:{$0.title=="待确认 28 项…"}),"diagonal crossing")
            hover("陪伴")
            check(!title("语音聊天…").isEnabled && title("食物图鉴…").isEnabled, "book and disabled voice action")
            check(middle("清理空间")==base,"same root position")
            hover("设置")
            check(visible(view).contains(where:{$0.title=="代码与素材许可…"}),"settings last")
            hover("大小",for:0.18)
            check(visible(view).contains(where:{$0.title=="大"}),"third column")
            check(middle("清理空间")==base,"same root across third column")
            check(closes==0,"no actions on hover")
            hover("陪伴")
            check(visible(view).contains(where:{$0.title=="语音聊天…"}),"return to first group without clicking")
        }
        panel.dismiss();panel.dismiss()
        check(closes==1 && !panel.isVisible,"dismiss once")
    }
}

private func hungryStatus() -> PetStatus {
    PetStatus(fullness:18, mood:"hungry", mood_text:"肚子饿了", last_scan_empty:false, total_eaten_bytes:0, meals:0,
              menu:.init(exists:false, fresh:false, totals:[:]), stomach:.init(count:0, bytes:0),
              disk:.init(free:50, total:100), auto_snacks:false)
}

// Run with isolated preferences and the sprite assets next to WhaleChecks.
// Deliver synthetic events straight to the view, without moving the system pointer.
private func testMealHover() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let model = AppModel()
    model.status = hungryStatus()
    guard let pet = PetController(model:model) else { fatalError("Missing test sprites") }
    defer { pet.teardown() }
    var opens = 0
    pet.onOpenMenu = { filter, reuse in
        check(filter == .recommended && reuse, "only open recommended review")
        opens += 1
    }
    pet.refresh()
    let stage = pet.stage
    let hit = stage.badgeRect
    check(stage.mealPrompt == .search && !hit.isEmpty, "hungry bubble")
    func event(_ kind:NSEvent.EventType, _ r:NSRect) -> NSEvent {
        let point = stage.convert(NSPoint(x:r.midX, y:r.midY), to:nil)
        return NSEvent.mouseEvent(with:kind, location:point, modifierFlags:[], timestamp:0, windowNumber:pet.window.windowNumber,
                                  context:nil, eventNumber:1, clickCount:1, pressure:0)!
    }
    func wait(_ seconds:Double) {
        RunLoop.current.run(until:Date().addingTimeInterval(seconds))
        check(!pet.card.panel.isVisible && opens == 0, "hover never opens status card or file review")
    }
    let outside = hit.offsetBy(dx:hit.width/2 + 2, dy:0)
    stage.mouseMoved(with:event(.mouseMoved, hit))
    wait(0.41)
    stage.play("hungry")
    check(stage.badgeRect == hit, "hover target stays put while changing pose")
    stage.mouseMoved(with:event(.mouseMoved, outside))
    wait(0.2)
    wait(0.35)
    stage.mouseDown(with:event(.leftMouseDown, hit))
    stage.mouseDragged(with:event(.leftMouseDragged, outside))
    stage.mouseUp(with:event(.leftMouseUp, outside))
    check(opens == 0, "dragging off cancels review")
    stage.mouseDown(with:event(.leftMouseDown, hit))
    stage.showMealPrompt(.review(.cookie))
    stage.mouseUp(with:event(.leftMouseUp, stage.badgeRect))
    check(opens == 0, "changing action cancels a press")
    pet.refresh()
    stage.mouseDown(with:event(.leftMouseDown, stage.badgeRect))
    check(opens == 0, "wait for release")
    stage.mouseUp(with:event(.leftMouseUp, stage.badgeRect))
    check(opens == 1 && model.status?.fullness == 18 && model.selected.isEmpty, "a click only opens review")
    stage.thought("🍚")
    stage.mouseDown(with:event(.leftMouseDown, stage.badgeRect))
    stage.mouseUp(with:event(.leftMouseUp, stage.badgeRect))
    check(opens == 1 && stage.mealPrompt == .search, "ordinary food emoji carries no action")
    let cache = Candidate(id:"b", tier:"snack", kind:"cache", title:"缓存", reason:"", paths:["cache"],
                          bytes:25, size_exact:true, selected:false)
    model.menu = ForageMenu(scanned_at:Date(), home:"/tmp", duration_ms:1, candidates:[cache])
    pet.refresh()
    check(stage.mealPrompt == .review(.cookie), "recent scan has a real recipe")
    stage.mouseDown(with:event(.leftMouseDown, stage.badgeRect))
    stage.mouseUp(with:event(.leftMouseUp, stage.badgeRect))
    check(opens == 2 && model.selected.isEmpty, "review without selecting")
    stage.mouseDown(with:event(.leftMouseDown, stage.badgeRect))
    model.menu?.scanned_at = Date().addingTimeInterval(-301)
    stage.mouseUp(with:event(.leftMouseUp, stage.badgeRect))
    check(opens == 2 && stage.mealPrompt == .search, "an expired menu click never starts a new scan")
    model.working = true
    pet.refresh()
    check(stage.badgeRect.isEmpty && stage.mealPrompt == nil, "no stale hit area when busy")
}

#if CLOSEOUT_TESTS
if CommandLine.arguments.count==3,CommandLine.arguments[1]=="--agent-preview" {
    try previewAgent(CommandLine.arguments[2])
    exit(0)
}
if CommandLine.arguments.contains("--check-agent"){
    checkWorkspaceAgent()
    print("Agent checks: \(checks) passed")
    exit(0)
}
if CommandLine.arguments.count==3,CommandLine.arguments[1]=="--closeout-preview" {
    previewCloseout(CommandLine.arguments[2])
    exit(0)
}
if CommandLine.arguments.contains("--check-closeout"){
    checkCloseout()
    checkResourceAdvice()
    checkLegacySurvey()
    print("Closeout checks: \(checks) passed")
    exit(0)
}
#endif

if CommandLine.arguments.contains("--meal-hover") {
    testMealHover()
    print("Meal hover checks: \(checks) passed")
    exit(0)
}

if CommandLine.arguments.contains("--menu-hover") {
    testMenuCascade()
    print("Pet menu hover checks: \(checks) passed")
    exit(0)
}

do {
    var c = CareState()
    check(c.inspectionBudget(passive:false,afterAction:false) == "65s","normal plan budget")
    c.request = CareRequest(goal:.explore,readOnly:true,question:.deeperStored)
    check(c.inspectionBudget(passive:false,afterAction:false) == "180s","explicit deep inquiry gets time")
    check(c.inspectionBudget(passive:true,afterAction:false) == "65s" && c.inspectionBudget(passive:false,afterAction:true) == "65s","background and post-action budget unchanged")
    check(CompanionRequest.parse("剩下那24组4.68G，哪些是真的没用了？") == .careQuestion(.deeperStored),"remaining question with punctuation")
}

check(CompanionRequest.parse("鲸鱼娘，别乱跑。") == .pin(true), "pin request")
check(CompanionRequest.parse("鲸鱼娘胃里的31G都是些什么东西？") == .stomach, "explain the actual stomach breakdown")
check(CompanionRequest.parse("胃里哪个最大") == .stomach, "stomach amount distinct from menu")
check(CompanionRequest.parse("开启自动清理") == .cleanupSettings, "chat cannot grant permission")
check(CompanionRequest.parse("可以动了") == .pin(false), "release request")
check(CompanionRequest.parse("我现在没播放歌曲") == .musicCorrection, "accept correction")
check(CompanionRequest.parse("你听见什么歌了？") == .musicQuestion, "ask about perception")
check(CompanionRequest.parse("鲸鱼娘，磁盘还剩多少空间？") == .freeSpace, "read current free space without scanning")
check(CompanionRequest.parse("请陪我专注 25 分钟！") == .focus(25), "timed focus")
check(CompanionRequest.parse("陪我专注二十五分钟") == .focus(25), "spoken focus")
check(CompanionRequest.parse("不要开始专注25分钟") == nil, "negated focus")
check(CompanionRequest.parse("我想知道如何解除固定") == nil, "discussing commands")
check(CompanionRequest.parse("抱抱我") == .gesture(.hug) && CompanionRequest.parse("再来一次") == .encore, "follow-up")
for (prompt, expected) in [
    ("陪我专注半小时", CompanionRequest.focus(30)), ("请帮我定个25分钟的番茄钟", .focus(25)),
    ("专注一刻钟", .focus(15)), ("专注一个半小时", .focus(90)), ("专注二十十分钟", .focusHelp),
    ("我没有在听音乐", .musicCorrection), ("我现在没放歌啊", .musicCorrection), ("现在在放歌吗", .musicQuestion),
    ("就待在这，别动", .pin(true)), ("先不清理磁盘了", .cleanupDeclined), ("清理磁盘会删掉照片吗", .cleanupSafety),
    ("我要恢复刚才的文件", .undoCleanup), ("撤回刚才的清理", .undoCleanup), ("陪我玩一会", .play)
] {
    check(CompanionRequest.parse(prompt) == expected, prompt)
    check(!PetIntent.diskReview(prompt) && PetIntent.foodReview(prompt) == nil, "do not open a scan for \(prompt)")
}
check(CompanionRequest.duringFocus("还剩多久？") == .focusStatus && CompanionRequest.parse("还剩多久？") == nil, "follow-up uses context")
check(CompanionRequest.parse("不要定个25分钟的番茄钟") == nil, "declined timer")
check(CompanionRequest.parse("让一让") == .makeWay && CompanionRequest.parse("回来吧") == .returnHere, "manual temporary displacement")
check(CompanionRequest.parse("我好累") == .comfort && CompanionRequest.parse("不累") == nil, "offer comfort on a direct request")
let roundTime = Date()
var match = HandGame()
for a in CompanionRequest.Hand.allCases {
    for b in CompanionRequest.Hand.allCases {
        let before = (match.wins, match.losses)
        match.start(now: roundTime, choice: b)
        check(match.play(a, now: roundTime) != nil, "a round")
        check(!match.waiting(at: roundTime) && match.play(a, now: roundTime) == nil, "single answer per round")
        check(match.wins + match.losses == before.0 + before.1 + (a == b ? 0 : 1), "one winner or draw")
    }
}
check(match.wins == 3 && match.losses == 3 && CompanionRequest.Hand.paper.beats(.rock), "game scoring")
match.start(now: roundTime)
match.endTurn()
check(!match.waiting(at: roundTime) && match.wins == 3 && match.losses == 3, "dismissed prompt stops taking touches and keeps score")
match.start(now: roundTime)
check(match.play(.scissors, now: roundTime.addingTimeInterval(31)) == nil, "touch returns to normal after timeout")
match.start(now: roundTime.addingTimeInterval(100))
check(match.wins == 0 && match.losses == 0, "reset expired game")

let playbackTime = Date()
var player = PlaybackSignal()
check(!player.confirmed(pid: 82, now: playbackTime) { true }, "an active app alone is not playback")
player.update(state: "Playing", pid: 82, now: playbackTime)
check(player.confirmed(pid: 82, now: playbackTime) { true }, "playing with process output")
check(!player.confirmed(pid: 82, now: playbackTime) { false }, "closed output")
check(!player.confirmed(pid: 83, now: playbackTime) { true }, "restarted player")
check(!player.confirmed(pid: 82, now: playbackTime.addingTimeInterval(601)) { true }, "stale player signal")
for state in ["Paused", "Stopped", "Unknown"] {
    player.update(state: state, pid: 82, now: playbackTime)
    check(!player.confirmed(pid: 82, now: playbackTime) { true }, state)
}
check(PlayerActivity.mentionsPlayback("听见" + "歌曲啦") && !PlayerActivity.mentionsPlayback("喝口水吧"), "unsolicited music claim")
check(PlayerActivity.mentionsPlayback("听 见主人在播那支英文 歌啦") && !PlayerActivity.mentionsPlayback("我想唱歌"), "avoid inference across spaces")

let displayArea = CGRect(x: -1440, y: 40, width: 1440, height: 820)
let leftFin = CGPoint(x: 0.16, y: 0.28)
let rightFin = CGPoint(x: 0.82, y: 0.28)
for (action, frame) in [("sit", 1), ("tailwag", 2), ("spin", 3)] {
    check(PetStage.touchRegion(leftFin, state: action, frame: frame) == "tail", action + " left tail")
    check(PetStage.touchRegion(rightFin, state: action, frame: frame) == "body", action + " other side")
    check(PetStage.touchRegion(rightFin, state: action, frame: 0) == "tail", action + " right tail")
}
check(PetStage.touchRegion(CGPoint(x: 0.4, y: 0.45), state: "lounge", frame: 0) == "head", "lying down")
let spriteRect = CGRect(x: 48, y: 10, width: 128, height: 128)
for (left, bottom) in [(-1418, 330), (-160, 350), (-525, 200)] {
    let free = CGRect(x: left, y: bottom, width: 128, height: 128)
    check(PetAnchor(sprite: free, area: displayArea, display: 1, edgesOnly: true) == nil, "interior releases pin")
}
for (left, bottom, expectedX, expectedY) in [(-1450, 340, -1440, 340), (-138, 240, -128, 240),
                                         (-820, 725, -820, 732), (-500, 50, -500, 40), (-1510, 760, -1440, 732)] {
    let rect = CGRect(x: left, y: bottom, width: 128, height: 128)
    let pin = PetAnchor(sprite: rect, area: displayArea, display: 2, edgesOnly: true)!
    let saved = try JSONDecoder().decode(PetAnchor.self, from: JSONEncoder().encode(pin))
    let edge: Roamer.Edge? = expectedY == 732 ? .top : expectedX == -1440 ? .left : expectedX == -128 ? .right : nil
    check(saved.edge == edge, "top corners hang, sides peek")
    let pos = saved.origin(in: displayArea, sprite: spriteRect)
    check((pos.x + 48).rounded() == CGFloat(expectedX) && (pos.y + 10).rounded() == CGFloat(expectedY), "edge + corner restore")
    let smaller = CGRect(x: 0, y: 0, width: 900, height: 600)
    let moved = saved.origin(in: smaller, sprite: spriteRect)
    check(smaller.contains(spriteRect.offsetBy(dx: moved.x, dy: moved.y)), "reposition on another display")
}

do {
    let body = CGRect(x: -128, y: 300, width: 128, height: 128)
    let pin = PetAnchor(sprite: body, area: displayArea, display: 1, edgesOnly: true)!
    let far = CGPoint(x: -200, y: 360), near = CGPoint(x: -160, y: 360)
    let approach = PointerApproach(from: far, to: near, elapsed: 0.04, body: body)!
    check(PointerApproach(from: near, to: far, elapsed: 0.04, body: body) == nil, "leaving the pet")
    check(approach.targets(covered: { _ in false }).isEmpty, "transparent pixels never displace pet")
    let targets = approach.targets { body.contains($0) }
    check(targets.count == 3 && targets.allSatisfy { body.contains($0) }, "approaching a covered control")
    check(approach.likelyControl(at: targets[0], in: displayArea), "fast deliberate trajectory")
    let slow = PointerApproach(from: near, to: CGPoint(x: -156, y: 360), elapsed: 0.04, body: body)!
    check(!slow.likelyControl(at: targets[0], in: displayArea), "slow approach for pet interaction")
    check(!slow.likelyControl(at: targets[0], in: body), "hover near toolbar still targets the pet")
    check(!slow.canYield(onPet:false,size:128), "slow approach to a verified control is still an interaction")
    check(!approach.canYield(onPet:true,size:128), "arrival on painted body cancels any prediction")
    check(approach.canYield(onPet:false,size:128), "predict a fast approach from outside the pet")
    let side = approach.sidestep(body: body, area: displayArea, pin: pin)!
    check(side.dx > 0 && side.dy == 0, "peek retracts horizontally behind right edge")
    check(!approach.stillApproaching(far, body: body), "late control result after reversal")
    check(approach.stillApproaching(targets[0], body: body), "pointer reached the control")
    var move = CourtesyMove(origin: body.origin, body: body, offset: side, start: 0, blockedUntil: 1.1, retract: true)
    check(move.frame(at: 2, mouse: targets[0], busy: false, reduced: true)?.point == move.destination.origin, "leave button exposed")
    check(move.frame(at: 4, mouse: far, busy: true, reduced: true) != nil, "no movement during a click")
    check(move.frame(at: 4.5, mouse: far, busy: false, reduced: false)?.moving == false, "delay before returning")
    for i in 0..<25 { _ = move.frame(at: 4.9 + Double(i)/40, mouse: far, busy: false, reduced: false) }
    check(move.frame(at: 5.6, mouse: far, busy: false, reduced: false) == nil, "return to pin")
}

for size: CGFloat in [80, 128, 160, 220] {
    for y in [displayArea.minY - 0.03 * size, 400, displayArea.maxY - size] {
        let body = CGRect(x: -800, y: y, width: size, height: size)
        let pin = PetAnchor(sprite: body, area: displayArea, display: 2, edgesOnly: true)
        for sign: CGFloat in [-1, 1] {
            let near = CGPoint(x: body.midX - sign * (size / 2 + 32), y: body.midY)
            let app = PointerApproach(from: CGPoint(x: near.x - sign * 24, y: near.y), to: near, elapsed: 0.04, body: body)!
            let step = app.sidestep(body: body, area: displayArea, pin: pin)!
            check(step.dx * sign >= size && step.dy == 0, "run away from pointer, even with transparent foot padding")
            var trip = CourtesyMove(origin: body.origin, body: body, offset: step, start: 0, blockedUntil: 1.1)
            let button = CGPoint(x: body.midX, y: body.midY)
            let away = CGPoint(x: -50, y: 70)
            var last = body.origin
            var heightStable = true, smooth = true, turned = false, returned = false
            for i in 0...170 {
                let mouse = (i <= 20 || (56...60).contains(i)) ? button : away
                guard let frame = trip.frame(at: Double(i)/40, mouse: mouse, busy: false, reduced: false) else {
                    returned = i > 100 && abs(last.x - body.minX) < 2
                    break
                }
                if frame.point.y != y { heightStable = false }
                let change = (frame.point.x - last.x) * sign
                if abs(change) > size * 0.115 { smooth = false }
                if i == 56 && change > 0 { turned = true }
                last = frame.point
            }
            check(heightStable && smooth && turned && returned, "reverse mid-step continuously and reach home")
        }
        let narrow = body.insetBy(dx: -16, dy: 0)
        check(PointerApproach.offset(body: body, area: narrow, pin: nil, avoiding: body.origin) == nil, "no vertical escape on a short ledge")
    }
}

do {
    var release = DropPause()
    check(!release.ready(at: 100), "tap is not a drag")
    release.moved(to: .zero, at: 0)
    release.moved(to: CGPoint(x: 3, y: -1), at: 0.35)
    check(!release.ready(at: 0.36) && release.ready(at: 0.46), "intentional hold tolerates minor jitter")
    release.moved(to: CGPoint(x: 20, y: 1), at: 0.47)
    check(!release.ready(at: 0.6), "moving cancels the hold")
    let ledge = Platform(y: 270, x0: 0, x1: 480, window: 1)
    let ground = Platform(y: 270, x0: 0, x1: 480, window: nil)
    let body = CGRect(x: 180, y: 252, width: 128, height: 128)
    check(Roamer.seat(in: [ground, ledge], at: body, seatHeight: 25)?.window == 1, "match seated contact to a real ledge")
    check(Roamer.seat(in: [ground], at: body, seatHeight: 25) == nil, "do not sit through Dock")
    check(Roamer.seat(in: [ledge], at: body.offsetBy(dx: 0, dy: 100), seatHeight: 25) == nil, "do not capture distant drops")
    check(Roamer.seat(in: [ledge], at: body.offsetBy(dx: -232, dy: 0), seatHeight: 25) == nil, "stay clear of corners")
    check(ledge.following(CGRect(x: 0,y: 0,width: 480,height: 270), to: CGRect(x: 50,y: 20,width: 480,height: 270), rider: 155)?.x == 205, "chosen seat travels with window")
}

do {
    func wave(_ xs: [CGFloat], height: CGFloat = 1.2, interval: Double = 0.15) -> Int {
        var wave = PointerWave()
        return xs.enumerated().filter { wave.sample(CGPoint(x: $0.element, y: height), at: Double($0.offset) * interval) }.count
    }
    let passes: [CGFloat] = [-0.5, 0, 0.5, 0, -0.5, 0, 0.5]
    check(wave(passes) == 1 && wave(passes.map { -$0 }) == 1, "deliberate greeting in either direction")
    check(wave(passes, height: 0.7) == 0 && wave(passes, height: 2) == 0, "do not steal pats or distant work")
    check(wave(passes, interval: 0.5) == 0 && wave(passes, interval: 0.012) == 0, "no stale or instant waves")
    check(wave([-0.2, -0.1, 0, 0.1, 0.2, 0.3, 0.5]) == 0 && wave(passes.map { $0 * 0.15 }) == 0, "jitter and one pass are quiet")
}

for prompt in ["帮我清理一下垃圾", "请智能清理", "优先清理什么？", "鲸鱼娘，哪些能删？", "帮我清一下垃圾", "帮我看看哪些文件可以删"] {
    check(PetIntent.foodReview(prompt) == .recommended, prompt)
}
for (prompt, group) in [("只看重复文件", FoodFilter.duplicates), ("有重复文件吗", .duplicates), ("查一下重复文件", .duplicates), ("查看安装包", .installers), ("清理下载残留", .downloads),
                        ("扫描开发缓存", .development), ("找一下缓存", .cache), ("打开清理菜单", .all)] {
    check(PetIntent.foodReview(prompt) == group, prompt)
}
for prompt in ["不要查找重复文件", "什么是垃圾清理", "讲讲清理缓存", "写一篇清理垃圾的教程", "看看 https://example.org/重复文件", "清理磁盘"] {
    check(PetIntent.foodReview(prompt) == nil, prompt)
}
let filters = AppModel()
let scanNotes = ["下载残留已跳过 2 项", "查重已保留 2 项"]
check(FoodFilter.duplicates.relevantNote(scanNotes) == scanNotes[1] &&
      FoodFilter.installers.relevantNote(scanNotes) == nil, "explain the empty category being viewed")
let dup = Candidate(id: "a", tier: "maybe", kind: "duplicate", title: "副本", reason: "", paths: ["copy"], bytes: 1,
                    size_exact: true, selected: false, keep_path: "original")
var sharedCopy = dup
sharedCopy.id = "b"
sharedCopy.bytes = 0
do {
    let feed = AppModel(), now = Date()
    check(feed.hungerPrompt(at:now) == nil, "no assumed hunger while loading")
    feed.status = hungryStatus()
    check(feed.hungerPrompt(at:now) == .search, "a hungry whale can look for food")
    feed.menu = ForageMenu(scanned_at:now, home:"/tmp", duration_ms:1, candidates:[])
    check(feed.hungerPrompt(at:now) == nil, "rest after an empty scan")
    var cache = dup
    cache.kind = "cache"
    cache.tier = "snack"
    cache.size_exact = false
    cache.keep_path = nil
    feed.menu?.candidates = [sharedCopy, cache]
    check(feed.hungerPrompt(at:now) == nil, "exclude uncertain and zero-byte portions")
    feed.menu?.candidates?.append(dup)
    check(feed.hungerPrompt(at:now.addingTimeInterval(299)) == .review(.twins), "preview a recommended recipe")
    check(feed.hungerPrompt(at:now.addingTimeInterval(300)) == .search && feed.hungerPrompt(at:now.addingTimeInterval(-1)) == .search, "stale or future scan")
    cache.size_exact = true
    feed.menu?.candidates = [cache]
    check(feed.hungerPrompt(at:now) == .review(.cookie) && feed.selected.isEmpty, "show cookie without selecting files")
    cache.bytes = 200
    var uncertain = dup
    uncertain.bytes = 300
    uncertain.size_exact = false
    feed.menu?.candidates = [dup, uncertain, cache]
    check(feed.hungerPrompt(at:now) == .review(.cookie), "match the largest eligible dish in the spoken summary")
    feed.working = true
    check(feed.hungerPrompt(at:now) == nil, "rest while a task runs")
    feed.working = false
    feed.status?.last_meal_at = now
    check(feed.hungerPrompt(at:now) == nil && feed.hungerPrompt(at:now.addingTimeInterval(300)) == .search, "rest after staging")
    feed.status?.mood = "content"
    check(feed.hungerPrompt(at:now.addingTimeInterval(600)) == nil, "no bubble when full")
    let first = StomachEntry(id:"1", candidate_id:"a", title:"缓存", reason:"", tier:"snack", kind:"cache",
                             eaten_at:now, digest_at:now, bytes:1, state:"pending")
    var a1=first,a2=first,other=first
    a1.batch_id="a";a2.batch_id="a";a2.id="2";other.id="3";other.batch_id="b"
    check(SpaceSteps.restoreGroup(a1,entries:[a1,a2,other])==[a1,a2],"undo preview excludes unrelated batches")
    check(SpaceSteps.restoreGroup(first,entries:[a1,a2,other]).isEmpty,"stale preview is rejected")
    a1.batch_id="";a2.batch_id=""
    check(SpaceSteps.restoreGroup(a1,entries:[a1,a2])==[a1],"empty batch id never joins unrelated entries")
    check(SpaceSteps.allowRecentUndo(search:" ",group:false,filter:false) &&
        !SpaceSteps.allowRecentUndo(search:"photo",group:false,filter:false) &&
        !SpaceSteps.allowRecentUndo(search:"",group:true,filter:false) &&
        !SpaceSteps.allowRecentUndo(search:"",group:false,filter:true),"never undo invisible batches from a filtered view")
    check(SpaceSteps.storageNotice(1,skips:2,more:false).contains("仍占") && SpaceSteps.storageNotice(1,skips:2,more:false).contains("跳过 2"),"temporary storage is not released space")
    check(SpaceSteps.storageNotice(0,skips:3,more:true).contains("未暂存"),"no false success on a skipped batch")
    check(SpaceSteps.removalNotice(bytes:90,change:-15,errors:1).contains("净变化 −") &&
        SpaceSteps.removalNotice(bytes:90,change:nil,errors:1).contains("未完成"),"distinguish removal and measured net free space")
    check(SpaceSteps.netExplanation(20,-5) != nil && SpaceSteps.netExplanation(20,5)==nil && SpaceSteps.netExplanation(20,nil) != nil,"unknown or falling free space needs an explanation")
    check(SpaceSteps.observation(2,paused:true).contains("暂停") &&
        SpaceSteps.observation(2,paused:false).contains("仍获授权") &&
        SpaceSteps.observation(nil,paused:false).contains("无法核实"),"viewing notifications cannot revoke permissions")
    check(SpaceSteps.menuTitle(hasChoice:true).contains("继续"),"keep an unfinished draft discoverable")
    var second = first
    second.kind = "duplicate"
    var receipt = EatResult(eaten:nil, skipped:[.init(id:"b", title:"跳过", why:"变化")], bytes:0, fullness:18)
    check(receipt.taste.isEmpty, "no food for skipped items")
    receipt.eaten = [first, first]
    check(receipt.taste.contains(WhaleDish.cookie.reaction) && !receipt.taste.contains("双拼"), "single flavor reaction")
    receipt.eaten?.append(second)
    check(receipt.taste.contains(WhaleDish.cookie.name) && receipt.taste.contains(WhaleDish.twins.name) && receipt.taste.contains("双拼"), "mixed plate comes from the receipt")
    for text in ["怎么喂你", "你饿了吗", "你吃饱了吗"] {
        check(CompanionRequest.parse(text) == .appetite && PetIntent.foodReview(text) == nil, "asking about appetite does not scan")
    }
}
var partial = dup
partial.id = "c"
partial.kind = "partial_download"
partial.keep_path = nil
filters.menu = ForageMenu(scanned_at: Date(), home: "/tmp", duration_ms: 1, candidates: [dup, sharedCopy, partial])
filters.foodFilter = .recommended
check(filters.visibleCandidates == [dup, partial] && filters.selected.isEmpty, "recommendation never auto-selects")
filters.selected = ["c"]
filters.foodFilter = .duplicates
check(filters.selected == ["c"] && filters.visibleSelected.isEmpty && filters.hiddenSelectionCount == 1 &&
      filters.visibleCandidates == [dup, sharedCopy], "hidden selections are preserved and excluded from the current action")
filters.foodFilter = .downloads
check(filters.visibleCandidates == [partial], "only interrupted downloads")
do {
    let keep = "/test/桌面/鲸鱼.mov", copy = "/test/下载/鲸鱼 copy.mov"
    let a = "/test/下载/a.mov", b = "/test/下载/镜头 \"B\".mov"
    let files = [DuplicateFile(path: keep, bytes: 120, clone_group: "kept"),
                 DuplicateFile(path: copy, bytes: 120, clone_group: "kept"),
                 DuplicateFile(path: a, bytes: 100, clone_group: "pair"),
                 DuplicateFile(path: b, bytes: 100, clone_group: "pair")]
    let group = Candidate(id: "g1", tier: "maybe", kind: "duplicate", title: "重复文件", reason: "",
                          paths: [copy, a, b], bytes: 100, size_exact: true, selected: false,
                          keep_path: keep, duplicate_files: files)
    let other = Candidate(id: "other", tier: "meal", kind: "installer", title: "安装包", reason: "",
                          paths: ["/test/file.dmg"], bytes: 90, size_exact: true, selected: false)
    let model = AppModel()
    model.menu = ForageMenu(scanned_at: Date(), home: "/test", duration_ms: 1, candidates: [group, other])
    let possible = model.totals([group])
    check(model.selected.isEmpty && possible.count == 3 && possible.bytes == 100 && possible.allocated == 320, "true copy count, allocations and clone sharing")
    model.stageCopy(keep, in: group, selected: true)
    model.stageCopy("/test/unlisted", in: group, selected: true)
    check(model.selected.isEmpty, "only non-keeper members may be staged")
    model.stageCopy(a, in: group, selected: true)
    check(model.selectedBytes == 0 && !model.canIgnore(group), "an unselected clone still retains the blocks")
    model.stageCopy(b, in: group, selected: true)
    check(model.selectedBytes == 100 && model.totals([group], selectedOnly: true).count == 2, "fully selected clones counted once")
    model.keep(a, in: group)
    check(model.visibleDuplicateChoices[group.id] == DuplicateChoice(keep_path: a, paths: [b]), "changing keeper never selects previous original")
    model.stageCopy(copy, in: group, selected: true)
    model.stageCopy(keep, in: group, selected: true)
    check(!model.canIgnore(group) && model.selectedBytes == 120, "protect actions never affect a different set of paths")
    model.pick(other, selected: true)
    model.foodFilter = .installers
    check(model.visibleSelected == [other] && model.selectedBytes == 90 && model.hiddenSelectionCount == 3, "only visible paths are actionable")
    check(model.visibleDuplicateChoices.isEmpty, "hidden groups excluded from CLI choices")
    model.foodFilter = .all
    check(model.selectedBytes == 210 && model.hiddenSelectionCount == 0, "filters preserve path selection")
    let args = try ForageCLI.eatArguments(ids: model.visibleSelected.map(\.id), duplicates: model.visibleDuplicateChoices)
    let choices = try JSONDecoder().decode([String: DuplicateChoice].self, from: Data(args.last!.utf8))
    check(Array(args.dropLast()) == ["eat", "--ids", "g1,other", "--duplicates"] && choices == model.visibleDuplicateChoices, "CLI exact subset including special characters")
    let chat = try ForageCLI.eatArguments(ids: [group.id])
    check(chat == ["eat", "--ids", "g1"], "chat keeps independent consent")
    let invalid = [group.id: DuplicateChoice(keep_path: keep, paths: [])]
    check((try? ForageCLI.eatArguments(ids: [group.id], duplicates: invalid)) == nil, "an empty subset never expands to the entire group")
    model.selected.removeAll()
    check(model.visibleDuplicateChoices.isEmpty && model.duplicateChoice(for: group)?.keep_path == keep, "reset clears checkmarks and keeper overrides")
    var locked = group
    locked.keep_locked = true
    model.keep(b, in: locked)
    model.pick(locked, selected: true)
    check(model.duplicateChoice(for: locked)?.keep_path == keep && model.canIgnore(locked), "protected keeper survives group selection")
    var old = group
    old.duplicate_files = nil
    let legacy = try JSONDecoder().decode(Candidate.self, from: JSONEncoder().encode(old))
    check(legacy.duplicateFiles == nil && model.duplicateChoice(for: legacy) == nil, "legacy menu keeps whole-group behavior")

    let done = StomachEntry(id: "done", candidate_id: "first", title: "一", reason: "", tier: "meal",
                            kind: "fed", eaten_at: Date(), digest_at: Date(), bytes: 0, state: "spat", batch_id: "batch")
    var pending = done
    pending.id = "pending"
    pending.state = "in_stomach"
    let conflict = SkipItem(id: "pending", title: "二", path: b, why: "原位置已有同名文件，已暂停自动消化")
    let response = SpitResult(entries: [done, pending], restored_paths: [keep], skipped: [conflict])
    check(response.hasNameConflict && response.retryEntry?.id == pending.id, "batch retry can start from the remaining conflict")
    let occupied = SpaceItem(group: "project", name: "项目", path: "/test/projects", bytes: 700, delta_bytes: 0, exact: true, anomaly: false)
    let empty = SpaceItem(group: "app", name: "缓存", path: "/test/cache", bytes: 0, delta_bytes: -10, exact: true, anomaly: false)
    let report = SpaceReport(scanned_at: Date(), total_bytes: 700, items: [empty, occupied])
    check(report.orderedGroups == ["project", "app"], "show a nonempty space category first")
}

for prompt in ["打开磁盘急救", "磁盘空间很紧张", "帮我清理一下磁盘", "扫描磁盘", "帮我看看渲染帧", "清理渲染工程", "序列帧占了多少"] {
    check(PetIntent.diskReview(prompt), prompt)
}
for prompt in ["不要清理缓存", "磁盘急救是什么教程", "如何清理磁盘", "取消清理磁盘", "帮我写一篇清理磁盘的教程", "不要扫描渲染帧", "怎么清理序列帧", "我在渲染帧"] {
    check(!PetIntent.diskReview(prompt), prompt)
}
let diskJSON = #"""
{"scanned_at":"2026-01-01T00:00:00Z","total_bytes":500000000000,"free_bytes":15000000000,"notes":[],"items":[
  {"id":"a","stage_id":"h.a","title":"编译缓存","path":"/tmp/cache","bytes":1000000,"exact":true,"group":"cache","actionable":true,"reason":"已检查"},
  {"id":"b","stage_id":"f.b","title":"校验帧","path":"/tmp/work/proof.rgba","bytes":5000000,"exact":true,"group":"proof","actionable":true,"reason":"只读"},
  {"id":"c","title":"部分缓存","path":"/tmp/partial","bytes":100,"exact":false,"group":"cache","actionable":true,"reason":"中断"},
  {"id":"d","title":"暂存","path":"/tmp/stored","bytes":200,"exact":true,"group":"stomach","actionable":false,"reason":"暂存"}]}
"""#
let report = try makeDecoder().decode(DiskReport.self, from: Data(diskJSON.utf8))
var inspection = DiskInspection(report: report)
inspection.picks = ["a", "b", "c", "d", "missing"]
check(inspection.selected.map(\.id) == ["a", "b", "c"], "real disk items can be selected")
check(inspection.selectedCaches.map(\.id) == ["a"], "only a confirmed cache can be released")
check(!inspection.canCleanSelection && !inspection.canStageSelection, "incomplete selection disables both actions")
inspection.picks = ["a", "b"]
check(inspection.canStageSelection && !inspection.canCleanSelection, "complete items can be staged")
inspection.picks = ["a"]
check(inspection.canCleanSelection && inspection.canStageSelection, "a complete cache supports both actions")
var lockedCache = report.items[0]
lockedCache.review_only = true
check(!lockedCache.canStage && !lockedCache.canRelease, "read-only cache guard also covers exact results")
var reviewInspection = DiskInspection(report: DiskReport(scanned_at: Date(), free_bytes: 0, total_bytes: 100, items: [lockedCache], notes: []))
reviewInspection.picks.insert(lockedCache.id)
check(!reviewInspection.canStageSelection && !reviewInspection.canCleanSelection, "stale selection cannot stage protected folders")
inspection.accept(report)
check(inspection.selected.isEmpty && inspection.picks.isEmpty, "rescan clears selection")
check(Fmt.diskChange(nil).isEmpty && Fmt.diskChange(0).contains("暂未变化"), "no invented savings")
check(Fmt.diskChange(-1_000_000).contains("−") && Fmt.diskChange(1_000_000).contains("+"), "net disk space")
check(PetIntent.diskReview("磁盘又危机了") && PetIntent.diskReview("磁盘空间严重不足"), "local disk emergency")
check(PetIntent.diskReview("帮我看看谁占了磁盘") && PetIntent.recentWork("看看最近写入"), "workspace intent")
check(!PetIntent.diskReview("不用查看最近变动") && !PetIntent.diskReview("取消查看最近写入"), "cancel workspace review")
check(report.recent_work == nil && !DiskFilter.recent.includes(report.items[0]), "old report and separate work inventory")
check(Fmt.diskUsage(remaining: 0.002) == "已用超过 99%" && Fmt.diskUsage(remaining: 0) == "已用 100%", "near-full rounding")
var pulse = DiskPulse()
let diskStart = Date(timeIntervalSince1970: 1_800_000_000)
func recordDisk(_ freeGiB: Int64, seconds: TimeInterval) -> Date {
    let at = diskStart.addingTimeInterval(seconds)
    pulse.record(DiskReading(date: at, free: freeGiB << 30, total: 1000 << 30))
    return at
}
_ = recordDisk(75, seconds: 0)
check(pulse.pressure == .normal && pulse.trendText == nil, "single reading")
let fallingAt = recordDisk(68, seconds: 60)
check(pulse.pressure == .dropping && pulse.takeNotice(at: fallingAt) != nil, "sudden fall")
check(pulse.takeNotice(at: fallingAt) == nil, "no duplicate alerts")
let lowAt = recordDisk(26, seconds: 120)
check(pulse.pressure == .low && pulse.takeNotice(at: lowAt) != nil, "escalate on the same day")
let criticalAt = recordDisk(8, seconds: 150)
check(pulse.pressure == .critical && pulse.takeNotice(at: criticalAt) != nil, "critical")
let urgentAt = recordDisk(1, seconds: 180)
check(pulse.pressure == .urgent && pulse.takeNotice(at: urgentAt) != nil, "urgent")
let swingAt = recordDisk(7, seconds: 210)
check(pulse.takeNotice(at: swingAt) == nil, "threshold oscillation")
_ = recordDisk(86, seconds: 1000)
check(pulse.pressure == .normal && pulse.trendText == nil, "wake after long gap")
let expiredAt = recordDisk(0, seconds: 1100)
check(pulse.takeNotice(at: expiredAt.addingTimeInterval(120)) == nil, "no stale alerts")
var swapping = DiskPulse()
func swapSample(_ free: Int64, _ allocated: Int64?, _ seconds: Double) {
    swapping.record(DiskReading(date:diskStart.addingTimeInterval(seconds),free:free << 30,total:1000 << 30,swapAllocated:allocated.map { $0 << 30 }))
}
swapSample(12,15,0)
swapSample(5,21,60)
check(swapping.swapTrend?.contains("增加") == true,"swap allocation grew while volume space fell")
check(swapping.takeNotice(at:diskStart.addingTimeInterval(60))?.contains("保存工作") == true,"no cleanup promise for swap pressure")
swapSample(5,10,100)
check(swapping.swapTrend == nil,"unrelated trends")
swapSample(16,10,150)
check(swapping.swapTrend?.contains("减少") == true,"system recovery")
swapSample(6,nil,180)
check(swapping.swapTrend == nil,"missing sample")
var schedule = ReliefSchedule()
check(!schedule.begin(.normal, at: diskStart) && !schedule.begin(.dropping, at: diskStart), "no deletion for trend alone")
check(schedule.begin(.low, at: diskStart), "low space starts relief")
check(!schedule.begin(.low, at: diskStart.addingTimeInterval(31)), "throttle scans")
check(schedule.begin(.critical, at: diskStart.addingTimeInterval(32)), "escalation bypasses cooldown")
check(schedule.begin(.urgent, at: diskStart.addingTimeInterval(33)), "urgent starts relief")
check(!schedule.begin(.urgent, at: diskStart.addingTimeInterval(332)), "urgent cooldown")
check(schedule.begin(.urgent, at: diskStart.addingTimeInterval(333)), "retry on persistent pressure")
schedule.failed(at: diskStart.addingTimeInterval(334))
check(schedule.begin(.urgent, at: diskStart.addingTimeInterval(455)), "retry failed scan")
check(schedule.offerReview(at: diskStart) && !schedule.offerReview(at: diskStart.addingTimeInterval(3600)), "suppress duplicate prompts")
let pending = Candidate(id: "picked", tier: "maybe", kind: "deps", title: "依赖", reason: "核对后删除",
                        paths: ["/test/p"], bytes: 123, size_exact: true, selected: true)
let staged = StomachEntry(id: "stored", candidate_id: "picked", title: "暂存", reason: "已检查", tier: "maybe",
                          kind: "deps", eaten_at: diskStart, digest_at: diskStart, bytes: 123,
                          bites: [Bite(orig: "/test/p", stored: "/test/s", bytes: 123)], state: "in_stomach", digest_paused: true)
let review = ReviewItem(pending)!
check(ReviewItem.confirmedEntries([review], moved: []).isEmpty, "nothing staged, nothing to digest")
check(ReviewItem.confirmedEntries([review], moved: [staged]) == ["stored"], "exact approved move")
check(ReviewItem.confirmedEntries([ReviewItem(staged)!], moved: []) == ["stored"], "confirm previous staging")
do {
    var second=pending
    second.id="other"
    second.paths=["/test/other"]
    let another=ReviewItem(second)!
    check(ReviewItem.confirmedEntries([review,another],moved:[staged]).isEmpty,"missing move vetoes the complete batch")
    check(ReviewItem.confirmedEntries([review,another],moved:[staged,staged]).isEmpty,"replayed move vetoes the batch")
    check(ReviewItem.confirmedEntries([review],moved:[staged,staged]).isEmpty,"additional entry vetoes removal")
    var held=staged
    held.held=true
    check(ReviewItem.confirmedEntries([review],moved:[held]).isEmpty,"hold between staging and deletion")
    var done=staged
    done.state="digested"
    done.bites?[0].gone=true
    let digest=DigestResult(digested:[done],bytes:123)
    check(digest.outcome(["stored"]) == .reported && digest.outcome(["other"]) == .unknown,"digest receipt scope")
    check(digest.outcome(["stored","other"]) == .partial,"partial digest distinct from success")
    done.state="spat"
    done.bites?[0].restored_to="/test/p"
    let restored=SpitResult(entry:done,restored_paths:["/test/p"])
    check(restored.matches([staged],rename:false),"restore receipt scope")
    check(!restored.matches([staged,staged],rename:false),"duplicated restore group rejected")
    done.bites?[0].restored_to="/alternate/path"
    check(!SpitResult(entry:done,restored_paths:["/alternate/path"]).matches([staged],rename:true),"no rename outside original directory")
}
for request in ["智能复核","胃里哪些能删","胃里的 18.66 GB 哪些有副本","检查临时工作目录","复核暂存和临时目录","临时目录哪些没用了"] {
    check(CompanionRequest.parse(request) == .spaceReview, "manual review request " + request)
    check(!PetIntent.diskReview(request) && PetIntent.foodReview(request) == nil, "no cleanup flow " + request)
}
for request in ["不要复核胃里","先别智能复核","自动清理开了吗","胃里有什么","什么是智能复核"] {
    check(CompanionRequest.parse(request) != .spaceReview, "no inferred consent " + request)
}
let testReviewJSON = """
{"scanned_at":"2026-01-08T10:00:00Z","stored":[{"entry_id":"stored","title":"演示","path":"/fixture/file","kind":"verified_copy","bytes":123,"reason":"有副本","changed":false}],"temporary":[{"kind":"swift_modules","path":"/fixture/swift","reason":"缓存","bytes":42}],"priority_bytes":123,"temporary_bytes":42,"stored_bytes":123,"limited":true,"notes":[]}
"""
let previewReport = try makeDecoder().decode(LocalSpaceReview.self, from: Data(testReviewJSON.utf8))
check(previewReport.covers([staged]) && !previewReport.covers([]), "review associated with exact ledger")
check(ReviewScope.priority.bytes(previewReport) == 123 && ReviewScope.temporary.bytes(previewReport) == 42 && ReviewScope.keep.bytes(previewReport) == 0, "no double count")
check(previewReport.spoken.contains("一部分"), "honest partial review")
let extraReviewJSON = """
{"scanned_at":"2026-01-08T10:00:00Z","stored":[{"entry_id":"one","title":"编译文件","path":"/fixture/old","kind":"rebuilt_cache","bytes":2034567,"reason":"缓存已重建","changed":false},{"entry_id":"two","title":"示例工作区","path":"/fixture/hold","kind":"keep","bytes":345,"details":[{"kind":"gradle_copy","path":"/fixture/hold/api.jar","bytes":128,"reason":"独立副本"}],"reason":"请保留","changed":false}],"temporary":[],"workspaces":[{"path":"/fixture/build","exact":false,"bytes":8192,"included":0,"reason":"数据库"}],"priority_bytes":2034567,"temporary_bytes":0,"stored_bytes":2034912,"limited":false,"notes":[]}
"""
let detailReview = try makeDecoder().decode(LocalSpaceReview.self,from:Data(extraReviewJSON.utf8))
check(detailReview.workspaceLabel.contains("至少") && detailReview.workFolders.first?.name == "build","partial inventory volumes")
check(detailReview.stored.last?.details?.first?.bytes == 128 && ReviewScope.keep.bytes(detailReview) == 345,"subpaths never counted twice")
check(detailReview.summary(focus:.temporary,reading:nil).contains("1 个临时目录"),"workspace with no eligible item")
check(detailReview.summary(focus:.keep,reading:nil).contains("示例工作区"),"focus on held files")
check(detailReview.summary(focus:nil,reading:DiskReading(date:diskStart,free:4<<30,total:100<<30)).contains("优先看"),"low space highlights regenerated cache only")
for text in ["空间不足，先别删","我现在空间不足了","剩下的 6.7G 哪些是真的没用了","临时工作目录哪些没用了"] {
    check(CompanionRequest.parse(text) == .spaceReview, "non-destructive review " + text)
}
check(CompanionRequest.reviewFocus("检查临时工作目录") == .temporary && CompanionRequest.reviewFocus("为什么保留") == .keep,"open matching tab")
let reviewModel=AppModel()
reviewModel.spaceChecking=true
check(!reviewModel.canAct, "no cleanup action while reviewing")
var changedEntry = staged
changedEntry.candidate_id = "other"
check(ReviewItem.confirmedEntries([review], moved: [changedEntry]).isEmpty, "do not release other IDs")
changedEntry = staged
changedEntry.bites?[0].orig = "/test/replacement"
check(ReviewItem.confirmedEntries([review], moved: [changedEntry]).isEmpty, "changed path refused")
changedEntry.note = "暂存记录需要单独检查"
check(ReviewItem(changedEntry) == nil, "disputed items require individual inspection")
check(!ReviewItem.validID("a,b") && !ReviewItem.validID("  "), "malformed ID refused")

let video = RenderSequence.Video(path: "/tmp/film.mp4", ticket: "frames-selected")
let otherVideo = RenderSequence.Video(path: "/tmp/old.mp4", ticket: "frames-other")
let frames = RenderSequence(source: "聚宝盆", project: "film", folder: "frames", count: 600, newest: Date(),
                            samples: [], videos: [video, otherVideo])
let group = DiskItem(id:"group",title:"film",path:"/tmp/frames",bytes:12345,exact:true,reason:"",actionable:true,group:"sequence",frames:frames)
check(DiskFilter.projects.includes(group) && !DiskFilter.review.includes(group) && !group.canRelease, "frame sets are separate from caches")
var clone = report.items[1]
clone.clone_group = "full-clone"
check(DiskReport.occupied([clone, clone, report.items[1]]) == 2 * clone.bytes, "count each full clone group once")
let tiny = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
let samples = Array(repeating: tiny, count: 3)
var comparison = FrameComparison(originals: samples, video: video, decoded: samples, videoCount: 600, difference: 2)
check(comparison.canStage(frames, video: video), "reviewed frames")
check(!comparison.canStage(frames, video: otherVideo), "another reference video")
comparison.difference = 34
check(!comparison.canStage(frames, video: video), "different edit, identical duration")
comparison.difference = 1
comparison.videoCount = 599
check(!comparison.canStage(frames, video: video), "truncated clip")
comparison.videoCount = 600
comparison.decoded.removeLast()
check(!comparison.canStage(frames, video: video), "missing sample")

check(!ProcessInfo.ActivityOptions.userInitiatedAllowingIdleSystemSleep.contains(.idleSystemSleepDisabled), "idle sleep")
for prompt in ["帮我写一篇文章", "复制和粘贴的快捷键是什么", "不要看我复制的链接", "看看网页怎么排版", "怎么设置剪贴板链接"] {
    check(!PetIntent.clipboardLink(prompt), prompt)
}
for prompt in ["请看看我复制的链接", "帮我总结剪贴板里的文章", "读一下我刚复制的网址"] {
    check(PetIntent.clipboardLink(prompt), prompt)
}
for string in ["https://localhost:42/page", "http://127.0.0.1/a", "http://[::1]/", "https://abc.local/test", "https://user:pass@example.com", "https://example.org/?access_token=x", "https://example.org/#code=abc"] {
    check(!PetIntent.shareableLink(URL(string: string)!), string)
}
check(PetIntent.shareableLink(URL(string: "https://example.org/story?a=3")!), "public URL")
check(PetIntent.agendaDays("明天有什么安排") == 1..<2, "tomorrow")
check(PetIntent.agendaDays("今天有会吗") == 0..<1, "today")
check(PetIntent.agendaDays("帮我写一个日程安排") == nil, "new agenda")
check(PetIntent.agendaDays("不用看日程") == nil, "calendar declined")
check(PetIntent.city("杭州", in: "我在杭州"), "explicit city")
check(!PetIntent.city("杭州", in: "明天杭州下雨吗"), "weather only")
check(!PetIntent.city("上海", in: "我在杭州"), "different city")
check(PetIntent.continuesYesterday("接着昨天的话题聊"), "continuity")
check(!PetIntent.continuesYesterday("昨天的天气怎么样"), "ordinary chat")

let now = Date()
for seconds in [50.0, 92, 180, 300, 360, 601] {
    let start = now.addingTimeInterval(seconds)
    let date = PetIntent.snooze(start: start, now: now)!
    let remaining = start.timeIntervalSince(date)
    check(date > now && date <= start && (date == start || remaining >= 60), "snooze at \(seconds)")
}
check(PetIntent.snooze(start: now, now: now) == nil, "event started")
var timer = FocusTime()
timer.sample(gap: 10, idle: 3, working: true)
timer.sample(gap: 8, idle: 3, working: false)
check(timer.seconds == 10, "work only")
timer.sample(gap: 10, idle: 320, working: true)
check(timer.seconds == 0, "idle resets")
timer.sample(gap: 1800, idle: 0, working: true)
check(timer.seconds == 0, "sleep resets")

do {
    for (key, lines) in Persona.lines {
        check(lines.allSatisfy { !$0.contains("白饭") && !$0.contains("白飯") }, "rice wording in \(key)")
    }
    for input in ["白饭", "白飯", "晚安", "谢谢"] {
        let answer = LocalChat.reply(to: input, tier: 1, hungry: true, brainOff: true)
        check(answer.text.contains("米饭") && answer.text == Persona.wording(answer.text), "local reply to \(input)")
    }
    let expected = "白米饭、白米饭！白米饭和米饭，蛋包饭。明白"
    let raw = "白饭、白飯！白米饭和米饭，蛋包饭。明白"
    check(Persona.wording(raw) == expected, "normalize all rice mentions")
    check(Persona.wording(expected) == expected, "keep approved wording unchanged")
    var words = Persona.Wording()
    var tags = TagStream()
    var spoken = ""
    for delta in ["白", "[jo", "y]饭、白", "", "飯！白", "米饭和米饭，蛋包饭。明白"] {
        for case .text(let text) in tags.feed(delta) { spoken += words.feed(text) }
    }
    for case .text(let text) in tags.finish() { spoken += words.feed(text) }
    check(spoken == expected, "rice across chunks and silent body tags")
    check(Persona.wording("饭点到了") == "饭点到了", "a new line starts independently")
    check(Mouth.speakable("白（点头）饭、白🍚饭、白[joy]飯") == "白米饭，白米饭，白米饭", "rice after speech cleanup")
}

let data = Data(#"{"current":{"temperature_2m":-2.5,"weather_code":73},"daily":{"temperature_2m_max":[4.1],"temperature_2m_min":[-3],"weather_code":[71]}}"#.utf8)
let forecast = Weather.forecast(data, city: "测试")
check(forecast?.code == 73 && forecast?.temperature == -2.5, "weather scene")
check(Mouth.speakable(forecast!.text).contains("零下三 到 四 度"), "negative forecast")
check(Mouth.speakable("最低−3度") == "最低零下三度", "signed zero")
check(Mouth.speakable("-8~-2℃") == "零下八到零下二度", "negative interval")
check(Mouth.speakable("8-14度") == "八到十四度", "positive interval")
check(Mouth.speakable("2026-12-11 09:05").contains("二零二六年十二月十一日 九点零五分"), "date and time")

let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("dustkeeper-tests-" + UUID().uuidString)
try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }
do {
    let path = scratch.resolvingSymlinksInPath().appendingPathComponent("clean/config.json")
    let cancelled = try PetConfig.configure(.daily, enabled: true, at: path) { hours in
        check(hours == 24, "default recovery window"); return false
    }
    check(!cancelled && !FileManager.default.fileExists(atPath: path.path), "cancelled prompt creates nothing")
    try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"protect":["~/Projects"],"auto_relief":true,"snack_digest_hours":48}"#.utf8).write(to: path)
    func readSettings() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
    }
    try PetConfig.configure(.daily, enabled: true, at: path) { hours in hours == 48 }
    let d = try readSettings()
    let token = d["auto_snacks_consent"] as! String
    check(UUID(uuidString: token) != nil && d["auto_snacks"] as? Bool == true, "explicit opt-in")
    check(d["protect"] as? [String] == ["~/Projects"] && d["auto_relief_consent"] == nil, "preserve exclusions and never upgrade old true")
    try PetConfig.configure(.pressure, enabled: true, at: path) { _ in true }
    let both = try readSettings()
    let pressure = both["auto_relief_consent"] as! String
    let denied = try PetConfig.configure(.renewable,enabled:true,at:path) { _ in false }
    let offByDefault = try readSettings()
    check(!denied && offByDefault["auto_renewable"] == nil,"renewable not inherited from earlier policies")
    try PetConfig.configure(.renewable,enabled:true,at:path) { _ in true }
    let three = try readSettings()
    let stable = three["auto_renewable_consent"] as! String
    check(three["auto_renewable"] as? Bool == true && UUID(uuidString:stable) != nil &&
          Set([stable,pressure,token]).count == 3 && three["auto_snacks_consent"] as? String == token &&
          three["auto_relief_consent"] as? String == pressure, "distinct renewal scope")
    try PetConfig.configure(.renewable,enabled:false,at:path) { _ in fatalError("revocation") }
    let revoked = try readSettings()
    check(revoked["auto_renewable_consent"] == nil && revoked["auto_renewable"] as? Bool == false, "independent revocation")
    try PetConfig.configure(.renewable,enabled:true,at:path) { _ in true }
    let later = try readSettings()
    check(later["auto_renewable_consent"] as? String != stable, "reset observation epoch")
    let noArchive = try PetConfig.configure(.archives,enabled:true,at:path) { _ in false }
    let untouched = try readSettings()
    check(!noArchive && untouched["auto_archives"] == nil,"no old policy can enlist paused entries")
    try PetConfig.configure(.archives,enabled:true,at:path) { _ in true }
    let four = try readSettings()
    let arch = four["auto_archives_consent"] as! String
    check(Set(CleanupPolicy.allCases.compactMap { four[$0.consentKey] as? String }).count == 4,"archive consent is distinct")
    let declinedWeb = try PetConfig.configure(.web,enabled:true,at:path) { _ in false }
    let webOff = try readSettings()
    check(!declinedWeb && webOff["auto_web_consent"] == nil,"old grants never cover web caches")
    try PetConfig.configure(.web,enabled:true,at:path) { _ in true }
    let five = try readSettings()
    check(Set(CleanupPolicy.allCases.compactMap { five[$0.consentKey] as? String }).count == 5 && five["auto_web"] as? Bool == true,"independent web policy")
    try PetConfig.configure(.web,enabled:false,at:path) { _ in fatalError("no prompt to revoke web consent") }
    let onlyFour = try readSettings()
    check(onlyFour["auto_web_consent"] == nil && onlyFour["auto_archives_consent"] as? String == arch,"only revoke web")
    let webWarning = CleanupPolicy.web.details(hours:24)
    check(["30 天","7 天","至少 3 次","永久删除","重新计时"].allSatisfy(webWarning.contains),"web observation and effect explained")
    try PetConfig.configure(.archives,enabled:false,at:path) { _ in fatalError("revocation must be immediate") }
    let closed = try readSettings()
    check(closed["auto_archives_consent"] == nil && closed["auto_renewable_consent"] as? String == later["auto_renewable_consent"] as? String,"only the archive grant revoked")
    try PetConfig.configure(.archives,enabled:true,at:path) { _ in true }
    let revised = try readSettings()
    check(revised["auto_archives_consent"] as? String != arch,"grant restarts observation")
    let explicit = CleanupPolicy.archives.details(hours:24)
    check(["重新计时","至少 3 次","7 天","14 天","永久删除","跳过","保护"].allSatisfy(explicit.contains),"scope explained")
    let rule = CleanupPolicy.renewable.details(hours:48)
    check(["至少 7 天","至少 24 小时","永久删除","无法撤回","不会删除整个工作目录"].allSatisfy(rule.contains),"clear explanation before enabling")
    check(pressure != token && both["auto_snacks_consent"] as? String == token, "independent opt-ins")
    try PetConfig.configure(.daily, enabled: false, at: path) { _ in fatalError("revocation must be immediate") }
    let off = try readSettings()
    check(off["auto_snacks_consent"] == nil && off["auto_snacks"] as? Bool == false && off["auto_relief_consent"] as? String == pressure, "revoke one opt-in")
    try PetConfig.configure(.daily, enabled: true, at: path) { _ in true }
    let rotated = try readSettings()
    check(rotated["auto_snacks_consent"] as? String != token, "new consent cannot revive old batches")
    do {
        try PetConfig.configure(.daily, enabled: true, at: path) { _ in
            try! Data("{}".utf8).write(to: path); return true
        }
        fatalError("stale consent")
    } catch {}
    let current = try readSettings()
    check(current.isEmpty, "never overwrite concurrent configuration change")
    let declinedSort = try PetConfig.configure(.sorting,enabled:true,at:path) { _ in false }
    let afterDecline = try readSettings()
    check(!declinedSort && afterDecline["auto_sort"] == nil,"sorting requires an explicit decision")
    try PetConfig.configure(.sorting,enabled:true,at:path) { _ in true }
    let withSort = try readSettings()
    check(withSort["auto_sort_consent"] is String && withSort["auto_renewable"] == nil,"sorting opt-in independent")
    try PetConfig.configure(.sorting,enabled:false,at:path) { _ in false }
    let withoutSort = try readSettings()
    check(withoutSort["auto_sort_consent"] == nil,"sorting opt-out revokes the marker")
    var collision = [String:Any]()
    for policy in CleanupPolicy.allCases {
        collision[policy.rawValue] = true
        collision[policy.consentKey] = policy == .renewable ? token : token.lowercased()
    }
    try JSONSerialization.data(withJSONObject:collision).write(to:path)
    try PetConfig.configure(.renewable,enabled:false,at:path) { _ in false }
    let noFallback = try readSettings()
    check(CleanupPolicy.allCases.allSatisfy { noFallback[$0.rawValue] as? Bool == false && noFallback[$0.consentKey] == nil }, "no cross policy revival")
    let snapshot=try Data(contentsOf:path)
    do {
        try PetConfig.configure(.pressure,enabled:true,at:path){_ in
            try! snapshot.write(to:path,options:.atomic)
            return true
        }
        check(false,"same bytes at new inode cannot inherit permission")
    }catch{}
    check((try? Data(contentsOf:path))==snapshot,"preserve same-content replacement")
    let root=path.deletingLastPathComponent()
    let prior=root.deletingLastPathComponent().appendingPathComponent("old-clean")
    do{
        try PetConfig.configure(.daily,enabled:true,at:path){_ in
            let files=FileManager.default
            try! files.moveItem(at:root,to:prior)
            try! files.createDirectory(at:root,withIntermediateDirectories:false)
            try! files.moveItem(at:prior.appendingPathComponent("config.json"),to:path)
            return true
        }
        check(false,"the parent is part of the settings grant")
    }catch{}
    check((try? Data(contentsOf:path))==snapshot,"no grants after parent switch")
    do{
        let state=try AgentDocumentStore(path,limit:4<<20)
        var physical=[CChar](repeating:0,count:Int(PATH_MAX))
        precondition(realpath(root.path,&physical) != nil)
        let d=try ArchiveFS.fd(String(cString:physical))
        defer{close(d)}
        do{
            try state.save(Data("{}".utf8),in:d,verify:{_ in false})
            check(false,"readback failure cannot replace current file")
        }catch{}
        check((try? Data(contentsOf:path))==snapshot,"failed readback leaves confirmed data")
    }
    let alias = scratch.resolvingSymlinksInPath().appendingPathComponent("settings-link")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: path)
    do {
        try PetConfig.configure(.daily, enabled: true, at: alias) { _ in fatalError("symlink") }
        fatalError("followed symlink")
    } catch {}
    check(CleanupPolicy.pressure.details(hours: 48).contains("无法撤回") && CleanupPolicy.daily.details(hours: 48).contains("48 小时"), "disclose deletion and expiry")
    var media = staged
    media.kind = "fed"
    media.bites?[0].orig = "/sample/Movies/movie.mp4"
    check(media.reviewGroup == .personal && ReviewItem(media) == nil, "personal work kept out of bulk deletion")
    media.bites?[0].orig = "/sample/org.blenderfoundation.blender/com.apple.metal"
    check(media.reviewGroup == .graphics && ReviewItem(media) == nil, "manual graphics cache")
    check(media.reviewTitle.contains("Blender") && StomachEntry.overview([media,staged]).contains("图形编译缓存"), "explain storage in chat")
    media.bites?[0].orig = "/sample/SDK.xip"
    check(media.reviewGroup == .installers && ReviewItem(media) == nil, "classify dropped installer")
    media.kind = "duplicate"
    check(media.reviewGroup == .duplicates && ReviewItem(media) == nil, "legacy copy without a keeper")
    media.kind = "cache"
    media.bites?[0].orig = "/sample/Foo.ShipIt"
    check(media.reviewGroup == .updates && ReviewItem(media) == nil, "pending app update")
    let tmp = DiskItem(id: "tmp",title: "tmp",path: "/tmp/a",bytes: 1024,exact: true,reason: "",actionable: true,group: "temporary")
    check(!tmp.canStage && !tmp.canRelease, "even a malformed temporary row stays read-only")
}
let memory = scratch.appendingPathComponent("memory.md")
try "- 旧记录（2025-01-01）\n- [临时] 过期的话（2020-01-01）\n".write(to: memory, atomically: true, encoding: .utf8)
let book = MemoryBook(directory: scratch)
check(book.notes.count == 1 && book.notes.first?.text == "旧记录", "legacy and expired memory")
check(book.remember("喜欢茶", kind: .preference), "add")
check(book.remember("喜欢茶", kind: .preference) && book.notes.count == 2, "deduplicate")
check(!book.remember("密码是某某", kind: .important), "sensitive memory")
var revisions = 0
book.onRevision = { revisions += 1 }
check(book.remember("喜欢咖啡", kind: .preference, replacing: book.notes.last!.id), "edit")
book.forget(book.notes[0].id)
check(revisions == 2 && book.notes.count == 1, "forget and reset context")
book.draft = "会后待办样本"
book.addTask()
check(!book.context().contains("会后待办样本"), "private to-do")
book.toggle(book.tasks[0])
book.reload()
check(book.tasks.first?.done == true && book.context().contains("[喜好] 喜欢咖啡"), "reload")
let other = MemoryBook(directory: scratch)
check(other.remember("外部更新", kind: .habit), "concurrent edit")
check(!book.remember("覆盖", kind: .habit), "stale revision refused")
book.reload()
check(book.context().contains("外部更新") && !book.context().contains("覆盖"), "preserved")
// A system prompt must not hold the main thread or start Pi after a cancel.
func waitForBrain(_ done: () -> Bool) -> Bool {
    let limit = Date().addingTimeInterval(2)
    while !done() && Date() < limit {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    return done()
}
let promptStarted = DispatchSemaphore(value: 0)
let dismissPrompt = DispatchSemaphore(value: 0)
let promptFinished = DispatchSemaphore(value: 0)
let delayedBrain = Brain {
    precondition(!Thread.isMainThread)
    promptStarted.signal()
    _ = dismissPrompt.wait(timeout: .now() + 2)
    promptFinished.signal()
    return .unavailable
}
delayedBrain.start()
check(delayedBrain.status == .off && delayedBrain.pid==0,"a normal start without a session cannot touch credentials")
delayedBrain.connectSaved()
delayedBrain.connectSaved()
check(promptStarted.wait(timeout: .now() + 2) == .success && delayedBrain.status == .starting, "nonblocking encrypted-file lookup")
let settings = BrainSettings()
settings.refresh(brain: delayedBrain)
check(settings.keyHint.isEmpty && !settings.needsAccess, "settings do not load the secret")
delayedBrain.stop()
dismissPrompt.signal()
check(promptFinished.wait(timeout: .now() + 2) == .success, "dismiss simulated local unlock")
RunLoop.current.run(until: Date().addingTimeInterval(0.05))
check(delayedBrain.status == .off && delayedBrain.pid == 0, "ignore late local result")
do{
    let resume=DispatchSemaphore(value:0),done=DispatchSemaphore(value:0)
    let retry=DispatchSemaphore(value:0)
    retry.signal()
    let pending=Brain(keyWait:0.12){
        precondition(!Thread.isMainThread)
        if retry.wait(timeout:.now()) != .success{return .missing}
        _=resume.wait(timeout:.now()+3)
        done.signal()
        return .unavailable
    }
    pending.connectSaved()
    check(waitForBrain{pending.status == .keyTimeout} && pending.pid==0,"stalled startup falls back before Pi")
    let setting=BrainSettings()
    setting.refresh(brain:pending)
    check(setting.needsAccess && setting.status.contains("仅本机") && setting.keyHint.isEmpty,"manual reconnect after timeout")
    pending.connectSaved()
    check(waitForBrain{pending.status == .missing},"manual reconnect gets a new token")
    resume.signal()
    check(done.wait(timeout:.now()+2) == .success,"late response released")
    RunLoop.current.run(until:Date().addingTimeInterval(0.06))
    check(pending.status == .missing && pending.pid==0,"timed-out reply cannot alter newer connection")
}
let deniedOnce=DispatchSemaphore(value:0)
deniedOnce.signal()
let lockedBrain=Brain {deniedOnce.wait(timeout:.now()) == .success ? .unavailable:.missing}
lockedBrain.connectSaved()
check(waitForBrain { lockedBrain.status == .locked }, "authorization needed")
settings.refresh(brain: lockedBrain)
check(settings.needsAccess && settings.keyHint.isEmpty, "offer manual connection")
lockedBrain.connectSaved()
check(waitForBrain { lockedBrain.status == .missing }, "retry and distinguish missing key")
lockedBrain.restart()
lockedBrain.stop()
RunLoop.current.run(until: Date().addingTimeInterval(0.65))
check(lockedBrain.status == .off, "cancel scheduled restart")

do {
    let fm=FileManager.default
    // macOS temporaryDirectory commonly starts with the /var symlink.
    // Canonicalize the test home only. Never follow links inside the store.
    var temp=[CChar](repeating:0,count:Int(PATH_MAX))
    precondition(realpath(fm.temporaryDirectory.path,&temp) != nil)
    let root=URL(fileURLWithPath:String(cString:temp)).appendingPathComponent(UUID().uuidString)
    try! fm.createDirectory(at:root,withIntermediateDirectories:true)
    defer{try? fm.removeItem(at:root)}
    let vault=LocalCredential(home:root)
    let folder=root.appendingPathComponent(".dustkeeper-pet/credentials")
    let path=folder.appendingPathComponent(LocalCredential.file)
    if case .missing=vault.load(){check(true,"empty local store")}else{check(false,"missing file")}
    check(!vault.save("not a token") && !vault.exists,"invalid input never creates a local store")
    let a="sk-test-"+UUID().uuidString,b="sk-test-"+UUID().uuidString
    func has(_ value:String)->Bool{
        if case .found(let x)=LocalCredential(home:root).load(){return x==value}
        return false
    }
    if vault.save(a){
        let encrypted=try! Data(contentsOf:path)
        check(has(a) && encrypted.range(of:Data(a.utf8))==nil,"sealed file round-trip, no plaintext")
        var s=stat()
        check(lstat(folder.path,&s)==0 && s.st_mode & 0o777 == 0o700,"credential directory is private")
        check(lstat(path.path,&s)==0 && s.st_mode & 0o777 == 0o600,"credential file is private")
        check(!vault.save("wrong") && has(a),"invalid replacement preserves original")
        check(vault.save(b) && has(b) && !has(a),"rotation across new reader")
        let old=try! Data(contentsOf:path)
        var envelope=try! JSONSerialization.jsonObject(with:old) as! [String:Any]
        var body=Data(base64Encoded:envelope["box"] as! String)!
        body[body.count-1] ^= 1
        envelope["box"]=body.base64EncodedString()
        let damaged=try! JSONSerialization.data(withJSONObject:envelope)
        try! damaged.write(to:path)
        check(!has(b) && !vault.save(a),"damaged file never opens or gets overwritten")
        try! old.write(to:path)
        let link=root.appendingPathComponent("linked")
        try! fm.linkItem(at:path,to:link)
        check(!has(b) && !vault.remove() && !vault.save(a),"hard links rejected")
        try! fm.removeItem(at:link)
        check(chmod(path.path,0o644)==0 && !vault.exists && !has(b) && !vault.save(a),"reject readable-by-others file")
        check(chmod(path.path,0o600)==0 && has(b),"permission repair works")
        check(vault.remove() && !vault.exists,"remove only fixed encrypted file")
        try! Data("unchanged".utf8).write(to:link)
        try! fm.createSymbolicLink(at:path,withDestinationURL:link)
        check(!has(b) && !vault.save(a) && !vault.remove(),"refuse symlink destinations")
        check((try? String(contentsOf:link,encoding:.utf8))=="unchanged","symlink target untouched")
        print("Encrypted file: hardware round trip, tamper, rotation, permissions and links passed.")
    }else{
        check(!vault.exists && !fm.fileExists(atPath:path.path),"unavailable hardware leaves no plaintext fallback")
        print("Hardware unavailable, verified fail-closed path only.")
    }
    let pipe=Pipe()
    try! BrainBootstrap.write(a,to:pipe.fileHandleForWriting)
    try! pipe.fileHandleForWriting.close()
    let frame=try! pipe.fileHandleForReading.read(upToCount:530)!
    check(frame.count==a.utf8.count+2 && frame.dropFirst(2)==Data(a.utf8) && !BrainBootstrap.script.contains(a),"framed input keeps secrets out of command arguments")
    for typed in ["","sk-","sk-bad\nthing","an ordinary login phrase","password","123456789","sk-"+String(repeating:"s",count:510)]{
        check(!BrainConfig.acceptsInput(typed),"don't pass non-key input to the model or credential store")
    }
    check(BrainConfig.acceptsInput("sk-offline-fixture"),"explicit DeepSeek input")
    let session=BrainSession()
    let input=Brain(session:session,readKey:{preconditionFailure("automatic lookup was not approved")})
    let panel=BrainSettings()
    for build in [nil,"","47","48"] as [String?] {
        for approved in [nil,"","47","48"] as [String?] {
            for enabled in [false,true] {
                for upgrading in [false,true] {
                    let shouldRead=enabled && !upgrading && (build=="47" || build=="48") && approved==build
                    let eligible=BrainConfig.mayResume(enabled:enabled,build:build,approved:approved,afterUpgrade:upgrading)
                    check(eligible==shouldRead,"silent start is explicitly bound to a single build")
                    if !eligible{input.resumeIfApproved(enabled:enabled,build:build,approved:approved,afterUpgrade:upgrading)}
                }
            }
        }
    }
    for _ in 0..<5{input.start();panel.refresh(brain:input)}
    check(input.status == .off && panel.needsAccess && !panel.connected && panel.keyHint.isEmpty,"opening settings and idle retries never prompt")
    input.connectInput("not-an-api-key",save:false)
    check(session.ticket==nil && input.status == .off,"unrelated text never reaches Pi")
    let first=DispatchSemaphore(value:0)
    first.signal()
    let once=Brain(readKey:{
        precondition(!Thread.isMainThread && first.wait(timeout:.now()) == .success)
        return .unavailable
    })
    once.resumeIfApproved(enabled:true,build:"48",approved:"48",afterUpgrade:false)
    check(waitForBrain{once.status == .locked} && once.pid==0,"opted-in silent startup can decline and fall back")
    once.start()
    check(once.status == .off,"an unavailable key does not retrigger file access")
    check(session.accept("sk-first",as:.memory) && session.storage == .memory,"session-only input needs no persistent store")
    let old=session.ticket
    if case .found(let key)=session.read(old){check(key=="sk-first","approved analysis uses only this session")}else{check(false,"lookup session")}
    check(!session.accept("not-an-api-key",as:.memory) && session.ticket==old,"invalid input never destroys a good session")
    check(session.accept("sk-next",as:.encryptedFile) && session.ticket != old,"rotation changes grant")
    if case .unavailable=session.read(old){check(true,"old request cannot read the next key")}else{check(false,"stale request")}
    let next=session.ticket
    input.stop()
    check(input.storage==nil && input.keyHint.isEmpty && session.ticket==nil,"disconnect clears local access")
    if case .unavailable=session.read(next){check(true,"no fallback to persistent credentials after disconnect")}else{check(false,"leaked session")}
    session.accept("sk-last",as:.memory)
    input.shutdown()
    check(session.ticket==nil,"shutdown discards temporary connection")
    // Regression checks are command-line binaries without a bundled brain.
    // This also exercises the launch guard and never starts a real provider.
    if BrainConfig.bundled==nil {
        let local=BrainSession()
        let process=Brain(session:local,readKey:{preconditionFailure("Pi restart must not re-read")})
        process.connectInput("sk-only-for-this-process",save:false)
        check(local.storage == .memory && process.pid==0,"temporary mode reaches the Pi preflight without a encrypted-file lookup")
        let ticket=local.ticket
        for _ in 0..<3 {process.start()}
        check(local.ticket==ticket && process.pid==0,"repeated model starts reuse the session")
        process.connectInput("sk-already-submitted",save:true)
        check(local.storage == .encryptedFile && local.ticket != ticket,"after saving use the original input rather than a second read")
        panel.refresh(brain:process)
        check(panel.stored && !panel.keyHint.contains("sk-"),"settings never reveal the key")
        process.shutdown()
    }
}


do {
    for (q,goal) in [("鲸鱼娘，帮我腾出 5 GB",CareGoal.gain(5_000_000_000)),
                     ("腾 1.5GiB",.gain(1_610_612_736)), ("至少留20G",.floor(20_000_000_000)),
                     ("我现在空间不足了，帮我处理一波",.explore), ("腾到 20 GB",.floor(20_000_000_000)),
                     ("请帮我释放五个G",.gain(5_000_000_000)),("腾出两百兆",.gain(200_000_000)),
                     ("让磁盘至少留 18 GB",.floor(18_000_000_000)), ("帮我清出 800 MB 吧",.gain(800_000_000)),
                     ("我现在空间不足了，帮我腾出 2 GB",.gain(2_000_000_000))] {
        check(CompanionRequest.parse(q) == .care(CareRequest(goal:goal)),q)
    }
    for q in ["我空间不够了，帮我看下哪些能清，先别删","剩下的12.68G和那9G多的临时工作目录，哪些是真的没用了？先别删。另外我现在空间不足了，帮我处理一波",
              "我现在空间不足了，先别删","先别删，帮我腾出5GB","先别删看看能腾多少","空间不足，先别删","留足20 GB，先别删东西"] {
        check(CareRequest.parse(q)?.readOnly == true,"preview \(q)")
    }
    for q in ["别检查空间","不要帮我腾出5G","腾出-2GB","清理0G","腾30T","腾5G和3G","腾1,5GB","关于腾出5G的教程","帮我腾出十十G","请帮我清空下载","确认","永久删除","以上两类都清，约12GB","开启自动清理","今天写了5G文件","留足 0.0001GB","http://example.org/20G"] {
        check(CareRequest.parse(q) == nil,"no removal via chat \(q)")
    }
    check(CompanionRequest.parse("按方案清理") == .careQuestion(.showSelection), "follow-up only reveals existing plan")
    check(CompanionRequest.parse("先别删") == .cleanupDeclined, "cancel pending selections")
    for (q,intent) in [("你建议清哪些",CareQuestion.recommendations),("为什么没选",.held),("还差多少",.gap),
                       ("那 2.35G 还要多久？",.archives),("Blender 编译缓存还要几天",.archiveKind("metal")),
                       ("胃里剩下的56组暂存哪些是真的没用了",.storedVerdict),("哪些更新包过期了",.oldUpdates),("哪些保留件不见了",.lostKeeper),
                       ("剩下那24组4.68G哪些是真的没用了",.deeperStored),("剩下的24组暂存哪些没用了",.deeperStored),
                       ("旧更新包观察进度",.updateProgress),("那2G的旧更新包还有没有保留的必要",.updateProgress),("旧更新包会自动删吗",.updateProgress),
                       ("应用缓存观察进度",.webPolicy),("哪些应用缓存最多",.web),("哪些应用要先退出",.webBusy),("应用缓存会自动清吗",.webPolicy),
                       ("旧缓存观察得怎么样",.archives),("Go 编译缓存什么时候清",.archiveKind("go")),
                       ("哪些能自动清理",.renewable),("哪些是共享的",.shared),("建议保留的有哪些",.retained),("哪些还要我确认",.held),
                       ("那 3.25G 里哪些能清？",.refresh),("再深入判断一下",.refresh),
                       ("刚才腾了多少",.outcome),("空间去哪了",.cause),("重新检查空间",.refresh)] {
        check(CompanionRequest.parse(q) == .careQuestion(intent),q)
    }
    let now = previewReport.scanned_at.addingTimeInterval(10)
    let sharedJSON = testReviewJSON.replacingOccurrences(of:#""kind":"verified_copy""#,with:#""kind":"verified_copy","judgment":{"kind":"shared","label":"共享","note":"测试","days":10,"shared_bytes":123}"#)
    let shared = try makeDecoder().decode(LocalSpaceReview.self,from:Data(sharedJSON.utf8))
    let preview = CarePlan(report:shared,choices:[],deferred:[],free_bytes:54,expires_at:now)
    check(preview.waiting == 0 && preview.reviewTotal == 123 && preview.explanation.contains("共享"),"shared blocks stay out of potential savings")
    let partialJSON = extraReviewJSON.replacingOccurrences(of:#""kind":"keep""#,with:#""kind":"keep","judgment":{"kind":"partial","label":"部分","note":"仍有其他资料","days":6}"#)
    let partial = try makeDecoder().decode(LocalSpaceReview.self,from:Data(partialJSON.utf8))
    check(partial.partialBytes == 128 && ReviewScope.keep.bytes(partial) == 345 && partial.keepReason.contains("其中"),"subcache held with its parent")
    let forecast = RenewalForecast(days:8,watching:true,earliest:now.addingTimeInterval(120))
    check(forecast.message(enabled:true,now:now).contains("最早") && forecast.message(enabled:false,now:now).contains("可选"),"accurate waiting state")
    let renewalReceipt = RenewalSummary(checked:now,observed_bytes:20_000,deleted_bytes:0,watching:2,deleted_count:0,skipped:0,limited:true,free_change:nil)
    check(renewalReceipt.summary.contains("观察中 2 项") && renewalReceipt.summary.contains("部分检查") && !renewalReceipt.summary.contains("删除"),"never claim savings from observation")
    let opts = [235,169,168].enumerated().map { i,n in
        CareChoice(id:"c.\(i)",title:"测试",path:"/fixture/\(i)",kind:"swift_modules",reason:"闲置",bytes:Int64(n)*1_000_000)
    }
    var example = opts[0]
    example.forecast = forecast
    let priorConsent = CarePlan(report:previewReport,choices:[example],deferred:[],free_bytes:40,expires_at:now)
    check(priorConsent.resetObservations().renewable.first?.forecast?.watching == false, "new consent clears stale forecasts")
    let wi = CareChoice(id:"w.demo",title:"样例网页",path:"/fixture/Library/Application Support/Sample App/Cache/Cache_Data",kind:"web_cache",reason:"旧缓存",bytes:2_000_000)
    let stats = WebSurvey(files:34,apps:1,busy:1,recent:2,unverified:3,bytes:wi.bytes,eligible_auto:1_000_000,busy_apps:["正在用"],limited:false)
    let webPlan = CarePlan(web:stats,report:previewReport,choices:[wi],deferred:[],free_bytes:40,expires_at:now.addingTimeInterval(890))
    check(webPlan.coachChoices(at:now,allowed:{_ in true}).isEmpty,"unknown impact is never a quick suggestion")
    var networkChoice=wi
    networkChoice.impact="network"
    let keptCache=CareHold(title:"渲染内核缓存",reason:"最近用过。",bytes:12345678)
    let unsafeText=CareHold(title:"多行\n路径",reason:"不展示",bytes:10)
    let delayed=CarePlan(report:previewReport,choices:[],deferred:[keptCache,unsafeText],free_bytes:40,expires_at:now.addingTimeInterval(890))
    check(delayed.coachDeferred(at:now).map(\.title)==[keptCache.title] && delayed.coachChoices(at:now,allowed:{_ in true}).isEmpty,"deferred cache only explains, never authorizes")
    check(delayed.coachDeferred(at:now.addingTimeInterval(900)).isEmpty,"hold dates disappear when stale")
    let quickWeb=CarePlan(web:stats,report:previewReport,choices:[networkChoice],deferred:[],free_bytes:40,expires_at:now.addingTimeInterval(890))
    check(quickWeb.coachChoices(at:now,allowed:{_ in true}).count==1 && quickWeb.coachChoices(at:now,allowed:{_ in false}).isEmpty,"coach never overrides a hold")
    var offline=wi
    offline.impact="offline"
    let offlinePlan=CarePlan(web:stats,report:previewReport,choices:[offline],deferred:[],free_bytes:40,expires_at:now.addingTimeInterval(890))
    check(offlinePlan.coachChoices(at:now,allowed:{_ in true}).isEmpty,"offline copies never become a quick suggestion")
    check(webPlan.webAnswer.contains("Sample App") && webPlan.webAnswer.contains("34") && stats.busyLine.contains("正在用"),"app summary and hold reasons")
    check(webPlan.webTarget(wi)==wi && webPlan.webTarget(networkChoice)==nil,"web shield needs the same evidence, not just the same id")
    check(ProtectionReply(path:"/fixture/Library/Application Support/Sample App").matches(.web(wi)) &&
          !ProtectionReply(path:"/fixture/Library/Application Support/Other").matches(.web(wi)),"shield receipt binds the selected application")
    check(!ProtectionReply(ok:true,path:"/fixture").matches(.location("/fixture",true)) &&
          !ProtectionReply(ignored:["x","x"]).matches(.skip(["x"],false)), "mixed or repeated protection reports are inconclusive")
    check(wi.webApp == "Sample App" && webPlan.renewable.isEmpty && webPlan.capacity == wi.bytes,"separate policies no double count")
    check(webPlan.resetObservations().web?.eligible_auto == 1_000_000,"preserve survey")
    let wrong = CareChoice(id:"c.demo",title:"错误",path:wi.path,kind:wi.kind,reason:wi.reason,bytes:wi.bytes)
    check(!wrong.recognized,"web choice cannot borrow compiler selection")
    let obs = WebObservation(started:now,checked:now,until:now.addingTimeInterval(30*86400),watching:100,stable:0,busy:0,observed_bytes:1_200_000_000,stable_bytes:0,limited:true,missing:0,missing_bytes:0)
    check(obs.line.contains("不会删除") && obs.line.contains("100") && obs.line.contains("自动停止"),"distinct observation receipt")
    var watched = stats
    let retained = CareChoice(id:"o.held",title:"样例网页",path:wi.path,kind:"web_observed",reason:"仅观察",bytes:wi.bytes)
    watched.observed = [retained]
    let protectedPlan = CarePlan(web:watched,report:previewReport,choices:[],deferred:[],free_bytes:40,expires_at:now.addingTimeInterval(890))
    check(protectedPlan.capacity == 0 && protectedPlan.webAnswer.contains("排除") && !retained.recognized,"observation is never actionable")
    var protectedReport = previewReport
    protectedReport.stored[0].verdict = StoredVerdict(kind:"missing",label:"缺失",note:"保留",evidence_bytes:0)
    check(protectedReport.verdictAnswer(.lostKeeper).contains("最后的副本") && protectedReport.verdictGroups.first?.bytes == 123,"missing keeper warning and review total")
    let free:Int64 = 10_000_000_000
    let plan = CarePlan(report:previewReport,choices:opts,deferred:[],free_bytes:free,expires_at:now.addingTimeInterval(890))
    check(plan.waiting == 123 && plan.capacity == 572_000_000, "copies and temp parent not additive")
    check(plan.options(target:free+300_000_000).map(\.id) == ["c.1","c.2"],"smallest overage, not biggest first")
    check(plan.options(target:free+100_000_000).map(\.id) == ["c.2"],"single small gain")
    check(plan.options(target:free).isEmpty && plan.headline(target:free).contains("达"),"target already met")
    check(plan.headline(target:free+1_000_000_000).contains("还差"), "no promise to fill gap")
    check(plan.options(target:free+999_000_000).count == 3,"insufficient: approved scope only")
    let foreign = CareChoice(id:"c.4",title:"拒绝",path:"/fixture/app.apk",kind:"apk_copy",reason:"",bytes:1024)
    for bad in [opts+[opts[0]],opts+[foreign]] {
        let invalid = CarePlan(report:previewReport,choices:bad,deferred:[],free_bytes:free,expires_at:plan.expires_at)
        check(invalid.eligible.isEmpty,"reject mixed or repeated choices")
    }
    var care = CareState()
    care.request = CareRequest(goal:.gain(300_000_000))
    care.accept(plan,afterAction:false)
    check(care.pending(at:now).count == 2 && care.target == free+300_000_000,"bind request to inspected free")
    check(care.pending(at:plan.expires_at).isEmpty && care.pending(at:now.addingTimeInterval(-20)).isEmpty,"short life")
    care.picks.insert("unknown")
    check(care.pending(at:now).isEmpty,"foreign checkmark")
    care.phase = .checking
    care.previewOnly()
    care.accept(plan,afterAction:false)
    care.select(.explore)
    check(care.pending(at:now).isEmpty && care.picks.isEmpty,"veto survives async result and new goal")
    care.request = CareRequest(goal:.gain(300_000_000))
    care.accept(plan,afterAction:false)
    let receipt = CareResult(deleted_bytes:169_000_000,before_bytes:free,target_bytes:care.target,after_bytes:free-5_000_000,
                             deleted_count:1,stopped:0,skipped:[ReleaseResult.Skipped(id:"c.2",why:"已占用")])
    care.record(receipt,items:care.selected,at:now)
    check(care.last?.contains("−") == true && care.last?.contains("还差") == true && care.lastDetails.first?.contains("已占用") == true,"net decline and reason")
    care.accept(plan,afterAction:true)
    check(care.request.goal == .floor(free+300_000_000) && care.pending(at:now).isEmpty, "no repeated incremental goal")
    check(care.reply(.outcome,pulse:DiskPulse(),at:now)==care.last && care.reply(.gap,pulse:DiskPulse(),at:now)?.contains("还差")==true,"follow-up uses local receipt")
    var schedule = CareSchedule()
    func sample(_ seconds: Double,_ gib:Int64 = 9) -> DiskReading {
        DiskReading(date:now.addingTimeInterval(seconds),free:gib<<30,total:256<<30)
    }
    check(!schedule.due(sample(0),enabled:false,idle:true) && !schedule.due(sample(30),enabled:false,idle:true),"watch disabled")
    check(!schedule.due(sample(31),enabled:true,idle:true) && !schedule.due(sample(32),enabled:true,idle:true),"sustained pressure")
    check(!schedule.due(sample(61),enabled:true,idle:false) && schedule.due(sample(91),enabled:true,idle:true),"busy defer")
    check(!schedule.due(sample(121),enabled:true,idle:true) && !schedule.due(sample(151),enabled:true,idle:true),"do not nag")
    check(!schedule.due(sample(181,40),enabled:true,idle:true) && !schedule.due(sample(211,1),enabled:true,idle:true),"new drop needs confirmation")
    check(!schedule.due(sample(2100,1),enabled:true,idle:true) && schedule.due(sample(2130,1),enabled:true,idle:true),"worsening escalates after cooldown")
}



do {
 let now=Date()
 let paused=WebObservation(started:now,checked:now,until:now.addingTimeInterval(86400),watching:0,stable:0,busy:0,observed_bytes:0,stable_bytes:0,limited:true,missing:215,missing_bytes:8500000,pause_reason:"settings")
 check(paused.line.contains("215") && paused.line.contains("受保护") && !paused.line.contains("0 KB"),"paused observation never appears empty")
 let previous=UpdateObservation.Group(product:"Demo",old:"1",installed:"",successor:"",kind:"protected",note:"",bytes:2100,checks:0,days:0,previous_checks:2,previous_phase:"pending",pause_reason:"settings")
 check(previous.progress.contains("上次 2 次") && previous.brief.contains("条件"),"keep historical and current checks distinct")
 let a=ArchiveAdvice(kind:"go",label:"Go",basis:"",bytes:2000,records:2,days:14,protected:false,mode:"auto",checks:0)
 check(a.line.contains("首次核验") && !a.line.contains("核验 0 次"),"awaiting first check")
}
do {
    var dialog = ConversationIntent()
    let now = Date(timeIntervalSince1970: 100_000)
    func ask(_ text: String, _ seconds: TimeInterval = 0) -> CompanionRequest? {
        dialog.resolve(text, now: now.addingTimeInterval(seconds))
    }
    func info(_ r: CompanionRequest?) -> Bool {
        if case .localInfo(let line) = r { return !line.isEmpty }
        return false
    }
    for (text, request) in [
        ("你挡住我的按钮了", CompanionRequest.makeWay), ("你挡住按钮了，让一下", .makeWay),
        ("你先躲一下，我想点后面的按钮", .makeWay), ("你别乱跑了", .pin(true)),
        ("过来一下", .returnHere), ("亲亲我", .gesture(.heart)), ("给我一个抱抱", .gesture(.hug)),
        ("陪我学习十二分钟", .focus(12)), ("我想看一下你胃里的文件", .stomach),
        ("现在还有多少空间", .freeSpace), ("现在会自动删什么", .cleanupSafety),
        ("自动清理开了吗", .cleanupSettings), ("上次清了多少", .careQuestion(.outcome))
    ] { check(ask(text) == request, text) }
    for text in ["能不能先帮我扫一下，先别删", "只扫描不删除", "能帮我看看电脑里有哪些垃圾吗", "我的硬盘快满了，有什么能删的"] {
        check(ask(text) == .care(CareRequest(goal:.explore, readOnly:true)), "inspection only " + text)
    }
    for text in ["我第一次用，要怎么清理垃圾", "陪我五分钟", "怎么撤销刚才的清理", "怎么恢复文件", "我想找回刚才误删的文件"] {
        check(info(ask(text)), "explain before acting " + text)
    }
    for text in ["你这几天自动清理了多少", "昨天清掉多少", "最近几天自动清理释放了多少空间"] {
        check(ask(text) == .cleanupHistory(text), "completed amount " + text)
    }
    check(info(ask("观察进度")) && info(ask("现在有几组在观察")), "ambiguous observation")
    for text in ["那三个旧更新包观察得怎么样了", "那几个包呢", "这三个分别是哪三个", "为什么还要留着ExampleApp", "还要观察几天", "什么时候到期", "会不会自动删"] {
        check(ask(text) == .careQuestion(.updateProgress), "old update follow-up " + text)
    }
    check(info(ask("那1.7G缓存观察得怎么样了")), "cache cannot inherit an update observation")
    check(ask("应用缓存观察进度") == .careQuestion(.webPolicy) &&
          ask("那721.6M还要多久") == .careQuestion(.webPolicy), "size cannot change observation type")
    check(ask("Gradle观察进度") == .careQuestion(.archiveKind("gradle")) &&
          ask("观察进度") == .careQuestion(.archiveKind("gradle")), "specific old cache")
    check(info(ask("观察进度", 120)), "expired observation")
    check(ask("旧更新包还要留吗", 125) == .careQuestion(.updateProgress) &&
          info(ask("观察进度", 123)), "clock rollback")
    check(ask("应用缓存观察进度") == .careQuestion(.webPolicy) &&
          ask("今晚吃点什么") == nil && info(ask("观察进度")), "ordinary chat resets context")
    for text in ["深入判断剩余暂存", "那13组里还有多少能删", "哪些是真的没用了"] {
        check(ask(text) == .careQuestion(.deeperStored), text)
    }
    for text in ["那438M具体是哪几份", "我想看这三份视频的原件"] {
        check(ask(text) == .storedDetails(text), "inspect reported items " + text)
    }
    check(ask("剩下那13组3.2G，能再深入判断一下哪些没用？还有那800M的旧更新包，能观察一下还要不要保留？") == .reviewAndUpdates, "two read-only topics")
    check(info(ask("观察进度")), "two topics need clarification")
    for text in ["不要复核胃里", "别帮我再检查剩下那13组暂存哪些没用了", "不要亲亲我", "不要陪我学习五分钟", "你不用躲一下", "不要看我复制的链接", "https://example.org/旧更新包观察进度", "转述一下「撤销上次清理」", "确认", "直接删了吧"] {
        check(ask(text) == nil, "do not infer permission " + text)
    }
    for text in ["别帮我扫描磁盘", "不要扫描，只是问问", "先别清理磁盘"] {
        check(ask(text) == .cleanupDeclined && !PetIntent.diskReview(text) && PetIntent.foodReview(text) == nil, "declined scan " + text)
    }
    check(info(ask("观察进度")) && ask("应用缓存") == .careQuestion(.webPolicy), "bare observation choice")
    check(ask("我不想让你检查剩下那13组暂存哪些没用了") == nil, "declined investigation")
    check(!PetIntent.clipboardLink("我不想让你查看剪贴板链接"), "declined clipboard")
    check(PetIntent.agendaDays("不想读日程安排") == nil, "declined agenda")
}
do {
    check(ChatDraft.accepted("  只看\n先别删  ") == "只看\n先别删","preserve multi-line constraint")
    check(ChatDraft.accepted(String(repeating:"看",count:499)+"先别删") == nil, "never dispatch a truncated draft")
    check(ChatDraft.height(42)>ChatDraft.height(16) && ChatDraft.height(220)==86,"wrap and then scroll")
    check(InspectionStage("@inspect stored 4 56")?.count=="已核对 4 / 56 组","known progress")
    for bad in ["@inspect stored 5 2","@inspect index -1 0","@inspect nonsense 4 56","log path 4 56"] {
        check(InspectionStage(bad)==nil,"invalid stage")
    }
    // Whole seconds, like the stored ISO timestamp. Exercise the same
    // classification on every run, including close to midnight.
    let t=Date(timeIntervalSince1970:1_752_480_000)
    let stamp=ISO8601DateFormatter().string(from:t)
    let log=Data(["eat","digest","renew_compiler","archive_cache","web_cache","clear_compiler","spit"].map {
        "{\"at\":\"\(stamp)\",\"event\":\"\($0)\",\"bytes\":1000000}"
    }.joined(separator:"\n").utf8)
    let reply=CleanupHistory.summary(log,question:"这几天自动清了多少",now:t)
    check(reply.contains(Fmt.bytes(2000000)) && reply.contains("部分记录"),"manual, legacy and staged are not auto")
    let scripts=Data(["{\"at\":\"\(stamp)\",\"event\":\"profile_scripts\",\"automatic\":true,\"bytes\":16384}",
                      "{\"at\":\"\(stamp)\",\"event\":\"profile_scripts_watch\",\"bytes\":524288}"].joined(separator:"\n").utf8)
    let scriptTotals=CleanupHistory.totals(scripts,at:t)
    check(scriptTotals.automatic==16384 && scriptTotals.deleted==16384 && !scriptTotals.incomplete,"count confirmed script removals only")
    check(CleanupHistory.summary(scripts,question:"今天自动清了多少",now:t).contains(Fmt.bytes(16384)),"script history and live receipt agree")
    check(CleanupHistory.summary(log,question:"昨天清了多少",now:t).contains("没有可确认"),"date boundaries")
    check(CleanupHistory.summary(log,question:"今天清了多少",now:t).contains(Fmt.bytes(5000000)),"exclude moves")
    check(ReviewSearch.match("KEEP",["/demo/keeper",nil]) && !ReviewSearch.match("doc",[nil]),"review search")
}
do {
    check(QuotedSize("那712.2 M")?.matches(712_224_912) == true,"round capacity for read-only questions")
    check(QuotedSize("1GiB")?.matches(1_073_741_824) == true,"binary capacity")
    check(QuotedSize("那2G")?.matches(512_000_000) == false,"unmatched capacity")
    check(QuotedSize("哪两份文件") == nil,"do not infer bytes from a count")
}
do {
    var dialog=ConversationIntent()
    let start=Date()
    func ask(_ text:String,_ delta:Double=0)->CompanionRequest? {
        dialog.resolve(text,now:start.addingTimeInterval(delta))
    }
    for (text,want) in [("我们来猜拳吧",CompanionRequest.play),("我出剪刀",.hand(.scissors)),("再来一把",.play),
                        ("抱紧一点",.gesture(.hug)),("别挡着我",.makeWay),("先别乱动",.pin(true)),
                        ("我想专注半个小时",.focus(30)),("计时还剩多久",.focusStatus),("我在开会，你先安静一下",.quietMeeting(true)),
                        ("开完会了",.quietMeeting(false)),("现在扫到哪了",.inspectionStatus),("还要多久能扫完",.inspectionStatus),
                        ("停止检查",.stopInspection),("先暂停一下扫描",.stopInspection),("刚才扫出来的结果呢",.lastInspection),
                        ("查看扫描结果",.lastInspection),("原件缺失的在哪里",.missingCopies),("查看副本",.storedDetails("查看副本"))] {
        check(ask(text)==want,"everyday "+text)
    }
    _=ask("陪我五分钟")
    check(ask("那就计时吧",4) == .focus(5),"clarified duration")
    check(ask("不用了",5) == .endFocus,"cancel immediately after starting")
    check(ask("不用了",6) == nil,"no repeated cancellation")
    check(ask("开完会了") == .quietMeeting(false),"meeting can end early")
    check(ask("我在开会，先安静一下") == .quietMeeting(true),"meeting")
    check(ask("可以说话了") == .endFocus,"preserve focus shortcut")
    _=ask("陪我五分钟",5)
    check(ask("那就计时吧",125) != .focus(5),"expired duration")
    for q in ["最多能安全腾多少空间","只看可以重新生成的缓存","我空间快满了，先看看能清多少，别动文件"] {
        if case .care(let r)=ask(q) {check(r.readOnly && r.question == .recommendations,q)}
        else {check(false,q)}
    }
    for text in ["不要停止扫描","不要暂停检查","不要取消扫描","别取消当前检查"] {
        check(ask(text) != .stopInspection,text)
    }
    check(ask("不要检查剩下的那24组")==nil && ask("不要停止扫描") != .stopInspection,"negative commands")
    let iso=ISO8601DateFormatter()
    let cal=Calendar.current
    let anchor=cal.date(from:DateComponents(year:2026,month:6,day:10,hour:12))!
    func log(_ day:Int,_ bytes:Int,_ type:String)->String {
        let time=iso.string(from:cal.date(byAdding:.day,value:-day,to:anchor)!)
        return #"{"at":"\#(time)","event":"\#(type)","bytes":\#(bytes)}"#
    }
    let data=Data([log(15,16000000,"renew_compiler"),log(4,8000000,"renew_compiler"),log(1,4000000,"archive_cache"),
                   log(0,2000000,"clear_compiler"),log(0,1000000,"digest")].joined(separator:"\n").utf8)
    for (q,n) in [("上周自动清了多少",8000000),("最近三天自动清了多少",4000000),("我今天手动清了多少",2000000)] {
        check(CleanupHistory.summary(data,question:q,now:anchor).contains(Fmt.bytes(Int64(n))),q)
    }
    check(CleanupHistory.summary(data,question:"最近0天",now:anchor).contains("365"),"invalid period")
}
do {
    func permits(_ t:Double,visible:Bool=true,focused:Bool=true,repeated:Bool=false)->Bool {
        ChatDraft.canSubmitReturn(visible:visible,focused:focused,repeated:repeated,keyTime:t,readyTime:100)
    }
    check(permits(101),"fresh Return in key editor")
    check(!permits(99.9) && !permits(.nan),"stale key on restore")
    check(!permits(110,repeated:true) && !permits(110,focused:false) && !permits(110,visible:false),"held key, lost focus or hidden editor")
}
// The preview and the real planner share the same bounded selection rules.
do {
    let now = Date()
    let plan = PracticeSpace.plan(at: now)
    func picks(_ gain:Int64) -> [String] { plan.options(target:plan.free_bytes + gain).map(\.id) }
    check(picks(500_000_000) == ["w.art"],"local rebuild first")
    check(picks(1_000_000_000) == ["w.art","w.page"],"avoid recompiling for a small overage")
    check(picks(2_000_000_000).count == 3,"include compile cache if needed")
    check(picks(5_000_000_000).count == 3 && plan.suggestedBytes == 2_070_000_000,"no offline sacrifice")
    check(plan.headline(target:plan.free_bytes+5_000_000_000).contains("还差"),"report shortfall")
    var care = CareState()
    care.accept(plan,afterAction:false)
    check(care.picks.isEmpty,"no implicit selection on opening")
    care.select(.explore)
    check(care.picks.count == 3 && !care.picks.contains("h.offline"),"explicit recommendation")
    care.previewOnly()
    care.select(.gain(5_000_000_000))
    check(care.picks.isEmpty && care.pending(at: now).isEmpty,"read only survives a large goal")
    func extra(_ path: String, _ n:Int64 = 10) -> CarePlan {
        let c=CareChoice(id:"w.another",title:"试验",path:path,kind:"web_cache",reason:"",bytes:n)
        return CarePlan(report:plan.report,choices:plan.choices+[c],deferred:[],free_bytes:0,expires_at:plan.expires_at)
    }
    for path in ["/sample","/sample/GRAPHICS","/SAMPLE/graphics/data","/sample//other","/sample/../x","/"] {
        check(extra(path).eligible.isEmpty,"reject ambiguous plan \(path)")
    }
    check(extra("/sample/big",Int64.max).eligible.isEmpty,"reject overflowing total")
    check(extra("/sample/another").suggested.count == 3,"unknown cost remains opt-in")
}
do {
    let good = ["provider":"deepseek","baseUrl":"https://api.deepseek.com","api":"openai-completions","id":"deepseek-flash"]
    check(PetModelPolicy.accepts(good,fake:false),"effective model accepted")
    for (field,value) in [("provider","anthropic"),("provider","amazon-bedrock"),("provider","openrouter"),
                           ("id","claude"),("id","anthropic.future"),("api","anthropic-messages"),
                           ("baseUrl","https://api.deepseek.com.invalid"),("baseUrl","https://api.anthropic.com/v1"),
                           ("baseUrl","https://api.deepseek.com@third.invalid"),("baseUrl","")] {
        var bad = good
        bad[field] = value
        check(!PetModelPolicy.accepts(bad,fake:false),"reject effective override \(field)")
    }
    check(!PetModelPolicy.accepts(nil,fake:false),"missing effective model")
    let stub=["provider":"petfake","baseUrl":"http://127.0.0.1:47002/v1","api":"openai-completions","id":"fake"]
    check(PetModelPolicy.accepts(stub,fake:true) && !PetModelPolicy.accepts(stub,fake:false),"local fixture only")
}
do {
    var greeting = GreetingSequence()
    check(greeting.respond(at:1) == .wave,"first wave")
    check(greeting.respond(at:3) == .love,"second wave")
    check(greeting.respond(at:5) == .clap,"high five")
    check(greeting.respond(at:12) == .wave,"greeting resets")
    var habit = PerchHabit([Int.max,0,0])
    let frame = CGRect(x:-1000,y:0,width:1000,height:750)
    check(habit.preferred == nil,"malformed preferences")
    habit.note(x:-850,in:frame)
    check(habit.preferred == nil,"a single placement is not a habit")
    habit.note(x:-910,in:frame)
    check(habit.preferred == 0,"learn a coarse region on a second monitor")
    let surface=Platform(y:160,x0:-985,x1:-770,window:42)
    func reachable(_ point:CGPoint)->Bool {
        habit.seat([surface],frame:frame,feet:CGPoint(x:-800,y:0),pointer:point,size:100) != nil
    }
    check(reachable(.zero) && !reachable(CGPoint(x:-835,y:160)),"avoid a crowded perch")
    for _ in 1...12 {habit.note(x:0,in:frame)}
    check(habit.preferred == 2 && habit.weights.max() == 8,"learn changed preference, bounded weights")
}
// Recipes are display-only and stay independent of cleanup permission.
check(WhaleDish.allCases.count == 20 && Set(WhaleDish.allCases.map(\.name)).count == 20,"pantry recipes")
check(WhaleDish.tiles(at:URL(fileURLWithPath:"pet/assets/pantry/menu.png")).count == 20,"all twenty crops")
check(WhaleDish.recipes.count == 16 && !WhaleDish.recipes.contains(.rice) && !WhaleDish.recipes.contains(.parfait), "book contains only cleanup recipes")
check(WhaleDish.file("duplicate","/keep.JPG") == .twins,"duplicate takes precedence")
check(WhaleDish.file("cache","/Blender/Cycles") == .brownie && WhaleDish.file("cache","/Caches/GPUCache") == .jelly,"specific cache flavors")
check(WhaleDish.file("fed","/a.PSD") == .cake && WhaleDish.file("fed","/a.PSD",directory:true) == .bento,"folder shape survives file names")
check(WhaleDish.file("fed","/a.FLAC") == .donut && WhaleDish.file("fed","/a.TAR.GZ") == .croissant,"music and archives")
check(WhaleDish.file("fed","/a.unknown") == .onigiri && WhaleDish.file("render_frames","/a.png") == .popcorn,"fallback and render frames")
check(WhaleDish.file("fed","/a.pkg") == .taiyaki && WhaleDish.file("fed","/a.PDF") == .sandwich,"packages and documents")
check(PracticeSpace.plan(at:Date()).choices.map(\.dish) == [.cookie,.jelly,.brownie,.croissant],"different demo recipes")
check(WhaleDish.file("fed","/video.h264") == .popcorn && WhaleDish.file("fed","/a.mesh") == .sushi && WhaleDish.file("fed","/b.npz") == .sandwich,"media and model exports")
check(WhaleDish.file("old_download","/a.mp3") == .donut && WhaleDish.file("old_download","/a.mp4") == .popcorn, "old media flavors")
check(WhaleDish.file("fed","/tmp/a.blend") == .sushi && WhaleDish.file("fed","/tmp/a.cr3") == .cake,"distinguish sources from video")
check(WhaleDish.file("fed","/tmp/node_modules",directory:true) == .pancakes,"dependencies as a stack")
check(CleanupPolicy.allCases.count == 7 && Set(CleanupPolicy.allCases.map(\.consentKey)).count == 7, "independent opt ins")
check(WhaleDish.file("sort_download","/Downloads/sample.dmg") == .taiyaki && WhaleDish.file("sort_download","/Downloads/sample.zip") == .croissant,"same flavors after staging")
check(WhaleDish.file("sort_render","/work/proof.rgba") == .popcorn, "keep proof recipe throughout observation")

do {
    let web = DiskItem(id:"w.checked", title:"示例应用", path:"/cache/Example/Cache_Data", bytes:8400000, exact:true,
                       reason:"只处理已核验条目", actionable:true, group:"web_cache", review_only:true)
    let source = DiskItem(id:"big", title:"海边短片.mov", path:"/user/Movies/test.mov", bytes:132000000, exact:true,
                          reason:"手动核对", actionable:false, group:"review", category:"视频", usage:"近期未见活动",
                          activity:"quiet", idle_days:46,stage_id:"f.demo")
    let unknown=DiskItem(id:"unknown",title:"模型.bin",path:"/model.bin",bytes:281000000,exact:true,reason:"打开记录不全",actionable:false,group:"review",category:"AI 模型",activity:"unknown",idle_days:300)
    let b=DiskItem(id:"b",title:"Blender",path:"/cache/gpu",bytes:89000000,exact:true,reason:"",actionable:false,group:"render_cache",stage_id:"b.gpu")
    let stamp=Date()
    let r=DiskReport(scanned_at:stamp,free_bytes:80,total_bytes:200,items:[web,source,unknown,b,report.items[0]],notes:[])
    check(r.caches.map(\.id)==[web.id,"a"],"only verified cache groups count")
    check(web.canRelease && !web.canStage && web.careID == web.id && web.dish == .jelly,"web selectors never move a directory")
    check(report.items[0].careID=="h.a","home cache route")
    check(b.canStage && !b.canRelease && !b.isFrame && b.dish == .brownie && DiskFilter.frames.includes(b),"Blender staging remains reversible")
    check(!unknown.canStage && !unknown.canRelease && !DiskFilter.cold.includes(unknown),"missing timestamps do not imply idle")
    check(!group.canStage && !group.canRelease,"frame sets require a video comparison")
    check(r.valid(at:stamp.addingTimeInterval(899)) && !r.valid(at:stamp.addingTimeInterval(900)) && !r.valid(at:stamp.addingTimeInterval(-1)),"stale and future review")
    check(r.valid(at:stamp.addingTimeInterval(299),for:300) && !r.valid(at:stamp.addingTimeInterval(300),for:300),"reuse window")
    var q=DiskQuery()
    check(q.rows(r,.cold).map(\.id)==[source.id],"confirmed quiet items")
    q.text="爆米花 mov"
    check(q.rows(r,.all).map(\.id)==[source.id],"food plus extension")
    q.text="example"
    check(q.rows(r,.all).map(\.id)==[web.id],"localized path")
    check(DiskQuery.visiblePicks(["big",web.id,"a","b","unknown"],in:q.rows(r,.all))==[web.id],"hidden picks discarded")
    q=DiskQuery(category:"AI 模型",activity:"unknown")
    check(q.rows(r,.large).map(\.id)==[unknown.id],"category and activity")
    check(DiskQuery.visiblePicks([unknown.id],in:q.rows(r,.large)).isEmpty,"read-only picks never remain")
    var d=DiskInspection(report:r)
    d.picks=[web.id,"big"]
    check(!d.canCleanSelection && !d.canStageSelection,"no mixed web and file batch")
    d.picks=[web.id,"a"]
    check(d.canCleanSelection && !d.canStageSelection,"web and home may share a confirmation")
    let emptyFooter=d.restricted(to:[])
    check(emptyFooter.selected.isEmpty && !emptyFooter.canCleanSelection && !emptyFooter.canStageSelection,"zero matches shows zero selected immediately")
    let oneFooter=d.restricted(to:[web])
    check(oneFooter.selected.map(\.id)==[web.id] && oneFooter.canCleanSelection && !oneFooter.canStageSelection,"filtered subtotal and actions use the same rows")
    check(d.picks.count==2,"calculating a visible selection is pure")
    d.applyQuery(DiskQuery(text:"示例应用"),filter:.cache)
    check(d.picks==[web.id] && d.canCleanSelection && d.restricted(to:[web]).picks==d.picks,"query immediately enables the smaller confirmed batch")
    d.applyQuery(DiskQuery(),filter:.cache)
    check(d.picks==[web.id],"widening does not restore hidden rows")
    d.applyQuery(DiskQuery(text:"unmatched"),filter:.cache)
    check(d.selected.isEmpty && !d.canCleanSelection,"empty query clears in the input transaction")
    d.picks=[web.id]
    d.applyQuery(DiskQuery(),filter:.all)
    check(d.picks.isEmpty,"summary does not retain a hidden selection")
    let receipt=DiskReceipt(batch:"one",count:1,bytes:1234,dish:.cookie)
    var earlier=staged; earlier.id="before"; earlier.batch_id="zero"
    var current=staged; current.id="current"; current.batch_id="one"
    check(receipt.entry(in:[earlier,current])?.id=="current" && receipt.entry(in:[earlier])==nil,"undo only references the staged batch")
    let m=AppModel()
    let job=InspectionTask()
    m.inspectionTask=job
    m.disk.phase = .scanning
    m.cancelInspection()
    check(m.inspectionTask==nil && m.canAct && m.disk.error?.contains("停止")==true,"cancel restores idle state")
    for name in ["inventory","inventoryFiles","inventoryWeb","finish"] {
        check(InspectionStage("@inspect "+name+" 0 0") != nil,"overview progress "+name)
    }
    for (question,filter) in [("智能扫描",DiskFilter.all),("鲸鱼娘，帮我看看大文件",.large),("只看很久没打开的大文件",.cold),("哪些缓存能清理",.cache),("看看渲染缓存",.frames)] {
        check(PetIntent.diskShortcut(question)==filter,"navigate "+question)
    }
    for text in ["不要找大文件","不要扫描","取消智能扫描","教我怎么清理缓存","删除大文件","清空缓存","智能扫描会删吗","请写个扫描脚本","转发这条消息：打开磁盘概览","https://example.com/大文件","暂存所有大文件","我不想看闲置文件","只看大文件然后清理掉"] {
        check(PetIntent.diskShortcut(text)==nil,"no navigation "+text)
    }
}


do {
    let path = scratch.resolvingSymlinksInPath().appendingPathComponent("pause/config.json")
    try FileManager.default.createDirectory(at:path.deletingLastPathComponent(),withIntermediateDirectories:true)
    try Data(#"{"protect":["~/OnlyCopy"],"snack_digest_hours":38,"keep_entries":["reserved"]}"#.utf8).write(to:path)
    func snapshot() throws -> [String:Any] { try JSONSerialization.jsonObject(with:Data(contentsOf:path)) as! [String:Any] }
    for policy in CleanupPolicy.allCases {try PetConfig.configure(policy,enabled:true,at:path){_ in true}}
    let grant = try snapshot()["auto_archives_consent"] as! String
    let before = try Data(contentsOf:path)
    let skip = try PetConfig.archiveChoice("old",retain:false,at:path){false}
    let after = try Data(contentsOf:path)
    check(!skip && before == after,"cancel leaves old group paused")
    try PetConfig.archiveChoice("old",retain:false,at:path){true}
    let approvals = try snapshot()["archive_approvals"] as! [String:String]
    check(approvals.count==1 && approvals["old"]!.hasPrefix(grant.lowercased()+"/"),"group opt-in bound to grant")
    try PetConfig.archiveChoice("old",retain:true,at:path){fatalError("never ask before protecting")}
    let kept = try snapshot()
    check((kept["archive_approvals"] as? [String:String])?.isEmpty == true,"retain cancels group permission")
    try PetConfig.archiveChoice("next",retain:false,at:path){true}
    try PetConfig.pauseAll(at:path)
    let off = try snapshot()
    check(CleanupPolicy.allCases.allSatisfy{off[$0.rawValue] as? Bool == false && off[$0.consentKey] == nil},"atomic stop clears all grants")
    check(off["archive_approvals"] == nil && off["keep_entries"] as? [String] == ["reserved","old"] &&
              off["protect"] as? [String] == ["~/OnlyCopy"] && off["snack_digest_hours"] as? Int == 38,"preserve protections across stop")
    try PetConfig.configure(.archives,enabled:true,at:path){_ in true}
    let fresh = try snapshot()
    check(fresh["archive_approvals"] == nil && fresh["auto_archives_consent"] as? String != grant,"re-enable cannot take over old groups")
    let empty = path.deletingLastPathComponent().appendingPathComponent("absent")
    try PetConfig.pauseAll(at:empty)
    check(!FileManager.default.fileExists(atPath:empty.path),"no side effect for a new user")
} catch { fatalError("pause checks \(error)") }
do {
    var intent=ConversationIntent()
    func askSafety(_ text:String)->CompanionRequest? {intent.resolve(text,now:Date())}
    for phrase in ["先别删","先别删东西","暂停自动清理","关闭所有自动清理","取消自动清理","请停止自动清理"] {
        check(askSafety(phrase) == .pauseAllCleanup, "global stop "+phrase)
    }
    for phrase in ["停止扫描","扫描一下先别删","只看，不删除","别暂停自动清理","你可以暂停自动清理吗","“暂停自动清理”","教我关闭所有自动清理","先别删？","先别删，帮我整理一下"] {
        check(askSafety(phrase) != .pauseAllCleanup, "no settings change "+phrase)
    }
    check(askSafety("会自动删除安装包吗") == .packageSafety,"package-aware answer")
    check(askSafety("我开了哪些自动清理") == .cleanupSettings,"show active policies")
    check(askSafety("我想保护一个文件夹") == .protectFiles,"open protections")
    check(askSafety("我的文件怎么不见了") == .stomach,"recovery without action")
    check(PetIntent.aiScope("frames") == .frames && PetIntent.aiScope("all --confirm") == nil && PetIntent.aiScope("digest") == nil,"fixed AI views only")
    check(askSafety("帮我整理大文件") == .findFiles(.large,""),"organize without selecting")
    check(askSafety("整理 大文件 Blender 视频") == .findFiles(.large,"Blender 视频"),"AI review phrase")
    for phrase in ["不要查找大文件","整理大文件并删除","整理 /Users/test/hidden","查找并清空","整理全部后移到胃里"] {
        check(PetIntent.assistedReview(phrase)==nil,"no actions in read-only review")
    }
}
do {
    let sample = URL(fileURLWithPath:"/Applications/Whale Test.app/Contents/Resources/dustkeeper-pet")
    let config = AssistantSetup.config(for:sample)!
    let root = try JSONSerialization.jsonObject(with:Data(config.utf8)) as! [String:Any]
    let launch = (root["mcpServers"] as! [String:Any])["whale"] as! [String:Any]
    check(launch.count == 2 && launch["command"] as? String == sample.path && launch["args"] as? [String] == ["assist-mcp"],"fixed read-only invocation")
}
// Chat, dictation and the pet menu resolve the same local inventory requests.
do {
    var dialog = ConversationIntent()
    func ask(_ text: String) -> CompanionRequest? {
        dialog.resolve(text, now: Date(timeIntervalSince1970: 800_000))
    }
    for (text, scope, term) in [
        ("帮我找一下最近生成的 AI 视频", DiskFilter.videos, ""),
        ("刚刚生成的视频占了多少空间", .videos, ""),
        ("请列出 ComfyUI 生成的视频", .videos, "ComfyUI"),
        ("找出重复下载的大模型", .duplicates, ""),
        ("哪些 AI 模型是重复的？", .duplicates, ""),
        ("AI 模型有重复的吗", .duplicates, ""),
        ("查找我刚刚生成的 AI 视频", .videos, ""),
        ("看看 ComfyUI 里重复下载的模型", .duplicates, "ComfyUI"),
        ("我的 AI 模型占了多少空间", .models, ""),
        ("查找 ComfyUI 模型", .models, "ComfyUI"),
        ("把用不到的 ComfyUI 临时文件列出来", .creative, "ComfyUI"),
        ("看看 comfyui 的临时目录", .creative, "ComfyUI"),
        ("查看创作工作区", .creative, ""),
        ("帮我看看哪些渲染缓存能删", .renderCaches, ""),
        ("渲染缓存里哪些可以清理？", .renderCaches, ""),
        ("先别删，看看 Blender 渲染缓存", .renderCaches, "Blender")
    ] {
        check(ask(text) == .findFiles(scope, term), "inventory only " + text)
    }
    for (key, label, filter) in [
        ("models","AI 模型",DiskFilter.models), ("duplicates","重复模型",.duplicates), ("creative","创作工作区",.creative),
        ("videos","视频",.videos), ("renderCaches","渲染缓存",.renderCaches)
    ] {
        let text = "整理 " + label
        check(PetIntent.aiScope(key) == filter && PetIntent.aiScope(key + " --confirm") == nil, "exact AI scope " + key)
        check(ask(text) == .findFiles(filter,""), "suggested MCP view " + text)
        check(ask(text + " ComfyUI clip_01") == .findFiles(filter,"ComfyUI clip_01"), "keyword view " + text)
        for suffix in [" 执行", " 并删除", " 授权", " --confirm", " ／tmp／a"] {
            check(PetIntent.assistedReview(text + suffix) == nil, "no action suffix " + text + suffix)
        }
    }
    check(ask("整理 视频 重复模型") == .findFiles(.videos,"重复模型"), "keep named view")
    for text in ["我想把所有的自动清理都关掉", "鲸鱼娘，帮我把自动清理全部关掉吧！",
                 "我希望关闭所有的自动删除", "先别删，我只想看看", "先别删除，我只想看一下"] {
        check(ask(text) == .pauseAllCleanup, "explicit stop " + text)
    }
    for text in ["不要把所有自动清理关掉", "我不想关掉自动清理", "自动清理都关掉了吗",
                 "可以把自动清理关掉吗", "我想把所有的自动清理都关掉？", "先别删，我只想看看？",
                 "『先别删』", "'暂停自动清理'", "朋友说先别删，我只想看看", "教我怎么暂停自动清理",
                 "我怕误删", "停止本次检查", "扫描一下先别删", "先别删，帮我腾出5GB"] {
        check(ask(text) != .pauseAllCleanup, "do not change permissions " + text)
    }
    for text in ["扫描一下先别删", "我怕误删，先帮我看一下", "只看看，不删除"] {
        check(ask(text) == .care(CareRequest(goal:.explore, readOnly:true)), "one inspection " + text)
    }
    for (text, bytes) in [("下次生成视频需要 5 GB，帮我腾出来", Int64(5_000_000_000)),
                          ("下次渲染视频需要 1.5 GiB，先帮我腾出来", 1_610_612_736),
                          ("生成视频还需要五个G，请帮我腾出来，先别删", 5_000_000_000)] {
        check(ask(text) == .care(CareRequest(goal:.gain(bytes), readOnly:true)), "plan only " + text)
    }
    for text in ["请帮我生成视频", "渲染视频", "不要找我的 AI 视频", "不想看 ComfyUI 模型", "别帮我查找重复下载的大模型",
                 "朋友说帮我找一下最近生成的 AI 视频", "「列出 ComfyUI 临时文件」", "查找并删除模型",
                 "查找模型然后自动清理", "查找 ComfyUI 视频并授权", "整理模型并执行", "删除全部渲染缓存",
                 "下次生成视频需要5GB", "下次生成视频需要1,5GB，帮我腾出来", "下次生成视频需要5GB，不要帮我腾出来",
                 "查找 AI 模型 直接放到废纸篓", "整理 AI 模型 自动处理", "转述：帮我腾出空间",
                 "下次生成视频需要5GB，帮我腾出空间并授权", "下次生成视频需要5GB，帮我腾出空间并执行",
                 "下次生成视频需要5GB，帮我腾出来并执行", "下次生成视频需要5GB，先清空缓存"] {
        let request = ask(text)
        if case .findFiles = request { check(false, "unexpected inventory " + text) }
        if case .care = request { check(false, "unexpected plan " + text) }
        check(PetIntent.diskShortcut(text) == nil && PetIntent.assistedReview(text) == nil &&
              !PetIntent.diskReview(text) && PetIntent.foodReview(text) == nil, "no fallback scan " + text)
    }
}

do {
    let now=Date()
    var state=CareState()
    var a=ConversationIntent()
    check(a.resolve("先查占用",now:now) == .care(CareRequest(goal:.explore,readOnly:true)),"first scan words")
    let plan=PracticeSpace.plan(at:now)
    state.request=CareRequest(goal:.gain(5_000_000_000),readOnly:true)
    state.accept(plan,afterAction:false)
    check(state.picks.isEmpty && state.pending(at:now).isEmpty,"guided preview does not select")
    check(!state.prepareForReview(at:plan.expires_at) && state.request.readOnly,"expired preview never starts review")
    check(state.prepareForReview(at:now) && state.pending(at:now).count==3 && state.target==plan.free_bytes+5_000_000_000,"explicit transition retains user's goal")
    check(!state.prepareForReview(at:now),"no double transition")
    state.previewOnly()
    check(state.picks.isEmpty && state.pending(at:now).isEmpty,"back to preview")
    var pulse=DiskPulse()
    func add(_ sec:Double,_ gb:Int64){
        pulse.record(DiskReading(date:now.addingTimeInterval(sec),free:gb*1_000_000_000,total:500_000_000_000))
    }
    add(0,48);add(30,47);add(60,46)
    let floor:Int64=40_000_000_000
    check(pulse.runway(floor:floor)?.minutes==nil,"do not predict from a single burst")
    add(90,45)
    check(pulse.runway(floor:floor)?.minutes==3,"conservative ETA")
    check(pulse.reserveWarning(floor,at:now.addingTimeInterval(90)) != nil && pulse.pressure == .normal,"warning does not activate pressure cleanup")
    check(pulse.reserveWarning(floor,at:now.addingTimeInterval(90)) == nil,"throttle reserve")
    add(120,39)
    check(pulse.reserveWarning(floor,at:now.addingTimeInterval(120))?.contains("还差")==true,"reserve crossed")
    add(150,43)
    check(pulse.runway(floor:floor)?.minutes==nil && pulse.runway(floor:0)==nil,"no ETA after rebound or when disabled")
    add(600,43)
    check(pulse.reserveWarning(floor,at:now.addingTimeInterval(700))==nil,"stale notices suppressed")
    var model=DiskItem(id:"sample",title:"frame.gguf",path:"/sample/a.gguf",bytes:120,exact:true,reason:"",actionable:true,group:"creator",category:"AI 模型")
    model.stage_id="f.unsafe"
    model.origin="ComfyUI"
    model.duplicate_group=1
    check(model.isModel && !model.canStage && !model.canRelease && model.dish == .sushi,"model read-only")
    check(DiskFilter.models.includes(model) && DiskFilter.creative.includes(model) && DiskFilter.duplicates.includes(model),"creation scopes")
    let report=DiskReport(scanned_at:now,free_bytes:1,total_bytes:5,items:[model],notes:[])
    check(DiskQuery(text:"ComfyUI").rows(report,.models).count==1,"source name searchable")
}
do {
    let plan=PracticeSpace.plan(at:Date())
    let stamp=plan.report.scanned_at
    let before=DiskReading(date:stamp.addingTimeInterval(-30),free:42,total:50,swap:nil,swapAllocated:nil)
    let after=DiskReading(date:stamp.addingTimeInterval(30),free:27,total:50,swap:nil,swapAllocated:nil)
    check(plan.availableNow(before)==plan.free_bytes && plan.availableNow(nil)==plan.free_bytes,"fresh plan wins over old status")
    check(plan.availableNow(after)==27,"live reserve follows newer sample")
}
do {
    let stamp=Date()
    let point=SpaceCheckpoint(at:stamp,processed:1_000_000_000,before:15_000_000_000,after:15_100_000_000)
    let reading=DiskReading(date:stamp.addingTimeInterval(180),free:14_000_000_000,total:30_000_000_000)
    check(point.valid(at:stamp) && !point.valid(at:stamp.addingTimeInterval(7*86400)),"checkpoint expiry")
    check(point.change(reading,at:stamp)==nil && point.change(reading,at:stamp.addingTimeInterval(400))==nil,"checkpoint rejects stale measurement")
    check(point.change(reading,at:reading.date)?.contains("减少")==true,"net change uses measured free space")
    check(!SpaceCheckpoint(at:stamp,processed:1,before:-1,after:0).valid(at:stamp),"invalid checkpoint ignored")
}
do {
    func make(_ name:String,_ category:String?,_ origin:String?) -> DiskItem {
        var x=DiskItem(id:name,title:name,path:"/sample/"+name,bytes:100,exact:true,reason:"",actionable:false,group:"review")
        x.category=category
        x.origin=origin
        return x
    }
    let set=[make("clip","视频","ComfyUI"),make("other","压缩包",nil),make("model","AI 模型","LM Studio"),make("tmp",nil,nil)]
    let report=DiskReport(scanned_at:Date(),free_bytes:100,total_bytes:500,items:set,notes:[])
    let card=DiskQuery(overviewOnly:true)
    check(card.ordered(report,.creative).map(\.id)==["clip"],"creative card keeps model separate")
    check(card.ordered(report,.large).map(\.id)==["other"],"other files card does not reopen all large files")
    check(card.ordered(report,.review).map(\.id)==["tmp"],"review card")
    check(DiskQuery().ordered(report,.creative).count==2 && DiskQuery().ordered(report,.large).count==3,"direct tabs include all")
    check(DiskQuery(text:"clip",overviewOnly:true).rows(report,.large).isEmpty,"card search cannot widen scope")
    for scope in [DiskFilter.creative,.large,.frames,.review,.projects,.models] {
        check(Set(card.rows(report,scope).map(\.id))==Set(set.filter(scope.includesOnOverview).map(\.id)),"overview matches rows "+scope.rawValue)
    }
}

// A figure quoted from a creator inventory is not a space target.
do {
    var dialog = ConversationIntent()
    let now = Date(timeIntervalSince1970: 845_000)
    func ask(_ text: String) -> CompanionRequest? { dialog.resolve(text, now: now) }
    for text in ["这98.07G创作相关的文件，哪些是真的没用了？", "鲸鱼娘，创作文件占了 98.07 GB，哪些能删？",
                 "这些创作文件还能再深入判断吗", "找出工作目录的重复副本", "查找工作目录里的重复文件",
                 "看看工作目录下的重复副本", "这些创作文件能省多少空间？", "先别删，看看创作文件哪些能安全清理",
                 "开启目标模式", "目标模式，先别删，看看能省多少"] {
        check(ask(text) == .creatorGoal(nil) && CompanionRequest.parse(text) == .creatorGoal(nil), text)
    }
    for (text, goal) in [("目标模式腾出10GB", CareGoal.gain(10_000_000_000)),
                         ("开启目标模式，先别删，帮我腾出 1.5 GiB", .gain(1_610_612_736)),
                         ("目标模式：留足三十个G，先别删", .floor(30_000_000_000))] {
        check(ask(text) == .creatorGoal(goal) && CompanionRequest.parse(text) == .creatorGoal(goal), text)
    }
    check(ask("腾出10GB") == .care(CareRequest(goal:.gain(10_000_000_000))), "plain gain")
    check(ask("留足30GB") == .care(CareRequest(goal:.floor(30_000_000_000))), "plain floor")
    check(ask("还差多少") == .careQuestion(.gap), "plain gap")
    check(ask("目标模式还差多少？") == .careQuestion(.gap), "goal status does not launch a scan")
    check(ask("先别删，看看能省多少") == .care(CareRequest(goal:.explore, readOnly:true, question:.recommendations)), "estimate only")
    check(ask("先别删") == .pauseAllCleanup && ask("停止检查") == .stopInspection, "stop controls")
    for text in ["创作文件占了98.07G", "目标模式98.07G", "目标模式腾出1,5GB", "目标模式腾出5GB和3GB",
                 "不要开启目标模式", "不要再深入判断这些创作文件", "别找工作目录的重复副本",
                 "朋友说开启目标模式", "「目标模式腾出5GB」", "怎么开启目标模式", "目标模式腾出10GB并执行",
                 "找出工作目录的重复副本并删除", "直接删掉这些创作文件", "目标模式自动删除所有副本"] {
        for request in [ask(text), CompanionRequest.parse(text)] {
            check(request == nil, "no goal, scan or control change " + text)
        }
    }
}


// One target persists across a refresh. Selecting, pausing and measuring
// do not implicitly consent to changing a path or start a new increment.
do {
    let now=Date(timeIntervalSince1970:1700000000)
    let gb:Int64=1_000_000_000
    let disk=DiskReading(date:now,free:15*gb,total:200*gb)
    let gain=SpaceGoal(.gain(10*gb),free:disk.free,total:disk.total,at:now)!
    let absolute=SpaceGoal(.floor(20*gb),free:disk.free,total:disk.total,at:now)!
    check(gain.target==25*gb && absolute.target==20*gb,"floor and gain differ")
    check(gain.gap(17*gb)==8*gb && gain.progress(20*gb)==0.5,"fixed target after refresh")
    check(gain.gap(10*gb)==15*gb && gain.progress(10*gb)==0,"disk refilled")
    check(gain.movement(10*gb)?.contains("少 ")==true && gain.movement(20*gb)?.contains("多 ")==true,"volume change direction")
    check(gain.movement(15*gb)==nil && gain.movement(-1)==nil,"no false trend on stable or unknown reading")
    check(gain.movement(15*gb+250_000)==nil,"suppress trivial flicker")
    check(absolute.gap(30*gb)==0 && absolute.progress(22*gb)==1,"floor reached")
    check(SpaceGoal(.gain(190*gb),free:disk.free,total:disk.total,at:now)==nil,"gain exceeds volume")
    check(SpaceGoal(.floor(0),free:disk.free,total:disk.total,at:now)==nil,"invalid floor")
    check(!gain.valid(at:now.addingTimeInterval(-1),total:disk.total),"future session")
    check(!gain.valid(at:now.addingTimeInterval(604800),total:disk.total),"seven-day cap")
    let suite="whale-goal-tests-"+UUID().uuidString
    let defaults=UserDefaults(suiteName:suite)!
    defer{defaults.removePersistentDomain(forName:suite)}
    SpaceGoal.save(gain,defaults:defaults)
    check(SpaceGoal.load(defaults:defaults,reading:disk)==gain,"reload original target")
    let saved=defaults.data(forKey:SpaceGoal.key)!
    let dictionary=try! JSONSerialization.jsonObject(with:saved) as! [String:Any]
    check(Set(dictionary.keys)==Set(["baseline","began","target","incremental","capacity"]),"no paths or consent in saved goal")
    SpaceGoal.save(nil,defaults:defaults)
    check(SpaceGoal.load(defaults:defaults,reading:disk)==nil,"end goal")
    func file(_ id:Int,_ size:Int64,_ delivered:Bool=false)->SharedWorkCopy{
        SharedWorkCopy(id:"G1.\(id)",path:"/work/demo\(id).jpg",keep:"/outputs/peer.jpg",project:"画册",kind:"图像副本",bytes:size,days:5,delivered:delivered,in_overview:false)
    }
    let items=[file(1,6*gb),file(2,4*gb),file(3,gb),file(4,gb,true)]
    let r=GoalState.recommend(items,gap:7*gb)
    check(r==["G1.1","G1.4"],"smaller tail and a delivered witness")
    check(GoalState.recommend(items,gap:0).isEmpty,"no selection after target reached")
    check(GoalState.recommend(items,gap:gb/2)==["G1.4"],"closest small item")
    let many=(0..<800).map{file($0,2_000_000)}
    check(GoalState.recommend(many,gap:gb*10).count==GoalState.maxBatch,"batch bounded")
    check(items[0].matches("画册") && items[0].matches("demo1") && !items[0].matches("demo4"),"goal search")
    func analysis(_ rows:[SharedWorkCopy],pending:Bool=false)->GoalAnalysis{
        GoalAnalysis(free_bytes:disk.free,expires_at:now.addingTimeInterval(1800),choices:rows,overview:[],overview_bytes:0,overview_savings:0,saving_bytes:rows.reduce(0){$0+$1.bytes},visited:10,compared:5,limited:false,overview_limited:false,pending:pending,blocked:nil)
    }
    let valid=analysis(items)
    var watch=analysis([])
    let inspected=CopyObservation(code:"read",reason:"近期读过，先保留。",count:2,bytes:4*gb)
    watch.observations=[inspected]
    check(watch.sound && watch.observationLabel?.contains("暂留 2 份")==true && watch.observationLabel?.contains("未计入")==true,"explain reserved duplicate bytes separately")
    check(ReserveItem.catalog(work:watch,care:nil,older:false,at:now).isEmpty && watch.saving_bytes==0,"read evidence never produces a selection")
    var heldState=GoalState()
    heldState.plan=watch
    check(heldState.answer(disk,at:now).contains("近期读过") && !heldState.answer(disk,at:now).contains("没有核实"),"chat explains the protection")
    let origin=CopyObservation(code:"origin",reason:"无法保留来源",count:3,bytes:gb)
    let dates=CopyObservation(code:"dates",reason:"无法保留时间",count:1,bytes:gb)
    check(watch.incompatibleNote==nil,"recent activity is not a permanent conflict")
    watch.observations=[inspected,origin]
    heldState.plan=watch
    check(watch.incompatibleNote?.contains("3 份")==true && heldState.answer(disk,at:now).contains("来源"),"pair failures remain clear behind larger activity holds")
    check(watch.saving_bytes==0 && ReserveItem.catalog(work:watch,care:nil,older:false,at:now).isEmpty,"known mismatch is not a benefit or action")
    watch.observations=[origin,dates]
    check(watch.incompatibleNote?.contains("4 份")==true && watch.incompatibleNote?.contains("时间")==true,"two types of verified mismatch")
    watch.observations=[inspected,inspected]
    check(!watch.sound && watch.observationLabel==nil,"malformed observations do not enter the offer")
    watch.observations=[CopyObservation(code:"large",reason:"bad",count:Int.max,bytes:Int64.max)]
    check(!watch.sound && watch.observationLabel==nil,"oversized counts rejected before addition")
    check(valid.observationLabel==nil,"older plans still load without protection groups")
    var transfer=GoalState()
    transfer.session=nil
    transfer.plan=valid
    transfer.recheck([items[0]],at:now,reading:disk,samePlan:true)
    check(transfer.selection==[items[0].id],"same-plan estimate keeps only the explicit selection")
    var old=items[0],revived=items[0],changed=items[1]
    old.revision="r1";revived.revision="r1";changed.revision="r2"
    transfer.plan=analysis([revived,changed])
    transfer.recheck([old,items[1]],at:now,reading:disk)
    check(transfer.selection==[revived.id],"only matching pairs carry across refresh")
    revived.revision="other"
    transfer.plan=analysis([revived])
    transfer.recheck([old],at:now,reading:disk)
    check(transfer.selection.isEmpty,"same path does not carry approval")
    transfer.session=SpaceGoal(.floor(disk.free),free:disk.free,total:disk.total,at:now)
    transfer.plan=analysis([old])
    transfer.recheck([old],at:now,reading:disk,samePlan:true)
    check(transfer.selection.isEmpty && transfer.selectionNote?.contains("满足")==true,"goal already met clears draft")
    let narrowed=GoalProjection(rows:[items[0]],selection:[],plan:valid,gap:7*gb,filtered:true)
    check(narrowed.amount==6*gb && narrowed.remaining==gb && narrowed.title.contains("筛选"),"only filtered work counts")
    let empty=GoalProjection(rows:[],selection:r,plan:valid,gap:7*gb,filtered:true)
    check(empty.amount==0 && empty.remaining==7*gb && !empty.title.contains("可省") && empty.hint.contains("清除筛选"),"empty results do not claim benefits")
    let partial=GoalProjection(rows:items,selection:r,plan:valid,gap:8*gb,filtered:false)
    check(partial.remaining==gb && partial.pickedCount==2 && partial.title.contains("已选") && partial.amount==7*gb,"only selected bytes projected")
    let capped=GoalProjection(rows:many,selection:GoalState.recommend(many,gap:gb*10),plan:analysis(many),gap:10*gb,filtered:false)
    check(capped.amount==1_536_000_000 && capped.hint.contains("已选满 768"),"explain batch ceiling")
    let all=GoalProjection(rows:many,selection:[],plan:analysis(many),gap:10*gb,filtered:false)
    check(all.shown==1_600_000_000 && all.hint.contains("最多选 768"),"all results distinct from one batch")
    check(GoalProjection(rows:items,selection:r,plan:valid,gap:0,filtered:false).title.contains("已达标"),"hide projected saving when met")
    let frames=FrameEvidence(count:12,nearby:2,matching:3,extra:1_200_000,complete:false,note:"帧号有缺口")
    let bucket=GoalBucket(kind:"保留逐帧素材",reason:"保留",count:1,bytes:gb,files:[GoalFinding(frames:frames,path:"/test",bytes:gb,counterpart:nil,idle_days:10)])
    check(bucket.detail.contains("已核实 0/1") && bucket.detail.contains("不计入") && frames.line.contains("附近有 2 个视频"),"frame overlap never becomes a saving")
    check(InspectionStage("@inspect goalEvidence 0 0")?.label.contains("压缩包")==true,"evidence step")
    check(valid.sound && valid.valid(at:now),"valid plan")
    check(!analysis(items+items).sound && !analysis(items,pending:true).valid(at:now),"ambiguous and interrupted plans blocked")
    check(!valid.valid(at:now.addingTimeInterval(1800)) && !valid.valid(at:now.addingTimeInterval(-4)),"time bounds")
    var state=GoalState()
    state.session=gain
    state.plan=valid
    check(state.candidates(at:now,reading:disk).isEmpty,"nothing preselected")
    state.selection=r
    state.restrictSelection(to:[items[0]])
    check(state.selection==["G1.1"],"filter drops hidden picks")
    check(state.candidates(at:now,reading:nil).isEmpty && state.candidates(at:now,reading:disk).count==1,"no measurement blocks")
    state.selection.insert("foreign")
    check(state.candidates(at:now,reading:disk).isEmpty,"invalid selection blocks")
    state.selection=r
    state.phase = .reviewing
    check(state.candidates(at:now,reading:disk).isEmpty,"single confirmation")
    state.phase = .idle
    check(state.candidates(at:now,reading:DiskReading(date:now,free:25*gb,total:disk.total)).isEmpty,"enough after confirmation")
    check(InspectionStage("@inspect goalWalk 20000 0")?.count != nil && InspectionStage("@inspect goalCompare 20 10")==nil,"walking and compare progress")
    let receipt=GoalReceipt(before_bytes:15*gb,after_bytes:25*gb,target_bytes:25*gb,shared_bytes:5*gb,done:["G1.1"],skipped:[],pending:false,pending_id:nil,stopped:5,reason:"复核时已达到目标，已停止共享")
    let initialDisk=DiskReading(date:now,free:15*gb,total:100*gb,volume:"same")
    func finished(_ free:Int64,_ mount:String="same",_ interval:TimeInterval=2)->DiskReading{
        DiskReading(date:now.addingTimeInterval(interval),free:free,total:100*gb,volume:mount)
    }
    check(receipt.resampled(from:initialDisk,to:finished(26*gb)).after_bytes==26*gb,"observe delayed volume release")
    check(receipt.resampled(from:initialDisk,to:finished(12*gb)).after_bytes==12*gb,"concurrent writes may outweigh shared bytes")
    check(receipt.resampled(from:initialDisk,to:finished(20*gb,"moved")).after_bytes==nil,"do not mix mounts")
    check(receipt.resampled(from:initialDisk,to:finished(30*gb,"same",-1)).after_bytes==nil,"reject stale reading")
    check(receipt.resampled(from:initialDisk,to:nil).after_bytes==nil,"do not infer net space")
    check(receipt.status.contains("达标后保留") && receipt.summary.contains("原独占") && receipt.summary.contains("净变化"),"separate allocation and measured change")
}


do {
    // ISO8601DateFormatter can round the last half millisecond into the next second.
    // Keep the fixture at a whole second so the future-record guard stays deterministic.
    let now=Date(timeIntervalSince1970:1_700_000_000)
    func ask(_ q:String)->CompanionRequest? {var flow=ConversationIntent();return flow.resolve(q,now:now)}
    for q in ["停止共享","停止后续处理","暂停清理","停止检查","请立即停止清理","这轮先别删"] {
        check(ask(q) == .stopInspection,"local stop \(q)")
    }
    for q in ["别再删了","不许再删了","停止自动清理"] {
        check(ask(q) == .pauseAllCleanup,"veto \(q)")
    }
    for q in ["不要停止共享","别停止检查","怎么停止共享","停止共享？","你知道怎样暂停自动清理吗","「停止后续处理」","翻译别再删了","继续清理"] {
        let r=ask(q)
        check(r != .stopInspection && r != .pauseAllCleanup && r != .endGoal,"not an order \(q)")
    }
    check(ask("结束目标") == .endGoal,"discard session")
    let at=ISO8601DateFormatter().string(from:now)
    func row(_ event:String,_ n:Int,_ key:String?=nil,_ more:String="")->String {
        let id=key.map{",\"operation_id\":\"\($0)\",\"origin\":\"desktop\""} ?? ""
        return "{\"at\":\"\(at)\",\"event\":\"\(event)\",\"automatic\":false,\"bytes\":\(n)\(id)\(more)}"
    }
    let old=(1...7).map{row("web_cache",1000000*$0)}
    let legacy=CleanupHistory.summary(Data(old.joined(separator:"\n").utf8),question:"刚才你自己清了多少",now:now)
    check(legacy.contains("缺少批次") && legacy.contains(Fmt.bytes(7000000)),"never infer a batch from timestamps")
    let fresh=[row("digest",4000000,"other"),row("web_cache",1000000,"new"),row("clear_compiler",5000000,"new"),row("care_receipt",6000000,"new",",\"completed\":1,\"partial\":1,\"stopped\":3,\"skipped\":2"),row("goal_shared",9000000,"share",",\"exclusive_bytes\":3000000")]
    let data=Data((old+fresh).joined(separator:"\n").utf8)
    for q in ["刚才你自己清了多少","上次手动清了多少"]{
        let text=CleanupHistory.summary(data,question:q,now:now)
        check(text.contains(Fmt.bytes(6000000)) && text.contains("部分完成 1") && text.contains("未开始 3"),"batch \(q)")
    }
    let beforeRecord=now.addingTimeInterval(-0.00025)
    check(CleanupHistory.totals(data,at:beforeRecord).deleted==0 &&
          CleanupHistory.summary(data,question:"刚才你自己清了多少",now:beforeRecord).contains("没有可确认"),
          "ignore even slightly future-dated receipts without joining batches")
    let agg=CleanupHistory.totals(data,at:now)
    check(agg.manual==38000000 && agg.shared==3000000 && agg.automatic==0,"no double-counted receipts or APFS")
    let part=CareResult(deleted_bytes:9000,before_bytes:500,target_bytes:510,after_bytes:510,deleted_count:0,stopped:0,skipped:[],partial:[.init(id:"w.x",why:"已达到目标",files:1,remaining:128,bytes:9000)],files:1)
    check(part.summary.contains("还剩 128 个") && !part.summary.contains("没有删除"),"interrupted group is not a full skip")
}


do {
    let now=Date()
    func service(_ seconds:Int,_ generation:UInt32=7,_ role:ServiceRole = .gradle,rss:Int64=13_000_000)->ServiceEvidence {
        let identity=ServiceIdentity(pid:501,uid:502,start:13,parent:1,parentStart:4,
            executable:"/Applications/Fixture/worker",cwd:"/fixture",generation:generation)
        return ServiceEvidence(id:identity,title:"Fixture",role:role,date:now.addingTimeInterval(Double(seconds)),
            uptime:Double(seconds+1),footprint:2_000_000_000,rss:rss,cpu:Double(seconds)/1000,
            consumers:0,listeners:1,managed:true,completion:12)
    }
    var book=ServiceLedger()
    let series=stride(from:0,through:480,by:10).map{$0}
    let trail=series.map{book.update([service($0)])[0]}
    check(trail.dropLast().allSatisfy{!$0.eligible} && trail.last!.eligible,"single observation never permits exit")
    let last=trail.last!
    check(last.sample.rank==2_000_000_000 && last.sample.rank != last.sample.rss,"footprint and RSS are separate")
    check(ExitReview(last,now:520)==nil,"stale prompt")
    let approval=ExitReview(last,now:481)!
    let monitor=ResourceMonitor()
    monitor.rows=[last]
    monitor.permitsExit={_,_ in false}
    check(monitor.candidates.isEmpty,"no suggestion after the goal or when the service is held")
    monitor.review=approval;monitor.query="write"
    check(monitor.review==nil,"search change cancels service confirmation")
    monitor.review=approval;monitor.filter=2
    check(monitor.review==nil,"filter changes revoke service approval")
    monitor.review=approval;monitor.focus=last.id
    check(monitor.review==nil,"service scope changes revoke approval")
    monitor.review=approval;monitor.tab=1
    check(monitor.review==nil,"other resource page cancels")
    monitor.review=approval;monitor.suspendServiceReview()
    check(monitor.review==nil && monitor.focus==nil,"build re-entry clears service and approval")
    var tested=book
    let next=tested.update([service(490)])[0]
    check(approval.valid(next,at:491) && !approval.valid(next,at:493.5) && !approval.valid(last,at:490),"one final observation with a freshness limit")
    for i in 0..<13{
        var modified=book
        var current=service(490)
        switch i {
        case 0:current.consumers=1
        case 1:current.busy=true
        case 2:current.completion=0
        case 3:current.observed=false
        case 4:current=service(490,13)
        case 5:current=service(530)
        case 6:current=service(490,7,.editor)
        case 7:current.childCount=1
        case 8:current.exited=true
        case 9:current=service(490,rss:0)
        case 10:current.consumers=nil
        case 11:current=service(490,0)
        default:current.completion=480
        }
        let row=modified.update([current])[0]
        check(!row.eligible && !approval.valid(row,at:491),"revocation \(i)")
    }
    var rapid=book
    var busy=service(492)
    busy.consumers=1
    let revoked=rapid.update([busy])[0]
    let quiet=rapid.update([service(502)])[0]
    check(!revoked.eligible && !quiet.eligible && quiet.seconds==0,"12 second build re-entry")
    var cpu=book
    let fast=ServiceEvidence(id:last.id,title:"Fixture",role:.gradle,date:now.addingTimeInterval(489),uptime:490,footprint:2_000_000_000,rss:3,cpu:45,consumers:0,listeners:1,managed:true,completion:12)
    check(!cpu.update([fast])[0].eligible,"active CPU prevents exit")
    let zombie=service(490,rss:0)
    check(ExitReview.outcome(original:last.id,live:zombie,known:true).contains("已归零"),"zero RSS with PID still visible")
    check(ExitReview.outcome(original:last.id,live:service(490,9),known:true).contains("新实例"),"new generation receives no prior authority")
    check(ExitReview.outcome(original:last.id,live:nil,known:false).contains("读不到"),"unknown is not exited")
    var kept=book
    kept.keep(last.id)
    check(!kept.update([service(490)])[0].eligible,"declining keeps instance protected")
    kept.sent(last.id)
    check(kept.update([service(500,8)])[0].explanation.contains("再次出现"),"restart loop held")
    var models=ServiceLedger()
    for t in stride(from:0,through:610,by:10){
        var m=service(t,21,.model)
        m.completion=0
        let r=models.update([m])
        check(!r[0].eligible,"no model consumer completion proof \(t)")
    }
    var active=service(620,21,.model)
    active.consumers=1
    _=models.update([active])
    var observed=false
    for t in stride(from:630,through:1230,by:10){
        var m=service(t,21,.model)
        m.completion=0
        observed=models.update([m])[0].eligible
    }
    check(!observed,"model health checks are never sufficient for a signal")
    let prefix="2025-05-01T12:34:56.000+0800 [INFO] [org.gradle.launcher.daemon.server."
    let begin=prefix+"DefaultIncomingConnectionHandler] Received command\n"+prefix+"DaemonStateCoordinator] Command execution: started\n"+prefix+"DaemonRegistryUpdater] Marking the daemon as busy\n"
    let finish=prefix+"exec.ExecuteBuild] The daemon has finished executing\n"+prefix+"DaemonStateCoordinator] Command execution: finished\n"
    let idle=prefix+"DaemonRegistryUpdater] Marking the daemon as idle\n"
    let done="\n"+begin+finish+idle
    let marker=BuildWitness.finishedAt(Data(done.utf8),base:87)
    check(marker != nil && BuildWitness.finishedAt(Data((done+prefix+"DefaultIncomingConnectionHandler] Received command\n").utf8),base:87)==nil,"build restarted")
    for invalid in ["Marking the daemon as idle\n",done+begin+idle,finish+idle,done+"fake "+idle,done+"partial"]{
        check(BuildWitness.finishedAt(Data(invalid.utf8),base:0)==nil,"incomplete or untrusted daemon log")
    }
    var exited=service(480,0,rss:0)
    exited.exited=true
    check(ExitReview.outcome(original:last.id,live:exited,known:true).contains("归零"),"kernel token unavailable at exit")
    func mem(_ s:TimeInterval,_ count:UInt64,_ size:UInt64=16384)->MemoryReading{
        MemoryReading(date:now.addingTimeInterval(s),memory:100,compressed:2,swapUsed:100,swapCapacity:200,pressure:2,pageSize:size,swapIns:5,swapOuts:count,uptime:s+1)
    }
    check(mem(10,160).paging(since:mem(0,20))?.written==140*16384,"read the actual page size")
    check(mem(10,160,4096).paging(since:mem(0,20,4096))?.written==140*4096,"different machine")
    check(mem(100,300).paging(since:mem(0,10))==nil && mem(10,9).paging(since:mem(0,10))==nil && mem(10,20).paging(since:mem(0,5,4096))==nil,"no inferred counters across gaps")
    var p=DiskPulse()
    p.record(DiskReading(date:now,free:36<<30,total:1000<<30,swap:5<<30))
    check(p.takeNotice(at:now) != nil,"low space notice")
    let later=now.addingTimeInterval(510)
    p.record(DiskReading(date:later,free:19<<30,total:1000<<30,swap:14<<30))
    let rapidNotice=p.takeNotice(at:later)
    check(p.rapidDrop && rapidNotice?.contains("交换已用量")==true && p.swapTrend==nil && p.takeNotice(at:later)==nil,"urgent change inside low-space cooldown")
}


do {
    let now=Date()
    func web(_ n:Int,_ id:String="a",_ rev:String="stable")->CareChoice {
        CareChoice(impact:"network",id:"w.\(id)\(n)",title:"Web",path:"/demo/site\(n)",kind:"web_cache",reason:"缓存",bytes:2_000_000,revision:rev,idle_days:n<=3 ? 29:30,files:5)
    }
    var care=CareState()
    let first=(1...13).map{web($0)}
    let refreshed=CarePlan(report:previewReport,choices:(1...10).map{web($0,"b")}+[web(15,"b")],deferred:[],free_bytes:900,expires_at:now.addingTimeInterval(450))
    care.accept(refreshed,afterAction:false)
    care.restoreDraft(first,target:1000,days30:true,at:now)
    check(care.pending(at:now).count==7 && !care.picks.contains(web(15,"b").id),"13 original, 3 missing, 3 too recent, no substitutions")
    check(care.changes?.contains("3 组不再符合")==true,"review delta shown")
    care.restoreDraft([web(4,"a","changed")],target:1000,days30:true,at:now)
    check(care.picks.isEmpty,"never transfer on equal name and size")
    care.restoreDraft(first,target:900,days30:false,at:now)
    check(care.picks.isEmpty && care.changes?.contains("已达到")==true,"met during refresh")
    care.previewOnly()
    care.restoreDraft(first,target:1200,days30:false,at:now)
    check(care.pending(at:now).isEmpty && care.picks.isEmpty,"veto overrides a draft")
}


do {
    let now=Date()
    func ask(_ s:String)->CompanionRequest?{var local=ConversationIntent();return local.resolve(s,now:now)}
    for s in ["看看内存","鲸鱼娘，谁在吃内存？","内存不够了","清理内存","释放内存","关掉模型服务","打开资源体检","检查交换区"]{
        check(ask(s) == .resources(0),"show memory without authorizing exit: "+s)
    }
    for (q,n) in [("查看磁盘变化",1),("检查旧运行包",2),("查看旧插件",2),("换目录继续查",3)]{
        check(ask(q) == .resources(n),q)
    }
    check(ask("谁占了内存") == .resources(0),"memory question")
    check(ask("先别关进程") == .keepServices,"explicit veto")
    check(ask("不要查内存") != .resources(0),"negative inspection")
    check(ask("现在还差多少") == .careQuestion(.gap),"current target")
    check(ask("我要留足 50 GB 可用空间") == .care(CareRequest(goal:.floor(50_000_000_000))),"user target")
    let report=previewReport
    let sub=CareChoice.Mature(id:"w.1.abc.old",revision:"old",idle_days:35,files:3,bytes:2_500_000)
    let full=CareChoice(impact:"network",id:"w.1.abc.all",title:"Browser",path:"/demo/web",kind:"web_cache",reason:"缓存",bytes:4_500_000,revision:"new",mature:sub,idle_days:17,files:5)
    let recent=CareChoice(impact:"network",id:"w.1.xyz.all",title:"Browser",path:"/demo/recent",kind:"web_cache",reason:"缓存",bytes:5_500_000,revision:"fresh",idle_days:29,files:5)
    let plan=CarePlan(report:report,choices:[full,recent],deferred:[],free_bytes:1000,expires_at:now.addingTimeInterval(450))
    var care=CareState()
    care.accept(plan,afterAction:false)
    care.chooseOlderWeb()
    check(care.webOnly30 && care.pending(at:now).map(\.id)==[sub.id],"narrowed within group")
    check(plan.webTarget(care.pending(at:now)[0])==full,"shield in the 30 day filter resolves the original app, never a new cleanup scope")
    care.select(.floor(100_000_000))
    check(care.webOnly30 && care.pending(at:now).map(\.bytes)==[sub.bytes],"keep age restriction across targets")
    care.select(.explore)
    check(care.webOnly30 && care.pending(at:now).map(\.files)==[3],"suggestions keep age restriction")
    care.picks=[full.id]
    check(care.pending(at:now).isEmpty,"old full ticket cannot leak into filtered scope")
    var invalid=full
    invalid.mature=CareChoice.Mature(id:"w.1.xyz.old",revision:"old",idle_days:30,files:2,bytes:2_400_000)
    check(invalid.matureChoice==nil,"reject cross-group tickets")
    func disk(_ seconds:Int,_ free:Int64)->DiskReading{
        DiskReading(date:now.addingTimeInterval(Double(seconds)),free:free,total:5000,swap:100,swapAllocated:200)
    }
    var trace=SpaceTrace(source:.user,amount:100,before:200,after:900,sample:disk(0,900))!
    do {
        var start=disk(-75,200),end=disk(0,900)
        start.volume="unit";end.volume="unit"
        start.swapAllocated=10<<30;end.swapAllocated=6<<30
        func result()->SpaceTrace{SpaceTrace(source:.sharing,amount:100,before:200,after:900,sample:end,start:start)!}
        check(result().net==700 && result().allocationDelta == -(4<<30) && result().files==100,"separate file/volume/swap readings")
        check(result().allocationNote?.contains("减少")==true,"shrinking swap not counted as shared bytes")
        start.swapAllocated=2<<30
        check(result().allocationNote?.contains("增加")==true,"swap growth can offset observed change")
        start.volume="other"
        check(result().allocationNote==nil,"different mount not compared")
        start.volume="unit";start.swapAllocated=nil
        check(result().allocationDelta==nil,"no use of swapped payload in place of allocation")
        start=disk(-660,200);start.volume="unit"
        check(result().allocationNote==nil,"stale sample no attribution")
        let old=try! JSONDecoder().decode(SpaceTrace.self,from:JSONEncoder().encode(trace))
        check(old.allocationNote==nil && old.net==700,"pre-upgrade numeric receipts remain readable")
    }
    check(trace.net==700 && trace.files==100,"outside changes not attributed to the app")
    for t in [10,22,47,57,285,330] {check(!trace.measure(disk(t,500)),"no fabricated follow-up")}
    for t in [30,60,300] {
        check(trace.measure(disk(t,600)) && !trace.measure(disk(t+1,700)),"one sample per checkpoint")
    }
    check(trace.lastDelta == -300 && trace.points.count==4,"rebound preserved")
    check(SpaceTrace(source:.policy,amount:0,before:150,after:900,sample:disk(0,900))==nil,"external work only")
}

// The URLProtocol is installed per request. Fake credentials, a private ledger,
// no live network, Keychain, Pi or user defaults are involved.
private final class AdviceStub: URLProtocol {
    static var received: [(URLRequest, Data)] = []
    static var respond: (Data) -> Data? = { _ in nil }
    static var status = 200
    static var wrongURL = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 1024)
            while true {
                let read = stream.read(&bytes, maxLength: bytes.count)
                guard read > 0 else { break }
                data.append(bytes, count: read)
            }
        }
        DispatchQueue.main.async { [self, data] in
            AdviceStub.received.append((request, data))
            guard let answer = AdviceStub.respond(data) else { return }
            let url = AdviceStub.wrongURL ? URL(string: "https://invalid.invalid/")! : request.url!
            let response = HTTPURLResponse(url: url, statusCode: AdviceStub.status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

do {
    typealias Facts = GoalAdviceFacts
    let gap = Facts(gap: true, busy: false, alternatives: false, rebound: false)
    let busy = Facts(gap: false, busy: true, alternatives: false, rebound: false)
    let all = Facts(gap: true, busy: true, alternatives: true, rebound: true)
    let none = Facts(gap: false, busy: false, alternatives: false, rebound: false)
    let stage = #"{"focus":"gap","ask":"stage"}"#
    let wait = #"{"focus":"busy","ask":"wait"}"#
    let trade = #"{"focus":"trade","ask":"compare"}"#
    let recheck = #"{"focus":"rebound","ask":"recheck"}"#
    for valid in [stage, wait, trade, recheck] {
        check(GoalAdvisor.question(valid, facts: all)?.last == "？", "only local questions can be displayed")
        check(GoalAdvisor.question(valid, facts: none) == nil, "do not invent a reason")
    }
    check(GoalAdvisor.question("\n{ \"ask\" : \"stage\", \r\n \"focus\":\"gap\" }\n", facts: gap) != nil, "JSON whitespace")
    for bad in ["", " ", "{}", "[]", stage + stage, stage + String(repeating: " ", count: 512), wait, trade, recheck,
                #"{"focus":"gap","ask":"wait"}"#, #"{"focus":"gap","ask":"stage","action":"apply"}"#,
                #"{"focus":"gap","ask":"stage","focus":"gap"}"#, #"{"focus":"gap","ask":"stage",}"#,
                #"{"focus":"g ap","ask":"stage"}"#, #"{"focus":false,"ask":"stage"}"#] {
        check(GoalAdvisor.question(bad, facts: gap) == nil, "refuse malformed or inapplicable suggestions")
    }

    func reply(_ content: String, extra: String = "", finish: String = "stop", model: String = "deepseek-flash") -> Data {
        let encoded = String(decoding: try! JSONEncoder().encode(content), as: UTF8.self)
        return Data("""
        {"model":"\(model)","object":"chat.completion","choices":[{"index":0,"finish_reason":"\(finish)",
        "message":{"role":"assistant","reasoning_content":"DO_NOT_SHOW","content":\(encoded)\(extra)}}],
        "usage":{"prompt_tokens":200,"prompt_cache_hit_tokens":50,"prompt_cache_miss_tokens":150,
        "completion_tokens":90,"total_tokens":290,"completion_tokens_details":{"reasoning_tokens":70}}}
        """.utf8)
    }

    var enabled = true, budget = 1.0, spent = 0.0, day = "today"
    let reserve = GoalAdvisor.reserveUSD
    let env = GoalAdvisor.Environment(enabled: { enabled }, budget: { budget }, spent: { spent }, day: { day },
        charge: { precondition(Thread.isMainThread); spent += $0 }, readKey: { interactive in
            precondition(!interactive && !Thread.isMainThread)
            return .found("offline-fixture")
        }, testProtocol: AdviceStub.self)
    func run(_ facts: Facts = gap, _ allowed: Bool = true, _ environment: GoalAdvisor.Environment? = nil) -> String? {
        var calls = [String?]()
        GoalAdvisor.request(facts, allowed: allowed, environment: environment ?? env) { result in
            precondition(Thread.isMainThread)
            calls.append(result)
        }
        check(waitForBrain { !calls.isEmpty } && calls.count == 1, "one advice callback")
        return calls[0]
    }
    let denied = GoalAdvisor.Environment(enabled: { enabled }, budget: { budget }, spent: { spent }, day: { day },
        charge: { _ in preconditionFailure("no charge") }, readKey: { _ in preconditionFailure("no key lookup") },
        testProtocol: AdviceStub.self)
    check(run(gap, false, denied) == nil, "separate opt-in")
    enabled = false
    check(run(gap, true, denied) == nil, "respect brain switch")
    enabled = true
    budget = reserve / 2
    check(run(gap, true, denied) == nil, "insufficient daily budget")
    budget = 1
    for key in [BrainConfig.SavedKey.missing, .unavailable, .found(""), .found("fixture\r\nX-Unsafe: yes")] {
        let blocked = GoalAdvisor.Environment(enabled: env.enabled, budget: env.budget, spent: env.spent, day: env.day,
                                               charge: env.charge, readKey: { _ in key }, testProtocol: AdviceStub.self)
        check(run(gap, true, blocked) == nil, "missing, locked or malformed key")
    }
    check(AdviceStub.received.isEmpty && spent == 0, "no request or reservation before checks")
    AdviceStub.respond = { _ in reply(stage) }
    check(run() == GoalAdvisor.question(stage, facts: gap), "accept only a local question")
    check(abs(spent - (150 * 0.30 + 50 * 0.006 + 90 * 1.20) / 1_000_000) < 1e-12, "count output once including thinking")
    let (request, bytes) = AdviceStub.received[0]
    check(request.url?.absoluteString == "https://api.deepseek.com/chat/completions" && request.httpMethod == "POST", "official route")
    check(request.value(forHTTPHeaderField: "Authorization") == "Bearer offline-fixture", "only fake authorization")
    check(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Cache-Control") == "no-store", "no cookies or cache")
    let payload = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    check(Set(payload.keys) == ["model","messages","thinking","reasoning_effort","response_format","stream","max_tokens"], "no tools or history settings")
    check(payload["model"] as? String == "deepseek-flash" && payload["reasoning_effort"] as? String == "low" &&
          payload["thinking"] as? [String: String] == ["type":"enabled"] &&
          payload["response_format"] as? [String: String] == ["type":"json_object"] &&
          payload["stream"] as? Bool == false && payload["max_tokens"] as? Int == 768, "thinking configuration on actual request")
    let messages = payload["messages"] as! [[String:String]]
    check(messages.map { $0["role"] } == ["system","user"] && messages.allSatisfy { Set($0.keys) == ["role","content"] }, "no inherited messages")
    check(messages.last?["content"] == #"{"gap_remains":true,"has_alternatives":false,"in_use":false,"rebound":false}"#, "only four flags")
    check(!String(decoding: bytes, as: UTF8.self).contains("offline-fixture"), "key never enters messages")
    let previousCount = AdviceStub.received.count
    AdviceStub.respond = { _ in reply("{}") }
    check(run(none) == "暂无可比较的事项。请以本机测量为准。" && AdviceStub.received.count == previousCount + 1, "explicit analysis without inventing a question")
    for bad in [reply(" "), reply(stage, finish: "length"), reply(stage, model: "other"),
                reply(stage, extra: #","tool_calls":[{}]"#), reply(stage, extra: #","server_tool_calls":[{}]"#),
                reply(stage, extra: #","content":"{}""#), reply(wait), Data(repeating: 32, count: 65537)] {
        AdviceStub.respond = { _ in bad }
        check(run() == nil, "reject unsafe response")
    }
    AdviceStub.respond = { _ in reply(stage) }
    AdviceStub.wrongURL = true
    check(run() == nil, "verify response origin")
    AdviceStub.wrongURL = false
    AdviceStub.status = 401
    let beforeAuth = spent
    check(run() == nil && abs(spent - beforeAuth) < 1e-12, "no charge on auth refusal")
    AdviceStub.status = 200
    AdviceStub.respond = { _ in nil }
    var short = env
    short.timeout = 0.15
    let beforeTimeout = spent
    check(run(gap, true, short) == nil && abs(spent - beforeTimeout - reserve) < 1e-12, "timeout keeps a single hold")
    var received = 0
    let countBeforeCancel = AdviceStub.received.count
    let handle = GoalAdvisor.request(gap, allowed: true, environment: env) { result in
        precondition(result == nil)
        received += 1
    }
    check(waitForBrain { AdviceStub.received.count > countBeforeCancel }, "pending request reached stub")
    handle.cancel()
    handle.cancel()
    check(waitForBrain { received == 1 }, "cancel completes once")
    AdviceStub.respond = { data in
        let inUse = String(decoding: data, as: UTF8.self).contains(#"in_use\":true"#)
        return reply(inUse ? wait : stage)
    }
    var answers = [String]()
    for f in [busy, gap] {
        GoalAdvisor.request(f, allowed: true, environment: env) { answers.append($0 ?? "") }
    }
    check(waitForBrain { answers.count == 2 } && Set(answers) == Set([GoalAdvisor.question(wait, facts: busy)!, GoalAdvisor.question(stage, facts: gap)!]), "concurrent advice stays separate")
    spent = 0
    budget = reserve
    AdviceStub.respond = { _ in nil }
    do {
        budget=1;spent=0
        let old=UserDefaults.standard.object(forKey:"flashGoalAdvice.v1")
        defer{UserDefaults.standard.set(old,forKey:"flashGoalAdvice.v1")}
        let session=AppModel()
        let route=PetModelPolicy.chatRoute
        check(route.suffix(2)==["--thinking","off"] && route.contains("deepseek-flash"),"off before analysis")
        var sessionCount=0
        let joint=GoalWorkspace(sender:{ f,allowed,done in
            sessionCount+=1
            return GoalAdvisor.request(f,allowed:allowed,environment:env,completion:done)
        })
        joint.end()
        joint.allowAdvice=true
        session.resources.rows=[]
        let prior=AdviceStub.received.count
        session.diskPulse.record(DiskReading(date:Date(),free:100,total:1000,volume:"draft"))
        joint.draft.diskPercent=50
        joint.draft.useMemory=false
        check(!joint.editing && joint.localFacts(session).gap,"initial editor analyzes the visible draft even before confirmation")
        joint.draft.diskPercent=5
        check(!joint.localFacts(session).gap,"initial editor clears the gap on slider change")
        AdviceStub.respond={_ in reply(stage)}
        var words=ConversationIntent()
        if case .joint(let q)=words.resolve("我想分析磁盘留100%可行吗",now:Date()){
            _=joint.present(q,model:session){_ in}
        }else{check(false,"typed analysis enters joint planning")}
        check(waitForBrain{!joint.thinking} && joint.advice?.hasPrefix("Flash")==true && sessionCount==1,"typed independent analysis")
        joint.analyze(session)
        check(waitForBrain{!joint.thinking} && joint.advice?.hasPrefix("Flash")==true && sessionCount==2,"panel independent analysis")
        check(AdviceStub.received.count==prior+2 && route==PetModelPolicy.chatRoute,"off after both entry points")
        for (_,payload) in AdviceStub.received.suffix(2){
            let body=try! JSONSerialization.jsonObject(with:payload) as! [String:Any]
            check((body["thinking"] as? [String:String])?["type"]=="enabled" && body["tools"]==nil && body["reasoning_effort"] as? String=="low","both requests: actual isolated thinking body")
        }
        AdviceStub.respond={_ in nil}
        joint.analyze(session)
        check(waitForBrain{AdviceStub.received.count==prior+3},"analysis in flight")
        joint.draft.diskPercent=60
        check(joint.advice==nil && !joint.thinking && route==PetModelPolicy.chatRoute,"target adjustment invalidates pending response")
        joint.allowAdvice=false
        joint.analyze(session)
        check(sessionCount==3 && joint.advice?.contains("仅本机建议")==true,"opt-out local only")
        budget=reserve;spent=0
    }
    let beforeRace = AdviceStub.received.count
    var race = 0
    for _ in 0..<2 { GoalAdvisor.request(gap, allowed: true, environment: short) { _ in race += 1 } }
    check(waitForBrain { race == 2 } && AdviceStub.received.count == beforeRace + 1 && spent == reserve, "reserve before parallel sends")
    budget = 1
    AdviceStub.respond = { _ in day = "tomorrow"; spent = 0.5; return reply(stage) }
    check(run() != nil && spent == 0.5, "no cross-day refund")
    // Real request serialization, independent transports, fake network only.
    do {
        typealias Q = CleanupQuestion
        let route=PetModelPolicy.chatRoute
        let facts: [Q.Fact] = [
            .init(.cache, bytes:37_421_301, files:4),
            .init(.copies, bytes:1<<31, files:12, unchanged:35, quiet:12),
            .init(.series, bytes:1<<32, files:400, unchanged:0, quiet:0, numbered:true, recent:true),
            .init(.staged, bytes:84122, files:2, unchanged:31, quiet:9),
            .init(.package, bytes:1<<30, files:7, unchanged:40, quiet:7),
            .init(.dependencies, bytes:1<<30, files:88),
            .init(.workspace, bytes:1<<30, files:100),
            .init(.build, bytes:1<<30, files:87)
        ]
        let q=Q(facts:facts,preference:.space,limited:true,gap:true)
        let pick = #"{"plan":[[1,"checkPaths"],[0,"checkCache"],[3,"checkOriginal"],[2,"keepFrames"],[4,"checkVersion"],[5,"checkRebuild"],[6,"checkOutput"],[7,"keepProject"]]}"#
        let expected=q.parse(pick)
        check(expected?.first?.index==1 && expected?.count==8,"model reorders locally verified facts")
        let prefix=Q(facts:[facts[2]],preference:.effort,limited:false,gap:true)
        for invalid in [#"{"plan":[[0,"checkPaths"]]}"#,#"{"plan":[[0,"checkEdit"]]}"#,#"{"plan":[[1,"keepProject"]]}"#,
                        #"{"plan":[[0,"remove"]]}"#,#"{"plan":[[0,"keepFrames"]],"tool":"rm"}"#,
                        #"{"plan":[],"plan":[[0,"keepFrames"]]}"#,#"{"plan":[[false,"keepFrames"]]}"#,
                        #"{"plan":[[0.0,"keepFrames"]]}"#,#"{"plan":[[0,"keepFrames"],[0,"keepFrames"]]}"#,
                        #"{"plan":[[0,"keepFrames","execute"]]}"#,"prefix",String(repeating:"x",count:1025)]{
            check(prefix.parse(invalid)==nil,"reject invented action, ambiguous shape, invalid index and unsafe evidence")
        }
        check(prefix.parse(" { \"plan\": [ [0, \"waitActivity\"] ] }\n")?.first?.call == .waitActivity,"activity caution")
        check(Q.Fact(.copies,bytes:1024,files:2,unchanged:91,quiet:3,numbered:true).options.contains(.checkPaths)==false,"numbered frames are not plain copies")
        func judged(_ value:Q = q, allowed:Bool = true, envTest:GoalAdvisor.Environment? = nil)->[Q.Finding]? {
            var calls=[[Q.Finding]?]()
            GoalAdvisor.judge(value,allowed:allowed,environment:envTest ?? env){ rows in
                precondition(Thread.isMainThread);calls.append(rows)
            }
            check(waitForBrain{!calls.isEmpty} && calls.count==1,"one cleanup analysis completion")
            return calls.first ?? nil
        }
        budget=0;spent=0;enabled=true
        let prior=AdviceStub.received.count
        AdviceStub.respond={ _ in reply(pick) }
        check(judged()==nil,"no cleanup request over budget")
        budget=1
        check(judged(allowed:false)==nil && judged(Q(facts:[],preference:.space,limited:true,gap:true))==nil && AdviceStub.received.count==prior,"no judge without consent or evidence")
        let heavy=Q.Fact(.workUnknown,bytes:1<<30,files:6,numbered:true,signals:Q.Signal.allCases)
        let tooLarge=Q(facts:Array(repeating:heavy,count:8),preference:.projects,limited:false,gap:false)
        check(tooLarge.valid && !GoalAdvisor.fits(tooLarge),"byte limit is independent of the row count")
        check(judged(tooLarge,envTest:denied)==nil && AdviceStub.received.count==prior,"reject over-limit input before loading a credential")
        check(judged()==expected && AdviceStub.received.count==prior+1,"one isolated judgment request")
        let (request,data)=AdviceStub.received.last!
        let body=try! JSONSerialization.jsonObject(with:data) as! [String:Any]
        let messages=body["messages"] as! [[String:String]]
        let content=messages.last!["content"]!
        let input=try! JSONSerialization.jsonObject(with:Data(content.utf8)) as! [String:Any]
        let groups=input["groups"] as! [[String:Any]]
        check(request.url?.host=="api.deepseek.com" && data.count<=Q.maxInput && body["model"] as? String=="deepseek-flash" &&
              (body["thinking"] as? [String:String])?["type"]=="enabled" && body["reasoning_effort"] as? String=="low" &&
              body["tools"]==nil && body["stream"] as? Bool==false && messages.count==2 && body["max_tokens"] as? Int==Q.maxOutput,"separate Flash thinking, bounded output and no tools")
        check(Set(input.keys)==["groups","partial","gap","preference"] && groups.count==facts.count &&
              groups.allSatisfy{Set($0.keys)==["class","size","count","unchanged","quiet","recent","numbered","allowed"]} &&
              !content.contains("/") && !content.contains("37421301") && !content.contains("84122"),"anonymous coarse facts only")
        check(spent>0 && spent<GoalAdvisor.cleanupReserveUSD,"settle only this request")
        let projected:[Q.Kind]=[.workMatch,.workTrack,.workTrial,.workDraft,.workExperiment,.workHint,.workLinked,.workArchive,.workUnknown]
        for kind in projected {
            let fact=Q.Fact(kind,bytes:4<<30,files:480,unchanged:33,quiet:23,numbered:true)
            let test=Q(facts:[fact],preference:.projects,limited:true,gap:false)
            check(test.parse(#"{"plan":[[0,"keepProject"]]}"#)?.count==1 &&
                  test.parse(#"{"plan":[[0,"checkOriginal"]]}"#)==nil,"work cannot select a staged copy")
            let recent=Q.Fact(kind,bytes:4<<30,files:480,unchanged:0,quiet:0,recent:true)
            check(recent.options.contains(.waitActivity) && !recent.options.contains(.checkTrial) &&
                  !recent.options.contains(.checkHandoff),"new activity prevents a handoff suggestion")
        }
        let comparisons=projected.prefix(3).map{Q.Fact($0,bytes:2<<30,files:45,unchanged:9,quiet:9)}
        let compare=Q(facts:comparisons,preference:.projects,limited:true,gap:false)
        let order = #"{"plan":[[1,"checkTrack"],[0,"checkHandoff"],[2,"keepProject"]]}"#
        AdviceStub.respond={_ in reply(order)}
        check(judged(compare)==compare.parse(order) && compare.parse(order)?.count==3,"compare actual classifications")
        let emitted=String(decoding:AdviceStub.received.last!.1,as:UTF8.self)
        check(!emitted.contains("folder") && !emitted.contains("projects/") && !emitted.contains("2147483648") &&
              !emitted.contains("ticket") && !emitted.contains("ref\""),"no project identities in the comparison")
        let largest=Q(facts:Array(repeating:.init(.dependencies,bytes:3<<30,files:14,numbered:true,recent:false),count:8),
                      preference:.projects,limited:true,gap:true)
        let keepAll="{\"plan\":["+(0..<8).map{"[\($0),\"keepProject\"]"}.joined(separator:",")+"]}"
        AdviceStub.respond={_ in reply(keepAll)}
        check(judged(largest)?.count==8,"eight groups fit even with long option names")

        AdviceStub.respond={_ in reply(pick,extra:#","tool_calls":[]"#)}
        check(judged()==nil,"never take tool calls")
        AdviceStub.respond={_ in reply(stage)}
        check(judged()==nil,"goal reply cannot cross into cleanup")
        AdviceStub.respond={_ in reply(pick,finish:"length")}
        check(judged()==nil,"truncated ranking discarded")
        AdviceStub.respond={_ in reply(pick,model:"other")}
        check(judged()==nil,"wrong model rejected")
        AdviceStub.respond={_ in nil}
        var shortCleanup=env;shortCleanup.timeout=0.06
        let previous=spent
        check(judged(envTest:shortCleanup)==nil && spent>=previous+GoalAdvisor.cleanupReserveUSD,"timeout and accounting")
        var revoked=false
        let pending=GoalAdvisor.judge(q,allowed:true,environment:env){result in revoked=result==nil}
        pending.cancel()
        check(waitForBrain{revoked},"late judgment cancelled")
        AdviceStub.respond={data in String(decoding:data,as:UTF8.self).contains("gap_remains") ? reply(stage):reply(pick)}
        var ranked:[Q.Finding]?,goalAnswer:String?
        GoalAdvisor.judge(q,allowed:true,environment:env){ranked=$0}
        GoalAdvisor.request(gap,allowed:true,environment:env){goalAnswer=$0}
        check(waitForBrain{ranked==expected && goalAnswer != nil},"separate goal and cleanup in flight")
        check(PetModelPolicy.chatRoute == route,"chat remains lightweight after cleanup")
        // Same production request builder, isolated protocol. No network or Keychain.
        do {
            let isolated="review-control-"+UUID().uuidString
            let d=UserDefaults(suiteName:isolated)!
            defer{d.removePersistentDomain(forName:isolated)}
            check(!BrainConfig.optedIn(d),"another account never inherits an unlimited budget")
            d.set(1,forKey:BrainConfig.manualKey)
            check(!BrainConfig.optedIn(d),"integer or corrupt preference cannot opt in")
            d.set(true,forKey:BrainConfig.manualKey)
            check(!BrainConfig.optedIn(d),"a loose boolean cannot bypass the daily cap")
            d.set(BrainConfig.explicitChoice,forKey:BrainConfig.manualKey)
            check(BrainConfig.optedIn(UserDefaults(suiteName:isolated)!),"explicit per-user choice survives reload")
            check(BrainConfig.permits(nil,spent:100_000,estimate:1),"absent limit admits explicit high spend")
            check(!BrainConfig.permits(0.15,spent:1.0,estimate:0.01) &&
                  !BrainConfig.permits(.infinity,spent:0,estimate:1) &&
                  !BrainConfig.permits(nil,spent:.nan,estimate:0.1),"closed on malformed figures")
            let a=AnonymousSample.Group(id:"abcdabcd99001122",kind:"workUnknown",bytes:34827633,files:28097,
                                      age:12,quiet:-1,numbered:false,recent:false,signals:[])
            let b=AnonymousSample.Group(id:"1111000022223333",kind:"cache",bytes:1937575,files:35,
                                      age:58,quiet:28,numbered:false,recent:false,signals:[])
            let missing=AnonymousSample.Group(id:"1234432112344321",kind:"unmapped",bytes:0,files:0,
                                      age:-1,quiet:-1,numbered:false,recent:false,signals:[])
            let value=AnonymousSample(schema:"whale-observations-v1",freeze:"001100110011001100110011",gap:true,groups:[a,b,missing])
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
            let data=try! encoder.encode(value)
            let encoded=String(decoding:data,as:UTF8.self)
            let sample=AnonymousSample.decode(data)!
            for malformed in [encoded.replacingOccurrences(of:a.id,with:b.id),
                              encoded.replacingOccurrences(of:a.kind,with:"private/name"),
                              encoded.replacingOccurrences(of:"\"gap\":true",with:"\"gap\":true,\"gap\":false"),
                              encoded.replacingOccurrences(of:"\"signals\":[]",with:"\"signals\":[\"unlisted\"]"),
                              encoded.replacingOccurrences(of:"\"gap\":true",with:"\"path\":\"extra\",\"gap\":true")] {
                check(AnonymousSample.decode(Data(malformed.utf8))==nil,"no invented attributes, extra keys or duplicate IDs")
            }
            let plan=WorkBatch(sample:sample)!
            check(plan.pages.count==1 && plan.groups.isEmpty && plan.lookup.count==2,"unmapped input stays local and cannot produce a task")
            var cost=10.0
            let noLimit=GoalAdvisor.Environment(enabled:{true},budget:{nil},spent:{cost},day:{"today"},
                charge:{cost+=$0},readKey:{_ in .found("offline-fixture")},testProtocol:AdviceStub.self,timeout:1)
            let before=AdviceStub.received.count
            let noAccess=BatchJudgment(lookup:{_ in .cancelled},testEnvironment:noLimit)
            noAccess.start(plan,preference:.space,live:nil){true}
            check(waitForBrain{!noAccess.busy} && AdviceStub.received.count==before && cost==10,"denied batch must not request or charge")
            let batch=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:noLimit)
            AdviceStub.respond={_ in reply(#"{"plan":[[1,"checkCache"],[0,"keepProject"]]}"#)}
            for _ in 0..<2{batch.start(plan,preference:.space,live:nil){true}}
            check(waitForBrain{!batch.busy} && batch.received==1 && batch.calls.count==2 &&
                  !batch.connected && AdviceStub.received.count==before+1,"one uncapped request above old budget, no duplicate")
            check(cost>10 && cost<10.001 && batch.spent>0 && batch.evidence.first?.transport.input==200 &&
                  batch.evidence.first?.transport.output==90 && batch.evidence.first?.transport.status==200 &&
                  batch.evidence.first?.transport.sent==true,"meter and settlement survive removal of user limit")
            let body=String(decoding:AdviceStub.received.last!.1,as:UTF8.self)
            check(![a.id,b.id,missing.id,value.freeze,"34827633","28097","private","offline-fixture"].contains(where:body.contains) &&
                  body.contains("deepseek-flash") && body.contains("enabled") && body.contains("low") && !body.contains("tools"),
                  "no local identifiers, raw counts, file names or tool access in anonymous batch")
            let receipt=String(decoding:sample.receipt(batch,plan:plan)!,as:UTF8.self)
            check(receipt.contains("isolated") && receipt.contains(a.id) && receipt.contains("unmapped") &&
                  receipt.contains("keepProject") && receipt.contains("checkCache") && !receipt.contains("DO_NOT_SHOW") &&
                  !receipt.contains("offline-fixture") && batch.ranks[1]==1,"annotated local receipt, never reasoning or credential")
            let blocked=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:noLimit)
            AdviceStub.status=429
            blocked.start(plan,preference:.space,live:nil){true}
            check(waitForBrain{!blocked.busy} && blocked.calls.isEmpty && !blocked.connected &&
                  blocked.evidence.first?.outcome=="limited" && AdviceStub.received.count==before+2,"provider limit retained without replays")
            AdviceStub.status=200
            let abort=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:noLimit)
            AdviceStub.respond={_ in nil}
            abort.start(plan,preference:.space,live:nil){true}
            check(waitForBrain{AdviceStub.received.count==before+3},"explicit analysis active")
            abort.stop()
            check(!abort.connected && !abort.busy && abort.evidence.first?.outcome=="cancelled" && abort.calls.isEmpty,"cancel drops authority and late results")
            var short=noLimit;short.timeout=0.08
            let late=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:short)
            late.start(plan,preference:.space,live:nil){true}
            check(waitForBrain{!late.busy} && late.calls.isEmpty && !late.connected &&
                  late.evidence.first?.outcome=="timeout" && AdviceStub.received.count==before+4,
                  "uncapped timeout cannot retry or keep a ticket")
            let twin=AnonymousSample.Group(id:"feedfeedfeedfeed",kind:a.kind,bytes:a.bytes,files:a.files,
                                           age:a.age,quiet:a.quiet,numbered:a.numbered,recent:a.recent,signals:a.signals)
            let merge=AnonymousSample(schema:sample.schema,freeze:sample.freeze,gap:sample.gap,groups:[a,twin,missing])
            let shared=WorkBatch(sample:merge)!
            check(shared.facts.count==1 && shared.lookup.count==2 && shared.lookup[a.id]==shared.lookup[twin.id] &&
                  shared.lookup[missing.id]==nil,"equivalent inputs share one pattern without inventing coverage")
            var aa=a,bb=b,cc=missing
            aa.observed=[.project,.manifest,.source]
            bb.observed=[.cache,.privateSome]
            cc.observed=[.unknown,.coverageLimited]
            let dual=AnonymousSample(schema:sample.schema,freeze:sample.freeze,gap:sample.gap,groups:[aa,bb,cc])
            let combo=WorkBatch(sample:dual)!
            check(combo.totalPages==2 && combo.additional.count==1 && combo.facts==plan.facts && combo.groups.isEmpty,
                  "independent observations without native answers entering a plan")
            let comparison=combo.additional[0]
            let extra=#"{"rows":[[1,"regenerate","rebuild"],[0,"keep","source"],[2,"unknown","coverage"]]}"#
            check(comparison.parse(extra)?.count==3,"neutral answer grammar")
            for malformed in [extra.replacingOccurrences(of:"regenerate",with:"delete"),
                              extra.replacingOccurrences(of:"[2,",with:"[1,"),
                              extra.replacingOccurrences(of:"coverage",with:"newReason"),
                              extra.replacingOccurrences(of:"[0,",with:"[false,"),
                              extra.replacingOccurrences(of:"\"rows\"",with:"\"path\":\"no\",\"rows\"")]{
                check(comparison.parse(malformed)==nil,"reject unapproved or incomplete observation")
            }
            var reads=0
            let dualRun=BatchJudgment(lookup:{_ in reads+=1;return .value("offline-fixture")},testEnvironment:noLimit)
            AdviceStub.respond={data in
                let text=String(decoding:data,as:UTF8.self)
                if text.contains("盲测员"){return reply(extra)}
                return reply(#"{"plan":[[1,"checkCache"],[0,"keepProject"]]}"#)
            }
            dualRun.start(combo,preference:.space,live:nil){true}
            check(waitForBrain{!dualRun.busy} && reads==1 && !dualRun.connected && dualRun.calls.count==2 &&
                  dualRun.comparisons.count==3 && dualRun.comparisons[2]?.choice == .unknown &&
                  dualRun.received==2 && dualRun.evidence.count==2 && AdviceStub.received.count==before+6,
                  "one permission and separate evidence for both requests")
            let observation=String(decoding:AdviceStub.received.last!.1,as:UTF8.self)
            check(![a.id,b.id,missing.id,sample.freeze,"workUnknown","keepProject","checkCache","34827633","28097","tools","offline-fixture"].contains(where:observation.contains) &&
                  observation.contains("enabled") && observation.contains("deepseek-flash") && observation.contains("low"),
                  "observation never inherits native verdicts or identifiers")
            let local=String(decoding:dual.receipt(dualRun,plan:combo)!,as:UTF8.self)
            check(local.contains("unmapped") && local.contains("coverage") && local.contains("keepProject") &&
                  !local.contains("DO_NOT_SHOW") && !local.contains("offline-fixture"),"independent outcomes never reveal reasoning")
            let rejected=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:noLimit)
            AdviceStub.respond={data in reply(String(decoding:data,as:UTF8.self).contains("盲测员") ? extra:"{}")}
            rejected.start(combo,preference:.space,live:nil){true}
            check(waitForBrain{!rejected.busy} && rejected.evidence.map(\.outcome)==["unreliable","accepted"] &&
                  rejected.calls.isEmpty && rejected.comparisons.count==3 && AdviceStub.received.count==before+8,
                  "invalid result reported, next independent page only, no replays")
            // A parseable prefix ending in "length" must never become an
            // adopted verdict. Only the explicitly requested failed page may run again.
            let history=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:noLimit)
            AdviceStub.respond={data in
                if String(decoding:data,as:UTF8.self).contains("盲测员"){return reply(extra)}
                return reply(#"{"plan":[[1,"checkCache"],[0,"keepProject"]]}"#,finish:"length")
            }
            history.start(combo,preference:.space,live:nil){true}
            check(waitForBrain{!history.busy} && history.calls.isEmpty && history.comparisons.count==3 &&
                  history.evidence.first?.transport.finish=="length" && history.evidence.last?.transport.finish=="stop",
                  "record only bounded finish codes and reject an apparently complete truncated answer")
            let localFirst=dual.receipt(history,plan:combo)!
            check(dual.retrying(localFirst,combo)==nil,"isolated receipts cannot authorize a real request")
            let original=Data(String(decoding:localFirst,as:UTF8.self).replacingOccurrences(of:"\"isolated\"",with:"\"provided_input\"").utf8)
            guard let retry=dual.retrying(original,combo) else{fatalError("closed repeat page selection")}
            check(retry.repeatPages==[0] && retry.requestCount==1 && retry.totalPages==2 && retry.limit==GoalAdvisor.cleanupReserveUSD,
                  "cost and request selection exclude all valid pages")
            check(dual.retrying(original+Data([32]),combo)==nil && dual.retrying(original,retry)==nil,
                  "noncanonical or recursive receipts do not start a repeat")
            let follow=BatchJudgment(lookup:{_ in .value("offline-fixture")},testEnvironment:noLimit)
            let n=AdviceStub.received.count
            AdviceStub.respond={_ in reply(#"{"plan":[[1,"checkCache"],[0,"keepProject"]]}"#)}
            follow.start(retry,preference:.space,live:nil){true}
            check(waitForBrain{!follow.busy} && AdviceStub.received.count==n+1 && follow.received==1 &&
                  follow.evidence[0].page==0 && follow.evidence[0].transport.outputLimit==8192 &&
                  follow.comparisons.isEmpty && follow.calls.count==2 && !follow.connected,
                  "separate consent, one retry, no imported answers and no replay")
            let newReport=try! JSONDecoder().decode(AnonymousSample.Report.self,from:dual.receipt(follow,plan:retry)!)
            check(newReport.retryPages==[0] && newReport.previousReceipt?.count==64 &&
                  newReport.comparisons.allSatisfy{$0.state=="not_requested"} && newReport.plannedPages==1 &&
                  newReport.extraPages==1 && newReport.assigned==3,"independent follow-up with original denominators")
            print("Observation isolation: separate closed grammars and permission checks passed.")
            print("Manual budget: no ceiling, private input, isolated meter, stop, duplicate and provider guard checks passed.")
        }
        do{
            let fs=FileManager.default
            let folder=fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! fs.createDirectory(at:folder,withIntermediateDirectories:true)
            defer{try? fs.removeItem(at:folder)}
            let desk=PersonalDesk(transport:PersonalMove(home:folder,transfer:{ _ in fatalError("unconfirmed move") }))
            let state=AppModel()
            func group(_ item:UInt64,_ path:String,_ kind:String)->PersonalGroup {
                let m=PersonalFile(path:path,device:1,inode:item,parent:2,size:12<<20,exclusive:4<<20,
                    changed:301,modified:300,born:200,days:42,quiet:28,block:"")
                return PersonalGroup(kind:kind,folder:m.directory,members:[m],rank:70,output:false,peer:"",size:m.size,exclusive:m.exclusive)
            }
            let a=group(101,"Downloads/DEV370_full_ota.zip","update")
            let b=group(102,"Documents/Studio/secret-title/frames/0000.png","frames")
            let report=PersonalList(rows:[a,b],visited:121,protected:0,skipped:0,limited:false,activity:true)
            check(desk.install(report,model:state) && desk.rows.count==2 && desk.selected.isEmpty,"manual suggestions have no default selection")
            check(desk.requestForPersonal([a.id])?.plan.units.map(\.key)==[a.id] && desk.requestForPersonal([])==nil,"manual browser never sends rows outside search")
            check(a.label.contains("DEV370") && b.label.contains("secret-title") && !b.label.contains("0000"),"use the model identifier or project for human decisions")
            check(!PersonalList(rows:[a,a],visited:2,protected:0,skipped:0,limited:false,activity:true).valid,"one object never contributes twice")
            check(!PersonalFile.allowed("../Downloads/test.zip") && !PersonalFile.allowed(".dustkeeper-pet/object-recovery/old.zip") && !PersonalFile.allowed("Library/Cache/data.bin") && !PersonalFile.allowed("Desktop/Example.app/package.zip"),"system, recovery and application paths do not become ordinary files")
            desk.set(a.members+b.members,on:true);desk.set(a.members,on:false)
            check(desk.selected.count==1 && desk.bytes==4<<20,"sum only the chosen exclusive allocation")
            desk.review(state)
            check(desk.confirm.count==1,"single confirmation with precise scope")
            desk.back();desk.clear();desk.commit(state)
            check(!desk.applying && desk.undoRows.isEmpty,"cancel is not a decision to move")
            desk.preserve(a.members,keep:true,model:state)
            let next=PersonalDesk(transport:PersonalMove(home:folder,transfer:{_ in fatalError("no transfer")}))
            check(next.install(report,model:state) && next.kept.count==1 && next.rows.count==1,"version opt-out survives a new reader")
            desk.preserve(a.members,keep:false,model:state)
            check(desk.rows.count==2 && desk.selected.isEmpty,"returning an item does not select it")
            enabled=true;budget=2;spent=0;AdviceStub.status=200;AdviceStub.wrongURL=false
            let start=AdviceStub.received.count
            AdviceStub.respond={_ in reply(#"{"plan":[[1,"keepFrames"],[0,"checkVersion"]]}"#)}
            desk.ask(state,environment:env)
            check(waitForBrain{!desk.thinking} && AdviceStub.received.count==start+1 && desk.rows.first?.id==b.id && desk.selected.isEmpty,"advice reorders and never selects")
            let payload=String(decoding:AdviceStub.received.last!.1,as:UTF8.self)
            check(!payload.contains("DEV370") && !payload.contains("secret-title") && !payload.contains("0000.png") && !payload.contains("Downloads/") && !payload.contains("tools") && payload.contains("enabled"),"only anonymous facts leave the desktop")
            AdviceStub.respond={_ in reply(#"{"plan":[[0,"remove"],[1,"keepFrames"]]}"#)}
            desk.ask(state,environment:env)
            check(waitForBrain{!desk.thinking} && desk.rows.first?.id==a.id && desk.advice.isEmpty && desk.selected.isEmpty,"invalid response leaves local ranking and no grant")
            AdviceStub.respond={_ in reply(#"{"plan":[[1,"keepFrames"],[0,"checkVersion"]]}"#)}
            let readsBefore=AdviceStub.received.count
            desk.authorize(state,remember:false,lookup:{ _ in .value("fake-temporary-key") },environment:env)
            check(waitForBrain{!desk.thinking} && AdviceStub.received.count==readsBefore+1 && !desk.manualConnection && desk.rows.first?.id==b.id,"explicit single analysis uses one isolated request and forgets")
            desk.authorize(state,remember:false,lookup:{ _ in .cancelled },environment:env)
            check(waitForBrain{!desk.thinking} && AdviceStub.received.count==readsBefore+1 && !desk.manualConnection,"cancelled authorization cannot make a request")
            let driver=PersonalMove(home:folder,transfer:{_ in fatalError("permanent action cannot fall back to trash")})
            let sub=driver.home.appendingPathComponent("Downloads")
            try! fs.createDirectory(at:sub,withIntermediateDirectories:true)
            func fakeFile(_ name:String)->PersonalFile{
                let src=sub.appendingPathComponent(name)
                try! Data(repeating:33,count:65536).write(to:src,options:.withoutOverwriting)
                var s=stat(),p=stat()
                precondition(lstat(src.path,&s)==0 && lstat(sub.path,&p)==0)
                return PersonalFile(path:"Downloads/"+name,device:s.st_dev,inode:s.st_ino,parent:p.st_ino,size:s.st_size,exclusive:s.st_blocks*512,
                    changed:PersonalMove.time(s.st_ctimespec),modified:PersonalMove.time(s.st_mtimespec),born:PersonalMove.time(s.st_birthtimespec),
                    days:21,quiet:14,block:"")
            }
            let chosen=fakeFile("only-approved.zip"),replacement=fakeFile("changed.zip"),other=fakeFile("extra.zip")
            func selection(_ a:[PersonalFile])->PersonalGroup{
                PersonalGroup(kind:"download",folder:"Downloads",members:a,rank:40,output:false,peer:"",
                    size:a.map(\.size).reduce(0,+),exclusive:a.map(\.exclusive).reduce(0,+))
            }
            let chosenRows=[selection([chosen,replacement])]
            let fresh=PersonalList(rows:[selection([chosen,replacement,other])],visited:3,protected:0,skipped:0,limited:false,activity:true)
            precondition(driver.verified(chosen))
            let scratch=PersonalDesk(transport:driver)
            check(scratch.install(fresh,model:state),"isolated list accepted")
            scratch.set([chosen,replacement],on:true);scratch.review(state)
            let code=scratch.fingerprint
            check(code.count==20,"exact version receipt")
            scratch.commit(state,permanent:"bad")
            check(!scratch.applying && driver.verified(chosen),"stale confirmation cannot execute")
            let stopped=driver.apply(chosenRows,fresh:fresh,permanent:true,allowed:{false},step:{_ in })
            check(stopped.stopped && stopped.moved.isEmpty && driver.verified(chosen),"stopped batch moves nothing")
            var probes=0
            let late=driver.apply(chosenRows,fresh:fresh,permanent:true,allowed:{probes+=1;return probes==1},step:{_ in })
            check(late.stopped && late.moved.isEmpty && driver.verified(chosen),"cancelled during final file probe")
            let changedPath=driver.home.appendingPathComponent(replacement.path)
            try! Data("new data".utf8).write(to:changedPath,options:.atomic)
            let action=driver.apply(chosenRows,fresh:fresh,permanent:true,allowed:{true},step:{_ in })
            check(action.moved==[chosen] && action.skipped==1 && action.backups.isEmpty && action.permanent,"only initially approved unchanged test file removed")
            let changedData=try! Data(contentsOf:changedPath)
            check(!fs.fileExists(atPath:driver.home.appendingPathComponent(chosen.path).path) && changedData==Data("new data".utf8) && driver.verified(other),"replacement and unselected sample remain")
            check(driver.apply(chosenRows,fresh:fresh,permanent:true,allowed:{true},step:{_ in }).moved.isEmpty,"no repeated removal")
            var before=DiskReading(date:Date(),free:6<<30,total:100<<30)
            before.volume="fixture"
            var after=DiskReading(date:before.date.addingTimeInterval(8),free:34<<30,total:before.total,volume:before.volume)
            let target=SpaceGoal(.floor(30<<30),free:before.free,total:before.total,at:before.date)!
            let round=DiskOutcome.manual(action,goal:target,start:before,end:after)
            check(round?.net==28<<30 && round?.finished==1 && round?.processed==chosen.exclusive && round?.category=="所选文件","manual receipt is delayed volume delta, separate from file allocation")
            let decoded=try! JSONDecoder().decode(DiskOutcome.self,from:JSONEncoder().encode(round!))
            check(decoded==round && decoded.belongs(target,after) && decoded.status.contains("1 份"),"persist manual totals only")
            after=DiskReading(date:after.date,free:2<<30,total:before.total,volume:before.volume)
            check(DiskOutcome.netSample(before,after)==(-4<<30),"include concurrent writes, even a decrease")
            after.volume="other"
            check(DiskOutcome.manual(action,goal:target,start:before,end:after)==nil && DiskOutcome.netSample(nil,after)==nil,"no estimate after remount or failed read")
            check(DiskOutcome.manual(stopped,goal:target,start:before,end:before)==nil,"no receipt for a stopped empty operation")
            func installer(_ item:UInt64,_ days:Int,_ peer:String="Downloads/Kit-4.apk")->PersonalGroup{
                let entry=PersonalFile(path:"Downloads/Kit-\(item).apk",device:2,inode:item,parent:8,size:50,exclusive:50,changed:6,modified:4,born:2,days:days,quiet:days,block:"")
                return PersonalGroup(kind:"installer",folder:"Downloads",members:[entry],rank:40,output:false,peer:peer,size:50,exclusive:50)
            }
            let kit=[installer(1,9),installer(2,7),installer(3,6)]
            check(PersonalDesk.olderInstallers(kit,query:"Kit").map(\.inode)==[1,2],"pick only older checked family members")
            check(PersonalDesk.olderInstallers(kit+[installer(5,15,"Downloads/Other.apk")],query:"Kit").isEmpty && PersonalDesk.olderInstallers(kit,query:"").isEmpty,"no mixed or unfiltered selection")
            print("Version-bound manual action and one-time offline authorization passed.")
            print("Manual decisions: grouped selection, holds, budgeted anonymous ranking and fallback passed.")
        }
        do{
            enabled=true;budget=1;spent=0;AdviceStub.status=200;AdviceStub.wrongURL=false
            func entry(_ i:Int)->PriorityPlan.Unit{
                let p=DeepProof.allCases[i % DeepProof.allCases.count]
                let n=Int64(i+1)<<25
                return .init(key:"PRIVATE_LOCATION_\(i)",bytes:n,
                    fact:.init(.workspace,bytes:n,files:i+1,unchanged:10,quiet:3,signals:[.source],proof:p))
            }
            check(InspectionStage("@inspect workCheck 4 0",deepReview:true)?.count=="正在检查第 5 份" &&
                  InspectionStage("@inspect workCheck 4 0")?.count != "正在检查第 5 份","package counts must not be displayed as megabytes")
            check(GoalAdvisor.Failure.from(400) == .rejected && GoalAdvisor.Failure.from(422) == .rejected,"identify request-format failure")
            let inputs=(0..<19).map(entry)
            let p=PriorityPlan(inputs,partial:false)!
            check(p.units.first?.key=="PRIVATE_LOCATION_18" && p.units.last?.key=="PRIVATE_LOCATION_0","rank by private storage before partitioning")
            check(p.pages.count>=3 && p.pages.flatMap{Array($0)}==Array(inputs.indices),"all 19 groups have exactly one page")
            let mixed=PriorityPlan([.init(key:"a",bytes:70,fact:inputs[0].fact,project:"PRIVATE_LOCATION-A"),
                                    .init(key:"b1",bytes:40,fact:inputs[1].fact,project:"PRIVATE_LOCATION-B"),
                                    .init(key:"b2",bytes:60,fact:inputs[2].fact,project:"PRIVATE_LOCATION-B")],partial:false)!
            let projected=mixed.question(0,gap:false).message()!.last!["content"]!
            check(mixed.units.map(\.key)==["b2","b1","a"] && !projected.contains("PRIVATE_LOCATION") &&
                projected.components(separatedBy:"\"project\":0").count==3,"group projects by exclusive total with page-local labels")
            check(mixed.remaining(after:["b1","b2"])?.units.map(\.key)==["a"],"resume without repaying for accepted work")
            let first=PriorityPlan.Unit(key:"other",bytes:inputs[0].bytes,fact:inputs[0].fact)
            let common=PriorityPlan([inputs[0],first],partial:false,merge:true)!
            check(common.patterns.count==1 && common.mapping[0].count==2,"identical anonymous patterns share cost without losing paths")
            check(PriorityPlan([entry(0),entry(0)],partial:false)==nil,"duplicate local ids rejected")
            var sizes=[Int]()
            func validResponse(_ data:Data)->Data{
                let body=try! JSONSerialization.jsonObject(with:data) as! [String:Any]
                let msg=body["messages"] as! [[String:String]]
                let payload=try! JSONSerialization.jsonObject(with:Data(msg[1]["content"]!.utf8)) as! [String:Any]
                let groups=payload["groups"] as! [[String:Any]]
                let plain=String(decoding:data,as:UTF8.self)
                check((body["response_format"] as? [String:String])?["type"]=="json_object" &&
                      msg[0]["content"]?.lowercased().contains("json")==true &&
                      msg[0]["content"]?.contains("{\"plan\":")==true,"every chunk must state JSON mode and show a plan example")
                check(groups.count<=8 && body["tools"]==nil && !plain.contains("PRIVATE_LOCATION") && !plain.contains("offline-fixture") && !plain.contains("~/") && !plain.contains("DO_NOT_SHOW") && !plain.contains("path\"") && (body["thinking"] as? [String:String])?["type"]=="enabled","all pages: anonymous thinking, no tools")
                sizes.append(groups.count)
                let list=groups.indices.reversed().map{i->String in
                    let allowed=groups[i]["allowed"] as! [String]
                    return "[\(i),\"\(allowed.first!)\"]"
                }
                return reply("{\"plan\":["+list.joined(separator:",")+"]}")
            }
            let baseline=AdviceStub.received.count
            AdviceStub.respond={validResponse($0)}
            let firstRun=PriorityAnalysis(plan:p,gap:true,env:env,allowed:{true})
            firstRun.start{_ in}
            check(waitForBrain{!firstRun.active} && firstRun.picks.count==19 && firstRun.receipts.count==p.pages.count,"19 independent decisions and all page receipts")
            check(Set(firstRun.picks.map(\.id))==Set(inputs.map(\.key)) && firstRun.picks.allSatisfy{v in
                let ui=p.units.first(where:{$0.key==v.id})!
                return ui.fact.options.first==v.call && p.pages[v.page-1].contains(p.units.firstIndex(where:{$0.key==v.id})!)
            },"reverse-ranked pages map to the correct file groups")
            check(AdviceStub.received.count==baseline+p.pages.count && sizes.reduce(0,+)==19,"no retries or extra calls")
            let stop=PriorityAnalysis(plan:p,gap:true,env:env,allowed:{true})
            let stoppedAt=AdviceStub.received.count
            stop.start{runner in if runner.receipts.count==1 && runner.active{runner.cancel()}}
            check(waitForBrain{!stop.active} && stop.stopped && AdviceStub.received.count==stoppedAt+1 && stop.picks.count==p.pages[0].count,"stop after a page preserves only accepted facts and prevents later charges")
            var valid=true
            let stale=PriorityAnalysis(plan:p,gap:true,env:env,allowed:{valid})
            AdviceStub.respond={d in valid=false;return validResponse(d)}
            stale.start{_ in}
            check(waitForBrain{!stale.active} && stale.picks.isEmpty && stale.receipts.count==1,"permission change invalidates the batch")
            AdviceStub.status=429
            let failure=PriorityAnalysis(plan:p,gap:false,env:env,allowed:{true})
            AdviceStub.respond={validResponse($0)}
            failure.start{_ in}
            check(waitForBrain{!failure.active} && failure.receipts.count==1 && failure.picks.isEmpty && failure.receipts.first?.usd==0,"stop on explicit rejection with zero estimate")
            AdviceStub.status=200;spent=0
            let short=p.remaining(after:Set(p.units.dropFirst(8).map(\.key)),smaller:true)
            check(short?.pages.count==2 && short?.pages.allSatisfy{$0.count<=4}==true,"retry only missed rows in smaller chunks")
            let resumed=PriorityAnalysis.resumed(choices:9,left:0,history:[
                .init(page:1,status:200,sent:true,accepted:1,usd:0.001,outcome:"accepted"),
                .init(page:2,status:200,sent:true,accepted:0,usd:0.002,outcome:"unreliable"),
                .init(page:3,status:200,sent:true,accepted:8,usd:0.003,outcome:"accepted")],problem:"")
            check(resumed.contains("9 / 9") && resumed.contains("0.006000"),"includes rejected output cost in cumulative total")
            check(InspectionStage("@inspect pictureShare 3 7")?.count=="3 / 7 份","picture sharing progress")
            let reportRows=(1...19).map{i->DeepRow in
                let f=DeepRef(path:"Documents/test\(i)/review-\(i).mp4",inode:UInt64(i),size:1000,modified:1234,changed:1234,exclusive:Int64(i))
                return DeepRow(folder:"Documents/test\(i)",kind:.preview,family:nil,members:[DeepMember(file:f,peer:nil,code:nil,version:nil)],
                    bytes:Int64(i),days:20,quiet:10,busy:i==1,source:false,numbered:false,output:false)
            }
            let testReport=DeepReview(schema:DeepScope.format,at:Int64(Date().timeIntervalSince1970),requested:19,visited:19,skipped:0,changed:0,protected:0,shared:0,limited:false,activity:true,rows:reportRows)
            let browse=DeepBrowse(reportRows,query:"REVIEW-14.mp4 ",category:.review,order:0,choices:[:])
            check(browse.ids==[reportRows[13].id] && browse.bytes==14 && !browse.hasPictures,"search matches a file inside a whole group")
            let mismatched=DeepBrowse(reportRows,query:"review-14.mp4",category:.keep,order:3,choices:[:])
            check(mismatched.ids.isEmpty && mismatched.blocks.isEmpty,"category and search intersect")
            let pending=DeepBrowse(reportRows,query:"",category:nil,order:2,choices:[:])
            check(pending.ids.count==18 && pending.blocks.first?.rows.first?.bytes==19,"unreviewed groups respect activity and sort by size")
            let extra=DeepRow(folder:"Documents/test2",kind:.test,family:"zz",members:reportRows[17].members,bytes:18,days:25,quiet:18,busy:false,source:false,numbered:false,output:false)
            let projects=DeepBrowse([reportRows[1],reportRows[18],extra],query:"",category:nil,order:3,choices:[:])
            check(!projects.hasPictures && projects.blocks.first?.bytes==20 && projects.blocks.first?.rows.first?.bytes==18,"group projects by total, then largest first")
            let rolling=DeepRef(path:"Documents/project/build/outputs/apk/debug/app-debug.apk",inode:99,size:1000,modified:1234,changed:1234,exclusive:1)
            let copy=DeepRow(folder:"Documents/test2",kind:.sameAPK,family:nil,
                members:[DeepMember(file:reportRows[1].members[0].file,peer:rolling,code:nil,version:nil)],bytes:2,days:4,quiet:3,busy:false,source:false,numbered:false,output:false)
            var guarded=copy
            guarded.notes=DeepNotes(scripts:2,registry:0,compared:false,unconfirmed:0)
            check(guarded.advisory?.contains("拼接")==true && guarded.fact==copy.fact,"missing literal link cannot prove disuse or influence the wire payload")
            guarded.notes=DeepNotes(scripts:1,registry:0,compared:false,unconfirmed:2)
            check(!guarded.valid,"reject inconsistent context counts")
            check(copy.valid && copy.proof == .volatileCopy && copy.category == .keep && copy.fact.options.contains(.keepRelease),"rolling build never treated as reliable retention")
            check(testReport.valid && testReport.scope.valid,"deep report validates and exports exact identities")
            let initial=Int64(Date().timeIntervalSince1970)
            let photoScope=DeepScope(schema:DeepScope.format,files:[DeepRef(path:"Documents/test2/review-2.png",inode:2,size:20,modified:123,changed:123,exclusive:2)],references:[DeepRef(path:"Documents/test1/review-1.png",inode:1,size:20,modified:123,changed:123,exclusive:2)])
            let testImageRow=DeepRow(folder:"Documents/test2",kind:.test,family:nil,
                members:[DeepMember(file:photoScope.files[0],peer:nil,code:nil,version:nil)],bytes:2,days:4,quiet:3,busy:false,source:false,numbered:false,output:false)
            check(testImageRow.pictureCandidate && !extra.pictureCandidate,"image affordance only appears for supported formats")
            let item=PictureReview.Pair(path:"Documents/test2/review-2.png",keep:"Documents/test1/review-1.png",stamp:String(repeating:"b",count:64),bytes:2)
            let preview=PictureReview(at:initial,exclusive_bytes:2,shared_bytes:0,checked:2,options:[item],confirmation:"I1.\(initial)."+String(repeating:"a",count:64),done:nil,skips:nil,stop:nil,pending:false)
            check(preview.verified(for:photoScope) && preview.subset([],scope:photoScope)==nil,"manual photo choice requires a selection")
            check(preview.subset([item.path],scope:photoScope)?.references.count==1 && !preview.matches([]),"bind review to selected roles")
            let desk=PersonalDesk(),model=AppModel()
            desk.installLarge(testReport,model:model)
            check(desk.deepPlan?.units.count==18 && desk.deepPlan?.units.first?.bytes==19,"open group not transmitted")
            check(desk.analysisShortcut.contains("19 组") && !desk.pauseQuickForAnalysis(),"return entry preserves report without cancelling idle state")
            desk.returnFromAnalysis(model,interrupted:false)
            check(!desk.reading && desk.deepPlan?.units.count==18,"return from analysis does not issue unsolicited scans")
            budget=0.0001
            let oldCount=AdviceStub.received.count
            desk.ask(model,deep:true,environment:env)
            check(!desk.thinking && AdviceStub.received.count==oldCount,"insufficient whole-round budget sends no data")
            budget=1
            desk.savedForAnalysis("sk-offline-fixture")
            check(desk.connected,"isolated connection initialized")
            desk.authorize(model,remember:false,deep:true,lookup:{_ in .cancelled},environment:env)
            check(waitForBrain{!desk.thinking} && desk.judgments.count==18 && desk.selected.isEmpty && desk.confirm.isEmpty && desk.receipts.count>=3,"full desktop chain only reports decisions")
            check(desk.deepPlan==nil && desk.receipts.last?.status==200 && AdviceStub.received.count>oldCount,"connected analysis respects isolated protocol")
            desk.installLarge(testReport,model:model)
            check(desk.requestForVisible([])==nil && desk.requestForVisible([reportRows[0].id])==nil,"busy or no match never widens the paid request")
            let sample=desk.requestForVisible(browse.ids)!
            let sentBefore=AdviceStub.received.count
            desk.installLarge(testReport,model:model)
            desk.ask(model,deep:true,request:sample,environment:env)
            check(!desk.thinking && AdviceStub.received.count==sentBefore,"refresh invalidates prior consent even when IDs match")
            let scoped=desk.requestForVisible(browse.ids)!
            let consent=scoped.plan.confirmation(deep:true,connected:false)
            check(consent.contains(scoped.plan.reserveText) && consent.contains("匿名") && consent.contains("密钥") && !consent.contains("Documents") && !consent.contains("review-14"),"show reservation without exposing project names")
            check(scoped.plan.partial && scoped.plan.units.count==1 && scoped.plan.bytes==14,"only visible facts included")
            desk.authorize(model,remember:false,deep:true,request:scoped,lookup:{_ in .value("sk-offline-fixture")},environment:env)
            check(waitForBrain{!desk.thinking} && Set(desk.judgments.keys)==browse.ids && desk.deepPlan?.units.count==17 && desk.receipts.count==1,"filtered analysis preserves the remaining groups")
            let previousSent=AdviceStub.received.count
            desk.ask(model,deep:true,request:scoped,environment:env)
            check(!desk.thinking && AdviceStub.received.count==previousSent && desk.requestForVisible(browse.ids)==nil,"no duplicate charge from stale confirmation")
            if let rest=desk.requestForVisible(pending.ids){
                desk.ask(model,deep:true,request:rest,environment:env)
                check(waitForBrain{!desk.thinking} && desk.judgments.count==18 && desk.receipts.reduce(0){$0+$1.accepted}==18 && desk.deepPlan==nil,"resuming after a filtered page covers each eligible group exactly once")
            }else{check(false,"missing continuation")}
            print("Scope checks: 1 visible + 17 remaining, stale consent and duplicate charge rejected.")
            desk.installLarge(testReport,model:model)
            var index=0
            AdviceStub.respond={data in index+=1;AdviceStub.status=(index==2 ? 429:200);return validResponse(data)}
            desk.ask(model,deep:true,environment:env)
            check(waitForBrain{!desk.thinking} && desk.resuming && !desk.judgments.isEmpty && desk.receipts.count==2,"partial transport failure leaves a fresh consent decision")
            let earlier=desk.judgments
            check(desk.deepPlan?.units.count==18-earlier.count && desk.deepPlan!.units.allSatisfy{earlier[$0.key]==nil},"accepted groups excluded from continuation")
            desk.ask(model,deep:true,environment:env)
            check(waitForBrain{!desk.thinking} && desk.judgments.count==18 && earlier.allSatisfy{desk.judgments[$0.key]==$0.value} &&
                desk.receipts.map(\.page)==Array(1...desk.receipts.count) && desk.receipts.reduce(0){$0+$1.accepted}==18 && !desk.resuming,
                "continue once without extra charges, retain page numbers")
            desk.forgetAnalysis()
            check(reportRows.first?.category == .keep && reportRows.last?.category == .review,"busy rows stay protected")
            print("Priority review: 19 groups, anonymous multi-page analysis, accounting, cancellation and stale responses passed.")
        }

        print("Cleanup judgment: actual isolated Flash body, 8 groups, consent, cancellation, usage and failures passed.")
    }
    AdviceStub.respond = { _ in nil }
    AdviceStub.received.removeAll()
}


do {
    let begin=Date(),g:Int64=1<<30
    let disk=DiskReading(date:begin,free:62*g,total:200*g,volume:"home")
    let draft=ReserveDraft(diskPercent:50,memoryPercent:50)
    let d=draft.diskGoal(disk)!
    check(d.percent==50 && d.gap(disk.free)==38*g,"percentage ceiling")
    check(GoalMath.required(101,50)==51 && GoalMath.required(.max,100)==Int64.max && GoalMath.required(100,0)==nil,"ceil percentage without overflow")
    check(!d.matches(DiskReading(date:begin,free:disk.free,total:disk.total,volume:"other"),at:begin),"a replacement mount never inherits target")
    check(!d.matches(DiskReading(date:begin,free:disk.free,total:disk.total+1,volume:"home"),at:begin),"capacity change invalidates target")
    var delta=draft;delta.kind = .gain
    let fixed=delta.diskGoal(disk)!
    let restore=ReserveDraft.current(fixed,nil)
    let exact=SpaceGoal(.gain(2*g),free:disk.free,total:disk.total,at:begin)!
    check(ReserveDraft.current(exact,nil).diskGoal(disk) == exact,"exact binary quantity survives decimal editor")
    check(restore.diskGoal(DiskReading(date:begin,free:88*g,total:disk.total,volume:"home"))?.target==fixed.target,"do not reset a gain on memory changes")
    func memory(_ t:Int,_ used:Int64=11*g,_ pressure:Int32=1,_ out:UInt64=0)->MemoryReading {
        MemoryReading(date:begin.addingTimeInterval(Double(t)),memory:24*g,compressed:2*g,swapUsed:10*g,swapCapacity:12*g,pressure:pressure,
          pageSize:16384,swapIns:0,swapOuts:out,uptime:Double(t),wired:2*g,anonymous:used-4*g,purgeable:g/2)
    }
    var m=MemoryGoal(began:begin,capacity:24*g,pct:50,duration:600,waitForWork:false)
    let samples=(0...60).map{memory($0*10)}
    check(m.progress(samples,at:samples.last!.date) == .stable,"stable RAM reserve")
    check(m.progress(Array(samples.dropLast()),at:samples.last!.date) == .observing(590),"no premature success")
    check(m.progress([memory(0),memory(600)],at:samples.last!.date) == .observing(0),"no stability over sampling break")
    check(m.progress([memory(0,13*g)],at:begin) == .border,"uncertainty stops any extra exit")
    check(m.progress([memory(0,11*g+1)],at:begin) == .border,"near threshold does not start success clock")
    check(m.progress([memory(0,12*g+g/4)],at:begin) == .border,"purgeable ambiguity halts")
    check(m.progress([memory(0,17*g)],at:begin) == .short(9*g/2),"4.5 GiB gap estimated from machine, not apps")
    check(m.progress([memory(0,11*g,2)],at:begin) == .border,"high pressure is not sustained success")
    check(m.progress([memory(0),memory(10,11*g,1,2000)],at:samples[1].date) == .observing(0),"paging spike resets stability")
    check(m.progress([memory(0)],at:begin.addingTimeInterval(46)) == .unavailable,"stale memory never offers action")
    m.waitForWork=true
    check(m.progress([memory(0,17*g)],at:begin) == .waiting,"wait for work is explicit")
    func item(_ key:String,_ amount:Int64,_ impact:Int,_ family:ReserveItem.Family = .share)->ReserveItem{
        ReserveItem(id:key,evidence:[key],ticket:key,family:family,title:key,reason:"local",group:"demo",bytes:amount*g,cost:impact)
    }
    let list=[item("a",20,0),item("b",19,0),item("c",38,4,.cache),item("ram",99,0,.service)]
    let filtered=GoalWorkspace()
    filtered.diskRows=Array(list.prefix(3))
    for row in list.prefix(3){filtered.choose(row,true)}
    filtered.narrow(.share,to:"b")
    check(Set(filtered.selected.keys)==["b","c"] && filtered.changes.count==1,"filter drops only hidden items in its category")
    let scopeModel=AppModel()
    scopeModel.diskPulse.record(disk)
    scopeModel.goalMode.session=d
    let narrowed=filtered.offers(scopeModel)
    check(narrowed.0.keys==["b"] && narrowed.1.keys==["b"],"trial cannot bring back a hidden row or add other categories")
    filtered.choose(list[0],true)
    filtered.narrow(nil,to:"")
    check(Set(filtered.selected.keys)==["b","c"],"clearing search cannot refill the list")
    let gentle=ReserveOffer.choose(list,gap:38*g,preference:.gentle,held:[])
    let few=ReserveOffer.choose(list,gap:38*g,preference:.few,held:[])
    check(gentle.keys==Set(["a","b"]) && gentle.bytes==39*g,"protect next launch first")
    check(few.keys==["c"] && few.bytes==38*g,"fewest operations")
    check(ReserveOffer.choose(list+[list[0]],gap:50*g,preference:.few,held:[]).keys.isEmpty,"no duplicate candidate")
    for mask in 0..<8{
        let exclusions=Set(list.prefix(3).enumerated().compactMap{(mask & (1 << $0.offset)) != 0 ? $0.element.id:nil})
        for pct in 1...100{
            let gap=max(0,GoalMath.required(disk.total,pct)!-disk.free)
            for mode in GoalPreference.allCases {
                let s=ReserveOffer.choose(list,gap:gap,preference:mode,held:exclusions)
                let sum=list.prefix(3).filter{!exclusions.contains($0.id)}.reduce(Int64(0)){$0+$1.bytes}
                check(s.keys.isDisjoint(with:exclusions) && !s.keys.contains("ram") && (gap==0 ? s.keys.isEmpty:(s.bytes>=gap || s.bytes==sum)),"preserve exclusions; never add RSS")
            }
        }
    }
    let long=(1...1200).map{item("copy\($0)",1,0)}
    let capped=ReserveOffer.choose(long,gap:900*g,preference:.gentle,held:["copy1"])
    check(capped.shares==GoalState.maxBatch && !capped.keys.contains("copy1"),"no 769th share")
    let sample=SharedWorkCopy(id:"G1.copy",path:"/demo/job/tmp/out.png",keep:"/demo/final.png",project:"demo",kind:"图像副本",bytes:500,days:10,delivered:true,in_overview:false,revision:"one")
    let work=GoalAnalysis(free_bytes:disk.free,expires_at:begin.addingTimeInterval(1000),choices:[sample],overview:[],overview_bytes:0,overview_savings:0,saving_bytes:500,visited:5,compared:1,limited:false,overview_limited:false,pending:false,blocked:nil)
    var strict=sample
    strict.manual_only=true
    let personal=GoalAnalysis(free_bytes:disk.free,expires_at:begin.addingTimeInterval(1000),choices:[strict],overview:[],overview_bytes:0,overview_savings:0,saving_bytes:500,visited:5,compared:1,limited:false,overview_limited:false,pending:false,blocked:nil)
    let personalRows=ReserveItem.catalog(work:personal,care:nil,older:false,at:begin)
    check(personalRows.count==1 && strict.requiresPick,"show manual choices in review")
    check(!strict.samePair(strict) && GoalState.recommend([strict],gap:500).isEmpty,"no bulk or renewed selection for reports")
    check(ReserveOffer.choose(personalRows,gap:500,preference:.gentle,held:[]).keys.isEmpty,"manual choices are not staged by dual goals")
    let grid=SharedWorkCopy(id:"G1.array",path:"/project/work/job/b/grid.npy",keep:"/project/work/job/a/grid.npy",project:"job",kind:"数值工作副本",bytes:500,days:10,delivered:false,in_overview:false,revision:"one")
    check(grid.label=="job/b/grid.npy" && GoalState.recommend([grid],gap:900).isEmpty,"disambiguate same-name manual choices")
    let root=CareChoice(impact:"local",id:"h.group",title:"cache",path:"/demo/JOB/TMP",kind:"home_cache",reason:"",bytes:500,revision:"rev")
    let cache=CarePlan(report:previewReport,choices:[root],deferred:[],free_bytes:500,expires_at:begin.addingTimeInterval(450))
    check(ReserveItem.catalog(work:work,care:cache,older:false,at:begin).isEmpty,"ancestor conflict across plans")
    check(ReserveItem.catalog(work:work,care:nil,older:false,at:begin).count==1,"share independently eligible")
}


do {
    func goalAsk(_ s:String)->CompanionRequest?{var c=ConversationIntent();return c.resolve(s,now:Date())}
    func parsed(_ s:String)->GoalQuestion?{if case .joint(let q)=goalAsk(s){return q};return nil}
    for (s,d,m) in [("磁盘留一半，内存也留一半，别打断安卓测试",50,50),("双50%",50,50),("双50",50,50),("内存留35%，硬盘留10%",10,35),("磁盘留8%，内存留40%",8,40)]{
        let q=parsed(s)
        check(q?.disk==d && q?.memory==m && q?.analyze==false,s)
    }
    check(parsed("磁盘留一半，内存也留一半，别打断安卓测试")?.holdWork==true,"veto conflicts locally")
    check(parsed("我说的 50% 是内存")?.memory==50 && parsed("我说的50%是内存")?.disk==nil,"resource correction")
    check(parsed("磁盘再腾50 GB，内存留一半")?.absolute == .gain(50_000_000_000),"mixed units")
    check(parsed("磁盘留足 60 GB，内存留 40%")?.absolute == .floor(60_000_000_000),"absolute then percent")
    check(parsed("内存留40%，磁盘再腾出 2 GiB")?.absolute == .gain(2<<30),"reserve then incremental GiB")
    check(parsed("磁盘留50%，内存留10G")==nil,"no accidental double percentage on absolute RAM")
    check(parsed("磁盘留足50 GB可行吗")?.absolute == .floor(50_000_000_000),"analyze the actual GB target")
    check(parsed("内存留60%，磁盘留5GB和10GB")==nil,"no guessing among alternatives")
    check(parsed("别动清灵")?.protectUnknown==true,"unknown project pauses file actions")
    check(parsed("愿意归档但不删原件")?.archiveOnly==true,"archive without deletion")
    check(parsed("构建又开始了")?.resetService==true,"build re-entry")
    for s in ["这两个目标可能吗","为什么建议保留","你建议我先清哪个","磁盘和内存都留 50% 可行吗？","比较一下方案","哪个方案打扰少","为什么进程占用这么高","内存为什么反弹了","怎么选更省事","分析取舍","为什么磁盘又满了"] {
        check(parsed(s)?.analyze==true,s)
    }
    for s in ["还差多少","不要停止检查","内存剩多少","磁盘还剩多少","停止本轮","先别删","不要联网分析目标","你好","抱抱","聊聊今天的天气","可以","删除","确认","我不会停止检查"]{
        check(parsed(s)?.analyze != true,"must not analyze "+s)
    }
    var follow=ConversationIntent()
    let date=Date()
    _=follow.resolve("给磁盘和内存都留一半",now:date)
    check(follow.resolve("还差多少",now:date) == .joint(GoalQuestion(readingOnly:true)),"visible draft for gap follow-up")
    check(follow.resolve("那有希望吗？",now:date) == .joint(GoalQuestion(analyze:true)),"goal feasibility follow-up")
    check(follow.resolve("为什么",now:date.addingTimeInterval(122)) != .joint(GoalQuestion(analyze:true)),"no stale analysis after context expires")
    check(goalAsk("不要停止检查") != .stopInspection,"do not negate a negation")
    check(goalAsk("停止本轮") == .stopInspection,"veto remains local")
    check(parsed("磁盘目标为 101%")==nil && parsed("内存留-30%")==nil && parsed("磁盘留5.5%")==nil,"bounds and punctuation")
    check(goalAsk("分析 /Users/test/Project 的磁盘余量") != nil && parsed("分析 /Users/test/Project 的磁盘余量")==nil,"sensitive analysis stays local")
}


do {
    let g:Int64=1<<30
    let begin=Date()
    let monitor=ResourceMonitor()
    let session=MemoryGoal(began:begin,capacity:24*g,pct:50,duration:600,waitForWork:false,afterWork:true)
    for i in 0...120{
        let elapsed=Double(i)*5
        monitor.record(MemoryReading(date:begin.addingTimeInterval(elapsed),memory:24*g,compressed:g,swapUsed:2000,swapCapacity:6000,pressure:1,pageSize:16384,swapIns:0,swapOuts:0,uptime:elapsed,wired:g,anonymous:8*g,purgeable:0))
    }
    let clock=begin.addingTimeInterval(600)
    check(session.progress(monitor.readings,at:clock) == .stable,"panel ticks preserve all ten minutes")
    check(session.resumed(true).progress(monitor.readings,at:clock) == .waiting,"after-work observation revoked on re-entry")
    check(session.resumed(false).progress(monitor.readings,at:clock) == .stable,"no re-entry")
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("fixture-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    defer{try? FileManager.default.removeItem(at:root)}
    var invoked=0
    check(!ResourceProbe.withMutationLock(root.path){invoked+=1;return true} && invoked==0,"no store lock never grants permission")
    let lock=root.appendingPathComponent("lock")
    check(FileManager.default.createFile(atPath:lock.path,contents:Data(),attributes:[.posixPermissions:0o600]),"isolated lock fixture")
    let taken=ResourceProbe.withMutationLock(root.path){
        !ResourceProbe.withMutationLock(root.path){invoked+=1;return true}
    }
    check(taken && invoked==0,"app and CLI share a nonblocking exclusive lock")
    check(ResourceProbe.withMutationLock(root.path){true},"lock released after operation")

    let model=AppModel(),state=model.objectives
    let disk=DiskReading(date:begin,free:2*g,total:100*g,volume:"home")
    var target=SpaceGoal(.floor(50*g),free:disk.free,total:disk.total,at:begin)!
    target.volume="home"
    model.goalMode.session=target
    model.diskPulse.record(disk)
    check(state.milestone(model)==nil,"no stage without verified offers")
    state.diskRows=[ReserveItem(id:"fixture",evidence:[],ticket:"1",family:.share,title:"demo",reason:"",group:"demo",bytes:7*g,cost:0)]
    check(GoalWorkspace.firstStage(free:23*g,total:926*g,target:463*g,offered:9*g)==27*g,"small batch does not promise an impossible percentage")
    check(GoalWorkspace.firstStage(free:23*g,total:926*g,target:30*g,offered:9*g)==nil,"no silent reduction when the full goal fits")
    let fixture=state.diskRows[0]
    state.selected[fixture.id]=fixture
    let preview=state.compareStage(model)!
    check(!state.stage && state.stageTarget==nil && state.target(model)==target.target && state.selected.count==1,"comparison is a read-only snapshot and dismiss leaves choices unchanged")
    check(preview.stop==5*g && preview.fullGap==48*g && preview.stageGap==3*g,"both comparison columns use the identical reading")
    func drift(_ dt:Double,_ room:Int64=2*g,_ volume:String="home")->DiskReading{
        DiskReading(date:begin.addingTimeInterval(dt),free:room,total:disk.total,volume:volume)
    }
    check(!state.useStage(preview,model,reading:drift(61)) && !state.stage,"expired comparison cannot lower threshold")
    check(!state.useStage(preview,model,reading:drift(-1)) && !state.stage,"backwards wall time rejected")
    check(!state.useStage(preview,model,reading:drift(1,2*g,"away")) && !state.stage,"reject a changed mounted volume")
    check(!state.useStage(preview,model,reading:drift(1,5*g)) && !state.stage,"drift onto the milestone does not authorize a different one")
    check(state.notice?.contains("已到") == true,"distinguish already reached from expired")
    let limited=ReserveItem(id:"small",evidence:[],ticket:"only",family:.cache,title:"demo",reason:"",group:"demo",bytes:80_000_000,cost:0)
    state.diskRows=[limited]
    let small=state.compareStage(model)!
    check(!state.useStage(small,model,reading:drift(1,g)) && !state.stage && state.notice?.contains("超过") == true,"explain when concurrent writes put the stage out of reach")
    state.diskRows=[fixture]
    check(!state.useStage(preview,model,reading:nil) && !state.stage,"never use a cached reading to adopt a goal")
    model.safetyGeneration+=1
    check(!state.useStage(preview,model,reading:disk) && !state.stage,"reauthorization needed after protection changed")
    let nextPreview=state.compareStage(model)!
    state.diskRows[0]=ReserveItem(id:"fixture",evidence:[],ticket:"2",family:.share,title:"demo",reason:"",group:"demo",bytes:7*g,cost:0)
    check(!state.useStage(nextPreview,model,reading:disk) && !state.stage,"same size with a changed ticket refused")
    state.diskRows[0]=fixture
    state.selected[fixture.id]=fixture
    state.held["file:/demo/never"]="preserve"
    let finalPreview=state.compareStage(model)!
    check(state.useStage(finalPreview,model,reading:disk) && state.stage && state.selected.isEmpty,"deliberate adoption clears disk intent")
    check(state.held.count==1 && model.goalMode.session==target && state.target(model)==5*g,"adoption keeps original objective and vetoes")
    state.unkeep("file:/demo/never")
    check(state.limit(0,session:target,reading:disk)==5*g && state.limit(60*g,session:target,reading:disk)==5*g,"stage cap across both inventory and direct request")
    let full=DiskReading(date:begin,free:5*g,total:disk.total,volume:"home")
    check(state.limit(0,session:target,reading:full)==nil && state.limit(50*g,session:target,reading:full)==nil,"stop at stage across pages")
    state.stop()
    check(state.limit(0,session:target,reading:full)==nil,"stopping a batch never raises the cap")
    state.restoreFullTarget(model)
    check(!state.stage && state.stageTarget==nil && state.target(model)==target.target && state.selected.isEmpty,"back to full target without checkmarks")
    state.held[ReserveItem.fileKey("/demo/Root/Cache")]="cache"
    check(state.pausesUnattended && state.denyFiles(["/demo/root/cache"]) && state.denyFiles(["/demo"]) && state.denyFiles(["/demo/root/cache/part"]),"veto includes ancestors, descendants and case aliases")
    check(!state.denyFiles(["/demo/root/cache-2","/demo/work"]),"no prefix false positive")
    state.unkeep(ReserveItem.fileKey("/demo/Root/Cache"))
    check(!state.pausesUnattended && !state.denyFiles(["/demo/Root/Cache"]),"unhold does not grant consent")
    var chat=ConversationIntent()
    if case .joint(let q)=chat.resolve("构建又开始了，内存还剩多少",now:begin){
        _=state.present(q,model:model){_ in}
        check(state.protectServices && !state.thinking,"veto precedes the numeric answer")
    }else{check(false,"compound service hold")}
    if case .joint(let q)=chat.resolve("别动文件，也别打断测试",now:begin){
        check(q.holdWork && q.protectUnknown,"two simultaneous vetoes")
    }else{check(false,"compound file and process veto")}
}

do {
    let model=AppModel(),state=model.objectives
    state.end()
    let rows=(1...GoalState.maxBatch).map{n in
        ReserveItem(id:"x\(n)",evidence:[],ticket:"copy\(n)",family:.share,title:"样例 \(n)",reason:"共享",group:"演练",bytes:2_000_000,cost:0)
    }
    let cache=ReserveItem(id:"file:/demo/cache",evidence:[],ticket:"c1",family:.cache,title:"示例网页缓存",reason:"可重新加载",group:"示例网页缓存",bytes:12_000_000,cost:2)
    state.selected=Dictionary(uniqueKeysWithValues:(rows+[cache]).map{($0.id,$0)})
    let review=ReviewSnapshot(state)
    let shown=review.list(.sharing).map(\.ticket)
    check(review.first == .sharing && review.count(.sharing)==GoalState.maxBatch && review.count(.cache)==1 && review.count(.service)==0,"full review page counts")
    check(state.reviewed(.share,shown:shown) && state.reviewed(.cache,shown:["c1"]),"separate review scopes match")
    check(!state.reviewed(.share,shown:["c1"]) && !state.reviewed(.cache,shown:[]) && !state.reviewed(.cache,shown:["c1","c1"]),"empty, duplicate or crossed receipts refused")
    state.deselect(.share)
    let changed=ReviewSnapshot(state)
    check(changed.count(.sharing)==0 && changed.count(.cache)==1 && !state.reviewed(.share,shown:shown),"group disappears without inherited confirmation")
    check(review.count(.sharing)==GoalState.maxBatch,"a visible review retains exactly the original identifiers")
    state.keep(cache,model)
    check(state.held[cache.id]==cache.title && state.pausesUnattended && ReviewSnapshot(state).first == .held,"single label and protection across pages")
    state.unkeep(cache.id)
    check(state.selected.isEmpty && !state.reviewed(.cache,shown:["c1"]),"unkeeping a category never restores a ticket")
    check(ReviewSnapshot(state).isEmpty && !changed.isEmpty,"unholding the final row can dismiss the sheet")
    let m=MemoryGoal(began:Date(),capacity:24<<30,pct:50,duration:600,waitForWork:false)
    let task=ReserveItem(id:"task:x",evidence:[],ticket:"task1",family:.service,title:"演练",reason:"",group:"",bytes:0,cost:0)
    state.selected[task.id]=task
    let ram=ReviewSnapshot(state)
    let detail=ram.objective(.service,disk:12345,memory:m) ?? ""
    check(detail.contains("12.00 GiB") && detail.contains("10 分钟") && !detail.contains("磁盘"),"service review uses the memory objective only")
    check(ram.objective(.cache,disk:12345,memory:m)==nil && changed.objective(.cache,disk:12345,memory:m)?.contains("磁盘")==true,"empty categories have no unrelated stop rule")
    check(state.selectionDetail(diskGap:9_000_000_000,bytes:0)=="内存余量需复测","a memory-only choice cannot imply disk gains")
    state.selected[cache.id]=cache
    check(state.selectionDetail(diskGap:9_000_000_000,bytes:cache.bytes)?.contains("内存余量需复测")==true,"a mixed choice estimates disk separately")
    state.deselect(.service)
    check(state.selectionDetail(diskGap:9_000_000_000,bytes:cache.bytes)?.contains("完整目标")==true,"disk-only choice gets its remaining gap")
    state.end()
}
do {
    // Synthetic counters and launches only. No live probes, timers or application windows.
    func point(_ t:TimeInterval,_ pressure:Int32=1,out:UInt64=0,compressed:Int64=1<<30,
               capacity:Int64=4<<30,wall:TimeInterval=0,page:UInt64=16384)->MemoryReading {
        MemoryReading(date:Date(timeIntervalSince1970:10000+t+wall),memory:32<<30,compressed:compressed,
                      swapUsed:2<<30,swapCapacity:capacity,pressure:pressure,pageSize:page,
                      swapIns:0,swapOuts:out,uptime:500+t)
    }
    func task(_ m:MemoryReading,name:String="qemu-system-aarch64-headless",role:ServiceRole = .editor,
              pid:Int32=71,start:UInt64=101,generation:UInt32=3,bytes:Int64=5_800_000_000,
              rss:Int64=1_000_000_000,clients:Int?=nil,listeners:Int=0)->ServiceEvidence {
        let id=ServiceIdentity(pid:pid,uid:5,start:start,parent:2,parentStart:1,
                               executable:"/private-fixture/"+name,cwd:"/private-fixture/project",generation:generation)
        return ServiceEvidence(id:id,title:"private-fixture",role:role,date:m.date,uptime:m.uptime,
                               footprint:bytes,rss:rss,cpu:0,consumers:clients,listeners:listeners)
    }
    func observed(_ series:[MemoryReading],_ tasks:(MemoryReading)->[ServiceEvidence])->ResourceGuidance {
        var guidance=ResourceGuidance()
        for m in series{guidance.observe(tasks(m),at:m,partial:false)}
        return guidance
    }
    func describe(_ series:[MemoryReading],_ guidance:ResourceGuidance=ResourceGuidance(),age:TimeInterval=0)->String {
        let m=series.last!
        return guidance.message(series,at:m.date.addingTimeInterval(age),uptime:m.uptime+age)
    }
    let normal=[point(0),point(10),point(20)]
    let rebound=[point(0,2),point(10,1),point(20,4)]
    let emulator=observed(rebound){[task($0)]}
    let repeated=describe(rebound,emulator)
    check(repeated.contains("再次升高") && repeated.contains("先保存工作") && repeated.contains("QEMU")
          && repeated.contains(Fmt.bytes(5_800_000_000)) && repeated.contains("用完后"),"sustained VM footprint and repeated pressure")
    check(!repeated.contains("private-fixture") && !repeated.contains("可单独复核"),"no paths or new permission in local advice")
    let spike=[point(0),point(10),point(20,4)]
    check(!describe(spike,observed(spike){[task($0)]}).contains("关闭模拟器"),"one pressure spike never suggests closing the emulator")
    for series in [[point(0,4)],[point(0),point(20)],[point(0),point(0.2),point(20)],
                   [point(0),point(10),point(40)],[point(0),point(10),point(20,wall:90)]] {
        check(!describe(series,observed(series){[task($0)]}).contains("QEMU"),"require spaced, continuous observations across both clocks")
    }
    check(!describe(rebound,emulator,age:19).contains("QEMU") && describe(rebound,emulator,age:46).contains("等待新的"),"stale task and meter expire separately")
    let next=point(30)
    let replacements:[[ServiceEvidence]]=[[],[task(next,start:102)],[task(next,generation:4)],[task(next,pid:72)],
        [task(next,name:"helper-qemu-system-aarch64-headless")],[task(next,bytes:10_000_000)],[task(next,rss:0)]]
    for replacement in replacements {
        var changed=emulator
        changed.observe(replacement,at:next,partial:false)
        check(!describe([next],changed).contains("QEMU"),"lost evidence, changed launches and zero RSS immediately retract old VM advice")
    }
    var interrupted=emulator
    interrupted.observe([task(next)],at:next,partial:true)
    interrupted.observe([task(point(40))],at:point(40),partial:false)
    check(!describe([point(40)],interrupted).contains("QEMU"),"partial scans break the observation streak")
    let brief=observed(normal){m in [task(m,bytes:m.uptime==520 ? 5_800_000_000:10_000_000)]}
    check(!describe(normal,brief).contains("QEMU"),"a name plus a single footprint spike is insufficient")
    let mimic=observed(normal){[task($0,name:"helper-qemu-system-aarch64-headless")]}
    check(!describe(normal,mimic).contains("QEMU"),"a name substring cannot prove emulator identity")
    let high=[point(0,2),point(10,2),point(20,2)]
    for clients in [Int?(1),nil] {
        var resumed=observed(high){[task($0)]}
        let tick=point(30,2)
        resumed.observe([task(tick),task(tick,name:"java",role:.gradle,pid:72,clients:clients)],at:tick,partial:false)
        let text=describe(high+[tick],resumed)
        check(text.contains("先保留") && !text.contains("关闭模拟器") && !text.contains("仍有连接"),"new or unknown activity suppresses a VM suggestion on the first sample")
    }
    let active=observed(rebound){m in
        [task(m),task(m,name:"java",role:.gradle,pid:72,clients:1),task(m,name:"java",role:.kotlin,pid:73,clients:2)]
    }
    let busy=describe(rebound,active)
    check(busy.contains("QEMU") && busy.contains("Gradle、Kotlin") && busy.contains("仍有连接")
          && busy.contains("先保留") && !busy.contains("关闭模拟器") && !busy.contains("可单独复核"),"connected builds stay protected alongside an emulator")
    let vmWithClient=observed(high){[task($0),task($0,name:"llama-server",role:.model,pid:82,clients:1,listeners:1)]}
    let heldAdvice=describe(high,vmWithClient)
    check(heldAdvice.contains("QEMU") && heldAdvice.contains("本地模型仍有连接") && !heldAdvice.contains("关闭模拟器"),"show live model and simultaneous VM pressure without a stop suggestion")
    let modelBytes:Int64=10_974_000_000
    let loaded=observed(high){m in
        [task(m),task(m,name:"llama-server",role:.model,pid:72,bytes:modelBytes,clients:1,listeners:1),
         task(m,name:"java",role:.gradle,pid:73,clients:1),task(m,name:"java",role:.kotlin,pid:74,clients:1)]
    }
    let ranked=describe(high,loaded)
    check(ranked.contains("本地模型仍有连接") && ranked.contains(Fmt.bytes(modelBytes))
        && ranked.contains("QEMU") && ranked.contains("Gradle、Kotlin") && !ranked.contains("关闭模拟器")
        && !ranked.contains(Fmt.bytes(modelBytes+5_800_000_000)),"connected model stays visible alongside emulator and compilers without additive estimate")
    check(ranked.range(of:"本地模型")!.lowerBound<ranked.range(of:"QEMU")!.lowerBound,"show larger measured model first")
    let waiting=observed(high){[task($0),task($0,name:"llama-server",role:.model,pid:72,bytes:modelBytes,clients:0,listeners:1)]}
    let waitingAdvice=describe(high,waiting)
    check(waitingAdvice.contains("暂未看到连接") && waitingAdvice.contains("QEMU") && waitingAdvice.contains(Fmt.bytes(modelBytes)) && !waitingAdvice.contains("关闭模拟器"),"visible listener not inferred safe to close")
    var changed=loaded
    changed.observe([task(next),task(next,name:"llama-server",role:.model,pid:72,bytes:modelBytes,clients:0,listeners:1)],at:next,partial:false)
    check(!describe([next],changed).contains("仍有连接") && !describe([next],changed).contains(Fmt.bytes(modelBytes)),"old connection and amount withdrawn on change")
    for reason in 0...2 {
        let unverified=observed(high){m in
            var sample=task(m,name:"llama-server",role:.model,pid:72,generation:reason==0 ? 0:3,bytes:modelBytes,clients:1,listeners:1)
            if reason==1{sample.observed=false}
            if reason==2{sample.footprintKnown=false}
            check(sample.visibleFootprint(at:m.date,uptime:m.uptime)==nil,"never present an unverified working set")
            return [sample]
        }
        let caution=describe(high,unverified)
        check(caution.contains("仍有连接") && !caution.contains(Fmt.bytes(modelBytes)) && !caution.contains(Fmt.bytes(1_000_000_000)),"still heed positive client without trusted size")
    }
    let live=task(next)
    let measured=live.visibleFootprint(at:next.date.addingTimeInterval(8),uptime:next.uptime+8)
    check(measured==live.footprint,"fresh footprint can be shown")
    for (wall,tick) in [(19.0,19.0),(2,9),(11,2),(-1,-1),(0,30)]{
        check(live.visibleFootprint(at:next.date.addingTimeInterval(wall),uptime:next.uptime+tick)==nil,"hide stale or mismatched clocks")
    }
    let production=observed(high){m in
        [task(m,generation:0),task(m,name:"Python",role:.app,pid:84,generation:0,bytes:11_400_000_000),
         task(m,name:"llama-server",role:.model,pid:72,bytes:modelBytes,clients:0,listeners:1)]
    }
    let liveText=describe(high,production)
    check(liveText.contains("Python") && liveText.contains("QEMU") && liveText.contains("本地模型")
          && !liveText.contains("关闭模拟器") && liveText.contains(Fmt.bytes(11_400_000_000)),"non-service processes have PID and start time but no audit token")
    let opaque=observed(high){[task($0,name:"sensitive-name",role:.worker,generation:0,bytes:10_000_000_000)]}
    let redacted=describe(high,opaque)
    check(!redacted.contains("sensitive-name") && redacted.contains("先保留"),"never echo arbitrary executable names in a suggestion")
    let idleModel=task(next,name:"llama-server",role:.model,clients:0,listeners:1)
    check(idleModel.restriction?.contains("先保留")==true && idleModel.restriction?.contains("卸载")==false,"no conflicting instruction to unload a listening model")
    var model=observed(normal){[task($0,name:"llama-server",role:.model,clients:0,listeners:1)]}
    check(describe(normal,model).contains("暂未看到连接") && describe(normal,model).contains("无法确认"),"listening does not prove inference completion")
    model.observe([task(next,name:"llama-server",role:.model,clients:1,listeners:1)],at:next,partial:false)
    check(!describe([next],model).contains("暂未看到连接"),"a client retracts the listener observation immediately")
    let unknown=observed(normal){[task($0,name:"llama-server",role:.model,listeners:1)]}
    check(!describe(normal,unknown).contains("暂未看到连接"),"unknown connections are not zero connections")
    let workers=observed(normal){m in
        [task(m,name:"Helper",bytes:3_000_000_000),task(m,name:"Helper",pid:73,bytes:3_000_000_000)]
    }
    let multi=describe(normal,workers)
    check(multi.contains("2 个进程") && multi.contains(Fmt.bytes(3_000_000_000)) && !multi.contains(Fmt.bytes(6_000_000_000)),"report a single footprint, never a sum")
    let transfer=describe([point(0),point(10,out:32768),point(20,out:65536)])
    check(transfer.contains("20 秒换出") && transfer.contains(Fmt.bytes(1<<30)),"two active intervals use actual page counters")
    for end in [point(20,out:32768),point(20,out:1),point(20,out:65536,wall:90),point(20,out:65536,page:4096)] {
        check(!describe([point(0),point(10,out:32768),end]).contains("换出"),"no sustained paging across spikes, counter resets, sleep or page-size changes")
    }
    let allocation=describe([point(0),point(10,capacity:5<<30),point(20,capacity:5<<30)])
    check(allocation.contains("已分配量增加") && !allocation.contains("换出"),"swap allocation is not paging I/O")
    let compressed=[point(0,compressed:9<<30),point(10,compressed:9<<30),point(20,compressed:9<<30)]
    check(describe(compressed).contains("压缩占用") && !describe([point(0),point(10),compressed[2]]).contains("压缩占用"),"compression must persist")
}
do {
    let token=String(repeating:"b",count:32)
    let root=String(repeating:"a",count:20)
    let old="w.draft."+root+"."+token
    let pinned="w.fresh."+root+"."+token+"~draft~"+token
    func prior(_ id:String,_ kind:String="web_cache")->CareChoice{
        CareChoice(id:id,title:"网页",path:"/fixture/test",kind:kind,reason:"",bytes:4000000)
    }
    check(CareState.recheckOptions([prior(old),prior("c.mock","swift_modules")])==["--recheck-web",old],"only selected web groups on refresh")
    check(CareState.recheckOptions([prior(pinned)])==["--recheck-web",pinned],"next refresh maintains earlier limit")
    for id in ["o."+old.dropFirst(2),old+",",old+"\n",old+"~bad","w./fixture/data","--confirm",String(repeating:"a",count:121)] {
        check(CareState.recheckOptions([prior(id)]).isEmpty,"malformed draft identifier rejected")
    }
    check(CareState.recheckOptions([prior(old),prior(pinned)]).isEmpty,"one scope per group")
    check(CareState.recheckOptions([]).isEmpty,"no old selectors on ordinary recheck")
    let workspace=GoalWorkspace()
    let item=prior(old)
    let row=ReserveItem(id:ReserveItem.fileKey(item.path),evidence:[],ticket:old,family:.cache,title:"网页",reason:"",group:"",bytes:item.bytes,cost:3,cache:item)
    workspace.choose(row,true)
    workspace.rememberWebScope()
    workspace.selected=[:]
    check(workspace.webScope.map(\.id)==[old] && workspace.intent.isEmpty,"earlier web scope carries no authority after sharing")
    workspace.held[row.id]="保留"
    check(workspace.webScope.isEmpty,"held web scope excluded from recheck")
    workspace.held=[:]
    workspace.deselect(.cache)
    check(workspace.webScope.isEmpty,"deliberately dropping the category discards hints")
    workspace.choose(row,true)
    workspace.rememberWebScope()
    workspace.stop()
    check(workspace.webScope.isEmpty,"stopping discards review hints")
}
do {
    let fixture=#"{"fullness":10,"mood":"content","mood_text":"","last_scan_empty":false,"total_eaten_bytes":0,"meals":0,"menu":{"exists":false,"fresh":false,"totals":{}},"stomach":{"count":4,"bytes":0,"archive_approved":0},"disk":{"free":1,"total":100},"auto_snacks":false}"#
    var s=try JSONDecoder().decode(PetStatus.self,from:Data(fixture.utf8))
    check(CleanupCoverage(s).switches.isEmpty && s.permissionSummary.contains("全部关闭"),"no grants on first run")
    s.auto_archives=true
    let pending=CleanupCoverage(s)
    check(pending.switches == [.archives] && pending.authorized.isEmpty && pending.title.contains("尚未授权"),"switch is not a group grant")
    s.auto_renewable=true
    let limited=CleanupCoverage(s)
    check(limited.authorized == [.renewable] && limited.title.contains("1 类") && limited.subtitle.contains("旧暂存全部保留"),"count effective groups separately")
    check(s.permissionSummary.contains("未授权任何组") && s.archiveReply.contains("全部保留") && limited.renewableReply.contains("未授权任何组"),"chat agrees with settings and archive summary")
    s.stomach.archive_approved=2
    check(CleanupCoverage(s).authorized.count==2 && s.permissionSummary.contains("仅授权 2 组"),"only granted groups")
    check(!s.archiveReply(for:"metal",now:Date()).contains("自动清理已开"),"other archive groups never authorize this kind")
    for number in [Int?.none,0,-1,5,2]{
        s.stomach.archive_approved=number
        s.stomach.unavailable=(number==0 || number==2)
        let c=CleanupCoverage(s)
        check(c.approved==nil && c.title.contains("待核实") && c.authorized == [.renewable] && !c.subtitle.contains("全部保留"),"bad or missing ledger cannot be reported as zero")
        check(c.renewableReply.contains("待核实") && s.archiveReply.contains("待核实") && s.archiveReply(for:"go",now:Date()).contains("待核实"),"archive uncertainty across chat routes")
    }
    s.auto_archives=false;s.auto_renewable=false;s.auto_sort=true
    let sort=CleanupCoverage(s)
    check(sort.authorized == [.sorting] && sort.renewableReply.contains("下载包托管已开") && sort.renewableReply.contains("30 天") && !sort.renewableReply.contains("均已关闭"),"download grant counted even when renewal disabled")
    s.auto_web=true;s.web_observation_blocked=true
    check(s.permissionSummary.contains("观察异常") && CleanupCoverage(s).renewableReply.contains("已暂停"),"blocked observation is not active deletion")
    s.stomach.unavailable=false;s.stomach.archive_approved=0;s.web_observation_blocked=false
    for mask in 0..<64 {
        s.auto_sort=mask&1 != 0; s.auto_snacks=mask&2 != 0; s.auto_relief=mask&4 != 0
        s.auto_renewable=mask&8 != 0;s.auto_archives=mask&16 != 0;s.auto_web=mask&32 != 0
        let c=CleanupCoverage(s)
        check(c.switches.count==mask.nonzeroBitCount && c.authorized.count==(mask&47).nonzeroBitCount,"all switch combinations with zero archive approvals")
        check(c.renewableReply.contains("均已关闭")==((mask&55)==0),"other policy language follows actual switches")
    }
}

do {
    let start=Date(timeIntervalSince1970:1_780_000_000)
    var pulse=DiskPulse()
    func reading(_ t:Double,_ vol:String?,_ free:Int64,_ swap:Int64)->DiskReading{
        DiskReading(date:start.addingTimeInterval(t),free:free<<30,total:900<<30,swap:nil,swapAllocated:swap<<30,volume:vol)
    }
    pulse.record(reading(0,"a",13,7))
    check(pulse.goalAlert(at:start)==nil,"no urgent banner for a stable volume")
    pulse.record(reading(60,"a",7,12))
    let at=start.addingTimeInterval(60)
    let alert=pulse.goalAlert(at:at)
    check(alert?.title.contains("告急")==true && alert?.detail?.contains("同期交换空间分配增加")==true,"coincident changes described without attribution")
    for seconds in [-1.0,19.0] {check(pulse.goalAlert(at:at.addingTimeInterval(seconds))==nil,"stale or future disk reading hidden")}
    pulse.record(reading(120,"b",1,15))
    let urgent=pulse.goalAlert(at:at.addingTimeInterval(60))
    check(pulse.change==nil && pulse.swapTrend==nil && urgent?.title.contains("保存工作")==true,"same-size remount cannot inherit earlier trend")
    pulse.record(reading(180,nil,1,20))
    check(pulse.goalAlert(at:start.addingTimeInterval(180))==nil && pulse.timeline.count==1,"unknown mount has no trend")
}

do {
    let a=GoalInterruption.resolve(.idle,.idle,joint:false,thinking:false,reviewing:false)
    check(a == .selection && a.message.contains("没有处理文件") && !a.message.contains("回执"),"preview cancellation never sounds like a completed delete")
    check(GoalInterruption.resolve(.idle,.idle,joint:false,thinking:true,reviewing:false) == .analysis,"analysis is separately cancellable")
    check(GoalInterruption.resolve(.idle,.checking,joint:false,thinking:false,reviewing:false) == .inspection,"checking files is read only")
    check(GoalInterruption.resolve(.applying,.idle,joint:false,thinking:false,reviewing:false) == .execution,"cache execution stop")
    check(GoalInterruption.resolve(.idle,.sharing,joint:false,thinking:false,reviewing:false) == .execution,"copy execution stop")
    check(GoalInterruption.resolve(.checkingAgain,.idle,joint:false,thinking:false,reviewing:false) == .followUp,"follow-up not mistaken for new scan")
    let m=AppModel()
    m.care.phase = .checkingAgain;m.care.last="上一次处理记录";m.care.lastDetails=["项目一"]
    m.inspectionTask=InspectionTask()
    m.cancelInspection()
    check(m.inspectionTask==nil && m.canAct && m.care.last=="上一次处理记录" && m.care.lastDetails==["项目一"],"stop follow-up keeps existing receipt")
    check(m.care.failure==GoalInterruption.followUp.message && m.care.failure?.contains("未更改")==false,"stopped follow-up does not deny previous execution")
}
do {
    let w=GoalWorkspace()
    check(w.endProtectionNotice==nil,"ending an unprotected goal needs no extra step")
    w.held["file:/example"]="示例"
    check(w.endProtectionNotice?.contains("原授权")==true && w.pausesUnattended,"a held file needs a clear warning before resuming auto cleanup")
    w.stop()
    check(w.held.count==1 && w.endProtectionNotice != nil,"cancel selections cannot discard holds")
    w.held=[:];w.protectServices=true
    check(w.endProtectionNotice != nil && w.endProtectionNotice?.contains("原授权")==false,"a service hold alone never claims to pause disk automation")
    w.protectFiles=true
    check(w.endProtectionNotice?.contains("长期保护")==true,"explicit pause survives until user chooses to lift it")
    let m=AppModel()
    m.care.phase = .checkingAgain;m.care.failure="先前处理结果未能核实。"
    m.inspectionTask=InspectionTask();m.cancelInspection()
    check(m.care.failure?.contains("未能核实")==true && m.care.failure?.contains("停止复查")==true && m.canAct,"do not overwrite uncertainty about an earlier action")
}
check(WhaleDish.allCases.allSatisfy{!$0.tastingHint.isEmpty && $0.tastingHint.count<=20},"all simulated bites fit alongside the plate")
check(WhaleDish.popcorn.tastingHint.contains("正片") && WhaleDish.sushi.tastingHint.contains("先别动") && WhaleDish.popcorn.reaction != WhaleDish.popcorn.tastingHint,"rehearsal is distinct from a real receipt")
do {
    let metrics = PetMenuLayout.Metrics(root: CGSize(width:166,height:174),child:CGSize(width:226,height:392))
    for screen in [CGRect(x:0,y:58,width:1512,height:886),CGRect(x:-1280,y:-430,width:1280,height:720),CGRect(x:800,y:400,width:460,height:315),CGRect(x:-380,y:0,width:345,height:206)] {
        let bounds=screen.insetBy(dx:8,dy:8)
        for x in [screen.minX-8,screen.minX,screen.midX,screen.maxX,screen.maxX+20] {
            for y in [screen.minY-25,screen.minY,screen.midY,screen.maxY,screen.maxY+25] {
                let root=PetMenuLayout.root(near:CGPoint(x:x,y:y),visible:screen,metrics:metrics)
                let sub=PetMenuLayout.next(metrics.child,after:root,top:root.frame.maxY-130,safe:bounds)
                check(bounds.contains(sub.frame),"the whole child window stays on the originating display")
                if bounds.width>=metrics.root.width+metrics.child.width+8 {
                    check(!sub.replacing && !sub.frame.intersects(root.frame),"normal screens keep both columns readable")
                } else {
                    check(sub.replacing && sub.frame.height <= bounds.height,"use a scrollable page with Back instead of clipping")
                }
                let next=PetMenuLayout.next(CGSize(width:170,height:240),after:sub,top:sub.frame.maxY,safe:bounds)
                check(bounds.contains(next.frame) && (next.replacing || !next.frame.intersects(sub.frame)),"third level fits beside or replaces the previous page")
                let p=PetMenuLayout.anchor(near:CGPoint(x:x,y:y),visible:screen,metrics:metrics)
                let r=CGRect(x:p.x,y:p.y-metrics.root.height,width:metrics.root.width,height:metrics.root.height)
                check(bounds.contains(r),"root menu inside this display including edge and docked pets")
                if bounds.width>=r.width+metrics.child.width+8 {
                    check(max(r.minX-bounds.minX,bounds.maxX-r.maxX)>=metrics.child.width+8,"at least one full submenu side stays clear")
                }
            }
        }
    }
}
do {
    // Different launches of the same model server can have opposite connection states.
    let large:Int64=9_130_000_000,small:Int64=698_600_000,vm:Int64=5_780_000_000
    func tick(_ n:Int)->MemoryReading {
        MemoryReading(date:Date(timeIntervalSince1970:Double(1000+n)),memory:32<<30,compressed:0,
                      swapUsed:nil,swapCapacity:nil,pressure:2,pageSize:16384,swapIns:0,swapOuts:0,uptime:Double(100+n))
    }
    func sample(_ m:MemoryReading,_ pid:Int32,_ size:Int64,_ clients:Int?,start:UInt64=9,generation:UInt32=3)->ServiceEvidence {
        let emulator=pid==73
        let name=emulator ? "qemu-system-aarch64":"llama-server"
        let id=ServiceIdentity(pid:pid,uid:5,start:start,parent:2,parentStart:1,
                               executable:"/fixture/"+name,cwd:"/fixture",generation:generation)
        return ServiceEvidence(id:id,title:name,role:emulator ? .editor:.model,date:m.date,uptime:m.uptime,
                               footprint:size,rss:123_000_000,cpu:0,consumers:clients,listeners:emulator ? 0:1)
    }
    let series=[0,10,20].map(tick)
    func measure(_ rows:(MemoryReading)->[ServiceEvidence])->ResourceGuidance {
        var g=ResourceGuidance()
        for m in series {g.observe(rows(m),at:m,partial:false)}
        return g
    }
    func read(_ g:ResourceGuidance,_ history:[MemoryReading],age:Double=0)->String {
        let last=history.last!
        return g.message(history,at:last.date.addingTimeInterval(age),uptime:last.uptime+age)
    }
    func matches(_ text:String,_ size:Int64,_ state:String)->Bool {
        text.split(separator:"。").contains{$0.contains(Fmt.bytes(size)) && $0.contains(state)}
    }
    let both=measure{[sample($0,72,small,1),sample($0,73,vm,nil),sample($0,71,large,0)]}
    let text=read(both,series)
    let last=tick(20)
    func hint(_ g:ResourceGuidance,_ m:MemoryReading,age:Double=0)->ResourceGuidance.GoalHint?{
        g.goalHint(m,at:m.date.addingTimeInterval(age),uptime:m.uptime+age)
    }
    let first=hint(both,last)
    check(first?.title.contains(GoalMath.space(large))==true && first?.detail.contains("无法确认")==true,"goal prioritizes one verified load, without an exit action")
    check(hint(both,last,age:19)==nil,"stale workload cannot prompt a decision")
    let vmTask=sample(last,73,vm,nil)
    check(ResourceGuidance.protectedLoad(vmTask,memory:last.memory,at:last.date,uptime:last.uptime)=="QEMU 模拟器" && !vmTask.role.service,"VM is visible without becoming a service")
    check(ResourceGuidance.protectedLoad(vmTask,memory:last.memory,at:last.date.addingTimeInterval(20),uptime:last.uptime+20)==nil,"do not identify an old VM")
    let modelTask=sample(last,71,large,0)
    check(ResourceGuidance.protectedLoad(modelTask,memory:last.memory,at:last.date,uptime:last.uptime)==nil,"models are not duplicated among non-service rows")
    check(matches(text,large,"暂未看到连接") && matches(text,vm,"QEMU") && matches(text,small,"本地模型仍有连接"),
          "each sustained model retains its own connection evidence and size alongside the VM")
    let positions=[large,vm,small].compactMap{text.range(of:Fmt.bytes($0))?.lowerBound}
    check(positions.count==3 && positions==positions.sorted(),
          "rank individual measured footprints, independent of input order")
    check(text.contains("无法确认") && text.contains("先保留") && !["关闭","退出","闲置","/fixture",Fmt.bytes(large+small),Fmt.bytes(large+small+vm)].contains(where:text.contains),
          "listeners do not imply completion, a combined saving or permission to stop")
    let swapped=measure{[sample($0,71,large,1),sample($0,72,small,0)]}
    let swapText=read(swapped,series)
    check(hint(swapped,last)?.title.contains("仍有连接")==true && hint(swapped,last)?.detail.contains("释放已加载")==false,"active largest model has no release guidance")
    check(matches(swapText,large,"本地模型仍有连接") && matches(swapText,small,"暂未看到连接"),
          "a client on the larger model cannot suppress a smaller listener")
    let alike=measure{[sample($0,72,small,2),sample($0,71,large,1)]}
    check(matches(read(alike,series),large,"仍有连接") && matches(read(alike,series),small,"仍有连接"),
          "same-name clients do not inherit each other's footprint")
    let uncertain=measure{m in
        var row=sample(m,72,small,1)
        row.footprintKnown=false
        return [sample(m,71,large,0),row]
    }
    let caution=read(uncertain,series)
    check(matches(caution,large,"暂未看到连接") && caution.contains("仍有连接") &&
          !matches(caution,large,"仍有连接") && !caution.contains(Fmt.bytes(123_000_000)) && !caution.contains(Fmt.bytes(small)),
          "an unverified connection remains a separate caution without an RSS fallback")
    let next=tick(30)
    for replacement in [sample(next,71,large,1),sample(next,71,large,nil),sample(next,71,large,0,start:10),
                        sample(next,71,large,0,generation:4),sample(next,71,large,0,generation:0)] {
        var changed=both
        changed.observe([replacement,sample(next,72,small,1)],at:next,partial:false)
        let current=read(changed,series+[next])
        check(hint(changed,next)?.detail.contains("释放已加载") != true,"model reactivation, replacement or missing data remove specific manual guidance immediately")
        check(!current.contains("暂未看到连接") && !current.contains(Fmt.bytes(large)) && matches(current,small,"仍有连接"),
              "loss or change of one instance retracts only that observation immediately")
    }
    let tied=measure{[sample($0,71,large,0),sample($0,72,large,1)]}
    let reordered=measure{[sample($0,72,large,1),sample($0,71,large,0)]}
    check(read(tied,series)==read(reordered,series),"equal footprints retain a deterministic order")
    for reason in 0...2 {
        let incomplete=measure{m in
            var row=sample(m,71,large,0,generation:reason==0 ? 0:3)
            if reason==1{row.footprintKnown=false}
            if reason==2{row.observed=false}
            return [sample(m,73,vm,nil),row]
        }
        let advice=read(incomplete,series)
        check(advice.contains("QEMU") && !advice.contains("暂未看到连接") && !advice.contains(Fmt.bytes(large))
              && !advice.contains("关闭模拟器"),"incomplete model evidence cannot suggest closing a concurrent workload")
    }
    var partial=both
    partial.observe([sample(next,71,large,0)],at:next,partial:true)
    check(hint(partial,next)==nil,"partial scans clear the first check")
    check(!read(partial,series+[next]).contains("本地模型") && !read(both,series,age:19).contains("本地模型"),
          "partial or stale scans retract the model descriptions")
}

do{
    let when=Date(),unit:Int64=1<<30
    var d=ReserveDraft(kind:.floor,diskPercent:10,diskGB:"100",memoryPercent:25,useMemory:false,wait:true,duration:60)
    d.both(30)
    check(d.kind == .percent && d.diskPercent==30 && d.useMemory && d.memoryPercent==30 && d.wait && d.duration==60,"one click preview preserves observation settings")
    d.both(0)
    check(d.diskPercent==30 && d.memoryPercent==30,"invalid preset ignored")
    let rd=DiskReading(date:when,free:16*unit,total:926*unit,volume:"here")
    let session=d.diskGoal(rd)!
    let small=GoalOutlook(rd,session,ceiling:158_500_000)!
    check(small.uncovered>261*unit && small.coverage=="不足 0.1%" && small.minor && small.needsInventory,"tiny batch cannot be a shortcut to 30 percent")
    check(small.conclusion.contains("仍差") && small.conclusion.contains("1.7%"),"honest attainable share")
    check(GoalOutlook(rd,session,ceiling:.max)!.possible==rd.total,"bounded projection")
    check(GoalOutlook(rd,session,ceiling:-3)==nil,"invalid offer")
    check(GoalOutlook(DiskReading(date:when,free:0,total:926*unit,volume:"there"),session,ceiling:455)==nil,"mount mismatch")
    let complete=GoalOutlook(DiskReading(date:when,free:300*unit,total:926*unit,volume:"here"),session,ceiling:123)!
    check(!complete.needsInventory && complete.uncovered==0 && complete.conclusion.contains("停止"),"goal reached")
    let testDisk:(Int64)->DiskReading={DiskReading(date:when,free:$0*unit,total:926*unit,volume:"here")}
    let trialA=VolumeTrial.summary(testDisk(7),session,amount:10*unit)
    let trialB=VolumeTrial.summary(testDisk(4),session,amount:10*unit)
    check(trialA.contains(GoalMath.space(7*unit)) && trialA.contains(GoalMath.space(session.target-17*unit)),"trial uses current free and not original baseline")
    check(trialA != trialB && trialB.contains(GoalMath.space(session.target-14*unit)),"ongoing writes increase the remaining gap")
    check(VolumeTrial.summary(testDisk(300),session,amount:1).contains("目标已达到"),"already reached goal is reported as reached")
    check(VolumeTrial.summary(nil,session,amount:1).contains("暂停目标试算"),"no stale fallback during probe failure")
    check(!VolumeTrial.summary(DiskReading(date:when,free:7*unit,total:926*unit,volume:"other"),session,amount:1).contains("最多"),"no trial after mount mismatch")
    for n in 1...100{
        d.both(n)
        let target=d.diskGoal(rd)!,candidate=GoalOutlook(rd,target,ceiling:100*unit)!
        check(candidate.uncovered==max(0,target.target-rd.free-100*unit) && candidate.gap==max(0,target.target-rd.free),"every percentage preserves original gap")
    }
    func area(_ folder:String="ChatGPT/demo/work/test",days:Int=12,open:Bool=false,partial:Bool=false,quiet:Bool=true)->GoalUsageReport.Area{
        .init(folder:folder,kind:"media",bytes:3*unit,exclusive:unit,days:days,partial:partial,open:open,quiet:quiet)
    }
    func make(_ rows:[GoalUsageReport.Area],_ known:Bool=true)->GoalUsageReport{
        .init(read_only:true,scanned_at:when,visited:2000,skipped:0,limited:false,activity_known:known,work:9*unit,outputs:2*unit,exclusive:3*unit,rows:rows)
    }
    let valid=make([area(),area("Codex/2026-12-12/demo/work/video",days:35),area("ChatGPT/demo/work/fresh",days:0,quiet:false)])
    let portable=area("Studio/work/animation")
    check(make([portable]).valid(at:when) && !portable.renderLayout,"local project visible, no render permission")
    for path in ["Codex/work/wrong","ChatGPT/work/wrong","Studio/outputs/final","Studio/work/shot/item","Studio/work/../file"]{
        check(!make([area(path)]).valid(at:when),"local review must stay inside the task")
    }
    do {
        let cut="ChatGPT/demo/work/test"
        let timestamp=Int64(when.timeIntervalSince1970)
        let prefix="R1.\(timestamp)."
        func render(_ path:String="rushes/sea",w:Int=1280,stamp:String?=nil,base:String?=nil)->RenderShot{
            .init(folder:cut+"/"+path,cut:base ?? cut,width:w,height:720,capture_width:w,capture_height:720,days:7,
                  count:15,total:19,bytes:unit,outside:5,outside_bytes:unit/2,
                  all_id:(stamp ?? prefix)+String(repeating:"a",count:43),outside_id:prefix+String(repeating:"b",count:43))
        }
        let fresh=RecentWork(area:"scratch",kind:"android",files:3,private_bytes:unit)
        let old=RecentWork(area:"work",kind:"media",files:15,private_bytes:unit/2)
        check(RecentWork.prominent([old,fresh],total:4*unit)==[fresh,old],"new growth ordered by private amount")
        check(RecentWork.prominent([fresh,fresh],total:4*unit).isEmpty && RecentWork.prominent([fresh,old],total:unit).isEmpty,"no doubled windows or inflated totals")
        check(RecentWork(area:"/tmp/name",kind:"android",files:3,private_bytes:unit).label==nil,"no raw path through area label")
        let sample=render()
        func review(_ group:[RenderShot],limited:Bool=false,amount:Int64?=nil)->RenderReview{
            .init(groups:group,expires_at:Date(timeIntervalSince1970:Double(timestamp)+900),logged:9,
                  held_bytes:unit,breakdown:["frames":amount ?? 2*unit,"other":unit],limited:limited)
        }
        let report=review([sample])
        check(report.valid(valid,at:when),"render ledger bound to the usage sample")
        check(!report.valid(valid,at:when.addingTimeInterval(900)),"expired ticket blocked")
        check(!review([sample],limited:true).valid(valid,at:when),"incomplete scope")
        check(!review([sample],amount:3*unit).valid(valid,at:when),"no extra private blocks")
        for invalid in [render("../bad"),render("one/.hidden"),render(w:3840),render(stamp:"G1."),render(base:"ChatGPT/demo/outputs")]{check(!review([invalid]).valid(valid,at:when),"reject unsafe scope")}
        check(!review([sample,sample]).valid(valid,at:when),"duplicate selector")
        let outside=RenderSelection(shots:[sample],includeUsed:false)!
        let entire=RenderSelection(shots:[sample],includeUsed:true)!
        check(outside.frames==5 && entire.frames==15 && outside.bytes==unit/2 && entire.bytes==unit,"separate trim totals")
        check(outside.tickets==[sample.outside_id] && entire.tickets==[sample.all_id],"separate scope identifiers")
        check(!outside.matches([]) && outside.matches([sample]) && !entire.matches([render("rushes/other")]),"scope changes retract draft")
        check(RenderSelection(shots:[],includeUsed:true)==nil && RenderSelection(shots:[sample,sample],includeUsed:false)==nil,"empty and repeated selections")
        let receipt=RenderResult(before_bytes:2*unit,after_bytes:unit,target_bytes:4*unit,deleted_bytes:unit,files:15,completed:1,remaining:0,reason:"")
        check(receipt.summary.contains("净减") && receipt.summary.contains("15"),"space may still decrease")
        check(InspectionStage("@inspect renderTrim 18 120")?.count != nil && InspectionStage("@inspect renderReview 11 10")==nil,"no unbounded progress")
    }
    check(valid.valid(at:when) && !valid.valid(at:when.addingTimeInterval(901)) && !valid.valid(at:when.addingTimeInterval(-1)),"time bound on inventory")
    check(valid.trial(minDays:7).count==2 && valid.trial(minDays:30).count==1 && valid.trial(minDays:7,excluding:{_ in true}).isEmpty,"what-if archive independent of actual plan")
    for bad in [make([area(open:true)]),make([area(partial:true)]),make([area(days:1)]),make([area(),area()]),make([area()],false),make([area("ChatGPT/demo/work/..")]),make([area("ChatGPT/demo/outputs/file")]),make([area("ChatGPT/demo/work/user/inner")]),make([area("/Users/test/absolute")]),make([area("ChatGPT/demo/work/a\u{202E}b")])]{
        check(!bad.valid(at:when),"unsafe directory cannot enter an archive projection")
    }
    func mem(_ time:Double,delta:Int64=0)->MemoryReading{
        MemoryReading(date:when.addingTimeInterval(time),memory:24*unit,compressed:3*unit,swapUsed:8*unit-10,swapCapacity:9*unit,pressure:1,pageSize:16384,swapIns:0,swapOuts:0,uptime:time+600,wired:6*unit,anonymous:8*unit-delta,purgeable:0)
    }
    func reading(_ seconds:Double,volume:String="here")->DiskReading{
        .init(date:when.addingTimeInterval(seconds),free:rd.free-unit,total:rd.total,volume:volume)
    }
    let baseline=GoalRecheck(firstDisk:rd,firstRAM:mem(0))
    check(valid.archiveSummary().bytes==2*unit && valid.archiveSummary().label.contains("2 个目录"),"archive line and selection agree")
    check(valid.archiveSummary(excluding:{$0.source=="Codex"}).bytes==unit && valid.archiveSummary(excluding:{_ in true}).bytes==0,"no protected items in summary")
    check(make([area()],false).archiveSummary().bytes==0,"incomplete observation hides the estimate")
    let watched=MemoryGoal(began:when,capacity:24*unit,pct:30,duration:30,waitForWork:false)
    let series=[mem(0),mem(5,delta:2*unit),mem(10)]
    check(watched.recentRange(series,at:series[2].date)?.contains("曾达到 30%")==true && watched.progress(series,at:series[2].date) != .stable,"one spike does not satisfy a memory target")
    check(watched.recentRange(series,at:when.addingTimeInterval(100))==nil && watched.recentRange(series+[mem(70)],at:when.addingTimeInterval(70))==nil,"stale or interrupted peak hidden")
    check(watched.recentRange([mem(0),mem(10),mem(20)],at:when.addingTimeInterval(20))==nil,"never report a false peak")
    let stable=[0.0,10.0,10.1,20.0,30.0].map{mem($0,delta:2*unit)}
    check(watched.progress(stable,at:stable.last!.date) == .stable,"unchanged extra sample in same second is harmless")
    var broken=stable
    broken[2]=mem(10.1)
    check(watched.progress(broken,at:stable.last!.date) != .stable,"a real dip always interrupts stability even within a second")
    check(baseline.compare(disk:reading(29),memory:mem(29)) == .sampling(1),"no premature resample")
    check(baseline.compare(disk:reading(30),memory:mem(30,delta:unit)) == .done(disk:-unit,room:unit,swap:0),"two distinct signed measurements")
    check(baseline.compare(disk:reading(30,volume:"replaced"),memory:mem(30)) == .interrupted && baseline.compare(disk:reading(60),memory:mem(60)) == .interrupted,"remount or sleep invalidates brief comparison")
    check(InspectionStage("@inspect goalUsage 75000 0")?.count != nil,"progress counts, no filenames")
    func joint(_ raw:String)->GoalQuestion?{
        var c=ConversationIntent()
        if case .joint(let q)=c.resolve(raw,now:when){return q}
        return nil
    }
    for phrase in ["双30","双30%","磁盘空间和内存都降到至少还有30%可用","内存和磁盘都留三成","两边都留百分之三十","怎么去把系统资源降到剩余30%就磁盘空间和内存都降到至少还有30%可用"]{
        let q=joint(phrase)
        check(q?.disk==30 && q?.memory==30,"dual target interpretation "+phrase)
    }
    check(joint("磁盘和内存怎样才能都留三成")?.analyze==true,"advice routes to separate thinking request")
    for phrase in ["双300%","把内存和磁盘使用率降到30%","两个目标降到30%","磁盘和内存要20%还是30%","内存降至30%","不要检查双30%","朋友发来「双30%」"]{
        check(joint(phrase)==nil,"ambiguous or vetoed target does not change draft "+phrase)
    }
}


do {
    let metrics=PetMenuLayout.Metrics(root:CGSize(width:162,height:204),child:CGSize(width:194,height:410))
    for screen in [CGRect(x:594,y:395.5,width:324,height:240),CGRect(x:-854.5,y:-520.5,width:324,height:240),CGRect(x:0.5,y:38.25,width:1240.5,height:710.5)]{
        let area=PetMenuLayout.safeArea(screen)
        let root=PetMenuLayout.root(near:CGPoint(x:screen.maxX,y:screen.maxY),visible:screen,metrics:metrics)
        let next=PetMenuLayout.next(metrics.child,after:root,top:root.frame.midY+0.25,safe:area)
        check(screen.insetBy(dx:8,dy:8).contains(area) && area==area.integral,"safe screen rounding stays inside fractional work area")
        check(area.contains(root.frame.integral) && area.contains(next.frame.integral),"whole window fits before AppKit rounds its physical origin")
    }
    let frame=CGRect(x:-780,y:50,width:180,height:172)
    let outside=CGPoint(x:1100,y:540),inside=CGPoint(x:-696,y:108)
    var tested=0
    func hit(_ value:Bool)->Bool{tested+=1;return value}
    check(PetWindow.receivesPointer(visible:true,held:false,moving:false,in:frame,at:outside,hit:hit(false)) && tested==0,"prime before direct first click without probing outside")
    check(PetWindow.receivesPointer(visible:true,held:false,moving:false,in:frame,at:inside,hit:hit(true)) && tested==1,"visible first press and context click")
    check(!PetWindow.receivesPointer(visible:true,held:false,moving:false,in:frame,at:inside,hit:hit(false)) && tested==2,"clear margin stays pass-through")
    for p in [outside,inside]{
        check(!PetWindow.receivesPointer(visible:false,held:true,moving:false,in:frame,at:p,hit:hit(true)),"hidden window never armed")
        check(!PetWindow.receivesPointer(visible:true,held:false,moving:true,in:frame,at:p,hit:hit(true)),"leave underlying controls alone during sidestep")
        check(PetWindow.receivesPointer(visible:true,held:true,moving:false,in:frame,at:p,hit:hit(false)),"preserve an established drag across margin")
    }
    check(tested==2,"no extra image samples while held or hidden")
    let g:Int64=1<<30,m:Int64=1<<20,t=Date(),epoch=String(repeating:"a",count:64)
    func at(_ s:Int)->Date{t.addingTimeInterval(Double(s))}
    func r(_ s:Int,_ offset:Int64=0,_ swap:Int64=0,_ vol:String="home")->DiskReading{
        DiskReading(date:at(s),free:30*g+offset,total:100*g,swapAllocated:swap,volume:vol)
    }
    var goal=SpaceGoal(.floor(30*g),free:29*g,total:100*g,at:t)!
    goal.volume="home"
    func band(_ s:Int,_ offset:Int64 = -g)->GoalWaterline{
        GoalWaterline([r(s,offset)],goal:goal,now:at(s))!
    }
    var gain=SpaceGoal(.gain(g),free:29*g,total:100*g,at:t)!
    gain.volume="home"
    check(GoalWaterline([r(0)],goal:gain,now:t)==nil,"incremental target never arms")
    check(GoalWaterline([r(0)],goal:goal,now:at(46))==nil && GoalWaterline([r(0)],goal:goal,now:at(-1))==nil,"stale and future readings fail closed")
    check(GoalWaterline([r(0)],goal:goal,now:t,since:at(1))==nil,"wake resets stale observations")
    let falling=GoalWaterline([r(0,256*m),r(30,192*m),r(60,128*m)],goal:goal,now:at(60))!
    check(falling.seconds==60 && falling.net == -128*m && falling.lossPerMinute==128*m,"sustained draw measured on net available space")
    check(falling.trigger==30*g+256*m && falling.stop==30*g+640*m && falling.eta==60 && falling.needsCheck,"lead one minute before erosion hits the floor")
    let burst=GoalWaterline([r(0,3*g),r(30,3*g),r(60)],goal:goal,now:at(60))!
    let swap=GoalWaterline([r(0,g),r(30,g/2,g/2),r(60,0,g)],goal:goal,now:at(60))!
    let rebound=GoalWaterline([r(0,g),r(30,g/2),r(60,g)],goal:goal,now:at(60))!
    let broken=GoalWaterline([r(0,g),r(80,g/2),r(110)],goal:goal,now:at(110))!
    check(burst.tooFast && burst.lossPerMinute==nil && swap.swapMoved && !swap.tooFast,"short burst and concurrent swap have no misleading forecast")
    for w in [burst,swap,rebound,broken,band(0,0)]{
        check(w.lossPerMinute==nil && w.eta==nil && !w.needsCheck && w.trigger==30*g,"unreliable predictions cannot delete in advance")
    }
    let low=GoalWaterline([r(0,-24*g),r(30,-25*g),r(60,-26*g)],goal:goal,now:at(60))!
    check(low.eta==nil && low.lowETA==60 && low.trend?.contains("2 GiB")==true,"below target the forecast warns about running out")
    // A large unrelated gain masked the simultaneous 1 GiB swap expansion.
    let mixed=[r(0,-22*g,16*g),r(30,-22*g,16*g),r(50,-20*g,16*g),r(60,-21*g,17*g),r(70,-21*g,17*g)]
    let pair=GoalWaterline(mixed,goal:goal,now:at(70))!
    check(pair.net>0 && pair.swapShift==g && !pair.tooFast && pair.lossPerMinute==nil && pair.trend?.contains("交换区")==true,"positive total must not hide an interval of swap allocation")
    var lost=r(40,g-128*m);lost.swapAllocated=nil
    let gap=GoalWaterline([r(0,g),r(20,g-64*m),lost,r(60,g-192*m)],goal:goal,now:at(60))!
    check(gap.lossPerMinute==nil && !gap.tooFast && gap.trigger==gap.floor,"unreadable swap interval cannot trigger predictive reclamation")
    let nextWindow=GoalWaterline(mixed+[r(90,-21*g-128*m,17*g),r(120,-21*g-256*m,17*g)],goal:goal,now:at(120))!
    check(nextWindow.seconds==60 && nextWindow.lossPerMinute != nil && !nextWindow.swapMoved,"forecast resumes with independent new observations")
    let reverse=GoalWaterline([r(0,g,17*g),r(30,2*g,16*g),r(60,g,17*g)],goal:goal,now:at(60))!
    check(reverse.swapMoved && reverse.swapShift==g && !reverse.tooFast,"opposite swap shifts do not cancel evidence")
    var pulse=DiskPulse()
    for i in 0...120{pulse.record(r(i,(120-Int64(i))*m))}
    check(pulse.timeline.count<=26 && pulse.timeline.first?.date==t && pulse.current?.date==at(120),"rapid refresh keeps the actual starting sample")
    let steady=GoalWaterline(pulse.timeline,goal:goal,now:at(120))!
    check(steady.net == -120*m && steady.lossPerMinute==60*m,"panel refresh cannot erase real sustained writing")
    for rate:Int64 in [1,16,64,250,530,1500,4096]{
        let w=GoalWaterline([r(0,rate*m),r(30,rate*m/2),r(60)],goal:goal,now:at(60))!
        check(w.trigger>=30*g && w.trigger<=31*g && w.stop<=32*g && w.stop>=w.trigger,"bounded lead and replenishment")
    }
    func armed()->GoalKeeper {
        var k=GoalKeeper()
        check(k.start(goal,epoch:epoch,reading:r(0),now:t),"confirm fixed-goal session explicitly")
        return k
    }
    func issue(_ k:inout GoalKeeper,_ s:Int,_ shift:Int64 = -g,_ allowed:Bool=true)->GuardOrder?{
        k.request(band(s,shift),goal:goal,epoch:epoch,at:at(s),uptime:Double(600+s),allowed:allowed)
    }
    var k=GoalKeeper()
    check(issue(&k,0)==nil && !k.start(goal,epoch:"",reading:r(0),now:t) && !k.start(gain,epoch:epoch,reading:r(0),now:t),"no automatic permission from a goal")
    k=armed()
    check(issue(&k,0,-g,false)==nil && issue(&k,15,0)==nil && issue(&k,30,-m)==nil,"manual work, threshold and small dip wait")
    check(k.request(band(30,-m),goal:goal,epoch:epoch,at:at(50),uptime:650,allowed:true)==nil,"repeated reading is not confirmation")
    let q=issue(&k,60,-m)!
    check(q.limit==2*g && issue(&k,90)==nil,"one pass at a time")
    k.revoke("停")
    check(k.running && !k.enabled && !k.start(goal,epoch:epoch,reading:r(60),now:at(60)),"await outstanding receipt on stop")
    func result(_ bytes:Int64=0,_ reason:String="empty")->GuardResult {
        GuardResult(before:29*g,after:28*g,bytes:bytes,count:bytes>0 ? 1:0,skipped:0,watching:2,larger:0,reason:reason)
    }
    k.finish(q,result:result(m,"stopped"),at:at(61))
    check(!k.running && !k.enabled && k.spent==m && k.last!.summary.contains("净减"),"partial cancellation attributed, concurrent growth distinguished")
    check(!result(q.limit+1).valid(q) && !result(0,"other").valid(q) && !result(1,"recovered").valid(q),"reject untrusted or impossible receipts")
    k=armed()
    var other=goal
    other.volume="new"
    let otherBand=GoalWaterline([r(0,-g,0,"new")],goal:other,now:t)!
    check(k.request(otherBand,goal:goal,epoch:epoch,at:t,uptime:1,allowed:true)==nil && !k.enabled,"same-size remount revokes")
    k=armed()
    check(k.request(band(0),goal:goal,epoch:epoch,at:at(55),uptime:101,allowed:true)==nil && !k.enabled,"stale balance cannot arm")
    k=armed()
    check(k.request(band(0),goal:goal,epoch:nil,at:t,uptime:1,allowed:true)==nil && !k.enabled,"permission lost")
    k=armed()
    check(k.alert(falling,at:at(60)) != nil && k.alert(falling,at:at(90))==nil,"alerts cool down")
    let ahead=k.request(falling,goal:goal,epoch:epoch,at:at(60),uptime:660,allowed:true)!
    check(ahead.trigger>ahead.floor && ahead.trigger<=ahead.stop,"only sustained trend anticipates crossing")
    k.finish(ahead,result:result(0,"recovered"),at:at(61))
    check(issue(&k,90)==nil,"minimum gap after bounce")
    k=armed()
    for i in 0..<4{
        let s=i*60,req=issue(&k,s)!
        k.finish(req,result:result(2*g,"checked"),at:at(s))
        if i<3{check(k.enabled && k.message?.contains("没抵过")==true,"insufficient reclamation is explicit")}
    }
    check(k.spent==8*g && !k.enabled && k.available==0 && issue(&k,300)==nil,"cumulative ceiling cannot be renewed silently")
    k=armed()
    var time=0
    for delay in [900,1800,3600,3600]{
        let req=issue(&k,time)!
        k.finish(req,result:result(),at:at(time))
        check(k.nextCheck==at(time+delay),"empty checks back off")
        for s in stride(from:time+30,to:time+delay,by:30){check(issue(&k,s)==nil,"do not rescan during backoff")}
        time+=delay
    }
    k=armed()
    check(issue(&k,0,0)==nil && issue(&k,121)==nil && k.observationStart==at(121),"sleep interrupts the observation window")
    let bad=issue(&k,151)!
    k.finish(bad,result:nil,at:at(152))
    check(!k.enabled && !k.running,"lost receipt stops session")
    func intent(_ text:String)->CompanionRequest?{var c=ConversationIntent();return c.resolve(text,now:t)}
    func question(_ text:String)->GoalQuestion?{if case .joint(let x)=intent(text){return x};return nil}
    for phrase in ["停止守护","关闭本轮自动守护","请停止持续守护","别再自动守护了"]{
        let x=question(phrase)
        check(x?.stopGuard==true && x?.readingOnly==true && x?.analyze==false,"immediate local stop "+phrase)
    }
    for phrase in ["开启自动守护","边写边清","一边生成一边清","守住30%","磁盘和内存保持30%可用"]{
        let x=question(phrase)
        check(x?.wantGuard==true && x?.stopGuard==false && x?.analyze==false,"guard request is a preview "+phrase)
    }
    check(question("磁盘和内存保持30%可用")?.memory==30 && question("守住30%")?.disk==30,"free targets parsed")
    check(question("保持在目标线上，能守住吗")?.analyze==true && question("边写边清为什么追不上")?.analyze==true,"analysis separate from opt-in and control")
    check(question("停止守护？")?.stopGuard != true && question("守住CPU占用率30%")==nil,"ambiguous and unrelated utterances have no authority")
    if case .cleanupDeclined=intent("先别删，自动守护也先别动"){}else{check(false,"veto beats guard")}
}

// The disk inventory is read-only even when an estimate can close the gap.
// Avoid including any actual machine paths in these fixtures.
do {
    let example = #"""
    {"read_only":true,"scanned_at":"2026-01-02T01:00:00Z","finished_at":"2026-01-02T01:05:00Z","capacity":50000000,"free":5000000,"start_free":5050000,"new_hour":0,"new_day":0,"visited":30,"files":10,"excluded":0,"unreadable":0,"uncertain":0,"activity_known":true,"limited":false,"allocated":32000000,"private_bytes":24000000,"week":18000000,"month":14000000,"quarter":10000000,"omitted":0,"compared":true,"compare_limited":false,"match_groups":1,"overlap":2000000,
     "rows":[{"area":"home","folder":"Documents/Project/work/scene","kind":"work","detail":"","new_hour":0,"new_day":0,"files":10,"private_bytes":24000000,"week":18000000,"month":14000000,"quarter":10000000,"last_write":1000,"open_images":0,"changed_large":0,"allocated_growth":0,"quiet_days":0,"active":false,"partial":false,"largest":14000000,"format":"image","overlap":2000000,"mix":{"image":20000000,"media":4000000},"evidence":""}],
     "matches":[{"paths":["Documents/Project/work/scene/a.png","Documents/Project/work/scene/b.png"],"count":2,"bytes":2000000,"overlap":2000000}]}
    """#
    func report(_ text:String)->VolumeInventory?{try? makeDecoder().decode(VolumeInventory.self,from:Data(text.utf8))}
    let result=report(example)
    check(result?.consistent==true,"exclusive amounts and matches reconcile")
    let aged=example.replacingOccurrences(of:#""evidence":"""#,with:#""evidence":"","idle":{"array":{"week":4000000,"month":3000000,"quarter":3000000},"raw":{"week":14000000,"month":11000000,"quarter":7000000}},"repeated":{"week":2000000,"month":0,"quarter":0}"#)
        .replacingOccurrences(of:#""matches":[{"paths""#,with:#""matches":[{"reason":"sequence","paths""#)
    let parts=report(aged)
    check(parts?.consistent==true && parts?.matches.first?.fits("逐帧","sequence")==true,"verified subsets and reason filter")
    check(parts?.matches.first?.fits("","work")==false,"other reason hidden")
    do {
        typealias Pair=VolumeInventory.Match
        let visible=[Pair(paths:["a","b"],more:nil,reason:"recent",count:2,bytes:28,overlap:28),
                     Pair(paths:["c","d"],more:nil,reason:"busy",count:2,bytes:20,overlap:20),
                     Pair(paths:["e","f","g"],more:nil,reason:"busy",count:3,bytes:20,overlap:15)]
        let reasons=VolumeInventory.reasons(visible)
        check(reasons.map(\.id)==["busy","recent"] && reasons.first?.count==2 && reasons.first?.bytes==35,"reason amounts count additional bytes once")
        check(VolumeInventory.reasons(visible.filter{$0.fits("g","all")}).first?.bytes==15,"filter before folding reasons")
        check(VolumeInventory.reasons(result?.matches ?? []).first?.id=="unknown","legacy reports avoid inferring permission")
        let bad=Pair(paths:[],more:nil,reason:"busy",count:2,bytes:1,overlap:Int64.max)
        check(VolumeInventory.reasons(visible+[bad]).isEmpty,"reject reason totals on overflow")
        check(VolumeInventory.cautions["small"]?.reason.contains("512 KiB")==true,"manual image threshold")
    }
    let numericOnly=VolumeInventory.rollup(parts?.rows ?? [],days:7,query:" 数值 ")
    check(numericOnly.count==1 && numericOnly.first?.bytes==4000000 && numericOnly.first?.olderBytes==3000000,"role query excludes other bytes in a matching folder")
    check(VolumeInventory.rollup(parts?.rows ?? [],days:30,query:"Scene").reduce(Int64(0)){$0+$1.bytes}==14000000,"path search keeps matching folder only")
    check(VolumeInventory.rollup(parts?.rows ?? [],days:7,query:"no such folder").isEmpty,"empty role query must never show unrelated bytes")
    for k in ["raw","small","context","task","reference","role","format"] {
        let variant=report(aged.replacingOccurrences(of:#""reason":"sequence""#,with:"\"reason\":\""+k+"\""))
        check(variant?.consistent==true && variant?.matches.first?.fits("",k)==true && variant?.matches.first?.fits("","work")==false,"hold reason remains distinct from work")
    }
    for key in ["program","record","log","code","font","document","geometry","scene","binary"]{
        let variant=report(aged.replacingOccurrences(of:#""array":"# ,with:"\""+key+"\":"))
        check(variant?.consistent==true && VolumeInventory.rollup(variant?.rows ?? [],days:7).count==2,"new idle roles must reconcile")
    }
    check(VolumeInventory.rollup(parts?.rows ?? [],days:7).reduce(Int64(0)){$0+$1.bytes}==18000000,"overlap never added to idle amount")
    check(VolumeInventory.rollup(parts?.rows ?? [],days:90).first?.bytes==7000000,"independent age windows")
    for (prefix,replacement) in [(#""reason":"sequence""#,#""reason":"autoDelete""#),(#""array":"#,#""unknown":"#),(#""raw":"#,#""modules":"#),(#""week":4000000"#,#""week":9223372036854775807"#),(#""week":2000000"#,#""week":2000001"#),(#""week":4000000"#,#""week":3999999"#)]{
        check(report(aged.replacingOccurrences(of:prefix,with:replacement))?.consistent==false,"block unsafe, unknown or unreconciled role")
    }
    let recoveryText=example.replacingOccurrences(of:#""kind":"work""#,with:#""kind":"build""#)
        .replacingOccurrences(of:#""media":4000000"#,with:#""archive":4000000"#)
        .replacingOccurrences(of:#""evidence":"""#,with:#""evidence":"packages","backup_pairs":[{"archive":"Studio-rollback.zip","bundle":"Studio-12.app.bak","files":5,"private_bytes":3500000}]"#)
    let restored=report(recoveryText)
    check(restored?.consistent==true && restored?.backups.count==1 && restored?.rows.first?.canEstimate==false,"rollback evidence is not an archive trial")
    check(restored?.backups.first?.matches("studio-12")==true && restored?.backups.first?.matches("missing")==false,"find by archive or matching bundle")
    for (from,to) in [("Studio-12.app.bak","../Other.app.bak"),("Studio-12.app.bak",".Hidden.app.bak"),
                      ("Studio-rollback.zip","folder/name.zip"),("Studio-rollback.zip","wrong.app"),
                      (#""files":5"#,#""files":2"#),("3500000","4100000"),("3500000","0"),
                      (#""activity_known":true"#,#""activity_known":false"#),(#""limited":false"#,#""limited":true"#),
                      (#""kind":"build""#,#""kind":"project""#)]{
        check(report(recoveryText.replacingOccurrences(of:from,with:to))?.consistent==false,"invalid backup evidence "+to)
    }
    check(InspectionStage("@inspect volumeBackup 3 6")?.portion==0.5 && InspectionStage("@inspect volumeBackup 3 65")==nil,"recovery progress is bounded")
    check(result?.rows.first?.canEstimate==true,"inactive work permits transfer estimate only")
    check(result?.listing(.all,days:30,query:"scene").first?.size(days:30)==14_000_000,"only quiet portion in comparison")
    check(result?.listing(.all,days:7,query:"missing").isEmpty==true,"search applies to selected group")
    check(result?.listing(.creation,days:90,query:"").first?.size(days:90)==10_000_000,"archive scope selection")
    check(result?.listing(.creation,days:7,query:"",wholeOnly:true).isEmpty==true,"partial occupancy isn't a whole folder")
    let recent=example.replacingOccurrences(of:#""new_hour":0,"new_day":0"#,with:#""new_hour":100,"new_day":6000000"#)
    check(report(recent)?.consistent==true,"newly created bytes cannot overlap week-old bytes")
    let detailed=recent.replacingOccurrences(of:#""detail":"""#,with:#""detail":"","hour_mix":{"image":100},"day_mix":{"image":5000000,"media":1000000}"#)
    check(report(detailed)?.consistent==true && report(detailed)?.rows.first?.growthBreakdown(1).contains("图片")==true,"hour view points at new file types")
    check(report(detailed)?.rows.first?.growthBreakdown(24).contains("影音")==true && report(detailed)?.rows.first?.growthBreakdown(0)=="","preserve distinct windows")
    check(report(detailed.replacingOccurrences(of:#""image":100}"#,with:#""image":101}"#))?.consistent==false,"hour total must be exact")
    check(report(detailed.replacingOccurrences(of:#""image":100}"#,with:#""disk":100}"#))?.consistent==false,"no type may exceed the parent window")
    check(report(example.replacingOccurrences(of:#""detail":"""#,with:#""detail":"","recently_read":6000000"#))?.consistent==true,"old content with a fresh read stays out of inactive bytes")
    check(report(example.replacingOccurrences(of:#""detail":"""#,with:#""detail":"","recently_read":6000001"#))?.consistent==false,"read-only subset cannot overlap quiet bytes")
    check(report(recent.replacingOccurrences(of:#""detail":"""#,with:#""detail":"","recently_read":1"#))?.consistent==false,"recently read cannot overlap newly created bytes")
    check(InspectionStage("@inspect workProof 70020 0")?.count != nil && InspectionStage("@inspect workProof 800000 0")==nil,"bounded evidence progress")
    let mixedActivity=recent.replacingOccurrences(of:#""open_images":0"#,with:#""open_images":1"#).replacingOccurrences(of:#""active":false"#,with:#""active":true"#)
    check(report(mixedActivity)?.rows.first?.observed==true && report(mixedActivity)?.recentWindow==1,"hour card should not jump to the live image view")
    check(report(recent.replacingOccurrences(of:#""new_hour":100"#,with:#""new_hour":0"#))?.recentWindow==24,"show the day when no hour samples exist")
    let newest=report(recent)?.listing(.recent,days:0,query:"scene").first
    check(newest?.size(in:.recent,days:0,recentHours:1)==100 && newest?.size(in:.recent,days:0,recentHours:24)==6000000,"hour and day creation windows are nested")
    check(result?.listing(.recent,days:0,query:"").isEmpty==true,"recent reads do not count as creation")
    check(report(recent)?.listing(.recent,days:7,query:"",wholeOnly:true).isEmpty==true,"never mix hot and idle filtering")
    check(report(recent)?.listing(.recent,days:0,query:"",recentHours:6).isEmpty==true,"ignore unsupported creation windows")
    check(report(recent.replacingOccurrences(of:#""new_day":6000000"#,with:#""new_day":6000001"#))?.consistent==false,"new and idle sums cannot exceed private bytes")
    check(report(recent.replacingOccurrences(of:#""new_hour":100"#,with:#""new_hour":6000001"#))?.consistent==false,"hour cannot exceed day")
    check(report(recent.replacingOccurrences(of:#""start_free":5050000"#,with:#""start_free":-1"#))?.consistent==false,"reject invalid initial reading")
    check(report(recent.replacingOccurrences(of:#""detail":"","new_hour":100"#,with:#""detail":"","new_hour":10"#))?.consistent==false,"missing recent values must fit the omitted remainder")
    let open=example.replacingOccurrences(of:#""active":false"#,with:#""active":true"#).replacingOccurrences(of:#""open_images":0"#,with:#""open_images":1"#).replacingOccurrences(of:#""mix":{"image":20000000"#,with:#""mix":{"disk":500000,"model":1500000,"archive":2000000,"image":16000000"#)
    let change=open.replacingOccurrences(of:#""changed_large":0,"allocated_growth":0"#,with:#""changed_large":2,"allocated_growth":512"#)
    let active=report(change)
    check(active?.consistent==true,"independent records of allocation growth")
    check(active?.listing(.recent,days:0,query:"模拟器",recentHours:0).first?.allocated_growth==512,"live image can be found on secondary activity text")
    check(active?.listing(.first,days:0,query:"磁盘映像").first?.breakdown.contains("磁盘映像")==true,"small fourth-ranked image category remains visible")
    check(active?.rows.first?.canEstimate==false && active?.listing(.first,days:0,query:"").isEmpty==true,"an observed image cannot enter transfer or shortlist")
    check(report(open)?.listing(.recent,days:0,query:"",recentHours:0).count==1,"observable disk remains visible when growth is zero")
    check(report(change.replacingOccurrences(of:#""active":true"#,with:#""active":false"#))?.consistent==false,"no growth on inactive row")
    check(report(change.replacingOccurrences(of:#""changed_large":2"#,with:#""changed_large":0"#))?.consistent==false,"growth implies a change")
    check(report(change.replacingOccurrences(of:#""allocated_growth":512"#,with:#""allocated_growth":9223372036854775807"#))?.consistent==false,"no overflow in growth")
    check(report(change.replacingOccurrences(of:#""activity_known":true"#,with:#""activity_known":false"#))?.consistent==false,"activity claims disabled if coverage is unknown")
    let quiet=example.replacingOccurrences(of:"18000000",with:"24000000").replacingOccurrences(of:#""quiet_days":0"#,with:#""quiet_days":10"#)
    check(report(quiet)?.consistent==true && report(quiet)?.listing(.creation,days:7,query:"",wholeOnly:true).count==1,"whole folder trial after complete coverage")
    check(report(quiet)?.listing(.creation,days:30,query:"",wholeOnly:true).isEmpty==true,"idle period must match the entire selection")
    check(report(quiet.replacingOccurrences(of:#""partial":false"#,with:#""partial":true"#))?.consistent==false,"can't claim a partial folder as quiet")
    check(report(quiet.replacingOccurrences(of:#""active":false"#,with:#""active":true"#))?.consistent==false,"active folder is not quiet")
    check(report(quiet.replacingOccurrences(of:#""quiet_days":10"#,with:#""quiet_days":90"#))?.consistent==false,"idle days and byte totals must agree")
    check(result?.listing(.first,days:0,query:"scene").count==1,"search beyond shortlist")
    check(result?.listing(.tools,days:0,query:"").isEmpty==true,"mutually exclusive sections")
    for (a,b) in [(#""read_only":true"#,#""read_only":false"#),("Documents/Project","../Downloads"),("Documents/Project","/etc"),("Documents/Project","Documents//Private"),
                  (#""omitted":0"#,#""omitted":1"#),("20000000","21000000"),("a.png","b.png"),("18000000","27000000"),("10000000","14000001"),
                  (#""compared":true"#,#""compared":false"#),(#""files":10"#,#""files":-1"#),(#""capacity":50000000"#,#""capacity":5000000"#),
                  (#""overlap":2000000"#,#""overlap":9223372036854775807"#)] {
        let text=example.replacingOccurrences(of:a,with:b)
        check(text != example && report(text)?.consistent != true,"reject conflicting inventory "+b)
    }
    for (a,b) in [(#""active":false"#,#""active":true"#),(#""partial":false"#,#""partial":true"#),(#""kind":"work""#,#""kind":"history""#),("Documents/Project","Documents/.private")] {
        check(report(example.replacingOccurrences(of:a,with:b))?.rows.first?.canEstimate==false,"unavailable for archive test "+b)
    }
    for p in ["private/etc","System","Library/../etc","/Library","opt///share","Applications/\u{202e}example"]{
        check(!VolumeInventory.safe(p,area:"shared"),"block injected Finder locations")
    }
    check(VolumeInventory.safe("Applications/Sample.app",area:"shared"),"application directory can be revealed")
    check(!VolumeInventory.safe("Applications/Sample.app",area:"shared",file:true),"no matching private files from shared scopes")
    check(InspectionStage("@inspect volumeWalk 5000000 0")?.count != nil,"indeterminate scan counter")
    check(InspectionStage("@inspect volumeCompare 27 12")==nil,"reject invalid match progress")
    check(InspectionStage("@inspect volumeCompare 15 30")?.portion==0.5,"match stage progress")
    check(InspectionStage("@inspect volumeReferences 40000 0")?.step==2 && InspectionStage("@inspect volumeReferences 600001 0")==nil,"bounded read-only work reference step")
    check(InspectionStage("@inspect volumeReferences 1 2")==nil,"no speculative percentage in reference review")
    check(InspectionStage("@inspect volumeFinish 0 0")?.step==3,"volume progress completes")
}

// Work review is a manual, short-lived decision. Trial selection, a
// stale ticket and a recommendation from another group cannot opt in.
do {
    let start=Date(timeIntervalSince1970:1_699_777_777)
    func option(_ k:WorkKind,_ folder:String,_ nonce:String="m")->WorkOption {
        var entry=WorkOption(id:"W1.1699777777."+k.rawValue+"."+String(repeating:nonce,count:16)+"."+String(repeating:"y",count:43),
                   folder:folder,evidence:"verified",retain:"retained",kind:k,days:9,files:k == .rust ? 3:1,private_bytes:4<<20)
        if k == .rust{
            entry.members=["dep-graph.bin","query-cache.bin","work-products.bin"].enumerated().map{n,s in
                WorkOption.Member(name:"crate/session/"+s,private_bytes:(n==0 ? 2:1)<<20)
            }
        }else if k == .packed{entry.manifest=String(repeating:"a",count:64);entry.members=[.init(name:"demo-0123456789abcdef.demo.123456789abcdef-cgu.0.rcgu.o",private_bytes:4<<20)]}
        else if k == .clang{entry.members=[.init(name:"demo.cc.1234567890ABCDEF.idx",private_bytes:4<<20)]
        }else if k == .rustobj{entry.members=[.init(name:"part.rcgu.o",private_bytes:4<<20)]}
        return entry
    }
    let rust=option(.rust,"Projects/Example/target/debug/incremental")
    let obj=option(.rustobj,"Projects/Example/target/debug/deps")
    let clip=option(.stream,"Documents/Studio/work/Takes/demo.h264")
    func proof(_ rows:[WorkOption])->WorkProof{WorkProof(started_at:start,expires_at:start.addingTimeInterval(900),free_bytes:1,choices:rows,holds:[],visited:20,limited:false,blocked:nil)}
    check(proof([rust,obj,clip]).valid(at:start),"verified independent classes")
    check(LocalReview.assess([.cache,.model,.privateAll]) == .weights,"offline weights survive cache labels")
    check(LocalReview.assess([.build,.app,.package,.workspaceOpen]) == .active,"workspace activity veto")
    check(LocalReview.assess([.sameVersion,.sameSeal,.pending,.update]) == .updater,"pending update veto")
    check(LocalReview.assess([.installer,.build]) == .rollback,"release package veto")
    check(LocalReview.assess([.dependency,.lockfile,.manager,.manifest]) == .dependency,"lockfile alone not restorable")
    check(LocalReview.assess([.externalClones,.privateNone]) == .references,"shared data not counted")
    check(LocalReview.assess([.objects,.compile,.archive,.partialProbe]) == .missing,"partial object observation veto")
    check(BatchJudgment.canContinue(unreliable:true,independent:false,work:true,consecutive:1)
        && !BatchJudgment.canContinue(unreliable:true,independent:false,work:true,consecutive:2)
        && !BatchJudgment.canContinue(unreliable:false,independent:true,work:true,consecutive:1),"one unreliable page never authorizes retries")
    let packed=option(.packed,"Documents/App/work/Source/build/local/x86_64-apple-darwin/release/deps")
    var unbound=packed;unbound.manifest=nil
    check(!proof([unbound]).valid(at:start),"no member fingerprint")
    unbound.manifest=String(repeating:"z",count:64)
    check(!proof([unbound]).valid(at:start),"invalid member fingerprint")
    check(proof([packed]).valid(at:start) && packed.kind.consent != obj.kind.consent,"release library copies require distinct consent")
    check(!proof([option(.packed,"Projects/App/target/debug/deps")]).valid(at:start),"release copy cannot cover debug")
    check(!ObjectBackup.validName("x-0123456789abcdef.y.123456789abcdef-cgu.0.rcgu.o"),"mismatched crate is a veto")
    let clang=option(.clang,"Projects/Sample/.cache/clangd/index")
    check(proof([clang]).valid(at:start) && clang.kind.consent=="rebuild-clangd-index","allow a verified index in its sole directory")
    for path in ["Projects/Sample/.cache/clangd","Documents/.history/.cache/clangd/index","Library/Caches/.cache/clangd/index","Projects/../.cache/clangd/index","Projects/A/cache/clangd/index"]{
        check(!proof([option(.clang,path)]).valid(at:start),"reject other hidden and cache folders")
    }
    for file in ["memo.txt","a.cc.1234567890ABCDEF.idx.bak",".x.cc.1234567890ABCDEF.idx","folder/x.cc.1234567890ABCDEF.idx"]{
        var item=clang
        item.members=[.init(name:file,private_bytes:4<<20)]
        check(!proof([item]).valid(at:start),"strict clang members")
    }
    func usage(_ outside:Int64,_ complete:Bool=true)->WorkObservation{
        WorkObservation(kind:"clones",state:"system",files:3,complete:complete,allocated:16384,private:0,shared:8192,linked:8192,unknown:0,outside_clones:outside,outside_links:8192,inside_private:0)
    }
    var held=proof([])
    held.observations=[usage(8192)]
    check(held.valid(at:start) && held.choices.isEmpty && usage(8192).allOutside,"accounting rows never issue decisions")
    check(!usage(8193).valid && !usage(-1).valid && !usage(8192,false).valid,"fail closed on contradictory shared bytes")
    held.observations=Array(repeating:usage(8192),count:97)
    check(!held.valid(at:start),"bound non-selectable rows")
    check(!proof([rust,rust]).valid(at:start),"reject duplicate proof")
    var unsafe=rust
    unsafe.members=[.init(name:"../user.bin",private_bytes:4<<20)]
    check(!proof([unsafe]).valid(at:start),"missing members or untrusted path")
    unsafe=rust;unsafe.members=nil
    check(!proof([unsafe]).valid(at:start),"missing member list")
    unsafe=obj;unsafe.members=[.init(name:"part.rcgu.o",private_bytes:7)]
    check(!proof([unsafe]).valid(at:start),"member amounts must add up")
    check(!proof([rust,option(.stream,clip.folder,"b")]).valid(at:start),"separate proof IDs from different calls")
    check(!proof([rust]).valid(at:start.addingTimeInterval(900)),"expired proofs cannot be used")
    let goal=SpaceGoal(.floor(4000),free:1,total:8000,at:start)!
    check(WorkDecision([rust,clip],session:goal,ceiling:3200,generation:1,round:1)==nil,"never mix consequences")
    check(WorkDecision([obj],session:goal,ceiling:4001,generation:1,round:1)==nil,"target cannot be raised for cleanup")
    check(Set(WorkKind.allCases.map(\.consent)).count==WorkKind.allCases.count,"explicit category consent")
    let t="T1."+String(repeating:"b",count:43)
    let name="Documents/Studio/work/Takes/master.mp4"
    let entry=TrackEntry(id:t,path:clip.folder,keeper:name,size:4<<20,available:true,occupied:false)
    check(entry.valid && !TrackIndex(tracks:[entry,entry],limited:false).valid,"dedicated recovery identity")
    check(!TrackEntry(id:t,path:clip.folder,keeper:name,size:4<<20,available:true,occupied:true).valid,"restore cannot replace an existing name")
    check(!TrackEntry(id:t,path:clip.folder,keeper:"Documents/Studio/work/X/movie.mp4",size:4<<20,available:true,occupied:false).valid,"reject cross-directory track")
    for path in ["Documents/Studio/outputs/Takes/demo.h264","Documents/P/work/../../other.h264","/Documents/X/work/t/x.h264","Documents/P/work/t/raw.mp4"]{
        check(!TrackEntry.raw(path),"reject unsupported track or location")
    }
    check(InspectionStage("@inspect workStream 3 12")?.portion==0.25 && InspectionStage("@inspect workClear 7 5")==nil,"manual verification progress")
    func manual(_ n:Int,_ project:String="Studio",_ delivered:Bool=true)->ReserveItem{
        let p="/home/demo/Documents/"+project
        let c=SharedWorkCopy(id:"G1." + String(n),path:p+"/work/Test/"+String(n)+".png",keep:p+"/outputs/"+String(n)+".png",project:"Test",kind:"图像副本",bytes:1240000,days:12,delivered:delivered,in_overview:false,revision:"abc",manual_only:true)
        return ReserveItem(id:ReserveItem.fileKey(c.path),evidence:["abc"],ticket:c.id,family:.share,title:c.name,reason:"manual",group:c.kind,bytes:c.bytes,cost:0,copy:c)
    }
    let rows=[manual(1),manual(2),manual(3,"Other"),manual(4,"Studio",false)]
    check(ManualCopies.collect(rows,permitted:{_ in true}).first?.tickets==["G1.1","G1.2"],"same project, same type and verified delivery only")
    check(ManualCopies.collect(rows,permitted:{$0.ticket != "G1.2"}).isEmpty,"respect hidden and retained choices")
    check(ReserveOffer.choose(rows,gap:100000000,preference:.gentle,held:[]).keys.isEmpty,"no manual groups included by recommender")
}
do {
    let sample=#"{"folder":"ChatGPT/Studio/work/take1","output":"edit.mp4","example":"ChatGPT/Studio/outputs/edit.mp4","state":"verify","files":4,"batch":1,"results":1,"exclusive":1548,"frames":1200,"media":12,"masters":8,"trials":4,"sources":300,"derived":0,"changed":110,"written":90,"access":120,"delivery":100,"latest_turn":100,"review_first":true,"web":false,"sibling_active":false,"open":false,"paused":false,"partial":true,"cited":false,"continued":false,"stopped":false,"ambiguous":true,"incomplete":true,"updated":false,"touched":true,"related":true}"#
    let base=#"{"scanned_at":200,"read_only":true,"video_metadata":false,"stale":false,"limited":false,"activity_known":true,"index_at":150,"visited":45,"threads":2,"skipped":2,"loose":0,"rows":["#
    func inventory(_ rows:[String])->TaskInventory{
        try! makeDecoder().decode(TaskInventory.self,from:Data((base+rows.joined(separator:",")+"]}").utf8))
    }
    let report=inventory([sample,sample.replacingOccurrences(of:"take1",with:"take2")])
    check(WorkBatch(report,gap:true,allow:{_ in true})==nil,"a quick inventory cannot start remote analysis")
    let deep=base.replacingOccurrences(of:#""video_metadata":false"#,with:#""video_metadata":true,"packages":true,"tracks_checked":true"#)
    let checked=try makeDecoder().decode(TaskInventory.self,from:Data((deep+sample+"]}").utf8))
    let one=WorkBatch(checked,gap:true,allow:{_ in true})
    check(one?.facts.count==1 && one?.pages.count==1,"one verified group yields one bounded projection")
    check(WorkBatch(checked,gap:true,allow:{_ in false})?.facts.isEmpty != false,"held group cannot be sent")
    let allWorks=report.portfolio(.delivered,term:"take2",allow:{_ in true})
    check(allWorks.count==1 && allWorks[0].members.count==2,"search preserves whole work and siblings")
    var position=WorkBrowseState(view:.all,focus:.edit,term:"take2",expanded:allWorks[0].folderKeys)
    let reindexed=TaskInventory.Group(id:"turn/9",members:Array(report.rows.reversed()),bytes:allWorks[0].bytes)
    check(position.restored(in:[reindexed])?.id=="turn/9","same folder set survives new batch numbers and display order")
    check(position.restored(in:[TaskInventory.Group(id:allWorks[0].id,members:[report.rows[0]],bytes:1548)])==nil,"reused batch with different members stays collapsed")
    position.focus = .final
    position.reconcile([reindexed])
    check(position.focus==nil && position.expanded==reindexed.folderKeys,"changed verdict remains reachable without stale category filter")
    position.reconcile([])
    check(position.expanded==nil && position.term=="take2" && position.view == .all,"only keep the local filter if protected members disappear")
    check(report.portfolio(.delivered,term:"",allow:{$0.name != "take1"}).isEmpty,"one protected sibling holds the entire work")
    let key=String(repeating:"a",count:24)+"."+String(repeating:"2",count:64)
    let fresh=Int64(Date().timeIntervalSince1970)
    let anchored=sample.replacingOccurrences(of:"\"incomplete\":true",with:"\"incomplete\":false").replacingOccurrences(of:"\"ambiguous\":true",with:"\"ambiguous\":false")
    let summary=#"{"policy":"edit","reason":"先留工程","groups":0,"checks":0,"trials":4,"sequences":1200,"tracks":0,"masters":8,"editable":300,"builds":0,"other":36,"ref":"\#(key)","modes":["edit"],"all_examples":["ChatGPT/Studio/outputs/edit.mp4"]}"#
    let studied=String(anchored.dropLast())+",\"study\":"+summary+"}"
    let work=inventory([studied])
    check(work.consistent && work.portfolio(.ready,term:"",allow:{_ in true}).count==1,"study authorises foreground preview only")
    check(report.firstWorks{_ in true}.isEmpty,"do not use protected or uncertain works to fill the short list")
    let big=sample.replacingOccurrences(of:"\"exclusive\":1548",with:"\"exclusive\":300000000")
    let large=inventory([big,big.replacingOccurrences(of:"take1",with:"take2")])
    let scope=large.largeWorks{_ in true}
    check(large.consistent && scope.count==1 && scope[0].members.count==2 &&
          !scope[0].canPreview && large.firstWorks{_ in true}.isEmpty,"large partial work has no cleanup scope")
    check(large.largeWorks{$0.name != "take2"}.isEmpty,"deny a sibling to protect a whole large group")
    let largeFact=large.comparison(scope[0],large:true)
    check(largeFact?.kind == .workArchive && largeFact?.options.contains(.checkSource)==true &&
          !largeFact!.options.contains(.checkHandoff) && large.comparison(scope[0])==nil,"never turn a weak signal into proof")
    let bigSite=inventory([big.replacingOccurrences(of:"\"web\":false",with:"\"web\":true")])
    check(bigSite.comparison(bigSite.largeWorks{_ in true}[0],large:true)?.kind == .workLinked,"web dependency signal")
    let open=big.replacingOccurrences(of:"\"open\":false",with:"\"open\":true")
        .replacingOccurrences(of:"\"review_first\":true",with:"\"review_first\":false")
    check(inventory([open]).largeWorks{_ in true}.isEmpty,"open directory is not a lead")

    check(work.firstWorks{_ in true}.first?.canPreview==true,"foreground preview stays reachable from the short list")
    let singleBatch=inventory([studied,studied.replacingOccurrences(of:"take1",with:"take2")])
    check(singleBatch.firstWorks{$0.name != "take2"}.isEmpty,"holding a sibling blocks the whole short-list entry")
    let testOnly=anchored.replacingOccurrences(of:"\"partial\":true",with:"\"partial\":false")
        .replacingOccurrences(of:"\"touched\":true",with:"\"touched\":false")
    let many=(2...5).map{n in testOnly.replacingOccurrences(of:"take1",with:"checks"+String(n))
        .replacingOccurrences(of:"\"batch\":1",with:"\"batch\":"+String(n))}
    var short=inventory(many+[studied])
    let hints=short.rows.filter{$0.name.hasPrefix("checks")}.map{
        CoachTrial(folder:$0.folder,label:"疑似试作",reason:"多组测试",cost:"可能需要重新生成",files:$0.files,bytes:12)
    }
    short.possible_trials=hints
    let highlights=short.firstWorks{_ in true}
    check(short.consistent && highlights.count==3 && short.portfolio(.all,term:"",allow:{_ in true}).count==5,"three suggestions, full set still available")
    check(short.comparison(highlights[0])?.kind == .workHint && short.comparison(highlights[0])?.options.allSatisfy({!$0.rawValue.hasPrefix("check")})==true,"partial preview is preservation-only")
    check(highlights.first?.canPreview==true && highlights.dropFirst().allSatisfy{!$0.canPreview},"trial hints never supply preview authority")
    check(short.firstWorks{$0.name=="checks3"}.count==1 && short.firstWorks{_ in false}.isEmpty,"no fallback to unrelated groups after a hold")
    short.possible_trials=[hints[0],hints[0]]
    check(short.firstWorks{$0.name.hasPrefix("checks")}.isEmpty,"duplicate trial hints are discarded")
    for field in ["origin_limited","stale","limited","activity_known"] {
        var data=try! JSONSerialization.jsonObject(with:Data((base+many[0]+"]}").utf8)) as! [String:Any]
        data[field]=field != "activity_known"
        var partial=try! makeDecoder().decode(TaskInventory.self,from:JSONSerialization.data(withJSONObject:data))
        partial.possible_trials=[hints[0]]
        check(partial.firstWorks{_ in true}.isEmpty,"no trial spotlight after incomplete evidence "+field)
    }
    let compared=#"{"policy":"edit","reason":"保留工程","groups":0,"checks":0,"trials":4,"sequences":1200,"tracks":0,"masters":8,"editable":300,"builds":0,"other":36,"media_proof":{"total":2,"full":1,"fragments":1,"full_bytes":6,"fragment_bytes":5,"limited":true},"package":{"compared":3,"matched":2,"bytes":30,"complete":false,"skipped":true}}"#
    let verifiedOnly=String(anchored.dropLast())+",\"study\":"+compared+"}"
    let deepBase=base.replacingOccurrences(of:"\"rows\":[",with:"\"packages\":true,\"tracks_checked\":true,\"rows\":[")
    let deepCase=deepBase+verifiedOnly+","+sample.replacingOccurrences(of:"take1",with:"take2")+"]}"
    let deepWorks=try! makeDecoder().decode(TaskInventory.self,from:Data(deepCase.utf8))
    let explained=deepWorks.retainedMatches{_ in true} ?? ""
    check(deepWorks.consistent && deepWorks.firstWorks{_ in true}.isEmpty,"incomplete comparisons never grant action")
    check(explained.contains("1 份视频") && explained.contains("2 份文件") && !explained.contains("MiB"),"report why partial work matches are retained without savings")
    check(deepWorks.retainedMatches{$0.name != "take2"}==nil,"held sibling suppresses the whole comparison summary")
    check(!inventory([studied.replacingOccurrences(of:"\"other\":36",with:"\"other\":37")]).consistent,"reject double-counted totals")
    check(!inventory([studied.replacingOccurrences(of:"\"all_examples\":[\"ChatGPT/Studio/outputs",with:"\"all_examples\":[\"ChatGPT/Evil/outputs")]).consistent,"all additional results are bound to the same project")
    func preview(_ rel:String)->WorkPreview{
        let json=#"{"folder":"ChatGPT/Studio/work/take1","policy":"edit","ref":"\#(key)","ticket":"P1.\#(fresh).edit.\#(key).\#(String(repeating:"f",count:64))","issued":\#(fresh),"effect":"工作文件","keep":"ChatGPT/Studio/outputs/edit.mp4","portions":[{"files":1,"bytes":4,"path":"\#(rel)"}],"files":1,"bytes":4,"private":4}"#
        return try! makeDecoder().decode(WorkPreview.self,from:Data(json.utf8))
    }
    let valid=preview("ChatGPT/Studio/work/take1/preview.mp4")
    check(valid.matches(work.rows[0],choice:.edit),"preview binds to selected area and receipt")
    check(!valid.matches(work.rows[0],choice:.retire),"cannot switch policies")
    check(!valid.matches(work.rows[0],choice:.edit,at:Date(timeIntervalSince1970:Double(fresh+600))),"expired preview")
    check(!preview("ChatGPT/Studio/work/take2/preview.mp4").matches(work.rows[0],choice:.edit),"other work area blocked")
    check(!preview("ChatGPT/Studio/work/take1/../preview.mp4").matches(work.rows[0],choice:.edit),"no traversal in preview")
    check(InspectionStage("@inspect workCheck 123 0") != nil && InspectionStage("@inspect workTracks 123 0") != nil,"progress labels for media and files")
    let subset=report.groups(.first,term:"take2")
    check(report.consistent && subset.count==1 && subset[0].bytes==3096,"same-turn search keeps the two work areas together")
    check(report.groups(.first,term:"",allow:{$0.name != "take2"})[0].bytes==1548,"exclude protected member")
    check(!inventory([sample,sample]).consistent,"no duplicate portfolio rows")
    check(!inventory([sample.replacingOccurrences(of:"Studio/outputs",with:"Another/outputs")]).consistent,"cross-project output")
    check(!inventory([sample.replacingOccurrences(of:"take1",with:"..")]).consistent,"reject traversal in work paths")
    check(!inventory([sample.replacingOccurrences(of:"take1",with:".hidden")]).consistent,"reject hidden directory")
    check(TaskInventory.request(report.rows)?.contains("不要删除")==true,"only copy a read-only request")
    for key in ["cited","open","paused","continued","sibling_active","updated","stopped"] {
        let altered=sample.replacingOccurrences(of:"\"\(key)\":false",with:"\"\(key)\":true")
        check(!inventory([altered]).consistent,"no review priority under "+key)
    }
    check(InspectionStage("@inspect taskWalk 110000 0") != nil && InspectionStage("@inspect taskLab 99000 0") != nil && InspectionStage("@inspect taskWalk 2100000 0")==nil,"bounded task progress")
    let lab=TaskInventory.Scratch(count:6,matched:5,answered:2,files:15,limited:true,activity_known:true,bytes:15,ended:8,linked:2,active:1,unclear:4)
    check(lab.valid,"temporary directory totals independent of Documents")
    let video=TaskInventory.Video(width:1280,height:720,samples:860)
    let bigger=TaskInventory.Video(width:1920,height:820,samples:940)
    check(TaskInventory.Comparison(example:video,master:bigger).note.contains("规格不同"),"different metadata keeps both")
    check(TaskInventory.Comparison(example:video,master:video).note.contains("不同内容"),"identical metadata is not equivalence")
}

// Isolated coach state. A report is disposable, never a deletion ticket.
do {
    let now=Date(timeIntervalSince1970:1_800_000_000)
    let unit=Int64(1_048_576)
    func source(_ path:String="Projects/Example/build",_ amount:Int64=32,
                identity:String="a",kind:String="build",format:String="compiled",
                limited:Bool=false,changing:Bool=false)->CoachSource {
        let n=amount*unit
        return CoachSource(kind:kind,label:"示例",folder:path,reason:"观察",cost:"保留",
            bytes:n,recent:0,cold:changing ? 0:n,files:3,limited:limited,changing:changing,
            formats:[format:n],identity:String(repeating:identity,count:32))
    }
    let sample=source()
    let runtime=source(".cache/example",200,identity:"b",kind:"runtime",format:"model")
    let newBuild=source("Projects/Other/build",64,identity:"c",kind:"build",format:"source")
    let live=source("Library/Caches/Editor",300,identity:"d",kind:"cache",limited:true,changing:true)
    let rows=[sample,runtime,newBuild,live]
    func report(_ list:[CoachSource])->CoachReport{
        CoachReport(read_only:true,scanned_at:Int64(now.timeIntervalSince1970),limited:true,sources:list)
    }
    check(report(rows).valid(now) && !report(rows).valid(now.addingTimeInterval(900)), "coach finite report")
    check(!report([sample,sample]).valid(now) && !report([sample,source("Projects/two")]).valid(now),"coach excludes repeated paths and aliases")
    check(!source("a/../b").valid && !source(format:"private").valid && !source(changing:true).valid,"coach invalid sources cannot be routed")
    check(CoachOrder.suggested.list(rows)==[sample] && CoachOrder.size.list(rows).first==live && CoachOrder.recent.list(rows).isEmpty,"coach sorting and protected material")
    check(source("Documents/Renders/work/project/build").workQuery=="Renders/work/project" && source(".codex/visualizations/work/project").workQuery==nil,"only route reportable work")
    var c=Candidate(id:"new",tier:"maybe",kind:"build_cache",title:"build",reason:"generated",paths:[sample.path+"/a"],bytes:123,size_exact:true,selected:false)
    check(sample.includes(c),"coach directory scope")
    c.paths.append(sample.path+"-other/keep")
    check(!sample.includes(c),"a sibling cannot expand scope")
    c.paths=[sample.path+"/../private"]
    check(!sample.includes(c),"invalid menu component")
    var trend=CoachTrend()
    trend.note([sample],at:now,volume:"mount")
    trend.note([source("Projects/Example/build",50)],at:now.addingTimeInterval(3600),volume:"mount")
    trend.note([source("Projects/Example/build",68)],at:now.addingTimeInterval(3610),volume:"mount")
    check(trend.rising.isEmpty,"quick refresh is not independent evidence")
    trend.note([source("Projects/Example/build",68)],at:now.addingTimeInterval(7200),volume:"mount")
    check(trend.rising[sample.id]==18*unit,"two real growth intervals")
    trend.note([source("Projects/Example/build",90,identity:"f")],at:now.addingTimeInterval(10800),volume:"mount")
    check(trend.rising.isEmpty,"folder replacement resets growth")
    trend.note([source("Projects/Example/build",120,identity:"f",limited:true)],at:now.addingTimeInterval(14400),volume:"mount")
    trend.note([source("Projects/Example/build",201,identity:"f")],at:now.addingTimeInterval(18000),volume:"mount")
    check(trend.rising.isEmpty,"partial scan breaks the series")
    let model=AppModel()
    check(model.coachResume==nil && !model.holdBackgroundFiles,"start without pending work")
    let leftKey=ReserveItem.fileKey("/fixture/second")
    let rightKey=ReserveItem.fileKey("/fixture/first")
    model.objectives.held=[leftKey:"同名测试",rightKey:"同名测试","task:example":"服务"]
    let held=model.coachHolds
    check(held.map(\.id)==[rightKey,leftKey] && model.holdBackgroundFiles && model.coachResume == .goal,"file holds have an independent home entrance")
    check(!model.cancelCoachHold(held[0]){false} && model.coachHolds==held,"cancel preserves the exact hold set")
    check(!model.cancelCoachHold(held[0]){model.objectives.invalidate();return true} && model.coachHolds.count==2,"changed review cannot release a hold")
    check(!model.cancelCoachHold(held[0]){true} && model.holdBackgroundFiles,"expired prompt does not resume cleanup")
    check(model.cancelCoachHold(model.coachHolds[0]){true} && model.coachHolds.map(\.id)==[leftKey] && model.holdBackgroundFiles,"same title does not combine holds")
    check(model.cancelCoachHold(model.coachHolds[0]){true} && model.objectives.held==["task:example":"服务"] && model.objectives.selected.isEmpty && !model.holdBackgroundFiles,"no file or service is selected on unhold")
    model.objectives.held=[:]
    model.reviewingCoachChoices=true
    check(model.holdBackgroundFiles && model.keepBlocked != nil && model.coachResume==nil,"review detail holds automation without routing away")
    CleanupCoach().leave(model)
    check(!model.holdBackgroundFiles,"closing review releases only its own hold")
    model.disk.picks=["disk"]
    check(model.coachResume == .overview && model.manualReviewOutsideCare && model.holdBackgroundFiles,"preserve smart scan picks")
    model.disk.picks=[];model.selected=["meal"]
    check(model.coachResume == .files,"preserve meal picks")
    model.selected=[];model.reviewPicks=["review"]
    check(model.coachResume == .review,"preserve review picks")
    model.reviewPicks=[];model.care.picks=["care"]
    check(model.coachResume == .care && !model.manualReviewOutsideCare && model.holdBackgroundFiles,"preserve care picks")
    model.care.picks=[]
    let compare=TaskInspection()
    let access=model.reserveInspection()
    compare.clear()
    check(model.volumeChecking,"an inactive sheet cannot release another scan")
    check(model.reserveInspection()==nil && !model.canAct,"another foreground operation cannot displace a current one")
    access?.cancel()
    check(!model.volumeChecking,"the original owner can unlock its scan")
    let next=model.reserveInspection()
    access?.cancel()
    VolumeInspection().clear()
    check(model.volumeChecking && !model.canAct,"a finished scan cannot unlock a later one")
    next?.cancel()
    func choice(_ id:String,_ path:String)->CareChoice {
        CareChoice(impact:"local",id:id,title:"可重建缓存",path:path,kind:"home_cache",reason:"复核",bytes:100)
    }
    let first=choice("h.a","/fixture/a"),second=choice("h.b","/fixture/b")
    var draft=CoachDraft()
    check(draft.includes(first) && draft.includes(second),"initial eligible choices")
    draft.set(second,on:false,in:[first,second])
    check(draft.includes(choice("h.a2","/fixture/a")) && !draft.includes(choice("h.b2","/fixture/b")) && !draft.includes(choice("h.c","/fixture/c")),"a recheck must not expand an edited choice")
    draft.set(first,on:false,in:[first,second])
    check(!draft.includes(first) && !draft.includes(second),"honor an empty choice")
}
do {
    let cfg=scratch.resolvingSymlinksInPath().appendingPathComponent("coach/config.json")
    try FileManager.default.createDirectory(at:cfg.deletingLastPathComponent(),withIntermediateDirectories:true)
    for text in [#"{"protect":["One"],"Protect":[]}"#,#"{"auto_web":true,"auto_\u0077eb":false}"#,
                 #"{"archive_approvals":{"a":"one","a":"two"}}"#,#"{"SNACK_DIGEST_HOURS":1}"#]{
        let before=Data(text.utf8)
        try before.write(to:cfg,options:.atomic)
        var refused=false
        do{try PetConfig.configure(.profiles,enabled:true,at:cfg){_ in fatalError("ambiguous consent must not prompt")}}catch{refused=true}
        let after=try Data(contentsOf:cfg)
        check(refused && after==before,"no silent recovery of ambiguous settings")
    }
    let clean=Data(#"{"protect":["project"],"extra":[{"title":"a},{\"title\""},{"title":"b"}]}"#.utf8)
    try clean.write(to:cfg,options:.atomic)
    let declined=try PetConfig.configure(.profiles,enabled:true,at:cfg){_ in false}
    let untouched=try Data(contentsOf:cfg)
    check(!declined && untouched==clean,"profile switch cancellation does not write")
    try PetConfig.configure(.profiles,enabled:true,at:cfg){_ in true}
    let config=try JSONSerialization.jsonObject(with:Data(contentsOf:cfg)) as! [String:Any]
    check(config["auto_profile_scripts"] as? Bool==true && config["auto_web"]==nil && config["protect"] as? [String]==["project"],"split script grant isolated")
    try PetConfig.pauseAll(at:cfg)
    let stopped=try JSONSerialization.jsonObject(with:Data(contentsOf:cfg)) as! [String:Any]
    check(stopped["auto_profile_scripts"] as? Bool==false && stopped["auto_profile_scripts_consent"]==nil,"pause stops profile scripts")
}

// Cross-user, offline coverage. All names and paths are synthetic.
do {
    let now=Date(timeIntervalSince1970:1_800_000_000)
    let t=Int64(now.timeIntervalSince1970)
    func pair(_ id:Int=0,other:String="Studio/Other/cover.png",days:Int=20,series:Int=0)->WorkEvidence.Row {
        let base="Studio/Sky\(id)/previews"
        return .init(kind:.copies,label:"Sky \(id)",folder:base,private_bytes:524288,recent:0,
                     files:1,days:days,unchanged:20,numbered:series,
                     examples:[.init(file:base+"/frame.png",peer:other,bytes:524288)])
    }
    func study(_ rows:[WorkEvidence.Row],visited:Int=100)->WorkEvidence {
        WorkEvidence(read_only:true,activity_known:true,limited:true,started:t-32,finished:t,
            visited:visited,compared:rows.count,groups:rows)
    }
    let verified=study([pair()])
    check(verified.valid(now,under:"Studio"),"chosen local folder")
    check(!verified.valid(now,under:"Studio/Sky0") && !verified.valid(now,under:"Studio2"),"peer cannot escape scope")
    check(!verified.valid(now.addingTimeInterval(900),under:nil),"work evidence expires")
    check(!study([pair(),pair()]).valid(now,under:nil),"repeated group refused")
    check(study([pair()],visited:1_500_000).valid(now,under:nil) && !study([pair()],visited:1_500_001).valid(now,under:nil),"partial page limit")
    check(!pair(days:-1).valid && !pair(days:21).valid && !pair(series:2).valid,"access dates and numbering")
    for other in ["/Studio/Sky.png","Studio/../Sky.png","Studio/Sky0/previews/frame.png","Studio/.keys/api.key","Library/Profiles/Sky.png","Studio/credentials/clip.png"] {
        check(!pair(other:other).valid,"unsafe evidence "+other)
    }
    check(!study([pair(),pair(1,other:"Studio/Sky0/previews/frame.png")]).valid(now,under:nil),"samples must not be keepers")
    check(!pair(series:1).fact.options.contains(.checkPaths) && !pair(days:0).fact.options.contains(.checkPaths),"numbered and recent reference protection")
    let ticket=UUID()
    let session=CleanupQuestion.Context(ticket:ticket,safety:5,protection:1,gap:false)
    check(session == .init(ticket:ticket,safety:5,protection:1,gap:false),"unchanged review can reuse judgment")
    check(session != .init(ticket:nil,safety:5,protection:1,gap:false),"disconnect invalidates cached advice")
    check(session != .init(ticket:UUID(),safety:5,protection:1,gap:false),"different session invalidates cached advice")
    check(session != .init(ticket:ticket,safety:6,protection:1,gap:false),"generation invalidates cached advice")
    check(session != .init(ticket:ticket,safety:5,protection:2,gap:false),"protection invalidates cached advice")
    check(session != .init(ticket:ticket,safety:5,protection:1,gap:true),"goal change invalidates cached advice")
    let rows=(0..<31).map{pair($0)}
    let leads=CleanupLead.build(caches:[],deferred:[],twins:[],work:rows,other:[])
    let labels=CleanupQuestion.Call.allCases.map(\.title)
    check(Set(labels).count==labels.count && labels.allSatisfy{!$0.isEmpty},"each review explains the specific next step")
    check(leads[0].subtitle(for:.checkPaths).contains(rows[0].label) && leads[0].subtitle(for:nil)==rows[0].label,"ranked files retain the local project name")
    for i in rows.indices {
        let batch=CleanupInquiry.page(leads,focus:rows[i].id)
        check(batch.count==leads.count && Set(batch.map(\.id))==Set(leads.map(\.id)) && batch.map(\.bytes)==batch.map(\.bytes).sorted(by:>),"size-first coverage includes every lead, regardless of focus")
    }
    let folders=["compile","network","local"].map{CareChoice(impact:$0,id:$0,title:"测试",path:"placeholder",kind:"cache",reason:"测试",bytes:10240)}
    let hold=CareHold(rule:"renewable",retry_after:t+86400,title:"近期有变动",reason:"继续核对",bytes:512<<20)
    let other=CareHold(title:"尚未核实",reason:"可能是原件",bytes:100)
    let costs=CleanupLead.build(caches:folders,deferred:[hold,other],twins:[],work:[],other:[])
    check(costs.map(\.fact.kind)==[.cache,.compile,.network,.renewable,.deferred],"separate offline, cost and opt-in")
    check(costs[2].fact.options.contains(.keepOffline) && costs[3].fact.options.contains(.checkRules) && !costs[4].fact.options.contains(.checkRules),"deferred is never an opt-in")
    func twin(_ i:Int,staged:String?=nil,days:Int=8)->TwinPreview.Group {
        let id="tw1.\(t)."+String(repeating:"b",count:32)+"."+String(repeating:String(i),count:64)
        return .init(id:id,keep:"Downloads/sky.png",originals:[staged ?? "Downloads/sky (\(i)).png"],bytes:524288,days:days,reverified:true)
    }
    func plan(_ rows:[TwinPreview.Group])->TwinPreview {
        TwinPreview(held:[],read_only:true,limited:false,started:t,expires:t+900,choices:rows)
    }
    let twinPlan=plan([twin(1),twin(2)])
    let badReceipt=TwinOutcome(groups:2,files:2,skipped:0,bytes:1,free_change:nil,reason:"")
    let partialReceipt=TwinOutcome(groups:1,files:1,skipped:1,bytes:524288,free_change:-500,reason:"保留件变化")
    check(badReceipt.summary(for:twinPlan.choices)==nil && partialReceipt.summary(for:twinPlan.choices)?.contains("未操作原件")==true,"reconcile receipts without claiming success")
    check(twinPlan.valid(now) && !twinPlan.valid(now.addingTimeInterval(900)),"same retained copy, 15 minute limit")
    check(!plan([twin(1,days:6)]).valid(now) && !plan([twin(1,staged:"Desktop/sky.png")]).valid(now),"staged age and folder")
    check(!plan([twin(1,staged:"Downloads/sky.png")]).valid(now) && !plan([twin(1),twin(2,staged:"Downloads/sky (1).png")]).valid(now),"retained and staged do not overlap")
    check(twinPlan.chosen([twin(1).id],now:now){_ in true}==[twin(1)],"explicit subset")
    check(twinPlan.chosen([twin(1).id,twin(3).id],now:now){_ in true}.isEmpty && twinPlan.chosen([twin(1).id],now:now){_ in false}.isEmpty,"stale or protected means no batch")
    check(InspectionStage("@inspect twinsClear 2 3")?.count?.hasSuffix("份")==true && InspectionStage("@inspect twinsProof 2 3")?.count?.hasSuffix("组")==true,"correct file and group units")
    check(InspectionStage("@inspect twinsClear 3 2")==nil,"refuse inconsistent progress")
    for veto in ["不要发到云端，内存为什么反弹","不要将数据上传，磁盘可行吗","别连网，分析磁盘","不要交给 DeepSeek","Don’t send this to DeepSeek","local only","别联网，内存为什么反弹了","不要用 DeepSeek 分析磁盘是否可行","只在本机比较方案","禁止发送，磁盘能清多少","仅本地看看","离线判断这些大文件","先别把文件传出去，不上传","不用 AI 比较两种方案"] {
        var intent=ConversationIntent()
        guard case .localInfo=GoalQuestion.resolve(veto),case .localInfo=intent.resolve(veto,now:Date()) else{
            fatalError("explicit local request could escape")
        }
        check(PetIntent.localOnly(veto),"local refusal")
    }
    check(!PetIntent.localOnly("联网分析磁盘是否够用") && !PetIntent.localOnly("哪些离线包可以保留"),"describing offline content is not a request")
    check(GoalQuestion.resolve("旅游的两种方案怎么选更好")==nil,"unrelated plans")
    let none=GoalAdviceFacts(gap:false,busy:false,alternatives:false,rebound:false)
    check(GoalAdvisor.question(" { } ",facts:none) != nil && GoalAdvisor.question(#"{"plan":[]}"#,facts:none)==nil,"a valid empty assessment is distinct from a failure")
    for (code,reason) in [(401,GoalAdvisor.Failure.authorization),(403,.authorization),(402,.balance),(429,.limited),(408,.timeout),(500,.network),(400,.rejected),(422,.rejected),(418,.incompatible)] {
        check(GoalAdvisor.Failure.from(code)==reason && !reason.explanation.contains("/"),"no raw error message")
    }
    for s in ["帮我多找点","用 DeepSeek 做清理判断","请 DeepSeek 帮我判断哪些能清理","帮我判断清理哪些","深度清理建议"] {
        check(PetIntent.moreSpace(s),"explicit review command "+s)
    }
    for s in ["请别多找点","请先不要用 DeepSeek 判断","展示某个空间","清理磁盘留30%","「帮我多找点」","帮我多找点再删除","打开 /Studio"] {
        check(!PetIntent.moreSpace(s),"ambiguous or veto "+s)
    }
    check(GoalQuestion.resolve("我的职业目标可行吗")==nil && GoalQuestion.resolve("帮我分析一下原因")==nil,"unrelated plans do not request a device assessment")
}


// Goal home: fresh confirmation for the unspent portion of a frozen plan.
do {
    let t=previewReport.scanned_at
    let until=t.addingTimeInterval(200)
    func copy(_ n:Int,_ manual:Bool=false)->SharedWorkCopy{
        SharedWorkCopy(id:"G1.\(n)",path:"/demo/work/c\(n)",keep:"/demo/outputs/c\(n)",project:"demo",kind:"图像副本",bytes:Int64(n),days:10,delivered:true,in_overview:false,revision:"r\(n)",manual_only:manual)
    }
    let list=[copy(28),copy(23),copy(19),copy(16),copy(30,true)]
    let plan=GoalAnalysis(free_bytes:98,expires_at:until,choices:list,overview:[],overview_bytes:0,overview_savings:0,saving_bytes:116,visited:5,compared:5,limited:false,overview_limited:false,pending:false,blocked:nil)
    let ids=GoalState.recommend(list,gap:56)
    let items=list.filter{ids.contains($0.id)}
    check(ids==["G1.28","G1.23","G1.16"],"first serving fits gap and excludes manual picks")
    let next=plan.remaining(after:items,at:t,free:137)
    check(next?.sound==true && next?.expires_at==until && next?.saving_bytes==49,"preserve snapshot lifetime and remove changed as well as completed rows")
    check(GoalState.recommend(next?.choices ?? [],gap:17)==["G1.19"],"show untouched reserve without repeating scan")
    check(GoalState.recommend(list,gap:0).isEmpty,"no additional picks at target")
    check(plan.remaining(after:[copy(999)],at:t,free:137)==nil && plan.remaining(after:items,at:until,free:137)==nil,"expired or unrelated set cannot renew a recommendation")
    func cache(_ n:Int)->CareChoice {
        CareChoice(impact:"local",id:"h.\(n)",title:"缓存",path:"/demo/cache\(n)",kind:"home_cache",reason:"",bytes:Int64(n),revision:"rev\(n)")
    }
    let care=CarePlan(report:previewReport,choices:[cache(16),cache(23)],deferred:[],free_bytes:1,expires_at:until)
    check(care.remaining(after:[cache(16)],at:t,free:17)?.choices.map(\.id)==["h.23"],"unreviewed cache survives partial batch")
    check(care.remaining(after:[cache(16)],at:until,free:17)==nil && care.remaining(after:[cache(3)],at:t,free:17)==nil,"cache selection fails closed")
    check(CarePlan.covering(care.choices,need:0).isEmpty && CarePlan.covering(care.choices,need:16).map(\.bytes)==[16],"cover only current gap")
    var r=DiskRound()
    r.omitted.insert(DiskRound.key("/demo/project"))
    r.attempted.insert(DiskRound.key("/demo/used"))
    check(r.refused("/demo/project") && r.refused("/demo/used") && !r.refused("/demo/next"),"do not recycle a held or attempted path")
    let goal=SpaceGoal(.floor(154),free:98,total:512,at:t)!
    let sample=DiskReading(date:until,free:80,total:512)
    let receipt=DiskOutcome(began:t,at:t,target:154,before:98,after:80,processed:39,finished:2,skipped:1,stopped:0,partial:0,staged:0,sharing:true)
    check(receipt.net == -18 && receipt.processed==39 && receipt.status.contains("跳过 1"),"activity elsewhere may outweigh a positive receipt")
    check(receipt.belongs(goal,sample) && !receipt.belongs(SpaceGoal(.floor(155),free:98,total:512,at:t)!,sample),"no stale receipt under another goal")
    let suite="test.quickdisk."+UUID().uuidString
    let defaults=UserDefaults(suiteName:suite)!
    defer{defaults.removePersistentDomain(forName:suite)}
    r.record(receipt,defaults)
    r.record(receipt,defaults)
    check(DiskOutcome.load(defaults)==receipt && DiskOutcome.load(defaults,previous:true)==receipt,"persist numeric history without action tickets")
    let files=WorkResult(kind:.packed,before_bytes:100,deleted_bytes:36,target_bytes:154,after_bytes:81,
                         files:7,remaining:1,completed:["private-ticket"],reason:"/private/path")
    let work=DiskOutcome.workReceipt(files,goal:goal,reading:sample)!
    check(work.status.contains("7 份") && work.status.contains("1 组未完成") && work.net == -19,"work reports files and unfinished groups independently of disk activity")
    check(work.category==WorkKind.packed.tab && work.amountLabel.contains("原独占"),"never label a work receipt as cache or copy sharing")
    check(DiskOutcome.workReceipt(files,goal:goal,reading:DiskReading(date:t,free:33,total:555))==nil,"work remains scoped to original goal")
    r.record(work,defaults)
    check(DiskOutcome.load(defaults)==work && DiskOutcome.load(defaults,previous:true)==receipt,"work retains the previous receipt and survives reopening")
    check(!String(decoding:defaults.data(forKey:DiskOutcome.key)!,as:UTF8.self).contains("private"),"no free text, path or execution ticket in work history")
    var invalid=work
    invalid.unfinishedGroups=129
    check(!invalid.belongs(goal,sample),"oversize work counts rejected")
    invalid=receipt;invalid.work = .packed
    check(!invalid.belongs(goal,sample),"mixed sharing and work history rejected")
    let stage=InspectionStage("@inspect workClear 3 12")
    check(stage?.workProgress==true && stage?.portion==0.25 && stage?.count?.contains("3 / 12")==true && InspectionStage("@inspect workProof 3 0")?.workProgress==false,"only the work clear stage reports files handled")
    defaults.set(Data(count:1025),forKey:DiskOutcome.key)
    check(DiskOutcome.load(defaults)==nil,"invalid numeric history ignored")
    var rejected=receipt
    let oneSkip=GoalReceipt.Skip(id:"secret",why:DiskOutcome.protectionReasons[0])
    rejected.issues=DiskOutcome.counts([oneSkip])
    check(rejected.protectionNote?.contains("来源") == true && rejected.protectionNote?.contains("secret")==false,"aggregate refusal explanation has no file ticket")
    rejected.issues=DiskOutcome.counts([oneSkip,oneSkip])
    check(rejected.protectionNote==nil,"a persisted reason can never exceed the refused item count")
    rejected.issues=DiskOutcome.counts([GoalReceipt.Skip(id:"private",why:"/private/foo")])
    check(rejected.protectionNote==nil,"unknown message is not persisted")
    let workspace=GoalWorkspace(),key=DiskRound.key("/demo/held")
    workspace.held[key]="cache"
    workspace.quickHoldKeys.insert(key)
    check(workspace.pausesUnattended && workspace.denyFiles(["/demo/held/item"]),"one hold protects the folder on other pages and pauses automatic cleanup")
    workspace.unkeep(key)
    workspace.held[key]="independent"
    check(!workspace.quickHoldKeys.contains(key) && workspace.denyFiles(["/demo/held"]),"quick undo cannot remove a newer hold made elsewhere")
    let gate=OneBatchAccess()
    gate.cancel()
    var seen=false
    if case .cancelled=gate.read({_ in seen=true;return .failed}) {check(!seen,"cancelled authorization never reads a credential")}
    else{check(false,"cancelled gate")}
    let during=OneBatchAccess()
    if case .cancelled=during.read({_ in during.cancel();return .value("test-only")}) {check(true,"late authorization discarded")}
    else{check(false,"discard delayed answer")}
}

private func verifyVersionHistory(){
    let fm=FileManager.default
    // On macOS temporaryDirectory can start with /var, a symlink to
    // /private/var. Give the fixture the same canonical root as the mover.
    let home=PersonalMove(home:fm.temporaryDirectory).home.appendingPathComponent(UUID().uuidString)
    let project=home.appendingPathComponent("Documents/Project")
    let bin=home.appendingPathComponent("TrashFixture")
    try! fm.createDirectory(at:project,withIntermediateDirectories:true)
    try! fm.createDirectory(at:bin,withIntermediateDirectories:true)
    defer{try? fm.removeItem(at:home)}
    func snapshot(_ name:String)->PersonalFile{
        let path=project.appendingPathComponent(name)
        if !fm.fileExists(atPath:path.path){try! Data(repeating:33,count:65536).write(to:path,options:.withoutOverwriting)}
        var s=stat(),p=stat()
        precondition(lstat(path.path,&s)==0 && lstat(project.path,&p)==0)
        return PersonalFile(path:"Documents/Project/"+name,device:s.st_dev,inode:s.st_ino,parent:p.st_ino,
            size:s.st_size,exclusive:s.st_blocks*512,changed:PersonalMove.time(s.st_ctimespec),modified:PersonalMove.time(s.st_mtimespec),
            born:PersonalMove.time(s.st_birthtimespec),days:35,quiet:28,block:"")
    }
    typealias Rev=VersionHistory.Revision
    func report(_ files:[PersonalFile],limited:Bool=false,stamp:String="a",one:Bool=false)->VersionHistory{
        let latest=Rev(label:"v10",reason:"latest",sample:"Documents/Project/sample_v10.png",count:1,days:2,bytes:65536,files:nil)
        let second=Rev(label:"v9",reason:"rollback",sample:"Documents/Project/sample_v9.png",count:1,days:6,bytes:65536,files:nil)
        let old=Rev(label:"v2",reason:one ? "oneOff":"review",sample:files[0].path,count:files.count,days:35,bytes:files.reduce(0){$0+$1.exclusive},files:files)
        let family=VersionHistory.Series(root:"Documents/Project",title:"preview",role:one ? "compare":"render",
            stamp:String(repeating:stamp,count:64),dated:one,revisions:one ? [old]:[latest,second,old])
        return VersionHistory(visited:5,limited:limited,activity:true,families:[family])
    }
    let a=snapshot("preview_v2_frame001.png"),b=snapshot("preview_v2_frame002.png")
    let base=report([a,b]),picks=base.picks
    if let file=ProcessInfo.processInfo.environment["WHALE_HISTORY_TEST_DATA"]{
        let data=try! Data(contentsOf:URL(fileURLWithPath:file))
        let local=try! JSONDecoder().decode(VersionHistory.self,from:data)
        check(local.valid,"engine output and Swift inventory agree")
        print("History report verified",local.families.count,local.picks.count)
    }
    check(base.valid && picks.count==1 && picks.first?.files.count==2,"version selection is a whole generation")
    check(base.recheck(picks) != nil && report([a,b],limited:true).recheck(picks)==nil,"incomplete focused check rejected")
    check(report([a,b],stamp:"b").recheck(picks)==nil,"keeper replacement invalidates entire family")
    check(report([a]).recheck(picks)==nil && report([a,b,snapshot("extra.png")]).recheck(picks)==nil,"changed frames never auto-extend or silently shrink")
    check(report([a],one:true).picks.first?.manualOnly==true,"single comparisons require separate choice")
    check(!report([snapshot("scene.blend")]).valid && !report([a,a]).valid,"source and repeated identity rejected")
    let failed=PersonalMove(home:home,transfer:{_ in fatalError("no action after changed proof")})
    let refused=VersionHistory.move(picks,fresh:report([a,b],stamp:"c"),driver:failed,running:{true},progress:{_ in})
    check(refused.moved.isEmpty && refused.skipped==2,"changed keeper forbids transfer")
    var calls=0
    let driver=PersonalMove(home:home,transfer:{src in
        calls+=1
        if calls==2{throw CancellationError()}
        let target=bin.appendingPathComponent(src.lastPathComponent)
        try fm.moveItem(at:src,to:target);return target
    })
    let partial=VersionHistory.move(picks,fresh:base,driver:driver,running:{true},progress:{_ in})
    check(calls==2 && partial.moved.isEmpty && partial.skipped==2 && fm.fileExists(atPath:project.appendingPathComponent(a.name).path),"partial frame move rolls back without overwriting")
    let again=report([snapshot(a.name),snapshot(b.name)])
    let success=VersionHistory.move(again.picks,fresh:again,driver:driver,running:{true},progress:{_ in})
    check(success.backups.count==2 && success.moved.count==2 && !success.permanent,"only a reversible transfer is exposed")
    if let original=success.backups.first{
        let alias=home.appendingPathComponent("TrashLink")
        try! fm.createSymbolicLink(at:alias,withDestinationURL:bin)
        let linked=PersonalMove.Return(source:original.source,trash:alias.appendingPathComponent(original.trash.lastPathComponent),change:original.change)
        check(driver.putBack(linked)==nil,"restore must still reject a symlink to the trash directory")
    }
    check(success.backups.compactMap{driver.putBack($0)}.count==2,"restore exact old generation from isolated trash")
    print("Version history: keeper drift, whole-frame checks, partial move rollback, restore passed.")
}
verifyVersionHistory()

#if CLOSEOUT_TESTS
checkCloseout()
checkLegacySurvey()
checkResourceAdvice()
checkGrowthSelection()
checkWorkspaceAgent()
private func verifyGrowth() throws{
    let locations=GrowthLocations(home:"/test",temporary:"/private/tmp")
    for item in ["Documents/X/file","Documents/p/.env","Library/Mail/out","Library/Application Support/Tool/users/id","Documents/Project/.git/file","Documents/name/credentials.json","Documents/p/a.key","Documents/p/.local/report","Downloads/../Documents/p"]{
        check(locations.zone("/test/"+item)==nil,"growth privacy")
    }
    check(locations.zone("/test/Documents/Demo/work/Draw/frames/test.jpg")?.label=="Draw","group by work")
    check(locations.zone("/test/Library/Application Support/Editor/Cache/Data/x")?.kind == .cache,"cache evidence")
    check(locations.zone("/private/tmp/a.gguf.part")?.kind == .downloads,"partial download")
    check(locations.zone("/test/Documents/abc1234567890/file")?.label=="Documents","hide id")
    let zone=GrowthZone(kind:.downloads,label:"Downloads")
    var a=GrowthIO(),b=GrowthIO()
    a.samples[42]=GrowthIO.Meter(name:"Tool",launched:7,written:88)
    b.samples[42]=GrowthIO.Meter(name:"Tool",launched:8,written:999999)
    check(b.since(a).isEmpty,"PID reuse is not traffic")
    b.samples[42]=GrowthIO.Meter(name:"Tool",launched:7,written:999999)
    check(b.since(a).first?.bytes==999911,"traffic is separate from free space")
    let g=GrowthCounter(limit:4)
    func level(_ t:Double,_ f:Int64,_ s:Int64=100)->GrowthLevel{GrowthLevel(at:t,mount:"local",capacity:2000,free:f,swap:s)}
    func sample(_ size:Int64,_ birth:Int64=11,_ i:UInt64=1)->GrowthFile{
        GrowthFile(key:GrowthKey(device:8,inode:i,born:birth*1_000_000_000),amount:size,logical:size,changed:size,zone:zone)
    }
    func writer(_ n:Int64,_ pid:Int32=8)->GrowthHandles{
        var h=GrowthHandles()
        h.writers[1]=GrowthWriter(name:"Editor",pid:pid,birth:1,fd:8,offset:n)
        return h
    }
    var history=GrowthHistory()
    history.append(g.finish(level(10,1000)))
    var earlier=GrowthLookback()
    earlier.account(sample(12,11),from:10,to:14)
    earlier.account(sample(20,9),from:10,to:14)
    earlier.account(sample(25,16),from:10,to:14)
    earlier.account(GrowthFile(key:sample(33,13).key,amount:33,logical:33,changed:16_000_000_000,zone:zone),from:10,to:14)
    check(earlier.total==12 && earlier.modified==2,"retrospective excludes old, future and rewritten files")
    g.setHandles(writer(50))
    g.accept("movie.part",sample(50),created:true,at:11)
    g.accept("movie.part",sample(50),created:true,at:12)
    g.accept("old",sample(200,5,2),created:true,at:13)
    let first=g.finish(level(14,950))
    history.append(first)
    check(first.net==50 && first.firstSeen==1 && first.rows.first?.strength==1,"existing size is not new")
    g.setHandles(writer(120))
    g.accept("movie",sample(120),renamed:true,at:15)
    g.accept("movie.part",nil,removed:true,renamed:true,at:16)
    let second=g.finish(level(17,800,180))
    history.append(second)
    check(second.net==150 && second.rows.first(where:{$0.zone==zone})?.strength==2,"rename and writer advance")
    g.setHandles(writer(160,9))
    g.accept("movie",sample(160),at:18)
    let third=g.finish(level(19,760,180))
    history.append(third)
    check(third.rows.first?.strength==1,"different process")
    var open=GrowthHandles()
    open.unlinked=80;open.heldUnlinked=[9]
    g.setHandles(open)
    g.accept("movie",nil,removed:true,at:21)
    let fourth=g.finish(level(22,920,180))
    history.append(fourth)
    check(fourth.net == -160 && fourth.unlinked==80,"separate held bytes")
    let roll=GrowthDigest(history,seconds:120)
    check(roll.peak==240 && roll.rebound==160 && roll.net==80 && roll.remaining==0,"real peak and rebound")
    check(roll.ascent==240 && roll.fall==160 && roll.swapChange==80 && roll.evidence(zone)?.strength==2,"gross vs net")
    check(GrowthDigest(history,seconds:4).net == -160,"do not recredit leading bucket")
    open.heldUnlinked=[2];g.setHandles(open)
    g.accept("old",nil,removed:true,at:23)
    let held=g.finish(level(24,920,180))
    check(held.net==0 && held.missed>0,"unlinked in use")
    g.noteLoss()
    history.append(g.finish(level(30,1400,180)))
    history.append(g.finish(level(32,1600,180)))
    let interrupted=GrowthDigest(history,seconds:120)
    check(interrupted.breaks==1 && interrupted.rebound==160 && interrupted.remaining == -680,"interruption not attributed")
    check(g.finish(level(200,1200)).gap,"sleep resets")
    check(history.valid,"valid history")
    let scratch=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:false)
    defer{try? FileManager.default.removeItem(at:scratch)}
    guard let canonical=realpath(scratch.path,nil) else{throw ArchiveIssue.changed}
    defer{free(canonical)}
    let vault=GrowthJournal(home:String(cString:canonical))
    try vault.save(&history)
    let decoded=try vault.read()
    check(decoded.periods.count==history.periods.count && decoded.targetPercent==30,"persistent bounded history")
    let saved=vault.root+"/growth-v1.json"
    let disk=try Data(contentsOf:URL(fileURLWithPath:saved))
    check(((try? ArchiveID.read(saved))?.mode ?? 0) & 0o077==0,"private permissions")
    check(!String(decoding:disk,as:UTF8.self).contains("movie.part"),"no raw paths")
    try FileManager.default.removeItem(atPath:saved)
    try FileManager.default.createSymbolicLink(atPath:saved,withDestinationPath:scratch.path)
    check((try? vault.save(&history))==nil && (try? vault.read())==nil,"link denied")
    let file=scratch.path+"/probe"
    try Data(repeating:1,count:4096).write(to:URL(fileURLWithPath:file))
    let spec=try ArchiveID.read(file)
    func openProbe(_ flags:Int32)->GrowthHandles{
        let f=openFile(file,flags);defer{close(f)}
        return GrowthHandles.current(device:spec.dev,only:[getpid()])
    }
    func openFile(_ p:String,_ f:Int32)->Int32{Darwin.open(p,f)}
    check(openProbe(O_RDONLY).writers[spec.ino]==nil,"reader is not writer")
    check(openProbe(O_RDWR).writers[spec.ino]?.pid==getpid(),"descriptor writer")
    func package(_ path:String)->ReviewFile{
        ReviewFile(path:path,device:8,inode:1,parent:2,size:1024,exclusive:1024,changed:1,modified:1)
    }
    let base=".codex/visualizations/2025/12/29/"+UUID().uuidString+"/debug/"
    check(package(base+"preview.apk").kind == .trialPackage,"manual package list")
    check(!ReviewFile.discoveryCandidate(base+"preview.apk"),"package never auto-discovered")
    check(package("Downloads/package.apk").kind==nil && package(base+"latest.apk").kind==nil && package(base+"release.apk").kind==nil,"retain projects and releases")
    print("Growth: privacy, identity, attribution, gaps, rebounds, journal and review checks passed")
}
try verifyGrowth()


#endif

print("Pet regression checks: \(checks) passed")
