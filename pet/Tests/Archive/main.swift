import Foundation
import Darwin

// No network. All git processes in these tests run under a disposable home.
let fm=FileManager.default
let real=realpath(fm.temporaryDirectory.path,nil)!
let scratch=URL(fileURLWithPath:String(cString:real)).appendingPathComponent("whale-test-"+UUID().uuidString)
free(real)
let home=scratch.appendingPathComponent("Home")
let folder=home.appendingPathComponent("Documents")
let remote=scratch.appendingPathComponent("test.git")
let scope=ArchiveScope(home:home.path,ledger:home.path+"/.dustkeeper-pet/git-archives-v1")
let svc=ArchiveService(scope:scope,stop:ArchiveStop())
var checks=0
func check(_ ok:Bool,_ label:String){
    if !ok{print("FAILED",label);exit(1)}
    checks+=1
}
func refuse(_ label:String,_ run:() throws->Void){
    do{try run();check(false,label)}catch{check(true,label)}
}
func write(_ root:URL,_ path:String,_ body:String)throws{
    let f=root.appendingPathComponent(path)
    try fm.createDirectory(at:f.deletingLastPathComponent(),withIntermediateDirectories:true)
    try Data(body.utf8).write(to:f)
}
func git(_ dir:URL,_ args:[String])throws->String{
    let g=try ArchiveGit(ArchiveStop())
    return try g.text(args,at:dir)
}
func plan(_ p:URL)throws->ArchiveSnapshot{try svc.scanner.plan(p.path)}
func save(_ p:URL)throws->ArchiveProof{
    let s=try plan(p)
    return try svc.archive(s,selected:s.suggested,address:remote.path,allowed:{true},progress:{_ in})
}
func remove(_ p:ArchiveProof)throws->ArchiveReceipt{
    precondition(p.snapshot.root.hasPrefix(folder.path+"/"))
    return try svc.remove(p,typedName:p.snapshot.name,acceptLoss:true,allowed:{true},progress:{_ in})
}
func verifyHost()throws{
    let login=HubOwner(login:"archiver",id:76)
    let owner=try JSONEncoder().encode(login)
    for access in HubAccess.allCases{
        let t=HubTarget(owner:login,name:"example",access:access)
        func data(push:Bool=true,correct:Bool=true,archived:Bool=false,id:Int=42)throws->Data{
            try JSONSerialization.data(withJSONObject:["owner":["login":login.login,"id":login.id],"full_name":t.full,"name":t.name,"id":id,
             "private":correct == (access == .restricted),"visibility":access.rawValue,"archived":archived,"disabled":false,"fork":false,"permissions":["push":push]])
        }
        var calls=0,exists=false
        let hub=HubClient{op in
            switch op{
            case .account:return owner
            case .inspect(let request):check(request==t,"bound query");return exists ? try data():nil
            case .create(let target):
                let json=try JSONSerialization.jsonObject(with:op.body!) as! [String:Any]
                check(target==t && op.route=="user/repos" && json.count==3 && json["name"] as? String==t.name && json["auto_init"] as? Bool==false && json["private"] as? Bool==(access == .restricted),"minimal body and visibility")
                calls+=1;exists=true;return try data()
            }
        }
        refuse("cancelled"){_=try hub.create(t,confirmed:false,rights:true)}
        if access == .world{refuse("public without rights"){_=try hub.create(t,confirmed:true,rights:false)}}
        check(calls==0,"no post before explicit approval")
        let destination=try hub.create(t,confirmed:true,rights:true)
        check(destination.target.url=="https://github.com/archiver/example.git" && calls==1,"verified url and exactly one post")
        try hub.recheck(destination)
        refuse("name collision"){_=try hub.create(t,confirmed:true,rights:true)}
        check(calls==1,"never overwrite")
        for payload in [try data(push:false),try data(correct:false),try data(archived:true),try data(id:43)]{
            refuse("reject unexpected repository or writability"){try HubClient{op in op == .account ? owner:payload}.recheck(destination)}
        }
        refuse("wrong account"){_=try HubClient{_ in try JSONEncoder().encode(HubOwner(login:"other",id:78))}.lookup(t)}
        refuse("signed out"){_=try HubClient{_ in nil}.account()}
        var requests=0
        refuse("timeout once, no retry"){
            _=try HubClient{op in
                if op == .account{return owner}
                if case .create=op{requests+=1;throw HubCLI.uncertain}
                return nil
            }.create(t,confirmed:true,rights:true)
        }
        check(requests==1,"one attempt")
    }
    for n in ["../bad","a/b","a.git","x?","-v","b\n","ghp_fake"]{
        check(!HubTarget(owner:login,name:n,access:.restricted).valid,"invalid repo name")
    }
}
func verifyReviewedFiles()throws{
    for file in ["render/scene_003.png","checks/camera.jpg","shot.h264","target/release/deps/code.rlib"]{
        check(ReviewFile.discoveryCandidate(file),"generated discovery")
    }
    for file in ["Final/001.png","masters/test.png","source/steps.h264","assets/hero.png","output.mov"]{
        check(!ReviewFile.discoveryCandidate(file),"no discovery of protected or unrelated materials")
    }
    let typed=folder.appendingPathComponent("Example Android")
    try write(typed,"app/src/main/demo.kt","class Demo")
    try write(typed,"app/src/main/auth/Service.kt","class Service")
    try write(typed,"build.gradle.kts","plugins {}")
    try write(typed,"app/src/main/Uploader.kt","val password = \"abc123\"")
    try write(typed,"app/build/Example.kt","class Generated")
    try write(typed,"Example.csproj","<Project />")
    let code=try plan(typed)
    check(code.suggested.contains("app/src/main/demo.kt") && code.suggested.contains("build.gradle.kts"),"include Kotlin")
    check(code.suggested.contains("Example.csproj"),"project manifests")
    let losses=ArchivePolicy.missingSources(code.entries.filter{!$0.suggested})
    check(losses.count==2 && losses.allSatisfy{!$0.selectable} && ArchivePolicy.omission(losses).contains("Kotlin 2"),"locked code warning")
    check(ArchivePolicy.mentionsHome(Data(("example "+NSHomeDirectory()+"/output.png").utf8)),"home path notice")
    check(!ArchivePolicy.mentionsHome(Data("outputs/picture.png".utf8)),"relative path")
    let emulator=folder.appendingPathComponent("Tools/.avdsdk/emulator")
    let core=["emulator","package.xml","source.properties","tools/a.pak","NOTICE.csv","._NOTICE.csv","lib/ca-bundle.pem"]
    for path in core{try write(emulator,path,"test bytes")}
    let group=try core.map{try ReviewFile.current("Documents/Tools/.avdsdk/emulator/"+$0,home:home.path)}
    let gate=ReviewSelection(scope:scope,stop:ArchiveStop(),activity:{[]})
    check(try gate.available(group,held:[],busy:[]).count==7,"only whole idle component")
    refuse("partial component"){_=try gate.available(Array(group.prefix(3)),held:[],busy:[])}
    refuse("active component"){_=try gate.available(group,held:[],busy:[group[3].inode])}
    let root=folder.appendingPathComponent("Short film")
    for f in ["frames/a.png","frames/b.png","frames/c.png","frames/d.png","new.mp4",".github/workflows/run.yml","project.swift"]{
        try write(root,f,"evidence "+f)
    }
    let p=try plan(root)
    check(p.entries.contains{$0.path==".github/workflows/run.yml" && !$0.selectable},"workflow must never be archived")
    func file(_ path:String)throws->ReviewFile{try ReviewFile.current("Documents/Short film/"+path,home:home.path)}
    let a=try file("frames/a.png"),b=try file("frames/b.png"),c=try file("frames/c.png"),d=try file("frames/d.png")
    let service=ReviewSelection(scope:scope,stop:ArchiveStop(),activity:{[b.inode]})
    let incoming=[a,b,c,d]
    let preview=try service.available(incoming,held:[c.inode],busy:service.activity())
    check(preview==[a,d],"keep held and active")
    check(!ReviewManifest(schema:ReviewManifest.format,files:[a,a]).valid,"no duplicates")
    check(!ReviewManifest(schema:ReviewManifest.format,files:[try file("new.mp4")]).valid,"never import movie")
    let approval=ReviewManifest.fingerprint(preview)
    check(service.apply(incoming,approval:approval,allowed:{true},progress:{_ in}).stopped,"never broaden")
    check(service.apply(preview,approval:approval,allowed:{false},progress:{_ in}).stopped,"withdrawn")
    try write(root,"frames/after.png","new")
    try write(root,"frames/d.png","changed")
    var locked=scope;locked.held=[a.stamp]
    let excluded=try ReviewSelection(scope:locked,stop:ArchiveStop()).available(preview,held:[],busy:[])
    check(excluded.isEmpty,"persistent hold and changes")
    let result=service.apply(preview,approval:approval,mode:.permanent,allowed:{true},progress:{_ in})
    check(result.removed==[a],"only approved unchanged file")
    for name in ["b","c","d","after"]{check(fm.fileExists(atPath:root.appendingPathComponent("frames/"+name+".png").path),"kept unrelated")}
}

