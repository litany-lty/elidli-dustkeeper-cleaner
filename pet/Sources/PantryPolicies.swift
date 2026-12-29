import SwiftUI

struct PantryPolicies:View {
    @ObservedObject var model:AppModel
    let watch:()->Void
    let restore:()->Void
    @ObservedObject private var protection:GoalWorkspace
    init(model:AppModel,watch:@escaping()->Void,restore:@escaping()->Void){
        self.model=model;self.protection=model.objectives;self.watch=watch;self.restore=restore
    }
    @State private var check=false
    @State private var advanced=false
    @State private var showAssistant = false
    @Environment(\.colorScheme) private var scheme
    private var s:PetStatus? { model.status }
    private var ink:Color {scheme == .dark ? .mint : Color(red:0.02,green:0.38,blue:0.43)}

    private func setting(_ title:String,_ note:String,_ art:WhaleDish,_ on:Bool,_ available:Bool=true,action:@escaping ()->Void) -> some View {
        HStack(spacing:14) {
            FoodPlate(dish:art,size:43)
            ReviewLabel(Text(title).font(.headline),
                Text(note).reviewExplanation())
            Spacer(minLength:14)
            Toggle(title,isOn:Binding(get:{on},set:{ requested in if requested != on {action()} }))
                .toggleStyle(.switch).labelsHidden()
                .disabled(s==nil || !available || (!on && !model.canAct))
        }.padding(.vertical,9)
    }

    private var web:Bool {s?.web_observation != nil || s?.web_observation_blocked == true}
    private var updates:Bool {s?.update_observation?.finished == false || s?.update_observation_blocked == true}
    private var archives:Bool {s?.archives?.until != nil}
    private var policies:[CleanupPolicy] { [.renewable,.daily,.web,.profiles,.sorting,.archives,.pressure] }
    private var active:[CleanupPolicy] { policies.filter { s?.isEnabled($0) == true } }
    private var coverage:CleanupCoverage? { s.map(CleanupCoverage.init) }
    private func row(_ policy:CleanupPolicy) -> some View {
        let on = s?.isEnabled(policy) == true
        let hours = s?.snack_digest_hours ?? 24
        return Group {
            switch policy {
            case .daily:
                setting(policy.label,"仅 Go 编译缓存。先移入胃里，\(hours) 小时后复核，符合条件就永久删除。",.cookie,on){model.toggleCleanup(policy)}
            case .pressure:
                setting(policy.label,"空间低于 5% 或 10 GiB，可能立即永久删除核验过的 " + (s?.auto_snacks == true ? "Python 和 Cycles 缓存。" : "Go、Python 和 Cycles 缓存。"),.latte,on){model.toggleCleanup(policy)}
            case .sorting:
                setting(policy.label,"闲置满 90 天的下载包可移入胃里。再等 30 天，原位有相同副本才永久删除暂存件。",.popcorn,on){model.toggleCleanup(policy)}
            case .archives:
                setting(policy.label,coverage?.archiveNote ?? "正在核对每组授权。",.cookie,on,!archives || on){model.toggleCleanup(policy)}
            case .profiles:
                let note = web ? "网页缓存目前只观察，自动删除已暂停。" : "应用里的 JavaScript 编译缓存。闲置 30 天再观察 7 天，复核后永久删除。"
                setting(policy.label, note + (on ? (s?.profile_scripts_watch?.line ?? "") : ""), .cookie,on,!web || on){ model.toggleCleanup(policy) }
            case .web:
                setting(policy.label,web ? (s?.web_observation_blocked == true ? "观察记录异常，已暂停自动清理。请到「观察与提醒」停止观察。" : "目前只观察。请先到「观察与提醒」停止观察。") :
                        "闲置 30 天后再观察 7 天。只永久删除核验过的网页和脚本缓存。",.jelly,on,!web || on){model.toggleCleanup(policy)}
            case .renewable:
                setting(policy.label,"闲置至少 7 天，隔天复核后永久删除。原始渲染帧、成片和浏览器缓存留在原处。",.brownie,on){model.toggleCleanup(policy)}
            }
        }
    }

