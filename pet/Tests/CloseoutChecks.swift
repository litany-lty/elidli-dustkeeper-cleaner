import Foundation
import SwiftUI
import AppKit

func checkCloseout(){
    func time(_ n:Double)->LeaseClock{LeaseClock(wall:1700000000+n,up:10000+n)}
    func entry(_ old:Bool=false,_ temp:Bool=true)->LeaseEntry{
        try! LeaseEntry.new(name:"临时实例",task:"联调",kind:.environment,adopted:old,temporary:temp,
                            scope:UUID().uuidString,key:"key",now:time(0))
    }
    func facts(_ flag:String="",_ revision:Int=1)->LeaseFacts {
        .init(finished:flag != "running",users:flag=="user" ? 1:0,busy:flag=="busy",queued:flag=="queued",
              writing:flag=="writing",restarting:flag=="restart",protected:flag=="protected",
              exclusive:flag != "shared",canReturn:flag != "readonly",canVerify:flag != "unverified",revision:revision)
    }
    func steady(_ old:Bool=false,_ temp:Bool=true)->LeaseEntry{
        var v=entry(old,temp)
        for n in [0,10,20,30] {_ = try! v.observe(facts(),now:time(Double(n)))}
        return v
    }
    func rejected(_ operation:()throws->Void)->Bool{
        do{try operation();return false}catch{return true}
    }
    // PetController sends typed and spoken commands through ConversationIntent.
    func ask(_ text:String)->CompanionRequest? {
        var conversation=ConversationIntent()
        return conversation.resolve(text,now:Date())
    }
    for text in ["检查遗留资源","打开任务收尾","鲸鱼娘，看看遗留进程"] {
        check(ask(text) == .resources(4),"safe legacy chat entry "+text)
    }
    check(ask("暂停自动收尾") == .keepServices,"pause by voice")
    check(ask("别检查遗留资源") != .resources(4),"negation does not open")
    check(!LeaseEntry.label("/private/key") && !LeaseEntry.label("host\nprompt"),"local aliases")
    var old=steady(true)
    check(rejected{try old.transition(.arm,now:time(31))} && old.ready(time(31)),"manual only adoption")
    var long=steady(false,false)
    check(!long.ready(time(31)) && rejected{try long.transition(.once,now:time(31))},"never reclaim permanent")
    var v=steady()
    v.housekeeping(now:time(31),allow:true)
    check(v.phase == .watching && v.needsAttention(time(31)),"no implicit authorization")
    try! v.transition(.arm,now:time(31))
    v.housekeeping(now:time(32),allow:false)
    check(v.phase == .watching,"no issue while work pending")
    v.housekeeping(now:time(33),allow:true)
    check(v.phase == .requested && v.receipt != nil,"one-time request")
    for flag in ["running","user","busy","queued","writing","restart","protected","shared","readonly","unverified",""] {
        var r=v
        let denied=try! r.observe(facts(flag,2),now:time(35))
        check(denied==nil && r.phase == .watching && !r.automatic && !r.ready(time(35)),"invalidate on revision change "+flag)
        if !flag.isEmpty{
            for n in [43,55,67,79] {_ = try! r.observe(facts(flag,2),now:time(Double(n)))}
            check(!r.ready(time(80)),"continuously blocked "+flag)
        }
    }
    for veto:LeaseEntry.Action in [.pause,.keep,.later,.resume]{
        var r=v
        try! r.transition(veto,now:time(34))
        let grant=try! r.observe(facts(),now:time(35))
        check(grant==nil && r.phase == .watching && !r.automatic,"veto cancels pending")
    }
    var delayed=v
    let expired=try! delayed.observe(facts(),now:time(56))
    check(expired==nil && !delayed.automatic && delayed.passes==1,"gap loses continuity")
    var sleep=v
    let wake=try! sleep.observe(facts(),now:LeaseClock(wall:1700000120,up:10035))
    check(wake==nil && sleep.phase == .watching,"sleep cancels")
    var dead=v
    dead.desktopStart=0
    let invalid=try! dead.observe(facts(),now:time(34))
    check(invalid==nil && dead.phase == .watching,"desktop replacement cannot consent")
    let token=try! v.observe(facts(),now:time(35))
    check(v.phase == .sent && token != nil,"same generation report")
    check(rejected{_ = try v.observe(facts(),now:time(36))},"never request twice")
    let proof=LeaseProof(released:true,peersSafe:true,billingClear:true,restarted:false)
    check(rejected{try v.verify(proof,receipt:UUID(),now:time(36))},"receipt bound to request")
    try! v.verify(.init(released:true,peersSafe:true,billingClear:false,restarted:false),receipt:token!,now:time(36))
    check(v.phase == .pending,"billing uncleared")
    try! v.verify(proof,receipt:token!,now:time(40))
    try! v.verify(proof,receipt:token!,now:time(69))
    check(v.phase == .reported,"provider claims lack an independent witness")
    try! v.verify(proof,receipt:token!,now:time(70))
    check(v.phase == .reported && v.needsAttention(time(71)),"repeated claims never close")
    checkAnonymousFileWitness()
    try! v.verify(.init(released:true,peersSafe:true,billingClear:true,restarted:true),receipt:token!,now:time(80))
    check(v.phase == .returned && !v.automatic && v.needsAttention(time(80)),"later restart")
    let fm=FileManager.default
    let home=fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("lease-tests-\(UUID())")
    try! fm.createDirectory(at:home,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    defer{try? fm.removeItem(at:home)}
    let vault=LeaseVault(home:home.path)
    func send(_ request:[String:Any],_ n:Double=0)throws->[String:String]{
        try LeaseWire.respond(JSONSerialization.data(withJSONObject:request),vault:vault,now:time(n))
    }
    var offer:[String:Any]=["op":"offer","task":"联调","name":"测试","kind":"device","instance":"generation-one","adopted":false,"temporary":true]
    let offerReply=try! send(offer)
    check(offerReply["state"]=="watching" && vault.exists,"durable lease")
    check(rejected{_ = try send(offer)},"no duplicate ownership")
    offer["command"]="NO";offer["instance"]="x"
    check(rejected{_ = try send(offer)},"reject execution fields")
    let details=try! JSONSerialization.jsonObject(with:JSONEncoder().encode(facts())) as! [String:Any]
    var report:[String:Any]=["op":"report","instance":"generation-one","id":offerReply["id"]!,"key":offerReply["key"]!,"facts":details]
    report["instance"]="other"
    check(rejected{_ = try send(report)},"cannot swap instance")
    report["instance"]="generation-one"
    report["key"]=String(repeating:"z",count:72)
    check(rejected{_ = try send(report)},"invalid capability")
    report["key"]=offerReply["key"]!
    report["facts"]=details.filter{$0.key != "writing"}
    check(rejected{_ = try send(report)},"missing writing is unknown")
    report["facts"]=details
    for n in [0,12,22,32] {_ = try! send(report,Double(n))}
    let active=try! vault.refresh(allow:true,now:time(33))[0]
    let armed=try! vault.desktop(active.id,epoch:active.epoch,action:.arm,now:time(33))[0]
    check(armed.automatic && rejected{_ = try vault.desktop(active.id,epoch:active.epoch,action:.once,now:time(34))},"stale UI snapshot blocked")
    let requested=try! vault.refresh(allow:true,now:time(35))[0]
    check(requested.phase == .requested,"consented")
    let stopped=try! vault.refresh(allow:false,stop:true,now:time(36))[0]
    check(!stopped.automatic && stopped.phase == .watching,"global pause persists")
    let location=home.appendingPathComponent(".dustkeeper-pet/closeout-v1/leases.json")
    let stored=try! String(contentsOf:location,encoding:.utf8)
    check(!stored.contains(offerReply["key"]!) && !stored.contains("generation-one"),"only digests")
    try! fm.removeItem(at:location)
    try! fm.createSymbolicLink(at:location,withDestinationURL:home.appendingPathComponent("outside"))
    check(rejected{_ = try vault.refresh(allow:true,now:time(37))} && !fm.fileExists(atPath:home.appendingPathComponent("outside").path),"no symlink traversal")

    var inventory=LegacyInventory()
    func local(_ start:UInt64=500,_ clients:Int=0,_ complete:Bool=true)->LegacySurvey.Report{
        var s=LegacySurvey.Report()
        s.processes=[.init(pid:100,parentPID:1,startMicros:start,name:"preview",cwdLabel:"工程",cwdKey:"dev2",aiAncestor:"Codex",
            cpuSeconds:1,footprintBytes:300000000,connections:clients,children:0,ports:[8000],complete:complete)]
        s.processesComplete=true;s.filesComplete=true;s.listenersComplete=true
        return s
    }
    var list=[LegacyItem]()
    for n in [0,15,30]{list=inventory.merge(ServiceScan(),local(),now:time(Double(n)))}
    check(list[0].issue == .repeated && list[0].seconds==30,"observe without authority")
    check(!list[0].candidate,"short quiet interval cannot trigger background discovery")
    var ongoing=inventory
    _=ongoing.merge(ServiceScan(),local(),now:time(90))
    let candidate=ongoing.merge(ServiceScan(),local(),now:time(151))[0]
    check(candidate.candidate,"sustained high-impact service can prompt for review")
    let busy=inventory.merge(ServiceScan(),local(500,1),now:time(45))[0]
    check(busy.issue == .busy && busy.seconds==0,"client resets")
    let unknown=inventory.merge(ServiceScan(),local(500,0,false),now:time(60))[0]
    check(unknown.issue == .unverified,"partial sample")
    var watch=LegacyWatch.make(list[0],all:list,state:.observing,now:time(30))
    watch.reconcile([],seen:[LegacyWatch.pidKey(100)],partial:false,survey:local(),now:time(50))
    check(watch.state == .unknown,"process below threshold is not gone")
    watch.reconcile([],seen:[],partial:true,survey:local(),now:time(70))
    check(watch.state == .unknown,"partial scan never confirms absence")
    watch.reconcile([],seen:[],partial:false,survey:local(),now:time(80))
    watch.reconcile([],seen:[],partial:false,survey:local(),now:time(112))
    check(watch.state == .ended,"repeat absence")
    let again=inventory.merge(ServiceScan(),local(501),now:time(125))
    watch.reconcile(again,seen:[LegacyWatch.pidKey(100)],partial:false,survey:local(501),now:time(125))
    check(again[0].id != list[0].id && watch.state == .similar,"PID reuse is new and never retried")
    var file=LegacyItem(id:"f",family:"",kind:.file,name:"文件",detail:"句柄",bytes:4096)
    file.complete=true
    var fw=LegacyWatch.make(file,all:[file],state:.observing,now:time(0))
    fw.reconcile([],seen:[],partial:false,survey:local(),now:time(50))
    fw.reconcile([],seen:[],partial:false,survey:local(),now:time(110))
    check(fw.state == .missing && file.issue == .disk,"disk not credited from missing inode")
    let domain="test-closeout-"+UUID().uuidString
    let preferences=UserDefaults(suiteName:domain)!
    defer{preferences.removePersistentDomain(forName:domain)}
    let desk=CloseoutDesk(vault:LeaseVault(home:home.path),defaults:preferences)
    desk.discovery=true
    for n in [0,60,120]{desk.apply(ServiceScan(),local(),seen:[LegacyWatch.pidKey(100)],engine:false,now:time(Double(n)))}
    check(desk.watches.count==1 && desk.watches[0].suggested && desk.pending==1 && desk.leases.isEmpty,"discovery never creates execution authority")
    let quietFacts=desk.context(desk.rows[0].id)!.facts
    check(quietFacts.issue == .repeated && quietFacts.detail?.recurring==false &&
          !ResourceAdvice.preview(quietFacts).contains("反复出现") &&
          !ResourceAdvice.local(quietFacts).contains("自动拉起"),"quiet interval is not a relaunch")
    let priorRows=desk.rows,priorWatches=desk.watches
    desk.rows=again;desk.watches=[watch]
    let replacement=desk.context(again[0].id)!.facts
    check(replacement.detail?.differentGeneration==true && replacement.detail?.recurring==false,"new process matches a watched family but remains a new identity")
    desk.rows=priorRows;desk.watches=priorWatches
    desk.watch(desk.rows[0],.observing)
    desk.setDiscovery(false)
    check(desk.watches.count==1 && !desk.watches[0].suggested,"owned watch survives discovery opt-out")
    desk.deferWatch(desk.watches[0].id)
    check(desk.pending==0,"snooze suppresses attention")
    desk.watch(desk.rows[0],.kept)
    let id=ServiceIdentity(pid:100,uid:getuid(),start:500,parent:1,parentStart:0,executable:"preview",cwd:"",generation:1)
    check(desk.keeps(id),"keep overrides the older review path")
    let other=ServiceIdentity(pid:100,uid:getuid(),start:501,parent:1,parentStart:0,executable:"preview",cwd:"",generation:1)
    check(!desk.keeps(other),"user preferences are not transferable to recycled PID")
    let restored=CloseoutDesk(vault:LeaseVault(home:home.path),defaults:preferences)
    check(restored.keeps(id) && !restored.discovery && restored.leases.isEmpty,"preference persistence grants no execution")
    print("Closeout: legacy, lease safety, receipts and disk handoff passed.")
}


func checkAnonymousFileWitness(){
    guard let handle=tmpfile() else{fatalError("scratch handle unavailable")}
    let fd=fileno(handle)
    let copied=Darwin.dup(fd)
    precondition(copied>=0)
    let real=try! LeaseWitness.bind(fd:fd,owner:getpid())
    check(real.inspect() == .present,"initial anonymous handle")
    let now=LeaseClock.now
    func at(_ n:Double)->LeaseClock{LeaseClock(wall:now.wall+n,up:now.up+n)}
    var r=try! LeaseEntry.new(name:"临时句柄",task:"证据验收",kind:.storage,adopted:false,temporary:true,scope:UUID().uuidString,key:"test",now:now)
    r.witness=real
    let ticket=UUID()
    r.phase = .sent;r.receipt=ticket
    let wrong=LeaseProof(released:true,peersSafe:true,billingClear:true,restarted:false)
    try! r.verify(wrong,receipt:ticket,now:at(1))
    try! r.verify(wrong,receipt:ticket,now:at(32))
    check(r.phase == .pending && r.observation == .present && fcntl(fd,F_GETFD)>=0,"two false reports never close a real held resource")
    fclose(handle)
    try! r.verify(wrong,receipt:ticket,now:at(64))
    check(r.phase == .pending && r.observation == .present,"duplicate descriptors still count")
    close(copied)
    try! r.verify(wrong,receipt:ticket,now:at(70))
    check(r.phase == .verifying && r.observation == .absent,"first independent disappearance")
    try! r.verify(wrong,receipt:ticket,now:at(99))
    check(r.phase == .verifying,"two independent observations cannot be coalesced")
    try! r.verify(wrong,receipt:ticket,now:at(100))
    check(r.phase == .closed && r.observation == .absent,"second independent disappearance")
    var fake=LeaseEntry(id:UUID(),keyDigest:"",name:"",task:"",instance:"",kind:.other,adopted:false,temporary:true,created:now.wall)
    fake.phase = .closed
    fake.housekeeping(now:at(1),allow:true)
    check(fake.phase == .reported,"old claims without a witness downgraded")
    let other=LeaseWitness(pid:real.pid,start:real.start+1,object:real.object)
    check(other.inspect() == .unknown,"identity replacement is not proof")
}
