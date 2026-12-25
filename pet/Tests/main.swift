import Foundation
import CoreGraphics

// Build this file alongside pet/Sources/*.swift except the application's main.swift.
private var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    precondition(condition(), name)
    checks += 1
}

for prompt in ["打开磁盘急救", "磁盘空间很紧张", "帮我清理一下磁盘", "扫描磁盘", "帮我看看渲染帧", "清理渲染工程", "序列帧占了多少"] {
    check(PetIntent.diskReview(prompt), prompt)
}
for prompt in ["不要清理缓存", "磁盘急救是什么教程", "如何清理磁盘", "取消清理磁盘", "帮我写一篇清理磁盘的教程", "不要扫描渲染帧", "怎么清理序列帧", "我在渲染帧"] {
    check(!PetIntent.diskReview(prompt), prompt)
}
let diskJSON = #"""
{"scanned_at":"2026-01-01T00:00:00Z","total_bytes":500000000000,"free_bytes":15000000000,"notes":[],"items":[
  {"id":"a","title":"编译缓存","path":"/tmp/cache","bytes":1000000,"exact":true,"group":"cache","actionable":true,"reason":"已检查"},
  {"id":"b","title":"校验帧","path":"/tmp/work/proof.rgba","bytes":5000000,"exact":true,"group":"proof","actionable":true,"reason":"只读"},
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
let delayedBrain = Brain { interactive in
    precondition(!Thread.isMainThread && !interactive)
    promptStarted.signal()
    _ = dismissPrompt.wait(timeout: .now() + 2)
    promptFinished.signal()
    return .unavailable
}
delayedBrain.start()
check(promptStarted.wait(timeout: .now() + 2) == .success && delayedBrain.status == .starting, "nonblocking Keychain lookup")
let settings = BrainSettings()
settings.refresh(brain: delayedBrain)
check(settings.keyHint.isEmpty && !settings.needsAccess, "settings do not read the Keychain")
delayedBrain.stop()
dismissPrompt.signal()
check(promptFinished.wait(timeout: .now() + 2) == .success, "dismiss simulated Keychain prompt")
RunLoop.current.run(until: Date().addingTimeInterval(0.05))
check(delayedBrain.status == .off && delayedBrain.pid == 0, "ignore late Keychain result")
let lockedBrain = Brain { interactive in interactive ? .missing : .unavailable }
lockedBrain.start()
check(waitForBrain { lockedBrain.status == .locked }, "authorization needed")
settings.refresh(brain: lockedBrain)
check(settings.needsAccess && settings.keyHint.isEmpty, "offer manual connection")
lockedBrain.start(allowInteraction: true)
check(waitForBrain { lockedBrain.status == .off }, "retry and distinguish missing key")
lockedBrain.restart()
lockedBrain.stop()
RunLoop.current.run(until: Date().addingTimeInterval(0.65))
check(lockedBrain.status == .off, "cancel scheduled restart")

print("Pet regression checks: \(checks) passed")
