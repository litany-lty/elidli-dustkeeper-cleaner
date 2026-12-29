import Foundation
import Darwin

/// A proposal contains identities, never an action, selection or permission.
struct ReviewFile:Codable,Equatable,Identifiable{
    let path:String
    let device:Int32
    let inode,parent:UInt64
    let size,exclusive,changed,modified:Int64
    var id:UInt64{inode}
    var dir:String{(path as NSString).deletingLastPathComponent}
    var name:String{(path as NSString).lastPathComponent}
    var stamp:String{ArchiveFS.digest(Data("\(inode):\(modified):\(changed):\(size)".utf8))}
    enum Kind:String,CaseIterable{
        case cargo="编译依赖",stream="视频裸流",image="图片和序列帧",android="安卓测试组件",trialPackage="旧测试安装包"
        var warning:String{
            switch self{
            case .trialPackage:return "清理后无法直接重装这个测试版本。请先保留最新和回退版本。"
            case .android:return "移除后，此处镜像或模拟器不能使用。再次下载可能需要网络，旧版可能已下架。"
            case .cargo:return "重新编译需要工具链，可能要联网。"
            case .stream:return "可能丢失未剪入成片的镜头，不能保证能从视频还原。"
            case .image:return "可能是唯一画面。剪辑、网页或动画可能缺图，需要重新制作。"
            }
        }
    }
    static func discoveryCandidate(_ path:String)->Bool{
        let parts=path.lowercased().components(separatedBy:"/")
        let file=parts.last ?? "",ext=(file as NSString).pathExtension
        let exclude=["master","final","original","source","backup","delivery","release-art","定稿","成品","成片","保留","母版","原图","原始"]
        guard !parts.contains(where:{component in exclude.contains(where:component.hasPrefix)}) else{return false}
        if ["h264","hevc"].contains(ext) || path.contains("target/debug/deps/") || path.contains("target/release/deps/"){return true}
        let hints=["render","frames","test","trial","preview","comparison","compare","proof","verification","check","review","snapshot","对比","验收","对照","试渲","试拍","截图","渲染"]
        let numbered=file.range(of:#"\d{3,}\.[a-z]+$"#,options:.regularExpression) != nil
        return ["png","jpg","jpeg","exr","webp","tiff","tif","avif"].contains(ext) &&
            (numbered || parts.contains(where:{component in hints.contains(where:component.hasPrefix)}))
    }
    // Support only the emulator distribution or a single Google APIs
    // system-image leaf. Never accept user AVDs, projects or the SDK root.
    var component:String?{
        let p=path.components(separatedBy:"/")
        guard let j=p.firstIndex(of:".avdsdk"),j>=2,j+2<p.count,
              p.prefix(j).filter({$0==".avdsdk"}).isEmpty else{return nil}
        var last=j+1
        if p[last]=="system-images"{
            guard j+5<p.count,p[j+2].range(of:#"^android-[0-9]{1,3}$"#,options:.regularExpression) != nil,
                  ["google_apis","default","google_apis_playstore"].contains(p[j+3]),
                  ["arm64-v8a","x86_64","x86","armeabi-v7a"].contains(p[j+4]) else{return nil}
            last=j+4
        }else if p[last] != "emulator"{return nil}
        guard !p.dropFirst(last+1).contains(where:{$0.hasSuffix(".avd") || $0=="snapshots"}) else{return nil}
        return p[0...last].joined(separator:"/")
    }
    // Manual manifests only. Never broaden discovery to APKs in Downloads,
    // production projects, app data, publishing or update directories.
    var isolatedPackage:Bool{
        let p=path.lowercased().components(separatedBy:"/")
        guard p.count>=8,p[0]==".codex",p[1]=="visualizations",
              p[2].count==4,p[3].count==2,p[4].count==2,
              p[2...4].allSatisfy({Int($0) != nil}),UUID(uuidString:p[5]) != nil,
              name.lowercased().hasSuffix(".apk"),size>0,exclusive>0,
              max(changed,modified)/1_000_000_000<=Int64(Date().timeIntervalSince1970)-86400 else{return false}
        let deny=["release","publish","prod","signed","archive","artifact","dist","backup","rollback","ota","update","delivery","official","baseline","winner","latest","final","store","保留","回退","备份","交付","发布","原件","正式","上架","定稿","最新版"]
        return p.dropFirst(6).allSatisfy{part in !part.hasPrefix(".") && !deny.contains(where:part.contains)}
    }
    var kind:Kind?{
        if isolatedPackage{return .trialPackage}
        if component != nil{return .android}
        let ext=(name as NSString).pathExtension.lowercased()
        if ext=="h264" || ext=="hevc"{return .stream}
        if ["jpg","jpeg","png","webp","exr","tiff","tif","avif"].contains(ext){return .image}
        if cargoRoot != nil && ["rlib","rmeta","o","dylib","a","d","pcm",""].contains(ext){return .cargo}
        return nil
    }
    var cargoRoot:String?{
        for marker in ["/target/debug/deps","/target/release/deps"] where dir.hasSuffix(marker){
            return String(dir.dropLast(marker.count))
        }
        return nil
    }
    // An emulator installation includes redistribution notices and a
    // bundled CA list. Only these relative names in a complete, verified
    // component can pass. Never relax exclusions on Git or individual files.
    private var installationResource:Bool{
        guard let root=component,root.hasSuffix("/emulator"),!ArchivePolicy.privatePath(root) else{return false}
        return ["NOTICE.csv","._NOTICE.csv","lib/ca-bundle.pem"].contains(String(path.dropFirst(root.count+1)))
    }
    var valid:Bool{
        guard inode>0,parent>0,size>0,exclusive>0,exclusive<(1<<47),size<(1<<47),modified>0,changed>0,
              kind != nil,ArchiveFS.safePath(path),(!ArchivePolicy.privatePath(path) || installationResource),!ArchivePolicy.automation(path) else{return false}
        let p=path.components(separatedBy:"/")
        let extra=[".minimax/bunny/spaces/",".codex/visualizations/",".workbuddy/workspace/sessions/"].contains(where:path.hasPrefix)
        let roots:Set<String>=["Downloads","Desktop","Documents","Movies","Pictures","Developer","Projects","WorkBuddy","IdeaProjects","workspace","code","src","repos","Studio","Work","AndroidStudioProjects","Videos","Downloads.old"]
        guard (2...22).contains(p.count),extra || roots.contains(p[0]) else{return false}
        for (i,s) in p.enumerated(){
            let l=s.lowercased()
            let sdkPart=component != nil && (s==".avdsdk" || (i==p.count-1 && ["._NOTICE.txt","._LICENSE","._source.properties","._NOTICE.csv"].contains(s)))
            if (l.hasPrefix(".") && !(extra && i==0) && !sdkPart) ||
                ["applications","library","icloud drive","cloudstorage","mobile documents","dropbox","google drive","onedrive","node_modules","trash","backups.backupdb"].contains(l) ||
                [".app",".framework",".appex",".bundle",".photoslibrary",".photolibrary",".vmwarevm",".fcpbundle",".utm"].contains(where:l.hasSuffix){return false}
        }
        return true
    }
    static func current(_ path:String,home:String)throws->Self{
        guard ArchiveFS.safePath(path) else{throw ArchiveIssue.unsafe}
        let absolute=home+"/"+path
        let d=try ArchiveFS.fd((absolute as NSString).deletingLastPathComponent)
        defer{close(d)}
        let folder=try ArchiveID.descriptor(d),f=try ArchiveID.at(d,(path as NSString).lastPathComponent)
        guard folder.owner==getuid(),folder.mode & 0o022==0,folder.dev==f.dev,f.regular,f.links==1,f.owner==getuid(),
              f.flags & 0x40068006==0,let bytes=ArchiveFS.exclusive(absolute,f),bytes>0 else{throw ArchiveIssue.changed}
        return Self(path:path,device:f.dev,inode:f.ino,parent:folder.ino,size:f.size,exclusive:bytes,changed:f.changed,modified:f.modified)
    }
    func sameIdentity(as other:Self)->Bool{
        // APFS may attribute more blocks to a surviving clone. Bytes are a
        // measurement, never an identifier or a reason to include a new path.
        path.utf8.elementsEqual(other.path.utf8) && device==other.device && inode==other.inode &&
        parent==other.parent && size==other.size && modified==other.modified && changed==other.changed
    }
    func matches(_ id:ArchiveID)->Bool{
        id.regular && id.links==1 && id.owner==getuid() && id.ino==inode && id.dev==device && id.size==size &&
        id.flags & 0x40068006==0 && id.modified==modified && id.changed==changed
    }

    /// Personal previews and validated manifests converge here. Admission is
    /// checked again after opening, locking and measuring the exact object.
    func transfer(home:String,mode:ReviewSelection.Method,trash:ReviewSelection.Trash?,
                  birth:Int64?=nil,allowed:()->Bool)throws->ReviewSelection.Return? {
        guard ArchiveFS.safePath(path) else{throw ArchiveIssue.unsafe}
        let parent=try ArchiveFS.fd(home+"/"+dir)
        defer{close(parent)}
        let folder=try ArchiveID.descriptor(parent)
        guard folder.ino==self.parent,folder.dev==device,folder.owner==getuid(),
              folder.mode & 0o022==0 else{throw ArchiveIssue.changed}
        let fd=openat(parent,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC|O_EXLOCK)
        guard fd>=0 else{throw ArchiveIssue.changed}
        defer{close(fd)}
        let identity=try ArchiveID.descriptor(fd)
        let origin=home+"/"+path
        guard matches(identity) else{throw ArchiveIssue.changed}
        if let birth {
            guard identity.birth==birth else{throw ArchiveIssue.changed}
        }else{
            guard let bytes=ArchiveFS.exclusive(origin,identity),bytes>0 else{throw ArchiveIssue.changed}
        }
        guard allowed() else{throw CancellationError()}
        guard try ArchiveID.at(parent,name)==identity else{throw ArchiveIssue.changed}
        if mode == .permanent {
            guard unlinkat(parent,name,0)==0 else{throw ArchiveIssue.changed}
            return nil
        }
        let url=URL(fileURLWithPath:origin)
        let movedTo:URL?
        if let trash {movedTo=try trash(url)}
        else{movedTo=try ReviewShelf(home:home).park(self,allowed:allowed)}
        guard let to=movedTo,to.isFileURL,to.path != url.path,
              let moved=try? ArchiveID.read(to.path),identity.sameNode(moved),moved.links==1,
              size==moved.size,moved.modified==modified else{throw ArchiveIssue.changed}
        return .init(file:self,destination:to,moved:moved)
    }
}
struct ReviewManifest:Codable {
    let schema:String
    let files:[ReviewFile]
    static let format="dustkeeper.files/1"
    var valid:Bool{
        guard schema==Self.format,(1...60000).contains(files.count) else{return false}
        var paths=Set<String>(),seen=Set<UInt64>()
        return files.allSatisfy{$0.valid && paths.insert(ArchiveFS.key($0.path)).inserted && seen.insert($0.inode).inserted}
    }
    static func unique(_ input:[ReviewFile])throws->[ReviewFile]{
        guard input.count<=120000 else{throw ArchiveIssue.unsafe}
        var names=[String:UInt64](),seen=[UInt64:ReviewFile](),out=[ReviewFile]()
        for item in input{
            let key=ArchiveFS.key(item.path)
            if let previous=seen[item.inode]{
                guard previous==item,previous.path.utf8.elementsEqual(item.path.utf8) else{throw ArchiveIssue.changed}
                continue
            }
            guard names[key]==nil else{throw ArchiveIssue.changed}
            names[key]=item.inode;seen[item.inode]=item;out.append(item)
        }
        guard out.count<=60000 else{throw ArchiveIssue.unsafe}
        return out
    }
    static func load(_ path:String)throws->Self{
        let home=NSHomeDirectory()
        guard path.hasPrefix(home+"/"),path.hasSuffix(".whalelist.json"),ArchiveFS.absolute(path),
              !path.contains("/.local/"),!ArchivePolicy.privatePath((path as NSString).lastPathComponent) else{throw ArchiveIssue("请选择本机的 .whalelist.json 清单。")}
        let file=try ArchiveID.read(path)
        guard file.regular,file.links==1,file.owner==getuid(),file.mode & 0o022==0,file.size>0,file.size<=24<<20,
              file.flags & 0x40000000==0 else{throw ArchiveIssue.unsafe}
        let fd=open(path,O_NOFOLLOW_ANY|O_CLOEXEC|O_RDONLY|O_NONBLOCK)
        guard fd>=0 else{throw ArchiveIssue.unsafe}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? handle.close()}
        guard try ArchiveID.descriptor(fd)==file,let data=try handle.read(upToCount:Int(file.size)+1),
              data.count==file.size,try ArchiveID.descriptor(fd)==file,
              let raw=try? JSONDecoder().decode(Self.self,from:data),let unique=try? Self.unique(raw.files),
              case let m=Self(schema:raw.schema,files:unique),m.valid else{throw ArchiveIssue("清单格式、范围或文件身份未通过核对。没有处理文件。")}
        return m
    }
    static func fingerprint(_ files:[ReviewFile])->String{
        let coder=JSONEncoder();coder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        return ArchiveFS.digest((try? coder.encode(files)) ?? Data())
    }
}
struct ReviewSelection{
    let scope:ArchiveScope
    let stop:ArchiveStop
    typealias Activity=()throws->Set<UInt64>
    var activity:Activity=ReviewSelection.openInodes
    enum Method{case stage,permanent}
    struct Return{
        let file:ReviewFile
        let destination:URL
        let moved:ArchiveID
        func restore(home:String,allowed:(String)->Bool={_ in false})->Bool{
            restoredIdentity(home:home,allowed:allowed) != nil
        }
        func restoredIdentity(home:String,allowed:(String)->Bool,authorized:()->Bool={true})->ArchiveID?{
            guard (file.valid || allowed(file.path)),destination.isFileURL else{return nil}
            let original=home+"/"+file.dir
            guard let to=try? ArchiveFS.fd(original) else{return nil}
            defer{close(to)}
            guard let from=try? ArchiveFS.fd(destination.deletingLastPathComponent().path) else{return nil}
            defer{close(from)}
            let n=destination.lastPathComponent
            guard let p=try? ArchiveID.descriptor(to),p.owner==getuid(),p.ino==file.parent,p.dev==file.device,
                  (try? ArchiveID.at(from,n))==moved,moved.regular,moved.links==1,moved.ino==file.inode,
                  moved.dev==file.device,moved.size==file.size,moved.modified==file.modified,authorized(),
                  (try? ArchiveID.at(from,n))==moved,
                  renameatx_np(from,n,to,file.name,UInt32(RENAME_EXCL))==0,
                  let returned=try? ArchiveID.at(to,file.name),moved.sameNode(returned) else{return nil}
            ReviewShelf(home:home).forget(destination,original:file.path)
            return returned
        }
    }
    typealias Trash=(URL)throws->URL?
    struct Outcome{
        var returns=[Return]()
        var removed=[ReviewFile]()
        var stopped=false
        var bytes:Int64{removed.reduce(0){$0+$1.exclusive}}
    }
    static func openInodes()throws->Set<UInt64>{
        // Request process IDs and file IDs only, never file names or arguments.
        let p=Process(),pipe=Pipe()
        let issue=ArchiveIssue("无法核实哪些文件正在使用，已停止。")
        p.executableURL=URL(fileURLWithPath:"/usr/sbin/lsof")
        p.arguments=["-nP","-FpiD"]
        p.standardInput=FileHandle.nullDevice;p.standardOutput=pipe;p.standardError=pipe
        p.environment=["PATH":"/usr/bin:/bin","LC_ALL":"C"]
        try p.run()
        DispatchQueue.global().asyncAfter(deadline:.now()+12){[weak p] in if let p,p.isRunning{p.terminate()}}
        let data=pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus==0,data.count<64<<20 else{throw issue}
        var ids=Set<UInt64>(),ours=false
        for line in String(decoding:data,as:UTF8.self).split(separator:"\n"){
            if line.first=="i",let id=UInt64(line.dropFirst()){ids.insert(id)}
            if line=="p\(getpid())"{ours=true}
            if line.hasPrefix("lsof:"){throw issue}
        }
        guard ours,!ids.isEmpty else{throw issue}
        return ids
    }
    func idleComponents(_ files:[ReviewFile],busy:Set<UInt64>)throws{
        let grouped=Dictionary(grouping:files.filter{$0.component != nil},by:{$0.component!})
        for (component,group) in grouped{
            let root=scope.home+"/"+component
            let fd=try ArchiveFS.fd(root);defer{close(fd)}
            let info=try ArchiveID.descriptor(fd)
            guard info.owner==getuid(),!busy.contains(info.ino) else{throw ArchiveIssue.changed}
            let all=Set(group.map(\.path))
            for name in ["package.xml","source.properties",component.hasSuffix("/emulator") ? "emulator":"system.img"]{
                guard try ArchiveID.at(fd,name).regular,all.contains(component+"/"+name) else{throw ArchiveIssue("不是完整的安卓模拟器或系统镜像清单，未处理。")}
            }
            var found=Set<String>()
            func walk(_ parent:Int32,_ prefix:String,_ depth:Int)throws{
                try stop.check()
                guard depth<16 else{throw ArchiveIssue.unsafe}
                for n in try ArchiveFS.children(parent){
                    let id=try ArchiveID.at(parent,n)
                    guard id.owner==getuid(),id.dev==info.dev,!busy.contains(id.ino) else{throw ArchiveIssue("该组件在使用或状态不明，请保留。")}
                    if id.dir{
                        let sub=openat(parent,n,ArchiveFS.folder)
                        guard sub>=0 else{throw ArchiveIssue.unsafe}
                        defer{close(sub)}
                        guard try ArchiveID.descriptor(sub)==id else{throw ArchiveIssue.changed}
                        try walk(sub,prefix+"/"+n,depth+1)
                    }else{
                        let path=prefix+"/"+n
                        guard id.regular,id.links==1,all.contains(path) else{throw ArchiveIssue.changed}
                        found.insert(path)
                    }
                }
            }
            try walk(fd,component,0)
            guard found==all else{throw ArchiveIssue.changed}
        }
    }
    func available(_ files:[ReviewFile],held:Set<UInt64>,busy:Set<UInt64>)throws->[ReviewFile]{
        let home=scope.home,volume=try ArchiveID.read(home).dev
        guard !scope.denyAll else{throw ArchiveIssue.protected}
        try idleComponents(files,busy:busy)
        let blocked=Set(scope.forbidden.map(ArchiveFS.key))
        var kept=[ReviewFile]()
        for f in files{
            try stop.check()
            guard f.device==volume,f.valid,!held.contains(f.inode),!scope.held.contains(f.stamp),
                  !busy.contains(f.inode),!busy.contains(f.parent) else{continue}
            var p=ArchiveFS.key(home+"/"+f.path),allowed=true
            while !p.isEmpty && p != "/"{
                if blocked.contains(p){allowed=false;break}
                p=(p as NSString).deletingLastPathComponent
            }
            guard allowed,let actual=try? ReviewFile.current(f.path,home:home),f.sameIdentity(as:actual) else{continue}
            if let build=f.cargoRoot{
                guard ["Cargo.lock","Cargo.toml"].allSatisfy({(try? ArchiveID.read(home+"/"+build+"/"+$0))?.regular==true}) else{continue}
            }
            kept.append(actual)
        }
        if files.contains(where:{$0.component != nil}) && kept.count != files.count{throw ArchiveIssue.changed}
        return kept
    }
    private func cargoLock(_ item:ReviewFile)throws->Int32{
        let file=(scope.home+"/"+item.dir as NSString).deletingLastPathComponent+"/.cargo-lock"
        let fd=open(file,O_NOFOLLOW_ANY|O_RDWR|O_CLOEXEC|O_NONBLOCK)
        guard fd>=0 else{throw ArchiveIssue.changed}
        guard let id=try? ArchiveID.descriptor(fd),id.regular,id.owner==getuid(),id.links==1,flock(fd,LOCK_EX|LOCK_NB)==0 else{close(fd);throw ArchiveIssue.changed}
        return fd
    }
    func apply(_ files:[ReviewFile],approval:String,mode:Method = .stage,trash:Trash?=nil,allowed:()->Bool,progress:(Int)->Void)->Outcome{
        var result=Outcome()
        guard !files.isEmpty,ReviewManifest(schema:ReviewManifest.format,files:files).valid,
              !approval.isEmpty,approval==ReviewManifest.fingerprint(files),allowed() else{result.stopped=true;return result}
        let sets=Dictionary(grouping:files.filter{$0.component != nil},by:{$0.component!})
        let ordinary=files.filter{$0.component==nil}
        var batches=stride(from:0,to:ordinary.count,by:512).map{Array(ordinary[$0..<min($0+512,ordinary.count)])}
        batches.append(contentsOf:sets.keys.sorted().compactMap{sets[$0]})
        var locks=[String:Int32](),lost=Set<String>()
        defer{for fd in locks.values{close(fd)}}
        for f in files where f.cargoRoot != nil && locks[f.dir]==nil && !lost.contains(f.dir){
            if let fd=try? cargoLock(f){locks[f.dir]=fd}else{lost.insert(f.dir)}
        }
        var offset=0
        for slice in batches{
            defer{offset+=slice.count;progress(offset)}
            guard allowed(),let active=try? activity() else{result.stopped=true;break}
            guard slice.count<=4096,let checked=try? available(slice,held:[],busy:active) else{continue}
            guard allowed() else{result.stopped=true;break}
            for file in checked where !lost.contains(file.dir) {
                do{
                    guard (try? stop.check()) != nil else{throw CancellationError()}
                    if let backup=try file.transfer(home:scope.home,mode:mode,trash:trash,allowed:{
                        allowed() && (try? stop.check()) != nil
                    }){result.returns.append(backup)}
                    result.removed.append(file)
                }catch is CancellationError{result.stopped=true;return result}
                catch{continue}
            }
        }
        return result
    }
}

/// Local, reversible parking. Each move writes a private recovery record
/// first, operates on one volume, and never replaces the original location.
struct ReviewShelf{
    let home:String
    private var dir:String{home+"/.dustkeeper-pet/manual-returns-v1"}
    private func folder(create:Bool)throws->Int32{
        let h=try ArchiveFS.fd(home);defer{close(h)}
        func child(_ parent:Int32,_ name:String)throws->Int32{
            if create && mkdirat(parent,name,0o700) != 0 && errno != EEXIST{throw ArchiveIssue.unsafe}
            let fd=openat(parent,name,ArchiveFS.folder)
            guard fd>=0 else{throw ArchiveIssue.unsafe}
            guard let d=try? ArchiveID.descriptor(fd),d.owner==getuid(),d.mode & (name=="manual-returns-v1" ? 0o077:0o022)==0 else{close(fd);throw ArchiveIssue.unsafe}
            return fd
        }
        let state=try child(h,".dustkeeper-pet");defer{close(state)}
        return try child(state,"manual-returns-v1")
    }
    func park(_ f:ReviewFile,allowed:()->Bool={true})throws->URL{
        guard ArchiveFS.safePath(f.path),!f.path.hasPrefix(".dustkeeper-pet/") else{throw ArchiveIssue.unsafe}
        let from=try ArchiveFS.fd(home+"/"+f.dir);defer{close(from)}
        let dirID=try ArchiveID.descriptor(from)
        guard dirID.ino==f.parent,dirID.dev==f.device,dirID.owner==getuid() else{throw ArchiveIssue.changed}
        let to=try folder(create:true);defer{close(to)}
        let key=UUID().uuidString.lowercased(),receipt=key+".json"
        let fd=openat(to,receipt,O_CREAT|O_EXCL|O_CLOEXEC|O_WRONLY|O_NOFOLLOW,0o600)
        guard fd>=0 else{throw ArchiveIssue.changed}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var moved=false
        defer{
            try? handle.close()
            if !moved{_=unlinkat(to,receipt,0)}
        }
        try handle.write(contentsOf:JSONEncoder().encode(f))
        try handle.synchronize()
        guard allowed() else{throw CancellationError()}
        guard f.matches(try ArchiveID.at(from,f.name)),renameatx_np(from,f.name,to,key,UInt32(RENAME_EXCL))==0 else{throw ArchiveIssue.changed}
        moved=true
        return URL(fileURLWithPath:dir+"/"+key)
    }
    func entries()->[ReviewSelection.Return]{
        guard let fd=try? folder(create:false) else{return []}
        defer{close(fd)}
        var result=[ReviewSelection.Return]()
        for name in (try? ArchiveFS.children(fd)) ?? [] where name.hasSuffix(".json"){
            let k=String(name.dropLast(5))
            guard UUID(uuidString:k)?.uuidString.lowercased()==k,let file=try? ArchiveID.at(fd,name),
                  file.mode & 0o077==0,file.owner==getuid(),file.regular,file.links==1,file.size<16384,
                  let raw=try? ArchiveFS.data(root:dir,path:name,id:file,limit:16384),
                  let original=try? JSONDecoder().decode(ReviewFile.self,from:raw),ArchiveFS.safePath(original.path),
                  !original.path.hasPrefix(".dustkeeper-pet/"),
                  let now=try? ArchiveID.at(fd,k),now.regular,now.owner==getuid(),now.links==1,
                  original.inode==now.ino,original.device==now.dev,original.size==now.size,original.modified==now.modified else{continue}
            result.append(.init(file:original,destination:URL(fileURLWithPath:dir+"/"+k),moved:now))
        }
        return result
    }
    func forget(_ location:URL,original:String){
        let key=location.lastPathComponent
        guard location.deletingLastPathComponent().path==dir,UUID(uuidString:key)?.uuidString.lowercased()==key,
              let fd=try? folder(create:false) else{return}
        defer{close(fd)}
        let name=key+".json"
        guard let file=try? ArchiveID.at(fd,name),let raw=try? ArchiveFS.data(root:dir,path:name,id:file,limit:16384),
              let entry=try? JSONDecoder().decode(ReviewFile.self,from:raw),entry.path==original else{return}
        _=unlinkat(fd,name,0)
    }
}