func checkBatch()throws{
    let area=folder.appendingPathComponent("Batch")
    for path in ["A/渲染/001.jpg","A/渲染/002.jpg","Other/A/渲染/001.jpg","River/film/raw.h264","src-tauri/target/debug/deps/a.rlib","src-tauri/Cargo.lock","src-tauri/Cargo.toml","src-tauri/target/debug/.cargo-lock"]{
        try write(area,path,"local test \(path)")
    }
    func file(_ path:String)throws->ReviewFile{try ReviewFile.current("Documents/Batch/"+path,home:home.path)}
    let a=try file("A/渲染/001.jpg"),b=try file("A/渲染/002.jpg"),c=try file("Other/A/渲染/001.jpg"),clip=try file("River/film/raw.h264")
    let build=try file("src-tauri/target/debug/deps/a.rlib")
    let list=try ReviewManifest.unique([a,b,a,c,clip,clip,build])
    check(list.count==5,"identical input paths count once")
    let grouped=BatchGroup.make(list,now:Date().addingTimeInterval(864000))
    check(grouped.count==4 && grouped.filter{$0.kind == .image}.count==2,"same leaf projects remain distinct")
    let empty=BatchPresentation(grouped,selection:[],query:"",filter:0,confirm:false)
    check(empty.bytes==0 && empty.selected.isEmpty,"nothing selected by default")
    check(empty.choose(recommended:true)==[build.id],"safe suggestion excludes photographs")
    let selected=BatchPresentation(grouped,selection:[a.id,c.id,clip.id],query:"002.jpg",filter:0,confirm:false)
    check(selected.choose(recommended:false)==[b.id] && selected.hidden==3,"bulk search selection is exact")
    let last=BatchPresentation(grouped,selection:[a.id,c.id,clip.id],query:"unrelated",filter:1,confirm:true)
    check(last.hidden==0 && last.shown.count==3 && last.bytes==a.exclusive+c.exclusive+clip.exclusive,"confirmation shows all and only selected")
    let amount=ReviewFile(path:a.path,device:a.device,inode:a.inode,parent:a.parent,size:a.size,exclusive:1,changed:a.changed,modified:a.modified)
    check(a.sameIdentity(as:amount) && !b.sameIdentity(as:amount),"allocation alone does not change identity")
    let bin=home.appendingPathComponent("Test Trash")
    try fm.createDirectory(at:bin,withIntermediateDirectories:true)
    func move(_ url:URL)throws->URL?{
        guard url.path.hasPrefix(area.path+"/") else{throw ArchiveIssue.unsafe}
        let dest=bin.appendingPathComponent(UUID().uuidString)
        try fm.moveItem(at:url,to:dest);return dest
    }
    let drive=ReviewSelection(scope:scope,stop:ArchiveStop(),activity:{[c.inode]})
    let batch=[a,b,c,clip]
    let frames=CleanupImpact.files([a,b,c])
    check(frames.kept.contains("模型、视频和脚本") && frames.loss.contains("缺帧"),"only old frames, no promise of recovery")
    check(CleanupImpact.files(batch).loss.contains("未剪入"),"mixed file risks")
    check(CleanupImpact.files([]).loss.isEmpty,"no evidence means no predicted loss")
    let mixed=BatchGroup.make(batch)
    let merged=BatchPresentation(mixed+mixed,selection:Set(batch.map(\.inode)),query:"",filter:0,confirm:true)
    check(merged.selected.count==4 && merged.bytes==batch.reduce(0){$0+$1.exclusive},"mixed summary counts each inode once")
    try write(area,"A/渲染/002.jpg","changed during review")
    let result=drive.apply(batch,approval:ReviewManifest.fingerprint(batch),trash:move,allowed:{true},progress:{_ in})
    check(result.returns.count==2 && result.removed==[a,clip],"trash default skips changed and active only")
    try write(area,"A/渲染/001.jpg","newer, must not overwrite")
    check(!result.returns[0].restore(home:home.path),"refuse to overwrite new file")
    check(result.returns[1].restore(home:home.path),"restore exact file")
    check(!result.returns[1].restore(home:home.path),"undo cannot be replayed")
    let test=try file("A/渲染/001.jpg")
    let kept=drive.apply([test],approval:ReviewManifest.fingerprint([test]),trash:{_ in throw ArchiveIssue.unsafe},allowed:{true},progress:{_ in})
    check(kept.removed.isEmpty && fm.fileExists(atPath:area.appendingPathComponent("A/渲染/001.jpg").path),"trash error never falls back to permanent")
    let parking=ReviewSelection(scope:scope,stop:ArchiveStop(),activity:{[]})
    let placed=parking.apply([test],approval:ReviewManifest.fingerprint([test]),allowed:{true},progress:{_ in})
    check(placed.returns.count==1,"staged with receipt")
    let reopened=ReviewShelf(home:home.path).entries()
    check(reopened.count==1 && reopened[0].file==test,"reload historical undo")
    check(reopened[0].restore(home:home.path),"undo after relaunch")
    check(ReviewShelf(home:home.path).entries().isEmpty,"undo ledger consumed")
    let large=(0..<11999).map{n in ReviewFile(path:"Documents/Sequence/frames/test-\(n).jpg",device:1,inode:UInt64(n+2),parent:1,size:16384,exclusive:16384,changed:1,modified:1)}
    let index=BatchGroup.make(large),selection=BatchPresentation(index,selection:[],query:"",filter:0,confirm:false).choose(recommended:false)
    check(selection.count==11999 && BatchPresentation(index,selection:selection,query:"",filter:2,confirm:true).bytes==11999*16384,"11999 preflight review")
}

