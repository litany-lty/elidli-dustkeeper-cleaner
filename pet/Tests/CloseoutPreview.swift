import AppKit
import SwiftUI

// Opt-in native previews. All names and readings are fixtures, with no active timer.
func previewCloseout(_ destination:String) {
    _=NSApplication.shared
    let model=AppModel(), clock=LeaseClock.now
    let desk=model.closeout
    guard let sandbox=ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
        URL(fileURLWithPath:sandbox).resolvingSymlinksInPath().path==URL(fileURLWithPath:NSHomeDirectory()).resolvingSymlinksInPath().path,
        sandbox.hasPrefix("/private/tmp/whale-") || sandbox.hasPrefix("/tmp/whale-"),!LeaseVault().exists else{fatalError("requires an empty isolated home")}
    desk.start(model);desk.stop()
    desk.now=clock
    let base=URL(fileURLWithPath:destination,isDirectory:true)
    var a=LegacyItem(id:"A9820AD1",family:"preview",kind:.process,name:"联调预览",detail:"本机进程",bytes:725000000)
    a.pid=4027;a.ai="Codex";a.folder="鲸鱼娘";a.ports=[8460];a.samples=5;a.seconds=75;a.rate=0.14;a.complete=true
    var b=LegacyItem(id:"B1",family:"model",kind:.process,name:"本地模型服务",detail:"运行中",bytes:6191999999)
    b.pid=5321;b.role = .model;b.complete=true;b.connected=2
    let c=LegacyItem(id:"C1",family:"",kind:.file,name:"已删除但仍打开",detail:"1 个持有进程 · PID 2914",bytes:310000000)
    var d=LegacyItem(id:"D1",family:"",kind:.process,name:"编译服务",detail:"编译服务",bytes:329868800)
    d.role = .gradle;d.children=3;d.pid=5324
    let e=LegacyItem(id:"E1",family:"",kind:.container,name:"local-preview",detail:"运行中",bytes:0)
    desk.rows=[a,b,c,d,e]
    desk.watches=[.make(c,all:desk.rows,state:.observing,now:clock)]
    var row=try! LeaseEntry.new(name:"临时预览环境",task:"演示联调",kind:.environment,adopted:false,temporary:true,
        scope:"preview-1",key:"demo",now:clock)
    row.facts=LeaseFacts(finished:false,users:1,busy:true,queued:false,writing:false,restarting:false,protected:false,
        exclusive:true,canReturn:true,canVerify:true,revision:1)
    row.reportAt=clock.wall;row.reportTick=clock.up
    desk.leases=[row]
    let from=HostedTask(id:"ada98c",alias:"联调任务 A",source:"Codex")
    let to=HostedTask(id:"be51b4",alias:"验收任务 B",source:"Codex")
    func hosted(_ state:String,_ key:String,_ label:String,_ kind:String,_ owners:[HostedTask])->HostedResource{
        let transferred=kind=="preview"
        return HostedResource(id:key,name:label,kind:kind,size:transferred ? 8192:1048576,port:transferred ? 49152:0,
          pid:transferred ? 5012:5180,started:500,created:Int64(clock.wall)-120,changed:Int64(clock.wall)-10,state:state,version:3,
          auto:state=="using",held:false,origin:from,owners:owners,last:transferred ? to:from,transfers:transferred ? 1:0,
          pending:0,active:0,quiet:0,due:0,reason:"")
    }
    desk.hosting=true;desk.connected=true;desk.autoNew=true
    desk.hosted=[hosted("using","526dc9f382","验收预览","preview",[to]),
                 hosted("verifying","0bca6701af","临时内存","memory",[]),
                 hosted("closed","97c4ea358b","临时草稿","scratch",[])]
    desk.paused=false
    desk.latest=Date()
    desk.dockerStatus="本机 Docker · 1 个容器"
    model.resources.record(MemoryReading.current(disk:nil))
    for (page,w,h,dark) in [(0,920,650,false),(1,920,650,false),(2,770,520,true)] {
        desk.tab=page;desk.selection=nil
        let view=NSHostingView(rootView:CloseoutView(model:model).background(Color(nsColor:.windowBackgroundColor)))
        let box=NSRect(x:0,y:0,width:w,height:h)
        let panel=NSWindow(contentRect:box,styleMask:[.titled,.closable],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed=false
        panel.appearance=NSAppearance(named:dark ? .darkAqua:.aqua)
        panel.contentView=view;panel.setContentSize(box.size)
        view.frame=box
        panel.setFrameOrigin(NSPoint(x:-30000,y:-30000))
        panel.orderBack(nil)
        RunLoop.current.run(until:Date().addingTimeInterval(0.35))
        view.layoutSubtreeIfNeeded();view.displayIfNeeded()
        guard let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds) else{fatalError("no rendering context")}
        view.cacheDisplay(in:view.bounds,to:rep)
        let png=rep.representation(using:.png,properties:[:])!
        try! png.write(to:base.appendingPathComponent("closeout-\(page).png"))
        panel.close()
    }
}
