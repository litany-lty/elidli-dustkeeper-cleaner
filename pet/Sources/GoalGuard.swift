import AppKit
import Foundation

/// The tiny order is never a command-line argument or a saved file. The
/// desktop owns the write end. Closing it also cancels a queued request.
final class GuardChannel {
    let order:GuardOrder
    private let pipe=Pipe()
    private let lock=NSLock()
    private var started=false,closed=false
    init(_ order:GuardOrder){self.order=order}
    func start(_ process:Process)throws{
        lock.lock()
        defer{lock.unlock()}
        guard !closed,!started else{throw CancellationError()}
        var data=try JSONEncoder().encode(order)
        data.append(10)
        guard data.count<512 else{throw CancellationError()}
        started=true
        try pipe.fileHandleForWriting.write(contentsOf:data)
        process.standardInput=pipe
        try process.run()
    }
    func close(){
        lock.lock()
        defer{lock.unlock()}
        guard !closed else{return}
        closed=true
        try? pipe.fileHandleForWriting.close()
    }
    deinit{close()}
}

extension AppModel {
    var releaseOwnIdleAudio:Bool{
        guard let g=objectives.goal,!g.waitForWork,!objectives.protectServices,
              !objectives.editing,case .short=objectives.status else{return false}
        return true
    }
    // A guided cleanup must never displace another window's working set.
    var manualReviewOutsideCare:Bool {
        objectives.editing || objectives.review || objectives.thinking || objectives.scanningBoth ||
        objectives.scope != nil || objectives.older || !objectives.selected.isEmpty ||
        !reviewPicks.isEmpty || !goalMode.selection.isEmpty || !selected.isEmpty || !disk.picks.isEmpty
    }
    var holdBackgroundFiles:Bool{
        personal.presenting || !personal.selected.isEmpty || personal.applying || batchJudgment != nil || objectives.pausesUnattended || manualReviewOutsideCare || !care.picks.isEmpty || reviewingCoachChoices
    }
    var keepBlocked:String?{
        if objectives.pausesUnattended {return "已暂停文件处理或有本轮保留项。"}
        if objectives.stage {return "正在使用阶段目标，已暂停自动守护。"}
        if batchJudgment != nil || manualReviewOutsideCare || !care.picks.isEmpty || reviewingCoachChoices {
            return "正有手动筛选、勾选或核对，先保留。"
        }
        if !canAct || !stomachReady || guardChannel != nil{return "等待当前操作和暂存核对完成。"}
        return nil
    }
    var renewableKey:String? {
        guard status?.auto_renewable==true,GoalKeeper.validEpoch(status?.renewal_epoch) else{return nil}
        return status?.renewal_epoch
    }
    func waterline(now:Date=Date())->GoalWaterline?{
        guard let g=goalMode.session else{return nil}
        return GoalWaterline(diskPulse.timeline,goal:g,now:now,since:keeper.observationStart)
    }
    func stopKeeper(_ reason:String="已停止自动守护，保留余量监测。"){
        guard keeper.enabled || keeper.running || guardChannel != nil else{return}
        guardChannel?.close()
        keeper.revoke(reason)
    }

    func confirmKeeper(){
        guard keepBlocked==nil,let key=renewableKey,let goal=goalMode.session,let b=waterline(),!keeper.enabled else{return}
        let ask = NSAlert(review: "允许本轮自动守护磁盘余量？",
            action: "开启本轮自动守护", risk: .destructive)
        ask.informativeText="目标 "+GoalMath.gib(b.floor)+"。低于目标或预计约两分钟内会跌破时，鲸鱼娘会按需永久删除已经授权且复核通过的闲置可再生缓存。不会再逐项询问，无法撤销。缓存可能需要重新生成。\n\n仅限至少 7 天未用、已间隔 24 小时核实的指定编译缓存。最多提前 1 GiB 启动，补到目标以上最多 2 GiB 就停止。每次最多处理 2 GiB，本轮累计最多 8 GiB。不处理作品和原有暂存，不关闭应用或进程。\n\n关闭面板后仍守护。更改目标、撤回授权、退出鲸鱼娘或目标过期即停。其他已开启的清理规则独立运行。"
        agent.execute(AgentSubject(.policies,.arm,[key,String(goal.target)]),valid:{
            self.keepBlocked==nil && key==self.renewableKey && goal==self.goalMode.session && !self.keeper.enabled
        },confirm:{ask.confirmed()}){work in
            guard let r=DiskReading.current(),keeper.start(goal,epoch:key,reading:r,now:Date()) else{
                objectives.notice="本轮状态已变化，未开启自动守护。请重新核对。"
                return agent.record(work,.preserved)
            }
            diskPulse.record(r)
            objectives.notice=nil
            agent.record(work,keeper.enabled && keeper.epoch==key ? .verified:.unknown)
        }
    }

    /// Only the existing background sampling loop may initiate a pass.
    /// Opening, scrubbing, chatting, and remeasuring are always read-only.
    func watchGoal(_ disk:DiskReading){
        let now=Date()
        guard let goal=goalMode.session,!goal.incremental,let band=waterline(now:now),
              disk.volume==goal.volume,disk.date==diskPulse.current?.date else{
            stopKeeper("读数、数据卷或目标已变化，自动守护已停止。")
            return
        }
        if keeper.running {
            if objectives.pausesUnattended || objectives.stage || keeper.goal != goal || keeper.epoch != renewableKey {
                stopKeeper("本轮选择或授权已变，已请求停止。")
            }
            return
        }
        if !objectives.editing,!objectives.stage,canAct,!objectives.scanningBoth,
           let text=keeper.alert(band,at:now){pet?.mention(text)}
        guard keeper.enabled else{return}
        if objectives.pausesUnattended || objectives.stage{stopKeeper("已保留文件或切换阶段，自动守护已停止。");return}
        let allowed=keepBlocked==nil && !guardSettingsOpen && NSApp.modalWindow==nil
        guard let order=keeper.request(band,goal:goal,epoch:renewableKey,at:now,
                                      uptime:ProcessInfo.processInfo.systemUptime,allowed:allowed) else{return}
        let channel=GuardChannel(order)
        guardChannel=channel
        ForageCLI.shared.maintainGoal(channel){[weak self] outcome in
            guard let self,self.guardChannel === channel else{return}
            self.guardChannel=nil
            let answer=try? outcome.get()
            let updated=DiskReading.current()
            self.keeper.finish(order,result:answer,at:Date())
            if let updated{self.diskPulse.record(updated)}
            if let answer,answer.valid(order),answer.bytes>0 {
                self.resources.trace(.policy,amount:answer.bytes,before:answer.before,after:answer.after,start:disk)
            }
            if answer==nil || (answer?.bytes ?? 0)>0 || (answer?.skipped ?? 0)>0 || answer?.reason=="changed" {
                self.care.plan=nil;self.goalMode.plan=nil;self.disk=DiskInspection()
                self.objectives.clearUsage();self.objectives.invalidate()
                self.spaceReview=nil
                self.refreshAll()
            }else{self.refreshStatus()}
            self.objectives.sample(updated,model:self,force:true)
            self.onChange?()
        }
    }
}