func verifyProjectQueue()throws{
    let q=ArchiveQueue(service:svc)
    let a=folder.appendingPathComponent("Blue"),b=folder.appendingPathComponent("Breeze")
    let x=folder.appendingPathComponent("Cliff"),d=folder.appendingPathComponent("Delta")
    let out=folder.appendingPathComponent("Returned")
    for item in [a,b,x,d]{
        try write(item,"src/main.py","print('"+item.lastPathComponent+"')")
        try write(item,"private/account.py","local material")
        try write(item,"clip/master.mp4","primary")
        try write(item,"clip/preview01.mp4",String(repeating:item.lastPathComponent,count:7000))
        try write(item,"build/out.js","generated")
        try write(item,"local_debug.py","open('/"+"Users/example/test')")
        try write(item,"notes.md","review")
        try write(item,"source/preview42.mp4","source")
    }
    let protected=try q.check(a.path,allowed:{true})
    check(!protected.canRemove && protected.item.parts.map(\.path)==["src/main.py"],"private content not selected or removable")
    for item in [a,b,x,d]{try fm.removeItem(at:item.appendingPathComponent("private"))}
    let r=try q.check(a.path,allowed:{true})
    check(!r.item.complete && r.item.parts.count==1 && r.item.omittedCode>=1,"local code excluded and counted")
    check(r.clips==["clip/preview01.mp4"] && r.canTrim,"only ordinary preview video")
    refuse("unsafe nested workspace"){_=try q.check(a.path,allowed:{false})}
    let list=ArchiveProjectList(schema:"dustkeeper.projects/1",projects:[r.proposal])
    let path=folder.appendingPathComponent("demo.whaleprojects.json")
    try JSONEncoder().encode(list).write(to:path)
    let file=try ArchiveProjectList.load(path.path,home:home.path)
    let alias=folder.appendingPathComponent("linked.whaleprojects.json")
    try fm.createSymbolicLink(at:alias,withDestinationURL:path)
    refuse("project suggestions never follow a link"){_=try ArchiveProjectList.load(alias.path,home:home.path)}
    let shared=folder.appendingPathComponent("shared.whaleprojects.json")
    try fm.copyItem(at:path,to:shared)
    try fm.setAttributes([.posixPermissions:0o666],ofItemAtPath:shared.path)
    refuse("untrusted writable project list"){_=try ArchiveProjectList.load(shared.path,home:home.path)}
    check(try q.check(a.path,proposal:file.projects[0],allowed:{true}).item==r.item,"new scope rechecked from list")
    let fake=ArchiveProjectList.Entry(root:r.id,seal:r.item.seal,parts:r.item.parts,clips:["clip/master.mp4"],amount:r.item.disk,partial:r.clipBytes)
    refuse("import cannot turn master into a draft"){_=try q.check(a.path,proposal:fake,allowed:{true})}
    let other=try q.check(b.path,allowed:{true}),err=try q.check(x.path,allowed:{true}),last=try q.check(d.path,allowed:{true})
    let fine=ArchiveDecision(review:r,local:.trim),whole=ArchiveDecision(review:other,local:.remove)
    let loss=CleanupImpact.project([whole])
    check(loss.loss.contains("没能确认有独立成片") && loss.loss.contains("母版") && loss.loss.contains("1 份源码") && loss.loss.contains("重剪"),"no proven external movie")
    let movie=folder.appendingPathComponent("delivered.mp4")
    try write(folder,"delivered.mp4","0000ftyp"+String(repeating:"v",count:2400))
    let withVideo=try q.check(b.path,movies:[movie.path,movie.path],allowed:{true})
    let videoJob=ArchiveDecision(review:withVideo,local:.remove)
    let estimate=CleanupImpact.project([videoJob,fine])
    check(estimate.kept.contains("目录外有 1 段") && estimate.kept.contains("未必") && estimate.loss.contains("1 段视频"),"evidence is not interchangeable, distinct delivery and trim")
    check(ArchiveOutsideMovie.read(movie.path,home:home.path,excluding:[folder.path])==nil,"internal output never counted outside")
    try write(folder,"delivered.mp4","changed during review")
    check(try q.execute([videoJob],address:remote.path,hub:nil,acceptLoss:true,allowed:{_ in true},progress:{_ in}).first?.receipt==nil && ArchiveFS.exists(b.path),"changed outside evidence vetoes upload and removal")
    check(CleanupImpact.project([ArchiveDecision(review:r,local:.keep)]).kept.contains("原件全部保留"),"conservative selection")
    func go(_ j:[ArchiveDecision],_ loss:Bool=true,_ directory:URL=remote,_ target:Int64?=nil)throws->[ArchiveOutcome]{
        try q.execute(j,address:directory.path,hub:nil,acceptLoss:loss,target:target,allowed:{p in p.hasPrefix(folder.path+"/")},progress:{_ in})
    }
    check(!ArchiveProjectList.independent([a.path,a.path+"/src"]),"parent and child conflict")
    refuse("duplicate review rejected"){_=try go([fine,fine])}
    refuse("no destructive default"){_=try go([fine,whole],false)}
    check(try go([fine],true,remote,1).first?.receipt==nil,"stop at target")
    let bad=try go([whole],true,scratch.appendingPathComponent("missing.git"))
    check(bad.first?.receipt==nil && ArchiveFS.exists(b.path),"failed remote leaves project")
    let initial=try go([ArchiveDecision(review:other,local:.keep)],false)
    guard let first=initial.first?.receipt else{throw ArchiveIssue("test upload failed: "+(initial.first?.message ?? ""))}
    check(first.state == .verified && ArchiveFS.exists(b.path),"upload only keeps folder")
    try write(x,"clip/master.mp4","edited")
    let holder=try FileHandle(forReadingFrom:d.appendingPathComponent("src/main.py"))
    let result=try go([.init(review:err,local:.remove),.init(review:last,local:.remove),fine,whole])
    try holder.close()
    check(result.map(\.verified)==[false,false,true,true],"only independently verified outcomes count as completed")
    check(result.count==4 && result[0].receipt==nil && ArchiveFS.exists(x.path),"unselected change rejected, queue continued")
    check(result[1].receipt==nil && ArchiveFS.exists(d.path),"opened after preview skipped")
    check(result[2].receipt?.trimmed==r.clips && !ArchiveFS.exists(a.path+"/clip/preview01.mp4"),"only eligible approved video cleared")
    check(ArchiveFS.exists(a.path+"/clip/master.mp4") && ArchiveFS.exists(a.path+"/source/preview42.mp4") && ArchiveFS.exists(a.path+"/local_debug.py"),"retained master, raw material, excluded code")
    check(result[3].receipt?.id==first.id && result[3].receipt?.state == .removed && !ArchiveFS.exists(b.path),"same receipt, explicit verified full removal")
    check(result[2].receipt?.branch != first.branch,"independent branches")
    try fm.createDirectory(at:out,withIntermediateDirectories:true)
    let restored=try svc.restore(try svc.ledger.read(first.id),into:out,allowed:{true})
    let bytes=try Data(contentsOf:restored.appendingPathComponent("src/main.py"))
    check(String(decoding:bytes,as:UTF8.self)=="print('Breeze')" && !ArchiveFS.exists(restored.path+"/local_debug.py"),"restore only verified sources")
    let clean=folder.appendingPathComponent("Minimal")
    try write(clean,"src/index.js","const colour = 3")
    check(try q.check(clean.path,allowed:{true}).item.complete,"complete source-only folder")
    let cancel=ArchiveStop();cancel.stop()
    let paused=ArchiveQueue(service:.init(scope:scope,stop:cancel))
    refuse("cancelled before planning"){_=try paused.check(clean.path,allowed:{true})}
}

