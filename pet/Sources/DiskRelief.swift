import AppKit
import SwiftUI

struct ReliefSchedule {
    private var lastRun: (level: DiskPressure, date: Date)?
    private var lastPrompt: Date?
    private var retryAfter: Date?

    mutating func begin(_ level: DiskPressure, at now: Date) -> Bool {
        guard level.rawValue >= DiskPressure.low.rawValue else { return false }
        if let lastRun, now >= lastRun.date, level.rawValue <= lastRun.level.rawValue {
            let interval: TimeInterval = level == .urgent ? 300 : level == .critical ? 900 : 1800
            let next = retryAfter ?? lastRun.date.addingTimeInterval(interval)
            guard now >= next else { return false }
        }
        lastRun = (level, now)
        retryAfter = nil
        return true
    }

    mutating func failed(at now: Date) {
        retryAfter = now.addingTimeInterval(120)
    }

    mutating func offerReview(at now: Date) -> Bool {
        if let lastPrompt, now >= lastPrompt, now.timeIntervalSince(lastPrompt) < 6 * 3600 { return false }
        lastPrompt = now
        return true
    }
}

struct ReliefResult: Decodable {
    let ran, incomplete: Bool
    let deleted_count: Int
    let deleted_bytes: Int64
    let free_change: Int64?
    let skipped: [ReleaseResult.Skipped]

    var summary: String {
        var message = deleted_count == 0 ? "本次没有可直接清理的闲置缓存"
            : "自动清理了 \(deleted_count) 项缓存，\(Fmt.bytes(deleted_bytes))" + Fmt.diskChange(free_change)
        if !skipped.isEmpty { message += " · 跳过 \(skipped.count) 项" }
        if incomplete { message += " · 部分缓存待复查" }
        return message
    }
}

extension AppModel {
    var autoRelief: Bool { status?.auto_relief == true }

    // Only startup, wake and the 30-second sampler call this. Opening the
    // disk inspector and clicking rescan are always read-only.
    func checkForRelief() {
        guard !holdBackgroundFiles,autoRelief, canAct, let reading = diskPulse.current,
              (0...90).contains(Date().timeIntervalSince(reading.date)) else { return }
        offerPendingReview()
        guard reliefSchedule.begin(diskPulse.pressure, at: reading.date) else { return }

        working = true
        reliefRunning = true
        ForageCLI.shared.run(["relieve", "--budget", "25s"], as: ReliefResult.self) { result in
            if let reading = DiskReading.current() { self.diskPulse.record(reading) }
            switch result {
            case .failure(let error):
                self.reliefSchedule.failed(at: Date())
                self.reliefSummary = "自动清理未完成 · " + error.localizedDescription
                self.issue = self.reliefSummary
                self.finishRelief(prompt: false)
                self.refreshAll()
            case .success(let report):
                guard report.ran else {
                    self.finishRelief(prompt: false)
                    self.refreshStatus()
                    return
                }
                self.resources.trace(.policy,amount:report.deleted_bytes,before:reading.free,after:DiskReading.current()?.free)
                self.reliefSummary = report.summary
                if report.deleted_count > 0 || !report.skipped.isEmpty {
                    self.disk = DiskInspection()
                }
                self.refreshStatus()
                self.updateReview(after: report)
            }
        }
    }

    private func updateReview(after report: ReliefResult) {
        // Avoid a full project scan on every pressure reading. Refresh
        // the menu on the first review, after deletions or when it expires.
        let stale = menu.map { Date().timeIntervalSince($0.scanned_at) > 3600 } ?? true
        let refresh = (stale || report.deleted_count > 0) && selected.isEmpty && reviewPicks.isEmpty
        let load: (@escaping (Result<ForageMenu, Error>) -> Void) -> Void =
            refresh ? ForageCLI.shared.scan : ForageCLI.shared.menu
        load { response in
            switch response {
            case .success(let menu):
                self.menu = menu
                self.selected.formIntersection((menu.candidates ?? []).map(\.id))
            case .failure(let error):
                self.menu = nil
                self.selected = []
                self.issue = error.localizedDescription
            }
            self.loadStomach { self.finishRelief(prompt: true) }
        }
    }

    private func finishRelief(prompt: Bool) {
        reliefRunning = false
        working = false
        if let reading = DiskReading.current() { diskPulse.record(reading) }
        onChange?()
        guard prompt else { return }
        reviewPending = !reviewItems.isEmpty && diskPulse.pressure.rawValue >= DiskPressure.low.rawValue
        if reviewPending {
            offerPendingReview()
        } else if let reliefSummary {
            pet?.mention(reliefSummary)
        }
    }

