import Foundation

struct ArchiveBridge {
    let agent:ResourceAgent
    let scope:ArchiveScope
    let projects:[ArchiveHint]
    let begin:()->Bool
    let end:(Bool)->Void
    let allowed:(String)->Bool
    var diskTarget:Int64?

    static func stamps()->[ArchiveID?]{
        let base=NSHomeDirectory()+"/.dustkeeper-pet/"
        return ["config.json","preferences.json","personal-holds-v1.json","track-recovery","stomach/ledger.json","object-recovery"].map{try? ArchiveID.read(base+$0)}
    }

    // No scans, paths, task records, account information or ledger reads in chat.
    static func summary(_ desk:PersonalDesk)->String {
        let leads=projects(home:NSHomeDirectory(),tasks:nil,desk:desk)
        guard let first=leads.first else{return "当前没有可用的项目线索。可在本机查找或选择项目，上传和移除均需另行确认。"}
        let limited=[desk.big?.limited,desk.versions.report?.limited].contains(true)
        return "已有 \(leads.count) 个目录线索，最大一项约 \(Fmt.bytes(first.bytes))。"+(limited ? "检查范围有限。":"")+"尚未核实归档范围或可释放量。上传和移除均需本机确认。"
    }

    // These are navigation choices, never action ids. The user still chooses
    // the projects locally and receives a new ticket after the file scan.
    static func offers(_ model:AppModel)->[AgentSuggestion]{
        func eligible(_ m:AppModel)->Bool{
            m.personal.canEdit && m.personal.selected.isEmpty && !m.objectives.pausesUnattended &&
            !m.manualReviewOutsideCare && m.batchJudgment==nil && m.care.picks.isEmpty &&
            !m.reviewingCoachChoices && m.coachResume==nil && (!m.personal.presenting || m.archiveDesk?.step == .pick)
        }
        func multiple(_ m:AppModel)->Bool{
            let home=NSHomeDirectory()
            let active=m.personal.presenting ? m.archiveDesk:nil
            let leads=active?.hints ?? ArchiveHint.merge(projects(home:home,tasks:nil,desk:m.personal),home:home)
            let held=m.protectedPaths+(active?.bridge.scope.forbidden ?? [])
            return leads.lazy.filter{row in
                !row.hold && !held.contains{ArchiveFS.intersects($0,row.path)}
            }.prefix(2).count>1
        }
        guard model.canAct,eligible(model) else{return []}
        return (multiple(model) ? [false,true]:[false]).map{batch in
            let label=batch ? "在本机挑选多个项目，核对各自的核心文件":"在本机选择一个项目，核对文件和 Git 历史"
            return AgentSuggestion(model,AgentSubject(.archive,.archive,UUID()),local:label,
                summary:label+"，未选择文件，不会上传或移除",eligible:{eligible($0) && (!batch || multiple($0))}){m,work in
                guard let desk=m.archiveDesk,desk.bridge.agent===m.agent,!desk.busy,desk.step == .pick,
                      work.phase == .preview,m.agent.current(work),eligible(m) else{return}
                m.recommendation=nil
                if batch{desk.back(.browse)}else{desk.chooseProject()}
            }
        }
    }

    static func projects(home:String,tasks:TaskInventory?,desk:PersonalDesk)->[ArchiveHint] {
        var leads=tasks?.rows.map{ArchiveHint.task($0,home:home)} ?? []
        for (root,rows) in Dictionary(grouping:desk.versions.report?.families ?? [],by:\.root){
            leads.append(.init(path:home+"/"+root,bytes:rows.reduce(0){GoalMath.add($0,$1.total)}))
        }
        for (root,rows) in Dictionary(grouping:desk.big?.rows ?? [],by:\.folder){
            leads.append(.init(path:home+"/"+root,bytes:rows.reduce(0){GoalMath.add($0,$1.bytes)}))
        }
        return ArchiveHint.merge(leads,home:home,independent:false)
    }
}