// Inject changes after the guarded rename, before the first destructive
// operation. These cases need neither timing sleeps nor a particular UI string.
func verifyArchiveRollback()throws{
    enum Scenario:String,CaseIterable{case hold,addedFile,stop}
    for scenario in Scenario.allCases{
        let project=folder.appendingPathComponent("Rollback-"+scenario.rawValue)
        try write(project,"main.py","print('preserve')")
        try write(project,"build/preview.mov","original")
        let proof=try save(project)
        let service=ArchiveService(scope:scope,stop:ArchiveStop())
        let stage=folder.appendingPathComponent(".whale-removing-"+proof.receipt.id)
        let isolated=stage.appendingPathComponent("project")
        var permitted=true,entered=false
        refuse("stop before first unlink "+scenario.rawValue){
            _=try service.remove(proof,typedName:proof.snapshot.name,acceptLoss:true,allowed:{permitted}){_ in
                guard !entered,ArchiveFS.exists(isolated.path) else{return}
                entered=true
                switch scenario{
                case .hold:permitted=false
                case .addedFile:
                    check((try? write(isolated,"late.py","new work")) != nil,"new staged content created")
                case .stop:service.stop.stop()
                }
            }
        }
        check(entered,"interruption happened after isolation "+scenario.rawValue)
        let body=try String(contentsOf:project.appendingPathComponent("main.py"),encoding:.utf8)
        check(body=="print('preserve')" && ArchiveFS.exists(project.path+"/build/preview.mov"),"original and omitted files returned")
        if scenario == .addedFile{check(ArchiveFS.exists(project.path+"/late.py"),"late file survived rollback")}
        let result=try service.ledger.read(proof.receipt.id)
        check(result.state == .verified && result.remainder==nil && !ArchiveFS.exists(stage.path),"rollback confirmed by ledger and filesystem")
    }
}