    private func offerPendingReview() {
        guard reviewPending else { return }
        guard !reviewItems.isEmpty, diskPulse.pressure.rawValue >= DiskPressure.low.rawValue else {
            reviewPending = false
            return
        }
        guard pet?.canShowReview == true else { return }
        reviewPending = false
        guard reliefSchedule.offerReview(at: Date()) else { return }
        pet?.mention("还有 \(reviewItems.count) 项等你确认，可以在「清理空间」里查看待确认项。")
        onReviewNeeded?()
    }
}

// The IDs of pending menu choices and already-staged entries are in
// different namespaces. Only explicit checks in the review window count.
struct ReviewItem: Identifiable, Hashable {
    let sourceID, title, reason: String
    let bytes: Int64
    let paths, locations: [String]
    let staged: Bool
    let dish: WhaleDish

    var id: String { (staged ? "stored:" : "menu:") + sourceID }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && !value.contains(",") && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init?(_ c: Candidate) {
        guard c.tier != "snack", c.size_exact, !c.paths.isEmpty, Self.validID(c.id) else { return nil }
        sourceID = c.id
        dish = c.dish
        title = c.title
        reason = c.reason
        bytes = c.bytes
        paths = c.paths
        locations = c.paths
        staged = false
    }

    init?(_ e:StomachEntry) {self.init(e,individual:false)}
    init?(_ e:StomachEntry,individual:Bool) {
        // Disputed and legacy entries need individual inspection in 胃里.
        guard e.state=="in_stomach",e.manual_blocked != true,e.held != true,Self.validID(e.id) else{return nil}
        if !individual {
            guard e.archive_active != true,e.sort_active != true,e.digest_paused==true,e.note?.isEmpty != false,
                  e.kind=="deps" || (e.kind=="duplicate" && e.keep_path?.isEmpty==false) else{return nil}
        }
        let remaining=e.pendingBites
        guard !remaining.isEmpty else { return nil }
        sourceID = e.id
        dish = e.dish
        title = e.title
        reason = e.reason
        bytes = e.bytes
        paths = remaining.map(\.orig)
        locations = remaining.map(\.stored)
        staged = true
    }

    // Never digest a different candidate or a partially moved selection.
    static func confirmedEntries(_ items: [ReviewItem], moved: [StomachEntry]) -> [String] {
        let fresh=items.filter{!$0.staged}
        var ids=items.filter(\.staged).map(\.sourceID)
        guard !items.isEmpty,Set(items.map(\.id)).count==items.count,fresh.count==moved.count,
              Set(moved.map(\.candidate_id))==Set(fresh.map(\.sourceID)) else{return []}
        let index=Dictionary(uniqueKeysWithValues:fresh.map{($0.sourceID,$0)})
        for entry in moved {
            guard validID(entry.id),entry.state=="in_stomach",entry.manual_blocked != true,
                  entry.held != true,entry.note?.isEmpty != false,let item=index[entry.candidate_id],
                  item.bytes==entry.bytes,entry.pendingBites.map(\.orig)==item.paths else{return []}
            ids.append(entry.id)
        }
        return Set(ids).count==items.count ? ids:[]
    }
}

extension DigestResult {
    func outcome(_ ids:[String])->AgentWork.Phase {
        let done=digested ?? [],all=Set(ids),removed=Set(done.map(\.id))
        guard bytes>=0,!all.isEmpty,ids.count==all.count,removed.count==done.count,removed.isSubset(of:all),
              done.allSatisfy({$0.state=="digested" && $0.pendingBites.isEmpty}),
              (errors ?? []).allSatisfy({all.contains($0.id) && !removed.contains($0.id)}) else{return .unknown}
        if removed==all {return .reported}
        if !done.isEmpty || bytes>0 {return .partial}
        return all==Set((errors ?? []).map(\.id)) ? .preserved:.unknown
    }
}

extension AppModel {
    var reviewItems: [ReviewItem] {
        let items = candidates.compactMap(ReviewItem.init) + (stomachReady ? stomach.compactMap(ReviewItem.init) : [])
        return items.sorted { $0.bytes > $1.bytes }
    }

