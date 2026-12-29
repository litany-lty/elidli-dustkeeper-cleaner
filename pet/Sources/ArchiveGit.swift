import Foundation
import Darwin

struct ArchiveEndpoint:Equatable{
    let value:String
    let transport:String
    var local:Bool{transport=="file"}
    static let invalid=ArchiveIssue("请用已有仓库的 HTTPS、SSH 地址或选择本机裸仓库。地址中不要包含密码、令牌、查询参数。")
    static func credentialLike(_ s:String)->Bool{
        let lower=s.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if lower.contains("://"),let url=URLComponents(string:lower),url.password != nil{return true}
        return ((lower.hasPrefix("https:") || lower.hasPrefix("http:")) && lower.contains("@")) ||
            ["ghp_","github_pat_","glpat-","gitea_","access_token=","token=","password=","x-token-auth","oauth2:"].contains(where:lower.contains)
    }
    static func parse(_ input:String)throws->Self{
        let s=input.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !s.isEmpty,s.utf8.count<950,!credentialLike(s),!s.contains("?"),!s.contains("#"),
              !s.unicodeScalars.contains(where:{$0.value<32 || $0.value==127}) else{throw invalid}
        if s.hasPrefix("/") || s.hasPrefix("file:///"){
            let path=s.hasPrefix("/") ? s:URL(string:s)?.path ?? ""
            guard path.hasPrefix("/"),path != "/",ArchiveFS.absolute(path),
                  !path.contains("\\"),!path.contains(":"),!path.contains("/.local/"),
                  !path.contains("/.git/"),!path.hasSuffix("/.git") else{throw invalid}
            return Self(value:path,transport:"file")
        }
        func match(_ p:String,_ t:String)->Bool{t.range(of:p,options:.regularExpression) != nil}
        func validPath(_ path:String)->Bool{
            !path.isEmpty && path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy{
                !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix("-") &&
                    match(#"^[a-zA-Z0-9_.~+@-]+$"#,String($0))
            }
        }
        if match(#"^[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[a-zA-Z0-9][a-zA-Z0-9_.-]*:"# ,s){
            guard let split=s.firstIndex(of:":"),validPath(String(s[s.index(after:split)...])) else{throw invalid}
            return Self(value:s,transport:"ssh")
        }
        guard let u=URLComponents(string:s),let proto=u.scheme,let host=u.host,!host.isEmpty,u.password==nil,
              !s.contains("%"), !s.contains("\\"),u.fragment==nil,u.query==nil,
              match(#"^[A-Za-z0-9][A-Za-z0-9.-]*$"#,host),!host.contains(".."),
              u.port.map({(1...65535).contains($0)}) ?? true,u.path.hasPrefix("/"),
              validPath(String(u.path.dropFirst())) else{throw invalid}
        if proto=="ssh"{
            if let user=u.user,!match(#"^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,40}$"#,user){throw invalid}
        }else{
            guard u.user==nil,!s.contains("@"),proto=="https" || (proto=="http" && host=="127.0.0.1" && (u.port ?? 0)>1023) else{throw invalid}
        }
        return Self(value:s,transport:proto)
    }
    func check(excluding root:String)throws{
        if local{
            guard !ArchiveFS.intersects(root,value) else{throw ArchiveIssue("目标仓库必须在整个项目以外，请选择另一个已有仓库。")}
            let fd=try ArchiveFS.fd(value);defer{close(fd)}
            guard try ArchiveID.descriptor(fd).owner==getuid(),
                  try ArchiveID.at(fd,"HEAD").regular,try ArchiveID.at(fd,"config").regular,
                  try ArchiveID.at(fd,"objects").dir,try ArchiveID.at(fd,"refs").dir,
                  !ArchiveFS.exists(value+"/objects/info/alternates"),!ArchiveFS.exists(value+"/commondir") else{throw Self.invalid}
        }
    }
}

/// Git runs in a clean, private repository. No source index, attributes,
/// clean/smudge filters, template hooks or user-defined URL rewrites are used.
final class ArchiveGit {
    var hub:HubDestination?
    let scratch:URL
    let stop:ArchiveStop
    private let base:[String:String]
    init(_ stop:ArchiveStop)throws{
        self.stop=stop
        let fm=FileManager.default
        guard let resolved=realpath(fm.temporaryDirectory.path,nil) else{throw ArchiveIssue.unsafe}
        defer{free(resolved)}
        scratch=URL(fileURLWithPath:String(cString:resolved),isDirectory:true).appendingPathComponent("whale-git-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        base=["PATH":"/usr/bin:/bin:/usr/sbin:/sbin","HOME":scratch.path,"LC_ALL":"C","LANG":"C",
              "GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1","GIT_ATTR_NOSYSTEM":"1",
              "GIT_TERMINAL_PROMPT":"0","GIT_ASKPASS":"/usr/bin/false","SSH_ASKPASS":"/usr/bin/false",
              "GIT_OPTIONAL_LOCKS":"0","GIT_NO_LAZY_FETCH":"1","GIT_NO_REPLACE_OBJECTS":"1",
              "GIT_CEILING_DIRECTORIES":scratch.path,"GIT_PROTOCOL_FROM_USER":"0",
              "GIT_AUTHOR_NAME":"Whale Archive","GIT_AUTHOR_EMAIL":"archive@localhost.invalid",
              "GIT_COMMITTER_NAME":"Whale Archive","GIT_COMMITTER_EMAIL":"archive@localhost.invalid"]
    }
    deinit{try? FileManager.default.removeItem(at:scratch)}
    func buffer()throws->FileHandle{
        let p=scratch.appendingPathComponent(UUID().uuidString).path
        let fd=open(p,O_CREAT|O_EXCL|O_CLOEXEC|O_RDWR|O_NOFOLLOW_ANY,0o600)
        guard fd>=0 else{throw ArchiveIssue("临时空间不足，请先留出归档和回读空间。")}
        guard unlink(p)==0 else{close(fd);throw ArchiveIssue.unsafe}
        return FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    }
    @discardableResult
    func run(_ args:[String],input:FileHandle?=nil,endpoint:ArchiveEndpoint?=nil,
             at:URL?=nil,ok:Set<Int32>=[0],error:ArchiveIssue=ArchiveIssue.verify,
             timeout:Double=180,program:String="/usr/bin/git")throws->FileHandle{
        try stop.check()
        var env=base
        env["GIT_ALLOW_PROTOCOL"]=endpoint?.transport ?? ""
        var settings=["-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false","-c","core.untrackedCache=false","-c","core.precomposeunicode=false","-c","core.quotePath=false","-c","core.pager=cat","-c","maintenance.auto=false","-c","gc.auto=0","-c","http.followRedirects=false","-c","credential.interactive=false","-c","fetch.fsckObjects=true","-c","receive.fsckObjects=true","-c","protocol.ext.allow=never"]
        if let hub,let endpoint{
            guard hub.valid,endpoint.value==hub.target.url,endpoint.transport=="https",let tool=HubCLI.tool else{throw HubCLI.changed}
            // Keep git itself on the isolated HOME. Only the official helper
            // sees the user's home when invoked for this verified endpoint.
            env["WHALE_GH_HOME"]=NSHomeDirectory()
            env["GH_CONFIG_DIR"]=HubCLI.config
            env["GH_HOST"]="github.com";env["GH_PROMPT_DISABLED"]="1";env["GH_NO_UPDATE_NOTIFIER"]="1"
            settings+=["-c","credential.helper=","-c","credential.https://github.com.helper=!HOME=\"$WHALE_GH_HOME\" "+tool+" auth git-credential"]
        }else if endpoint?.transport=="https"{settings+=["-c","credential.helper=osxkeychain"]}
        if endpoint?.transport=="ssh"{
            env["SSH_AUTH_SOCK"]=ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
            env["GIT_SSH_COMMAND"]="/usr/bin/ssh -oBatchMode=yes -oStrictHostKeyChecking=yes -oClearAllForwardings=yes -oConnectTimeout=15"
        }
        let output=try buffer()
        let p=Process()
        p.executableURL=URL(fileURLWithPath:program)
        p.currentDirectoryURL=at ?? scratch
        p.arguments=program=="/usr/bin/git" ? settings+args:args
        p.environment=env
        if let input{try input.seek(toOffset:0);p.standardInput=input}else{p.standardInput=FileHandle.nullDevice}
        p.standardOutput=output;p.standardError=program=="/usr/sbin/lsof" ? output:FileHandle.nullDevice
        do{try p.run()}catch{throw ArchiveIssue("无法启动本机 Git 或文件占用检查工具。请先检查开发工具是否可用。")}
        let until=ProcessInfo.processInfo.systemUptime+timeout
        while p.isRunning{
            do{try stop.check()}catch{if p.isRunning{p.terminate()};throw error}
            if ProcessInfo.processInfo.systemUptime>until{
                if p.isRunning{p.terminate()}
                throw ArchiveIssue("等待仓库或本机检查超时，未自动重试。请检查目标仓库与网络。")
            }
            Thread.sleep(forTimeInterval:0.015)
        }
        try stop.check()
        guard p.terminationReason == .exit,ok.contains(p.terminationStatus) else{throw error}
        try output.seek(toOffset:0)
        return output
    }
    func bytes(_ args:[String],input:Data?=nil,endpoint:ArchiveEndpoint?=nil,at:URL?=nil,ok:Set<Int32>=[0],error:ArchiveIssue=ArchiveIssue.verify)throws->Data{
        var stream:FileHandle?
        if let input{stream=try buffer();try stream?.write(contentsOf:input)}
        let r=try run(args,input:stream,endpoint:endpoint,at:at,ok:ok,error:error)
        guard try r.seekToEnd()<=96*1024*1024 else{throw ArchiveIssue.verify}
        try r.seek(toOffset:0)
        return try r.readToEnd() ?? Data()
    }
    func text(_ args:[String],at:URL?=nil,ok:Set<Int32>=[0])throws->String{
        let data=try bytes(args,at:at,ok:ok)
        guard let value=String(data:data,encoding:.utf8) else{throw ArchiveIssue.verify}
        return value.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    func create()throws{
        try run(["init","--bare","--quiet","--template=","--object-format=sha1",scratch.path])
    }
    func validate(_ address:ArchiveEndpoint,root:String)throws{
        try address.check(excluding:root)
        if address.local{
            let path=address.value+"/config"
            let m=try ArchiveID.read(path)
            let data=try ArchiveFS.data(root:address.value,path:"config",id:m,limit:1<<20)
            guard let lines=String(data:data,encoding:.utf8)?.lowercased(), !lines.contains("[include"),
                  !lines.contains("worktree"),!lines.contains("hookspath"),!lines.contains("promisor"),
                  !lines.contains("alternates"),!lines.contains("uploadpack"),!lines.contains("receivepack"),
                  try text(["config","--no-includes","--file",path,"--bool","core.bare"])=="true" else{throw ArchiveEndpoint.invalid}
        }
    }
}
struct ArchiveGitIndex {
    var repo=ArchiveRepo()
    var index=[String:String]()
    var executables=Set<String>(),staged=Set<String>(),ignored=Set<String>()
    static func inspect(_ root:String,entries:[ArchiveEntry],stop:ArchiveStop)throws->Self{
        let runner=try ArchiveGit(stop)
        var meta=Self()
        meta.repo.git=true
        let file=root+"/.git/config"
        let origin=try runner.text(["config","--file",file,"--no-includes","--get","remote.origin.url"],ok:[0,1])
        var raw=origin
        if raw.isEmpty{
            let remotes=try runner.text(["config","--file",file,"--no-includes","--get-regexp","^remote\\..*\\.url$"],ok:[0,1]).split(separator:"\n")
            if remotes.count==1,let url=remotes.first?.split(separator:" ",maxSplits:1).last{raw=String(url)}
        }
        if raw.isEmpty==false && !raw.hasPrefix("/") && !raw.contains(":") && !raw.contains("@"){
            let absolute=(root as NSString).appendingPathComponent(raw)
            if let actual=realpath(absolute,nil){
                defer{free(actual)}
                raw=String(cString:actual)
            }
        }
        if let endpoint=try? ArchiveEndpoint.parse(raw),(!endpoint.local || !ArchiveFS.intersects(endpoint.value,root)){
            meta.repo.remote=endpoint.value
        }else if !raw.isEmpty{meta.repo.note="旧地址不安全或无法确认，请重新选择仓库。"}
        let prefix=["--git-dir="+root+"/.git","--work-tree="+root]
        let at=URL(fileURLWithPath:root,isDirectory:true)
        let head=try runner.text(prefix+["rev-parse","--verify","--quiet","HEAD"],at:at,ok:[0,1])
        meta.repo.head=head
        var tracked=[String:String]()
        if !head.isEmpty{
            let tree=try runner.bytes(prefix+["ls-tree","-rz",head],at:at)
            for row in tree.split(separator:0){
                guard let t=String(data:row,encoding:.utf8),let pos=t.firstIndex(of:"\t") else{throw ArchiveIssue.changed}
                let fields=t[..<pos].split(separator:" ")
                guard fields.count==3 else{throw ArchiveIssue.changed}
                tracked[String(t[t.index(after:pos)...])]=String(fields[2])
            }
        }
        let index=try runner.bytes(prefix+["ls-files","--stage","-z"],at:at)
        for row in index.split(separator:0){
            guard let t=String(data:row,encoding:.utf8),let pos=t.firstIndex(of:"\t") else{throw ArchiveIssue.changed}
            let fields=t[..<pos].split(separator:" ")
            guard fields.count==3,fields[2]=="0" else{throw ArchiveIssue.changed}
            let path=String(t[t.index(after:pos)...])
            meta.index[path]=String(fields[1])
            if fields[0]=="100755"{meta.executables.insert(path)}
            if fields[0]=="160000"{meta.repo.submodules=true;meta.repo.note="有子模块，不能完整归档原仓库。"}
        }
        meta.staged=Set(tracked.keys).union(meta.index.keys).filter{tracked[$0] != meta.index[$0]}
        meta.repo.staged=meta.staged.count
        meta.repo.removed=Set(tracked.keys).union(meta.index.keys).subtracting(Set(entries.map(\.path))).count
        meta.repo.branches=try runner.text(prefix+["for-each-ref","--format=%(objectname)","refs/heads"],at:at).split(separator:"\n").count
        meta.repo.stashes=try runner.text(prefix+["stash","list","--format=%H"],at:at).split(separator:"\n").count
        let local=try runner.text(prefix+["rev-list","--count","--branches","HEAD","--not","--remotes"].filter{!head.isEmpty || $0 != "HEAD"},at:at)
        guard let number=Int(local) else{throw ArchiveIssue.changed}
        meta.repo.localCommits=number
        let paths=entries.filter{$0.role.optional && meta.index[$0.path]==nil}.map(\.path)
        if !paths.isEmpty{
            let ignored=try runner.bytes(prefix+["check-ignore","-z","--stdin"],input:Data((paths.joined(separator:"\0")+"\0").utf8),at:at,ok:[0,1])
            meta.ignored=Set(ignored.split(separator:0).map{String(decoding:$0,as:UTF8.self)})
        }
        return meta
    }
}