    private func section(_ title:String, _ policies:[CleanupPolicy]) -> some View {
        VStack(alignment:.leading,spacing:0) {
            Text(title).font(.system(size:13,weight:.semibold)).foregroundStyle(ink).padding(.top,13).padding(.bottom,2)
            ForEach(policies,id:\.self) { policy in
                row(policy)
                if policy != policies.last { Divider().padding(.leading,57) }
            }
        }
    }
    private var observe:some View {
        VStack(alignment:.leading, spacing:0) {
            Text(SpaceSteps.observation(coverage?.authorized.count,paused:pauseReason != nil)).fixedSize(horizontal:false,vertical:true)
                .reviewNote().padding(.top,14).padding(.bottom,4)
            Group {
                setting("空间偏低时提醒","只检查并准备方案。",.rice,model.careWatching) {
                    watch()
                    model.objectWillChange.send()
                }
                setting("旧更新包",s?.update_observation_blocked == true ? "记录异常，先停止这轮观察。" : "核对替代版本，观察 30 天。",.taiyaki,updates,model.canAct){model.toggleUpdateObservation()}
                setting("记录网页缓存变化",s?.web_observation_blocked == true ? "记录异常，先停止这轮观察。" : (s?.auto_web == true || s?.auto_profile_scripts == true) && !web ? "请先停用网页和应用脚本缓存的自动清理。" : "只观察 30 天。",.jelly,web,model.canAct && (web || (s?.auto_web != true && s?.auto_profile_scripts != true))){model.toggleWebObservation()}
                setting("记录旧暂存变化",s?.auto_archives == true ? "改为只观察须先关闭旧暂存开关。关闭会清除逐组授权。" : "只观察 30 天。",.brownie,archives,model.canAct && s?.auto_archives != true){model.toggleArchiveWatch()}
            }
        }
    }
    private var pauseReason:String?{
        guard let coverage,!coverage.authorized.isEmpty,model.holdBackgroundFiles else{return nil}
        if protection.pausesUnattended{return "本轮暂停处理文件。保留结束后，已授权的规则可继续运行。"}
        return "正在核对文件，先暂停后台清理。原来的授权没有改变。"
    }
    private var observationTitle:String {
        let count=[model.careWatching,updates,web,archives].filter{$0}.count
        let issue=s?.update_observation_blocked == true || s?.web_observation_blocked == true
        return "观察与提醒" + (s == nil ? "" : issue ? " · 请核对" : count>0 ? " · 已开 \(count) 项" : "")
    }
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:14) {
                PetPortrait(pose:active.isEmpty ? "wave" : "sweep",animated:true).frame(width:78,height:78)
                VStack(alignment:.leading,spacing:5) {
                    Text(pauseReason != nil ? "后台清理已暂停":coverage?.title ?? "正在核对设置")
                        .font(.system(size:20,weight:.bold))
                    Text(pauseReason ?? coverage?.subtitle ?? "还无法确认是否会自动删除。").fixedSize(horizontal:false,vertical:true)
                        .reviewNote()
                }
                Spacer(minLength:0)
                if s == nil || !active.isEmpty {
                    Button { _ = model.pauseAllCleanup() } label: {
                        Label("关闭并撤销授权",systemImage:"stop.fill")
                    }.buttonStyle(.borderedProminent).controlSize(.large).fixedSize()
                     .help("清空勾选并撤销自动清理和逐组授权。只读观察与提醒保留。")
                }
            }.padding(.horizontal,22).padding(.vertical,5).background(ink.opacity(0.07))
            Divider()
            if let notice=model.safetyNotice {
                Text(notice).font(.callout).foregroundStyle(ink).frame(maxWidth:.infinity,alignment:.leading)
                    .padding(.horizontal,24).padding(.vertical,9)
                Divider()
            }
            Picker("查看设置", selection: $check) {
                Text("自动清理规则").tag(false)
                Text(observationTitle).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.large)
            .padding(.horizontal,24).padding(.top,12).padding(.bottom,4)
            ScrollView {
                VStack(alignment:.leading,spacing:0) {
                    if check {
                        observe
                    } else {
                        if active.contains(.daily) && (active.contains(.pressure) || active.contains(.renewable)) {
                            Text("Go 缓存优先暂存。即使空间不足，也会保留完整的恢复时间。")
                                .font(.callout).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true).padding(.top,10)
                        }
                        if !active.isEmpty {
                            section("已开启",active)
                            Divider()
                        }
                        if s == nil {
                            Button("重新读取设置") { model.refreshStatus() }.padding(.vertical,18)
                        } else if active.count < policies.count {
                            if !active.contains(.renewable) {
                                section("常用", [.renewable])
                                Divider()
                            }
                            let rest = policies.filter{ !active.contains($0) && $0 != .renewable }
                            if !rest.isEmpty {
                                DisclosureGroup("其他可选项（\(rest.count)）", isExpanded: $advanced) {
                                    ForEach(rest,id:\.self) { policy in row(policy) }
                                }.padding(.vertical,14)
                            }
                        }
                    }
                }.id(check).padding(.horizontal,24).padding(.bottom,12)
            }
            .id(check)
            Divider()
            ReviewRow(Button("保护文件或文件夹…") {model.onOpenProtection?()}.buttonStyle(.link)) {
                Button("AI 协作…") { showAssistant = true }.buttonStyle(.link)
                    .sheet(isPresented:$showAssistant) { AssistantSetup { showAssistant=false } }
                Button("胃里与恢复…",action:restore).controlSize(.large)
            }.padding(.horizontal,24).frame(height:56)
        }.tint(ink).frame(minWidth:555,idealWidth:610,minHeight:490,idealHeight:575)
    }
}