    func digestNow(_ entry:StomachEntry) {
        guard let item=ReviewItem(entry,individual:true) else{return}
        remove([item],individual:entry)
    }
    func confirmReview(){
        remove(reviewItems.filter{reviewPicks.contains($0.id)},individual:nil)
    }

    // Single-item and batch removal share one authority. Staging is not
    // permission to delete a changed, partial or expanded batch.
    private func remove(_ items:[ReviewItem],individual:StomachEntry?) {
        guard canAct,!items.isEmpty else{return}
        let paths=items.flatMap(\.paths)
        guard !objectives.denyFiles(paths) else{return alert("本轮保留","没有删除任何文件。")}
        let revision=objectives.revision
        let originals=stomach.filter{e in items.contains{$0.staged && $0.sourceID==e.id}}
        let fresh=items.filter{!$0.staged}.map(\.sourceID)
        func allowed()->Bool{
            revision==objectives.revision && !objectives.denyFiles(paths) &&
                (originals.isEmpty || stomachReady && Set(originals).isSubset(of:stomach))
        }
        let target=AgentSubject(.cleanup,.clear,items)
        agent.execute(target,valid:{
            guard self.canAct,allowed() else{return false}
            if let individual {return self.stomachReady && self.stomach.contains(individual)}
            return self.reviewPicks==Set(items.map(\.id)) && Set(self.reviewItems.filter{self.reviewPicks.contains($0.id)})==Set(items)
        },confirm:{
            let size=Fmt.bytes(items.reduce(0){GoalMath.add($0,$1.bytes)})
            let title=individual.map{"永久删除「\($0.title)」？"} ?? "永久删除所选 \(items.count) 项，共 \(size)？"
            let box=NSAlert(review:title,cancel:individual==nil ? "取消":"再等等",action:"永久删除",risk:.destructive)
            if let e=individual {
                let advice=spaceReview?.stored.first{$0.entry_id==e.id}?.reason ?? e.reviewAdvice
                box.informativeText=advice+"\n\n会永久删除 \(paths.count) 项，共 "+size+"，无法撤回。"
            }else{box.informativeText="删除后无法撤回。请核对下列原始路径，目录包含其中的全部内容。"}
            let lines=items.map{item in
                (individual==nil ? item.title+" · "+Fmt.bytes(item.bytes)+"\n":"")+item.paths.joined(separator:"\n")
            }
            box.showOriginals(lines,height:min(270,CGFloat(paths.count)*80))
            return box.confirmed(activate:true)
        }){work in
            working=true
            if individual==nil {reviewPicks=[]}
            func finish(_ phase:AgentWork.Phase,_ title:String,_ detail:String=""){
                self.agent.record(work,phase)
                if let reading=DiskReading.current(){self.diskPulse.record(reading)}
                self.working=false
                self.cleanupNotice=title
                self.refreshAll()
                if detail.isEmpty {self.pet?.say(title)}else{self.alert(title,detail)}
            }
            func release(_ moved:[StomachEntry]) {
                let ids=ReviewItem.confirmedEntries(items,moved:moved)
                guard !ids.isEmpty,self.agent.current(work),allowed() else {
                    return finish(.preserved,"已停止删除","选项、文件或授权已变化。已暂存的文件可以从「胃里与恢复」放回。")
                }
                ForageCLI.shared.digestNow(ids:ids){result in
                    guard case .success(let d)=result,d.outcome(ids) != .unknown else{
                        return finish(.unknown,"删除结果未确认","请先核对暂存记录和文件状态。")
                    }
                    if d.bytes>0 {self.lastDigest=d}
                    self.pet?.digestedDishes((d.digested ?? []).prefix(3).map(\.dish))
                    let errors=d.errors ?? []
                    let title=SpaceSteps.removalNotice(bytes:d.bytes,change:d.free_change,errors:errors.count)
                    let detail=errors.map{"· \($0.path ?? $0.title)：\($0.why)"}.joined(separator:"\n")
                    finish(d.outcome(ids),title,!detail.isEmpty ? detail:individual==nil ? "已删除 \(d.digested?.count ?? 0) 项。":"")
                }
            }
            if fresh.isEmpty {return release([])}
            ForageCLI.shared.eat(ids:fresh){result in
                if case .success(let batch)=result,(batch.skipped ?? []).isEmpty {release(batch.eaten ?? [])}
                else{finish(.unknown,"暂存未完成，已停止删除","请检查暂存记录。")}
            }
        }
    }
}