func run()throws{
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    defer{try? fm.removeItem(at:scratch)}
    _=try git(scratch,["init","--bare","--template=","-q",remote.path])
    for s in ["git@example.invalid:user/old.git","ssh://git@example.invalid:2222/user/repo.git","https://example.invalid/team/proj.git","http://127.0.0.1:5555/a.git"]{
        check(try ArchiveEndpoint.parse(s).value==s,"normal address")
    }
    for s in ["https://name:bad@example.invalid/project","https://example.invalid/repo?token=fake","ext::bad","/../bin","http://example.invalid/repo","git@-bad:repo","file://remote.invalid/docs","https://example.invalid/a/../b","ssh://name@bad/xyz;echo"]{
        refuse("reject unsafe address"){_=try ArchiveEndpoint.parse(s)}
    }
    check(ArchiveEndpoint.credentialLike("  https://fixture:invalid@example.invalid/test  "),"trim inputs before detecting credentials")
    check(ArchiveEndpoint.credentialLike("ssh://fixture:invalid@example.invalid/test"),"clear SSH password fields")
    check(!ArchiveEndpoint.credentialLike("ssh://git@example.invalid:2222/user/repo.git"),"retain ordinary SSH identities")
    let p=folder.appendingPathComponent("海边灯塔")
    try write(p,"src/main.txt","test content\n")
    try write(p,"src/start.sh","#!/bin/sh\nprintf 'sample-light:42\\n'\n")
    try write(p,"README.md","light\n")
    try write(p,".env","DEMO_ONLY=unused")
    try write(p,"draft.unknown","user draft")
    try write(p,"src/example.txt","token = example_fixture_only")
    try write(p,"build/output","disposable")
    try write(folder,"sibling.txt","outside")
    try fm.createSymbolicLink(at:p.appendingPathComponent("pointer"),withDestinationURL:folder.appendingPathComponent("sibling.txt"))
    let s=try plan(p)
    check(!s.repo.git && s.suggested==["README.md","src/main.txt","src/start.sh"],"ordinary folder selection")
    check(!s.entries.contains{$0.path==".env" && $0.selectable},"excluded config")
    refuse("cannot include private paths"){_=try svc.archive(s,selected:[".env"],address:remote.path,allowed:{true},progress:{_ in})}
    refuse("bad endpoint"){_=try svc.archive(s,selected:s.suggested,address:scratch.appendingPathComponent("missing.git").path,allowed:{true},progress:{_ in})}
    refuse("inside remote"){try ArchiveEndpoint.parse(p.appendingPathComponent("inside.git").path).check(excluding:p.path)}
    refuse("broad parent"){_=try plan(folder)}
    refuse("changed permission"){_=try svc.archive(s,selected:s.suggested,address:remote.path,allowed:{false},progress:{_ in})}
    let halt=ArchiveStop();halt.stop()
    refuse("cancel before transfer"){_=try ArchiveService(scope:scope,stop:halt).archive(s,selected:s.suggested,address:remote.path,allowed:{true},progress:{_ in})}
    try write(p,"new-file","not approved")
    refuse("added file before push"){_=try svc.archive(s,selected:s.suggested,address:remote.path,allowed:{true},progress:{_ in})}
    let first=try save(p)
    let reopened=try svc.revisit(plan(p),receipt:first.receipt,allowed:{true})
    check(reopened.receipt==first.receipt,"new proof from exact files")
    refuse("revoked revisit"){_=try svc.revisit(first.snapshot,receipt:first.receipt,allowed:{false})}
    let unrelated=folder.appendingPathComponent("Unrelated")
    try fm.createDirectory(at:unrelated,withIntermediateDirectories:true)
    let same=unrelated.appendingPathComponent(first.snapshot.name)
    try fm.copyItem(at:p,to:same)
    refuse("same name different tree"){_=try svc.revisit(plan(same),receipt:first.receipt,allowed:{true})}
    let swapped=ArchiveProof(receipt:first.receipt,snapshot:try plan(same))
    refuse("same name cannot swap proof"){_=try remove(swapped)}
    check(ArchiveFS.exists(same.path+"/README.md"),"other same-name source retained")
    check(ArchiveFS.exists(p.path) && !ArchiveFS.exists(p.path+"/.git"),"archive alone leaves project untouched")
    refuse("do not overwrite on recovery"){_=try svc.restore(first.receipt,into:folder,allowed:{true})}
    refuse("independent consent"){_=try svc.remove(first,typedName:first.snapshot.name,acceptLoss:false,allowed:{true},progress:{_ in})}
    refuse("exact name"){_=try svc.remove(first,typedName:"wrong",acceptLoss:true,allowed:{true},progress:{_ in})}
    var guardScope=scope;guardScope.forbidden=[p.path+"/build"]
    refuse("new protection blocks deletion"){_=try ArchiveService(scope:guardScope,stop:ArchiveStop()).remove(first,typedName:first.snapshot.name,acceptLoss:true,allowed:{true},progress:{_ in})}
    try write(p,"build/late","new render")
    refuse("new excluded data blocks deletion"){_=try remove(first)}
    check(ArchiveFS.exists(p.path+"/build/late"),"new render survives")
    let second=try save(p)
    try write(p,"README.md","replaced\n")
    refuse("new content blocks deletion"){_=try remove(second)}
    let third=try save(p)
    let changed=folder.appendingPathComponent("alternate")
    try fm.moveItem(at:p,to:changed)
    try write(p,"new-owner","replacement")
    refuse("replaced directory"){_=try remove(third)}
    check(ArchiveFS.exists(p.path+"/new-owner") && ArchiveFS.exists(changed.path+"/README.md"),"both roots intact")
    let proof=try save(changed)
    let alt=scratch.appendingPathComponent("offline.git")
    try fm.moveItem(at:remote,to:alt)
    refuse("destination went offline"){_=try remove(proof)}
    try fm.moveItem(at:alt,to:remote)
    _=try git(remote,["update-ref",proof.receipt.ref,first.receipt.commit])
    refuse("branch no longer points at approved commit"){_=try remove(proof)}
    _=try git(remote,["update-ref",proof.receipt.ref,proof.receipt.commit])
    let handle=try FileHandle(forReadingFrom:changed.appendingPathComponent("README.md"))
    refuse("open file veto"){_=try remove(proof)}
    try handle.close()
    let done=try remove(proof)
    check(done.state == .removed && !ArchiveFS.exists(changed.path),"removal of just the confirmed root")
    check(try String(contentsOf:folder.appendingPathComponent("sibling.txt"),encoding:.utf8)=="outside","outside link untouched")
    let reset=ArchiveService(scope:scope,stop:ArchiveStop())
    let loaded=try reset.ledger.read(done.id)
    var blocked=scope
    blocked.denyAll=true
    refuse("global restore guard"){
        _=try ArchiveService(scope:blocked,stop:ArchiveStop()).restore(loaded,into:folder,allowed:{true})
    }
    let restored=try reset.restore(loaded,into:folder,allowed:{true})
    check(try String(contentsOf:restored.appendingPathComponent("README.md"),encoding:.utf8)=="replaced\n","fresh remote recovery")
    check(!ArchiveFS.exists(restored.path+"/.env") && !ArchiveFS.exists(restored.path+"/build"),"deliberate omissions absent")
    check(try git(restored,["status","--porcelain"]).isEmpty,"restored repo is clean")
    let project=folder.appendingPathComponent("GitProject")
    try write(project,"README.md","first")
    _=try git(project,["init","--template=","-q","-b","main"])
    _=try git(project,["remote","add","origin",remote.path])
    _=try git(project,["add","README.md"])
    _=try git(project,["commit","-qm","first"])
    try write(project,"README.md","current")
    try write(project,".gitignore","ignored/\n")
    try write(project,"ignored/asset.txt","wanted")
    let gitplan=try plan(project)
    check(gitplan.repo.git && gitplan.repo.remote==remote.path && gitplan.repo.localCommits==1,"existing remote and local commits")
    check(gitplan.repo.dirty==1 && !gitplan.suggested.contains("ignored/asset.txt"),"working copy and ignored status")
    let approved=try svc.archive(gitplan,selected:gitplan.suggested.union(["ignored/asset.txt"]),address:remote.path,allowed:{true},progress:{_ in})
    check(approved.receipt.parts.count==3 && (try? svc.fresh(gitplan)) != nil,"explicit resource inclusion and index preservation")
    let nested=project.appendingPathComponent("inner")
    try write(nested,"README.md","nested")
    _=try git(nested,["init","--template=","-q"])
    let problem=try plan(project)
    check(!problem.blockers.isEmpty && !problem.entries.contains{$0.path.hasPrefix("inner/") && $0.selectable},"nested repository blocked")
    try verifyArchiveRollback()
    print("Archive regression:",checks,"checks passed")
    try verifyHost();try verifyReviewedFiles();try checkBatch();try verifyProjectQueue()
    print("GitHub and file selection:",checks,"checks passed")
}
do{try run()}catch{print("Archive test stopped after",checks,"checks",error.localizedDescription);exit(1)}