extension CleanupPolicy {
    var shortTitle:String { wording.shortTitle }
    var label:String { wording.label }
    private var wording:(shortTitle:String, label:String){
        switch self {
        case .daily: return ("Go 暂存", "Go 缓存先暂存")
        case .pressure: return ("低空间删除", "空间不足时直接删除")
        case .sorting: return ("下载包暂存", "下载包先暂存")
        case .renewable: return ("闲置缓存", "闲置的编译与渲染缓存")
        case .profiles: return ("应用脚本", "应用脚本缓存")
        case .web: return ("网页缓存", "应用网页缓存")
        case .archives: return ("旧暂存", "旧暂存缓存需逐组同意")
        }
    }
}

extension PetStatus {
    func isEnabled(_ policy:CleanupPolicy) -> Bool {
        switch policy {
        case .daily:return auto_snacks
        case .pressure:return auto_relief == true
        case .sorting:return auto_sort == true
        case .profiles:return auto_profile_scripts == true
        case .web:return auto_web == true
        case .archives:return auto_archives == true
        case .renewable:return auto_renewable == true
        }
    }

    var permissionSummary:String { CleanupCoverage(self).summary }
}

/// The archives switch permits asking about individual groups. It is never
/// a group grant. Derive both the panel and chat from the same status snapshot.
struct CleanupCoverage {
    private let status:PetStatus
    let switches:[CleanupPolicy]
    let authorized:[CleanupPolicy]
    let approved:Int?
    init(_ s:PetStatus) {
        status=s
        let enabled=CleanupPolicy.allCases.filter(s.isEnabled)
        switches=enabled
        let verified=s.stomach.archive_approved.flatMap { n in
            s.stomach.unavailable != true && n>=0 && n<=s.stomach.count ? n:nil
        }
        approved=verified
        authorized=enabled.filter { $0 != .archives || (verified ?? 0)>0 }
    }
    private var archivesPending:Bool { switches.contains(.archives) && approved==nil }
    var title:String {
        if switches.isEmpty {return "自动清理已关闭"}
        if archivesPending {return "旧暂存授权待核实"}
        if authorized.isEmpty {return "尚未授权自动清理"}
        return "已授权 \(authorized.count) 类自动清理"
    }
    private var archiveState:String {
        guard let n=approved else{return "旧暂存授权组数待核实"}
        return n==0 ? "旧暂存未授权任何组，全部保留":"旧暂存仅授权 \(n) 组"
    }
    var archiveNote:String {
        if switches.contains(.archives) {
            guard let n=approved else{return archiveState+"。请到「胃里与恢复」核对。"}
            if n==0{return archiveState+"。可在「胃里与恢复」逐组选择。"}
            return archiveState+"。观察至少 7 天或 14 天，复核后永久删除符合条件的缓存。关闭会清除逐组授权。"
        }
        if status.archives?.until != nil{return "目前只观察。先在下方停止观察，才能逐组授权。"}
        return "打开后仍要逐组同意。不会自动接管已有暂存。"
    }
    var subtitle:String {
        if switches.isEmpty{return "只有你同意后，才会自动处理文件。"}
        if archivesPending{return "其他已授权 \(authorized.count) 类。请到「胃里与恢复」核对旧暂存。"}
        if authorized.isEmpty{return archiveState+"。"}
        let names=authorized.map(\.shortTitle).joined(separator:"、")
        let scope=switches.contains(.archives) && approved==0 ? "。旧暂存全部保留":""
        return names+scope+"。永久删除无法撤回。"
    }
    private func description(_ policy:CleanupPolicy)->String {
        if policy == .archives {return archiveState}
        if policy == .web || policy == .profiles {
            if status.web_observation_blocked == true {return "网页缓存已授权，观察异常已暂停"}
            if status.web_observation != nil {return "网页缓存已授权，目前只观察"}
        }
        return policy.label
    }
    var summary:String {
        if switches.isEmpty{return "自动清理全部关闭。扫描只列清单，不会自动移动或删除文件。"}
        let list=switches.map(description).joined(separator:"、")
        return title+"。"+list+"。可以说「暂停自动清理」。"
    }
    var renewableReply:String {
        let rule="只处理指定的可再生缓存。至少闲置 7 天，隔 24 小时以上再次核对。"
        let last=status.renewal?.summary ?? "还没开始首轮观察"
        var text=switches.contains(.renewable) ? "闲置自动清理已开。\(last)。\(rule)" : "闲置自动清理已关。"
        let others=switches.filter{$0 != .renewable}
        if others.isEmpty{return text+"其他自动策略均已关闭。"}
        for policy in others {
            switch policy{
            case .sorting:text+="下载包托管已开，暂存满 30 天且原位有相同副本才会永久删除。"
            case .archives:text+=archiveState+"。"
            case .web where status.web_observation_blocked == true || status.web_observation != nil,
                 .profiles where status.web_observation_blocked == true || status.web_observation != nil:text+=description(policy)+"。"
            default:text+=description(policy)+"已开。"
            }
        }
        return text
    }
}
