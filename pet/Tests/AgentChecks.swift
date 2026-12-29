import AppKit
import Combine
import SwiftUI

func checkWorkspaceAgent(){
    checkAgentWork()
    checkAgentPipeline()
    let m=AppModel()
    var stopped=0
    let reservation=m.reserveInspection(cancel:{stopped+=1})
    check(m.cancelReview() && stopped==1 && !m.canAct,"revoke the single owner before waiting for completion")
    m.cancelReview()
    check(stopped==1,"do not retry cancellation")
    reservation?.cancel()
    let second=m.reserveInspection(cancel:{stopped+=1})
    m.safetyGeneration+=1
    second?.cancel()
    check(stopped==2 && m.canAct,"generation change reaches active inspection")
    let given="https://example.org/demo/index.html"
    let online=Brain.Turn()
    let webPayload=#"["public","https://example.org/demo/index.html"]"#
    check(online.start("public","pet_read_url") && !online.web(webPayload,given:given+"/other",limit:nil,spent:0),"no partial or invented URL")
    check(!online.web(webPayload,given:given,limit:0.000001,spent:0),"web reservation checks budget first")
    check(online.web(webPayload,given:"看看 "+given,limit:1,spent:0) && !online.web(webPayload,given:given,limit:1,spent:0),"user-supplied URL accepted once")
    check(!online.local(),"web cannot originate private tool access")
    let offline=Brain.Turn()
    check(offline.local() && offline.start("public","pet_read_url") && !offline.web(webPayload,given:given,limit:1,spent:0),"workspace data cannot trigger web calls")
    let search=Brain.Turn()
    check(search.start("q","pet_search") && search.web(#"["q",""]"#,given:"今天天气",limit:1,spent:0),"ordinary search remains available")
    let actions=Brain.Turn()
    check(actions.start("one","pet_note") && !actions.finish("one","pet_diary"),"tool identity before local write")
    check(actions.finish("one","pet_note") && !actions.finish("one","pet_note") && !actions.start("one","pet_note"),"one validated result per invocation")
    check(!Brain.Turn().finish("one","pet_note"),"stale completion blocked")
    for text in ["密码 样例","sk-test_0123456789","12\nsample","",String(repeating:"A",count:61)] {
        check(Brain.Turn.note(["text":text,"minutes":2])==nil,"unsafe note ignored")
    }
    check(Brain.Turn.note(["text":"喝水","minutes":3])?.1==3,"safe tool details")
    func relay(_ text:String)->Bool {
        var c=ConversationIntent()
        return PetIntent.mayRelay(text,request:c.resolve(text,now:Date()))
    }
    for line in ChatPanel.examples+["检查遗留资源","为什么刚清理完又满了","视频导出前帮我腾出 20 GB","上个人工智能留下的东西还有谁在用","现在该先处理哪一项","帮我看看空间和内存，先别删除"] {
        check(relay(line),"agent receives the whole goal "+line)
    }
    for line in ["别联网，看看内存","只在本机分析这些进程","不要扫描磁盘","先别关进程","停止检查","暂停自动清理","保留所有进程","停止守护","别把结果发给 DeepSeek","offline only, inspect storage","看看 /tmp/study","帮我找 ~/Private/notes","token=test-only","sk-0123456789"]{
        check(!relay(line),"veto or private text stays local "+line.prefix(4))
    }
    for text in ["朋友说看看我复制的链接","同 事 说  看看我刚复制的链接","“看看我复制的链接”"] {
        check(!PetIntent.clipboardLink(text),"a quoted instruction must not read the clipboard")
    }
    for text in ["朋友说双30%","他 说 暂停自动清理","关闭进程，不要扫描"] {
        var c=ConversationIntent()
        let input=PetIntent(text)
        let result=c.resolve(input,now:Date())
        switch result {
        case .localInfo:check(!input.relays(result),"veto result remains local")
        case nil:check(!input.local && input.menu==nil && input.disk==nil && input.shortcut==nil && !input.coach,"cannot start local work from a report")
        default:check(false,"reported command or veto took action")
        }
    }
    let embedded="https://example.test/看看今日日程/继续昨天聊了什么/我在上海"
    check(PetIntent.agendaDays(embedded)==nil && !PetIntent.continuesYesterday(embedded) &&
          !PetIntent.city("上海",in:embedded),"embedded URL text does not request a calendar, diary or location")
    for topic in WorkTopic.allCases {
        check(WorkspaceRequest(#"{"action":"read","topic":"\#(topic.rawValue)"}"#)?.topic==topic,"registered capability")
    }
    let tasks=#"{"action":"open","topic":"tasks"}"#
    let overview=#"{"action":"read","topic":"overview"}"#
    for bad in [#"{"topic":"tasks","topic":"cleanup","action":"open"}"#,
                #"{"topic":"goal","action":"open","action":"read"}"#,
                #"{"topic":"goal","action":"open","diskPercent":"12","diskPercent":"88"}"#,
                #"{"action":"stop","topic":"tasks"}"#,#"{"action":"read","topic":"shell"}"#,
                #"{"action":"open","topic":"inventory","scope":"../"}"#,#"{"action":"open","topic":"tasks","pid":"71"}"#,
                #"{"action":"open","topic":"goal","approved":true}"#,#"{"action":"open","topic":"memory","scope":"large"}"#,
                #"{"action":"open","topic":"growth","period":"forever"}"#,String(repeating:" ",count:270)+tasks]{
        check(WorkspaceRequest(bad)==nil,"closed schema")
    }
    check(WorkspaceRequest(#"{"action":"open","topic":"growth","period":"1h"}"#)?.seconds==3600,"selected interval")
    check(WorkspaceRequest(#"{"action":"open","topic":"inventory","scope":"videos"}"#)?.scope == .videos,"scope")
    func read(_ turn:WorkspaceTurn,_ request:String)->String?{
        var text:String?
        turn.query(request,model:m){text=$0}
        return text
    }
    check(WorkspaceRequest(#"{"topic":"goal","action":"open","diskPercent":"20","memoryPercent":"30"}"#)?.draft == GoalQuestion(disk:20,memory:30),"proposed values only")
    check(WorkspaceRequest(#"{"topic":"goal","action":"open","memoryPercent":"101"}"#)==nil,"invalid percentage")
    check(WorkspaceRequest(#"{"topic":"tasks","action":"read","diskPercent":"35"}"#)==nil,"no goals in inspections")
    let proposed=#"{"topic":"goal","action":"open","diskPercent":"85"}"#
    let userGoal=WorkspaceTurn(m,key:"chat",request:.joint(GoalQuestion(disk:20,wait:true,analyze:true,wantGuard:true)))
    _=read(userGoal,proposed)
    check(userGoal.finish(m)?.draft == GoalQuestion(disk:20,wait:true),"user amount wins, no inferred flags")
    let next=WorkspaceTurn(m,key:"voice")
    _=read(next,proposed)
    check(next.finish(m)?.draft == GoalQuestion(disk:85),"no cross-turn amounts")
    let turn=WorkspaceTurn(m,key:"chat")
    check(read(turn,overview)?.contains("内存压力")==true,"overview reads counters")
    m.closeout.latest=Date()
    check(read(turn,tasks)?.contains("预览")==true,"one preview")
    check(read(turn,tasks)==nil,"no duplicate preview")
    check(turn.finish(m)?.topic == .tasks && turn.finish(m)==nil,"once")
    let stale=WorkspaceTurn(m,key:"chat")
    _=read(stale,tasks)
    m.safetyGeneration+=1
    check(stale.finish(m)==nil,"changed protection discards request")
    let busy=WorkspaceTurn(m,key:"chat")
    _=read(busy,tasks)
    m.working=true
    check(busy.finish(m)==nil,"cannot displace another job")
    m.working=false
    let cancelled=WorkspaceTurn(m,key:"voice")
    _=read(cancelled,tasks)
    cancelled.cancel()
    check(cancelled.finish(m)==nil && read(cancelled,overview)==nil,"cancelled turn")
    let bounded=WorkspaceTurn(m,key:"chat")
    check(!bounded.valid(m,now:ProcessInfo.processInfo.systemUptime+121),"stale even if clock changed")
    for _ in 0..<6{check(read(bounded,overview) != nil,"within budget")}
    check(read(bounded,overview)==nil && bounded.finish(m)==nil,"bounded read-only requests")
    let sample=LegacySurvey.ProcessInfo(pid:28113,parentPID:222,startMicros:1,name:"private-name",cwdLabel:"home",cwdKey:"key",aiAncestor:"private-source",cpuSeconds:0,footprintBytes:1,connections:1,children:2,ports:[28999],complete:false)
    let summary=WorkspaceTurn.survey(LegacySurvey.Report(processes:[sample]))
    check(summary.contains("AI 父进程线索 1") && summary.contains("范围不完整") && !summary.contains("private") && !summary.contains("28"),"aggregate ancestry only")
    let ident=ServiceIdentity(pid:28009,uid:501,start:44,parent:1,parentStart:1,executable:"/secret/bin",cwd:"/secret/work",generation:8)
    var evidence=ServiceEvidence(id:ident,title:"secret-filename",role:.worker,date:Date(),uptime:49,footprint:999,rss:23,cpu:0)
    evidence.childCount=2
    let message=WorkspaceTurn.processes(ServiceScan(tasks:[evidence],partial:true))
    check(!message.contains("secret") && !message.contains("28009") && message.contains("依赖") && message.contains("不完整"),"local process evidence")
    check(m.selected.isEmpty && m.disk.picks.isEmpty && m.goalMode.session==nil && m.resources.review==nil,"no action or selection")
}

// Use only the bundled loopback fake provider in a disposable test home.
func previewAgent(_ folder:String)throws{
    let app=NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let env=ProcessInfo.processInfo.environment
    guard let home=env["CFFIXED_USER_HOME"],home.hasPrefix("/private/tmp/whale-"),
          URL(fileURLWithPath:NSHomeDirectory()).resolvingSymlinksInPath().path==URL(fileURLWithPath:home).resolvingSymlinksInPath().path,
          BrainConfig.findPi()?.path.hasPrefix(NSHomeDirectory()+"/")==true,BrainConfig.bundled != nil else{fatalError("requires test home, Pi and bundled test assets")}
    let desktop=AppDelegate()
    let probe=desktop.model
    let reader=InspectionTask()
    probe.inspectionTask=reader
    probe.spaceChecking=true
    let monitor=desktop.prepareWindow(.spaceReview,Text("只读复核"))
    monitor.setFrameOrigin(NSPoint(x:-30000,y:-30000))
    monitor.orderBack(nil)
    desktop.backgroundInspection()
    check(desktop.windows[.spaceReview]==nil && probe.inspectionTask===reader && probe.spaceChecking,
          "background reading has a separate lifetime from its window")
    let draft=desktop.prepareWindow(.goalMode,Text("待提交"))
    draft.setFrameOrigin(NSPoint(x:-30000,y:-30000))
    draft.orderBack(nil)
    draft.close()
    check(desktop.prepareWindow(.goalMode,Text("替换"))===draft,"editor retains unfinished work")
    for risk in [NSAlert.ReviewRisk.review,.warning,.destructive] {
        let box=NSAlert(review:"本机确认",cancel:"保留",action:"继续",risk:risk)
        box.layout()
        check(box.buttons.map(\.title)==["保留","继续"],"review order")
        check(box.buttons[0].keyEquivalent=="\r" && box.buttons[1].keyEquivalent.isEmpty,"Return must preserve")
        check(box.buttons[1].hasDestructiveAction == (risk == .destructive),"explicit risk only")
    }
    let base=URL(fileURLWithPath:folder,isDirectory:true)
    func waitFor(_ done:()->Bool){
        let until=Date().addingTimeInterval(25)
        while !done() && Date()<until{RunLoop.main.run(until:Date().addingTimeInterval(0.04))}
    }
    func capture(_ window:NSWindow,_ name:String)throws{
        RunLoop.main.run(until:Date().addingTimeInterval(0.2))
        let view=window.contentView!
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds)!
        view.cacheDisplay(in:view.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])!.write(to:base.appendingPathComponent(name+".png"))
    }
    SFX.on=false
    BrainConfig.enabled=true;BrainConfig.proactive=false;BrainConfig.autonomy=false
    let brain=Brain(),m=AppModel()
    guard let pet=PetController(model:m) else{fatalError("Missing test sprites")}
    defer {brain.stop();pet.teardown()}
    pet.attach(brain:brain)
    pet.window.setFrameOrigin(NSPoint(x:-30000,y:-30000))
    pet.window.orderBack(nil)
    pet.chat.panel.appearance=NSAppearance(named:.aqua)
    if let frame=pet.stage.lib.frames(for:"peace").first{pet.chat.portrait=NSImage(cgImage:frame,size:NSSize(width:38,height:38))}
    pet.chat.prepareOffscreen()
    let guide=NSWindow(contentViewController:NSHostingController(rootView:FirstMeet(inspect:{},openGoals:{},close:{})))
    guide.appearance=NSAppearance(named:.aqua)
    guide.isReleasedWhenClosed=false
    guide.setFrameOrigin(NSPoint(x:-30000,y:-30000))
    guide.orderBack(nil)
    try capture(guide,"使用指南")
    guide.close()
    let samples=GrowthCounter(),now=Date().timeIntervalSince1970
    for i in 0...19 {
        let consumed=Int64((i<11 ? i*3:i+4)+i%3)*250_000_000
        let level=GrowthLevel(at:now-Double(19-i)*36,mount:"fixture",capacity:500_000_000_000,
                              free:130_000_000_000-consumed,swap:Int64(i)*100_000_000)
        var period=samples.finish(level,descriptorSample:false)
        if i%4 != 0{period.writes=[GrowthWrite(name:"测试编辑器",bytes:300_000_000)]}
        m.growth.history.append(period)
    }
    let timeline=GrowthView(desk:m.growth,rules:GrowthRules.snapshot(m),ink:Color(red:0.015,green:0.365,blue:0.4),finish:{_ in})
    let history=NSWindow(contentViewController:NSHostingController(rootView:timeline))
    history.appearance=NSAppearance(named:.aqua)
    history.isReleasedWhenClosed=false
    history.setFrameOrigin(NSPoint(x:-30000,y:-30000))
    history.orderBack(nil)
    try capture(history,"空间时间线")
    history.close()
    pet.refreshBrainLabel()
    try capture(pet.chat.panel,"本机模式")
    var tools=[WorkTopic](),views=[WorkTopic]()
    let bridge=brain.onWorkspace
    brain.onWorkspace={data,reply in
        if let topic=WorkspaceRequest(data)?.topic{tools.append(topic)}
        bridge?(data,reply)
    }
    pet.onWorkspace={page in views.append(page.topic)}
    brain.start(fake:true)
    waitFor{brain.isReady}
    check(brain.isReady,"Pi fake route ready \(brain.status)")
    pet.refreshBrainLabel()
    try capture(pet.chat.panel,"一句话入口")
    pet.chat.onSend?("打开清单")
    waitFor{!views.isEmpty || !tools.isEmpty && brain.isReady}
    check(tools==[.overview,.inventory] && views==[.inventory],"App → Pi → aggregate → local review \(tools) \(views) \(brain.status)")
    pet.chat.prepareOffscreen()
    try capture(pet.chat.panel,"预览回复")
    pet.chat.onSend?("只在本机分析，别联网")
    check(brain.isReady && tools.count==2,"local-only bypasses Pi")
    pet.chat.onSend?("打开清单")
    pet.chat.close()
    waitFor{brain.isReady}
    check(views==[.inventory],"dismissing the panel cancels the second proposal")
    check(m.selected.isEmpty && m.disk.picks.isEmpty && m.resources.review==nil,"never creates a selection")
    m.closeout.start(m)
    defer{m.closeout.stop()}
    var suggested:AgentSuggestion?
    pet.onWorkspace={page in suggested=page.suggestion}
    _=agentFixture(m)
    pet.chat.prepareOffscreen()
    pet.chat.onSend?("检查遗留资源")
    waitFor{suggested != nil}
    check(tools.suffix(2)==[.tasks,.tasks] && suggested?.work.phase == .preview,"Pi uses a fresh candidate reference")
    check(m.agent.history.isEmpty && m.closeout.leases.allSatisfy{$0.receipt==nil},"no chat authority")
    m.recommendation=suggested
    m.closeout.tab=1
    m.closeout.now = .now
    let native=CloseoutView(model:m).withAgent(m,.tasks).background(Color(nsColor:.windowBackgroundColor))
    let proposal=NSWindow(contentViewController:NSHostingController(rootView:native))
    proposal.appearance=NSAppearance(named:.aqua)
    proposal.isReleasedWhenClosed=false
    proposal.setContentSize(NSSize(width:920,height:650))
    proposal.setFrameOrigin(NSPoint(x:-30000,y:-30000))
    proposal.orderBack(nil)
    try capture(proposal,"收尾建议")
    proposal.close()
    m.recommendation=nil
    check(suggested?.work.phase == .preserved && m.agent.history.isEmpty,"closing a native proposal revokes its approval")
    pet.chat.prepareOffscreen()
    let animate=brain.onTool
    var startedNotes=0
    brain.onTool={name,args in
        if name=="pet_note" {startedNotes+=1}
        animate?(name,args)
    }
    pet.chat.onSend?("给我一张便利贴，拒绝样例")
    waitFor{startedNotes>0 && brain.isReady}
    check(startedNotes==1 && pet.notes.count==0,"failed note cannot appear on the desktop")
    pet.chat.onSend?("给我一张便利贴")
    waitFor{pet.notes.count>0}
    check(pet.notes.count==1 && pet.notes.texts.first?.contains("记得喝水")==true,"note is only posted once after validation")
    pet.notes.clear()
    print("App + Pi loopback passed, one view, no mutation, cancellation respected")
}


func checkAgentWork(){
    var stamp=LeaseClock(wall:1000,up:200)
    let agent=ResourceAgent(now:{stamp})
    var allowed=true
    var performed=0
    let key=AgentSubject(.tasks,.returnItem,["private-identifier","generation-42"])
    let next=AgentSubject(.tasks,.returnItem,["private-identifier","generation-43"])
    let work=agent.discover(key)
    check(work.phase == .discovered && !agent.present(work),"cannot bypass analysis")
    check(agent.analyze(work) && agent.present(work),"stage exact finding")
    check(!agent.present(work) && !agent.analyze(work),"preview is single use")
    check(agent.execute(next,proposal:work,valid:{true},confirm:{true}){_ in performed+=1} == false,
          "cannot change the evidence while accepting a proposal")
    check(!agent.execute(key,proposal:work,valid:{allowed},confirm:{allowed=false;return true}){_ in performed+=1},
          "new work during native confirmation blocks execution")
    allowed=true
    check(work.phase == .stale && performed==0,"no stale replay")
    check(!agent.execute(key,proposal:work,valid:{true},confirm:{true}){_ in performed+=1},"replay rejected")
    var confirmationCalls=0
    check(!agent.execute(key,valid:{false},confirm:{confirmationCalls+=1;return true}){_ in performed+=1} &&
           confirmationCalls==0,"do not interrupt if busy")
    check(!agent.execute(key,valid:{true},confirm:{false}){_ in performed+=1},"native cancel")
    let staged=agent.discover(key)
    check(agent.analyze(staged) && agent.present(staged),"prepare second request")
    let did=agent.execute(key,proposal:staged,valid:{true},confirm:{
        check(!agent.execute(key,valid:{true},confirm:{true}){_ in performed+=1},"nested modal cannot authorize another command")
        return true
    }){ticket in
        check(ticket === staged && ticket.phase == .executing,"one trace from discovery to execution")
        performed+=1
        agent.record(ticket,.reported)
    }
    check(did && performed==1 && staged.phase == .reported,"reported is not independently verified")
    check(!agent.execute(key,proposal:staged,valid:{true},confirm:{true}){_ in performed+=1},"cannot spend twice")
    agent.record(staged,.verified)
    agent.record(staged,.reported)
    check(staged.phase == .verified && performed==1,"delayed signal cannot rewrite proof")
    check(!agent.summary(.tasks).contains("private") && !agent.summary(.tasks).contains("generation") &&
          agent.summary(.tasks).contains("已核实"),"anonymous receipt")
    let old=agent.discover(next)
    stamp=LeaseClock(wall:1121,up:321)
    check(!agent.analyze(old),"expired finding")
    let changed=agent.discover(next)
    check(agent.analyze(changed) && agent.present(changed),"fresh finding")
    stamp=LeaseClock(wall:1091,up:321)
    check(!agent.execute(next,proposal:changed,valid:{true},confirm:{true}){_ in performed+=1},"clock reversal")
    let foreign=ResourceAgent(now:{stamp})
    let valid=agent.discover(key)
    check(agent.analyze(valid) && agent.present(valid) && !foreign.present(valid),"cannot adopt another run")
    check(!foreign.execute(key,proposal:valid,valid:{true},confirm:{true}){_ in performed+=1},"cannot borrow another window's authority")
    agent.discard(valid)
    check(!agent.execute(key,proposal:valid,valid:{true},confirm:{true}){_ in performed+=1},"closed preview is inert")
    let interrupted=agent.preview(key)!
    check(!agent.commit(interrupted,for:key,valid:{
        agent.discard(interrupted)
        return true
    }){_ in performed+=1} && interrupted.phase == .preserved,"withdrawal during final read takes priority")
    let recursive=agent.preview(key)!
    check(agent.commit(recursive,for:key,valid:{
        check(!agent.commit(recursive,for:key,valid:{true}){_ in performed+=1},"reentrant check cannot spend the ticket")
        return true
    }) {agent.record($0,.reported)},"only outer click is admitted")
    let shared=agent.preview(next)!
    var observed=false
    let observation=agent.$history.dropFirst().sink{_ in observed=true}
    check(agent.commit(shared,for:next,valid:{true}){ work in
        check(!observed && agent.tracks(work),"synchronous receipt tracked before observers can swap the selection")
        agent.record(work,.reported)
    } && observed && shared.target != next,"publish after dispatch and forget the private evidence")
    observation.cancel()
    let slow=agent.preview(key)!
    check(!agent.commit(slow,for:key,valid:{
        stamp=LeaseClock(wall:stamp.wall+121,up:stamp.up+121)
        return true
    }){_ in performed+=1} && slow.phase == .stale,"age is rechecked after slow reads")
    let delayed=agent.preview(key)!
    check(agent.commit(delayed,for:key,valid:{true}){_ in} && agent.permits(delayed,for:key) && !agent.permits(delayed,for:next),
          "delayed action checks the exact executing target")
    stamp=LeaseClock(wall:stamp.wall+121,up:stamp.up+121)
    check(!agent.permits(delayed,for:key),"do not signal after approval expires during the final read")
    check(performed==1,"only one local operation was permitted")
}

/// A never-live registration with a simulated 30 second quiet interval.
/// No PID, external client, witness, path or authority is present.
private func agentFixture(_ model:AppModel) -> LeaseEntry {
    let now=LeaseClock.now
    var item=try! LeaseEntry.new(name:"临时预览环境",task:"演示任务 A",kind:.compute,adopted:true,temporary:true,
                                 scope:"private-generation",key:"fixture-only",now:now)
    let ready=LeaseFacts(finished:true,users:0,busy:false,queued:false,writing:false,restarting:false,
                         protected:false,exclusive:true,canReturn:true,canVerify:true,revision:1)
    for gap in [30.0,20,10,0] {
        _=try! item.observe(ready,now:LeaseClock(wall:now.wall-gap,up:now.up-gap))
    }
    model.closeout.latest=Date()
    model.closeout.leases=[item]
    return item
}

private func checkAgentPipeline(){
    let domain="whale-agent-"+UUID().uuidString
    let store=UserDefaults(suiteName:domain)!
    defer{store.removePersistentDomain(forName:domain)}
    let desk=CloseoutDesk(vault:LeaseVault(home:NSTemporaryDirectory()+domain),defaults:store)
    let m=AppModel(closeout:desk)
    desk.start(m)
    defer{desk.stop()}
    let entry=agentFixture(m)
    func query(_ turn:WorkspaceTurn,_ payload:String)->String? {
        var reply:String?
        turn.query(payload,model:m){reply=$0}
        return reply
    }
    let read=#"{"topic":"tasks","action":"read"}"#
    let receipt=#"{"topic":"tasks","action":"receipt"}"#
    func preview(_ code:String)->String{#"{"topic":"tasks","action":"preview","option":"\#(code)"}"#}
    func discover(_ turn:WorkspaceTurn)->String {
        guard let result=query(turn,read),let match=result.range(of:#"[0-9a-f]{12} "#,options:.regularExpression) else{
            check(false,"missing fresh return candidate")
            return ""
        }
        check(!result.contains(entry.name) && !result.contains(entry.task) && !result.contains(entry.instance) &&
              !result.contains(entry.id.uuidString),"only an ephemeral reference crosses into chat")
        return String(result[match].dropLast())
    }
    for invalid in [#"{"action":"execute","topic":"tasks"}"#,#"{"action":"preview","topic":"tasks"}"#,
                    #"{"action":"read","topic":"tasks","option":"abcd00112233"}"#,
                    #"{"action":"receipt","topic":"goal","diskPercent":"85"}"#,
                    #"{"action":"preview","topic":"tasks","option":"abcd00112233","pid":"1"}"#,
                    #"{"action":"preview","topic":"tasks","option":"abcd00112233","option":"dead00112233"}"#] {
        check(WorkspaceRequest(invalid)==nil,"no external action or fabricated grant")
    }
    let turn=WorkspaceTurn(m,key:"chat")
    let token=discover(turn)
    check(query(WorkspaceTurn(m,key:"voice"),preview(token))==nil,"cross-turn reference rejected")
    check(query(turn,preview("000011112222"))==nil,"fabricated reference rejected")
    check(query(turn,preview(token)) != nil && query(turn,preview(token))==nil,"recommend exactly once")
    check(desk.leases==[entry] && m.agent.history.isEmpty && m.recommendation==nil,"a recommendation has no side effects")
    guard let choice=turn.finish(m)?.suggestion else{check(false,"proposal survives successful delivery");return}
    check(choice.work.phase == .preview && choice.work.target==entry.subject(.once) && choice.live(m),"one revision-bound preview")
    check(turn.finish(m)==nil && query(turn,receipt)==nil,"old turn retired")
    let moved=WorkspaceTurn(m,key:"voice")
    let token2=discover(moved)
    var newer=entry
    try! newer.transition(.keep,now:.now)
    desk.leases=[newer]
    check(!choice.live(m) && query(moved,preview(token2))==nil,"later hold blocks dispatch")
    check(query(moved,read)?.contains("选项")==false,"no recommendation from held resource")
    desk.leases=[entry]
    let refreshed=WorkspaceTurn(m,key:"refresh")
    let first=discover(refreshed)
    let second=discover(refreshed)
    check(first != second && query(refreshed,preview(first))==nil,"new observation retires old references")
    check(query(refreshed,preview(second)) != nil,"fresh option")
    m.safetyGeneration+=1
    check(refreshed.finish(m)==nil && m.agent.history.isEmpty,"revocation between response and UI")
    desk.leases=[]
    let legacy=LegacyItem(id:"opaque-held-ID",family:"private-scope",kind:.process,name:"不得透露的任务名",detail:"private-label",bytes:700000000,pid:74231,ai:"Codex",connected:3,busy:true)
    let docker=LegacyItem(id:"container-ID",family:"secret-project",kind:.container,name:"机密容器",detail:"运行中",bytes:0)
    desk.rows=[legacy,docker]
    desk.latest=Date()
    let observations=m.observations(desk.rows)
    check(observations.count==2 && observations.allSatisfy{$0.work.target.effect == .observe},"unregistered resources can only be watched")
    let watch=WorkspaceTurn(m,key:"tasks")
    let watchMessage=query(watch,read) ?? ""
    check(watchMessage.contains("只观察") && watchMessage.contains("任务忙碌") && !watchMessage.contains(legacy.name) &&
          !watchMessage.contains("74231") && !watchMessage.contains(docker.name) && !watchMessage.contains(docker.family),
          "legacy discovery discloses neither names nor process or container ids")
    check(m.returnOffers().isEmpty && desk.watches.isEmpty && m.agent.history.isEmpty,"a busy finding cannot become a lease, subscription or release")
    desk.watches=[.make(legacy,all:desk.rows,state:.kept,now:.now)]
    check(!observations[0].live(m) && m.observations(desk.rows).count==1,"do not replace an explicit keep with a watch")
    desk.rows=[];desk.watches=[]
    var claimed=entry
    claimed.phase = .closed
    claimed.proof=LeaseProof(released:true,peersSafe:true,billingClear:true,restarted:false)
    claimed.observation = .absent
    desk.leases=[claimed]
    let stub=HostedTask(id:"example",alias:"isolated",source:"test")
    let broken=HostedResource(id:"sample",name:"isolated",kind:"slot",size:0,port:0,pid:202,started:33,created:1,changed:2,
        state:"closed",version:2,auto:false,held:false,origin:stub,owners:[stub],last:stub,transfers:0,
        pending:0,active:0,quiet:0,due:0,reason:"")
    check(!broken.checked && broken.attention(.now) && !broken.status.contains("独立核实") &&
          !broken.evidence.contains("确认独立") && broken.advice(false).issue == .unverified,
          "inconsistent hosted receipt is never promoted in a card or diagnosis")
    check(!claimed.state(.now).contains("已核实") && !claimed.explanation(.now).contains("两次从系统") &&
          claimed.needsAttention(.now),"no independent provider receipt without a witness")
    let prior=query(WorkspaceTurn(m,key:"after-restart"),receipt) ?? ""
    check(prior.contains("未独立核实") && !prior.contains(claimed.name) && !prior.contains("已核实 1"),"historical reports require an independent witness")
    desk.leases=[entry]
    let oldSelection=m.agent.preview(AgentSubject(.restore,.restore,"fixture"))!
    m.safetyGeneration+=1
    check(!m.agent.current(oldSelection),"every tool is bound to a safety generation")
    let cacheTicket=m.agent.preview(AgentSubject(.cleanup,.clear,"immutable"))!
    check(!m.agent.execute(cacheTicket.target,proposal:cacheTicket,valid:{true},confirm:{m.safetyGeneration+=1;return true}){_ in
        check(false,"revoked ticket executed")
    } && cacheTicket.phase == .stale,"in-modal protection changes are global")
    let candidate=CareChoice(impact:"local",id:"h.only",title:"测试",path:"/fixture/report",kind:"home_cache",reason:"可重建",bytes:300,revision:"old")
    var drift=candidate
    drift.revision="new"
    check(AgentSubject.caches([candidate]) != .caches([drift]),"same size and path never substitute a new revision")
    let cache=m.agent.discover(.caches([candidate]))
    check(m.agent.analyze(cache) && m.agent.present(cache),"cache discovery through same runtime")
    let result=CareResult(deleted_bytes:300,before_bytes:400,target_bytes:0,after_bytes:700,deleted_count:1,stopped:0,skipped:[])
    var dispatched=0
    let accepted=m.agent.execute(.caches([candidate]),proposal:cache,valid:{true},confirm:{true}){work in
        dispatched+=1
        m.agent.record(work,AgentSubject.cacheOutcome(.success(result),items:[candidate.id],limit:0))
    }
    check(accepted && dispatched==1 && cache.phase == .reported,"disk counter alone cannot certify a release")
    let partial=CareResult(deleted_bytes:150,before_bytes:400,target_bytes:0,after_bytes:550,deleted_count:0,stopped:0,skipped:[],
                           partial:[.init(id:"h.only",why:"stop",files:1,remaining:1,bytes:150)])
    check(AgentSubject.cacheOutcome(.success(partial),items:[candidate.id],limit:0) == .partial,"partial receipt")
    check(AgentSubject.cacheOutcome(.success(partial),items:[drift.id],limit:100) == .unknown,"mismatched stop target")
    let report=query(WorkspaceTurn(m,key:"receipt"),#"{"topic":"cleanup","action":"receipt"}"#)
    check(report?.contains("未独立核实")==true && report?.contains("fixture")==false,"receipt scoped and anonymous")
    check(desk.leases.first?.receipt==nil && m.care.picks.isEmpty && m.resources.review==nil,"no live side effect")
}
