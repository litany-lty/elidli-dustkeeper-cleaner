import Foundation
import CryptoKit
import Darwin

struct ArchiveIssue: LocalizedError {
    let note:String
    init(_ text:String){note=text}
    var errorDescription:String?{note}
    static let changed=ArchiveIssue("项目或保留设置有变化。请返回重新检查，不会沿用原来的确认。")
    static let unsafe=ArchiveIssue("请选择主目录中独立的项目文件夹。不能选择用户目录、系统位置、云盘、链接或上层工作区。")
    static let verify=ArchiveIssue("远端版本、文件清单或内容未能核实。请检查仓库是否可用，项目会留在本机。")
    static let protected=ArchiveIssue("这里包含你选择保留的内容。请先查看保护设置。")
    static let cancelled=ArchiveIssue("已停止。若上传已经发出，仓库可能已有新分支。未移除本地项目。")
}
final class ArchiveStop {
    private let lock=NSLock()
    private var flag=false
    func stop(){lock.lock();flag=true;lock.unlock()}
    func check() throws {
        lock.lock();let stopped=flag;lock.unlock()
        if stopped{throw ArchiveIssue.cancelled}
    }
}
struct ArchiveID:Codable,Equatable {
    let dev:Int32
    let ino,links:UInt64
    let mode:UInt16
    let flags,owner:UInt32
    let size,allocated,birth,modified,changed:Int64
    init(_ s:stat){
        func ns(_ t:timespec)->Int64{Int64(t.tv_sec) &* 1_000_000_000 &+ Int64(t.tv_nsec)}
        dev=s.st_dev;ino=s.st_ino;links=UInt64(s.st_nlink);mode=s.st_mode;flags=s.st_flags;owner=s.st_uid
        size=s.st_size;allocated=s.st_blocks*512;birth=ns(s.st_birthtimespec);modified=ns(s.st_mtimespec);changed=ns(s.st_ctimespec)
    }
    var dir:Bool{mode & S_IFMT == S_IFDIR}
    var regular:Bool{mode & S_IFMT == S_IFREG}
    var link:Bool{mode & S_IFMT == S_IFLNK}
    var executable:Bool{mode & 0o111 != 0}
    func sameNode(_ b:Self)->Bool{dev==b.dev && ino==b.ino && owner==b.owner && mode==b.mode && birth==b.birth}
    func moved(_ b:Self)->Bool{sameNode(b) && modified==b.modified && size==b.size && flags==b.flags && links==b.links}
    static func read(_ path:String)throws->Self{
        var s=stat()
        guard lstat(path,&s)==0 else{throw ArchiveIssue.changed}
        return Self(s)
    }
    static func at(_ dir:Int32,_ name:String)throws->Self{
        var s=stat()
        guard fstatat(dir,name,&s,AT_SYMLINK_NOFOLLOW)==0 else{throw ArchiveIssue.changed}
        return Self(s)
    }
    static func descriptor(_ fd:Int32)throws->Self{
        var s=stat()
        guard fstat(fd,&s)==0 else{throw ArchiveIssue.changed}
        return Self(s)
    }
}
enum ArchiveFS {
    static let folder=O_RDONLY|O_DIRECTORY|O_NOFOLLOW_ANY|O_CLOEXEC
    static func fd(_ dir:String)throws->Int32 {
        let handle=open(dir,folder)
        guard handle>=0 else{throw ArchiveIssue.unsafe}
        return handle
    }
    static func children(_ dir:Int32)throws->[String]{
        let copy=openat(dir,".",O_DIRECTORY|O_RDONLY|O_CLOEXEC)
        guard copy>=0 else{throw ArchiveIssue.changed}
        guard let stream=fdopendir(copy) else{close(copy);throw ArchiveIssue.changed}
        defer{closedir(stream)}
        var names=[String]()
        while true{
            errno=0
            guard let p=readdir(stream) else{if errno != 0{throw ArchiveIssue.changed};break}
            let n=withUnsafePointer(to:&p.pointee.d_name){ptr in ptr.withMemoryRebound(to:CChar.self,capacity:1024){String(validatingUTF8:$0)}}
            guard let n else{throw ArchiveIssue.unsafe}
            if n=="." || n==".."{continue}
            guard safeComponent(n) else{throw ArchiveIssue("有无法安全还原的文件名，请先在访达中检查控制字符或特殊路径。")}
            names.append(n)
        }
        return names.sorted{$0.utf8.lexicographicallyPrecedes($1.utf8)}
    }
    static func safeComponent(_ n:String)->Bool{
        !n.isEmpty && n != "." && n != ".." && n.utf8.count<=768 && !n.contains("/") && !n.contains(":") &&
        !n.contains("\\") && !n.unicodeScalars.contains{$0.properties.generalCategory == .format || $0.properties.generalCategory == .control}
    }
    static func absolute(_ path:String)->Bool{
        path.hasPrefix("/") && path.dropFirst().components(separatedBy:"/").allSatisfy(safeComponent)
    }
    static func safePath(_ path:String)->Bool{
        !path.isEmpty && path.utf8.count<950 && path.components(separatedBy:"/").allSatisfy{safeComponent($0) && $0.lowercased() != ".git"}
    }
    static func key(_ s:String)->String{s.precomposedStringWithCanonicalMapping.lowercased()}
    static func under(_ path:String,_ parent:String)->Bool{
        let p=key(path),r=key(parent)
        return p==r || p.hasPrefix(r+"/")
    }
    static func intersects(_ a:String,_ b:String)->Bool{under(a,b) || under(b,a)}
    static func hex<D:Sequence>(_ bytes:D)->String where D.Element==UInt8{
        let digits=Array("0123456789abcdef".utf8)
        return String(decoding:bytes.flatMap{[digits[Int($0>>4)],digits[Int($0&15)]]},as:UTF8.self)
    }
    static func digest(_ data:Data)->String{hex(SHA256.hash(data:data))}
    static func data(root:String,path:String,id:ArchiveID,limit:Int64=100*1024*1024)throws->Data{
        guard id.regular,id.links==1,id.size<=limit,id.size>=0,id.owner==getuid(),id.flags & 0x40000000==0 else{throw ArchiveIssue.changed}
        let d=try fd(root);defer{close(d)}
        let h=openat(d,path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW_ANY|O_NONBLOCK)
        guard h>=0 else{throw ArchiveIssue.changed}
        let f=FileHandle(fileDescriptor:h,closeOnDealloc:true);defer{try? f.close()}
        guard try ArchiveID.descriptor(h)==id else{throw ArchiveIssue.changed}
        let bytes=try f.read(upToCount:Int(id.size)+1) ?? Data()
        guard bytes.count==id.size,try ArchiveID.descriptor(h)==id else{throw ArchiveIssue.changed}
        return bytes
    }
    static func exists(_ path:String)->Bool{var s=stat();return lstat(path,&s)==0 || errno != ENOENT}
    static func volume(_ path:String)->Int64?{
        var s=statfs()
        guard statfs(path,&s)==0 else{return nil}
        return Int64(s.f_bavail)*Int64(s.f_bsize)
    }
}
enum ArchiveRole:String,Codable{
    case code="源码与脚本",setup="工程与依赖清单",notes="文档",asset="必要资源",manual="其他文件"
    case ignored="Git 忽略的文件",large="大文件",generated="构建与依赖",sensitive="私密或本机资料"
    case link="链接与特殊文件",nested="嵌套仓库",metadata="原 Git 记录",pointer="LFS 指针",oversize="超出归档上限"
    var suggested:Bool{[Self.code,.setup,.notes,.asset].contains(self)}
    var optional:Bool{suggested || self == .manual || self == .ignored || self == .large}
}
struct ArchiveEntry:Identifiable{
    let path:String
    let file:ArchiveID
    var role:ArchiveRole
    var hash=""
    var hasHomePath=false
    var status=""
    var id:String{path}
    var selectable:Bool{role.optional && file.regular && !hash.isEmpty}
    var suggested:Bool{selectable && role.suggested}
}
struct ArchiveRepo {
    var remote=""
    var git=false
    var submodules=false
    var head=""
    var branches=0,localCommits=0,stashes=0,staged=0,removed=0,dirty=0,untracked=0,ignored=0
    var note=""
    var summary:String{
        if !git{return "普通文件夹 · 不会在原目录初始化 Git"}
        var parts=["分支 \(branches)","未提交 \(dirty)","未跟踪 \(untracked)","忽略 \(ignored)"]
        if staged>0{parts.append("暂存区有 \(staged) 项差异")}
        if removed>0{parts.append("已缺失 \(removed) 项")}
        return parts.joined(separator:" · ")
    }
}
struct ArchiveSnapshot {
    let root:String
    let parent:ArchiveID
    let nodes:[String:ArchiveID]
    let entries:[ArchiveEntry]
    let repo:ArchiveRepo
    let blockers:[String]
    let disk:Int64
    let emptyFolders:Int
    var name:String{(root as NSString).lastPathComponent}
    var suggested:Set<String>{Set(entries.filter(\.suggested).map(\.path))}
    func selected(_ names:Set<String>)throws->[ArchiveEntry]{
        let files=entries.filter{names.contains($0.path)}
        guard names.count==files.count,files.allSatisfy(\.selectable) else{throw ArchiveIssue.changed}
        return files
    }
    func matches(_ other:Self,renamed:Bool=false)->Bool{
        guard parent.sameNode(other.parent),nodes.count==other.nodes.count else{return false}
        for (k,v) in nodes{
            guard let b=other.nodes[k],(k.isEmpty && renamed ? v.moved(b):v==b) else{return false}
        }
        return true
    }
}
struct ArchiveScope{
    let home:String
    let ledger:String
    var forbidden=[String]()
    var held=Set<String>()
    var denyAll=false
    static var live:Self{
        let path=NSHomeDirectory()
        return Self(home:path,ledger:path+"/.dustkeeper-pet/git-archives-v1")
    }
    func check(_ root:String)throws{
        guard !denyAll,!forbidden.contains(where:{ArchiveFS.intersects(root,$0)}) else{throw ArchiveIssue.protected}
        guard root.hasPrefix(home+"/"),root.utf8.count<850,ArchiveFS.absolute(root),
              !ArchiveFS.intersects(root,ledger),!ArchiveFS.under(Bundle.main.executablePath ?? Bundle.main.bundlePath,root),
              !ArchiveFS.under(FileManager.default.currentDirectoryPath,root) else{throw ArchiveIssue.unsafe}
        let parts=String(root.dropFirst(home.count+1)).components(separatedBy:"/")
        let containers:Set<String>=["documents","desktop","applications","downloads","movies","pictures","music","public","sites","projects","developer","workspace","repos","work","workbuddy","ideaprojects","src","code","studio","androidstudioprojects","videos"]
        guard let first=parts.first,!parts.isEmpty,(parts.count>1 || !containers.contains(first.lowercased())),
              parts.allSatisfy({part in
                  let low=part.lowercased()
                  return ArchiveFS.safeComponent(part) && !part.hasPrefix(".") &&
                  !["library","applications","icloud","icloud drive","mobile documents","dropbox","google drive","onedrive","cloudstorage","node_modules","vendor","trash"].contains(low) &&
                  ![".app",".bundle",".photoslibrary",".photolibrary",".framework",".sparsebundle",".fcpbundle",".vmwarevm",".pvm"].contains(where:low.hasSuffix)
              }) else{throw ArchiveIssue.unsafe}
        var cursor=home
        for p in parts.dropLast(){
            cursor+="/"+p
            if ArchiveFS.exists(cursor+"/.git"){throw ArchiveIssue("这是另一个仓库的子目录。请选择独立的项目根目录。")}
        }
        let parent=(root as NSString).deletingLastPathComponent
        let pd=try ArchiveFS.fd(parent);defer{close(pd)}
        let fd=try ArchiveFS.fd(root);defer{close(fd)}
        let node=try ArchiveID.descriptor(fd),base=try ArchiveID.descriptor(pd)
        guard node.owner==getuid(),base.owner==getuid(),node.dev==base.dev,base.mode & 0o022==0,
              node.flags & 0x40000000==0 else{throw ArchiveIssue.unsafe}
        if parts.count==1 && !ArchiveFS.exists(root+"/.git"){
            throw ArchiveIssue("请从文稿、桌面或开发目录中选择具体项目。")
        }
    }
    func validateHolds(_ entries:[ArchiveEntry])throws{
        if held.isEmpty{return}
        for e in entries{
            let f=e.file
            let id=ArchiveFS.digest(Data("\(f.ino):\(f.modified):\(f.changed):\(f.size)".utf8))
            if held.contains(id){throw ArchiveIssue.protected}
        }
    }
}
enum ArchivePolicy{
    static let generated:Set<String>=["node_modules",".build",".gradle",".next",".nuxt",".parcel-cache",".turbo",".vite","__pycache__",".pytest_cache",".mypy_cache",".cache",".dart_tool","deriveddata",".swiftpm",".venv","venv","build","target","dist","coverage","pods","vendor","out","bower_components"]
    static let setup:Set<String>=["makefile","dockerfile","gemfile","gemfile.lock","go.mod","go.sum","package.json","package-lock.json","npm-shrinkwrap.json","pnpm-lock.yaml","yarn.lock","cargo.lock","cargo.toml","requirements.txt","pyproject.toml","poetry.lock","uv.lock","composer.json","composer.lock","cmakelists.txt","build.gradle","build.gradle.kts","settings.gradle","pom.xml","gradlew","podfile","podfile.lock","package.swift","package.resolved","bun.lockb","bun.lock","project.godot","mix.exs","deno.json","deno.jsonc","meson.build","build.sbt","project.yml","gradlew.bat","mvnw","mvnw.cmd","pubspec.yaml","pubspec.lock","gradle-wrapper.properties","libs.versions.toml",".gitignore",".gitattributes","tsconfig.json"]
    static let code=Set("swift m mm h c cpp hpp cc cxx cs fs fsx vb rs go js jsx mjs cjs ts tsx mts cts html htm css scss sass less vue svelte py java kts kt scala sbt groovy gradle rb php lua dart sh bash zsh pl r lua ex exs erl hrl clj cljs hs ml mli zig nim cu cuh asm s sol jl sql proto graphql glsl metal wgsl gd tscn mtl shader".split(separator:" ").map(String.init))
    static let resources=Set("png svg jpg jpeg webp avif gif icns ico ttf otf woff woff2 storyboard xib strings xcassets usdz obj glb gltf fbx blend psd wav mp3 mp4 mov json yaml yml toml xml gradle properties pbxproj xcscheme plist xcconfig".split(separator:" ").map(String.init))
    static let privateNames=Set("credentials secrets private keychain keys credentials.json password-store identity auth authkey profiles .ssh .gnupg .aws .azure .kube .docker .local .config .idea .vscode .npmrc .netrc .pypirc id_rsa id_ed25519 passwords wallet .ds_store .env auth.json .git-credentials .gitmodules application-local.yml google-services.json googleservice-info.plist local.properties users userdata personal customer-data xcuserdata".split(separator:" ").map(String.init))
    static func sourceType(_ path:String)->String?{
        let leaf=(path as NSString).lastPathComponent.lowercased()
        let ext=(leaf as NSString).pathExtension
        if ext=="kt" || ext=="kts"{return "Kotlin"}
        if ext=="java"{return "Java"}
        if ext=="swift"{return "Swift"}
        if ext=="py"{return "Python"}
        if ext=="rs"{return "Rust"}
        if ["ts","tsx","js","jsx","mjs","cjs","vue","svelte"].contains(ext){return "网页脚本"}
        if setup.contains(leaf) || ["xcodeproj","pbxproj","csproj","xcconfig","sln","vcxproj","gradle"].contains(ext){return "工程配置"}
        return code.contains(ext) ? "其他源码":nil
    }
    static func missingSources(_ excluded:[ArchiveEntry])->[ArchiveEntry]{excluded.filter(isSource)}
    static func isSource(_ file:ArchiveEntry)->Bool{
        guard file.role != .metadata && sourceType(file.path) != nil else{return false}
        let parts=file.path.lowercased().components(separatedBy:"/")
        return parts.contains("src") || (file.role != .generated && !parts.contains(where:generated.contains))
    }
    static func omission(_ files:[ArchiveEntry])->String{
        guard !files.isEmpty else{return ""}
        var kinds=[String:Int]()
        for file in files{kinds[sourceType(file.path) ?? "其他源码",default:0]+=1}
        let labels=kinds.sorted{$0.value==$1.value ? $0.key<$1.key:$0.value>$1.value}.prefix(3)
        let names=labels.map{"\($0.key) \($0.value) 份"}.joined(separator:"、")
        let locked=files.filter{!$0.selectable}.count
        return "缺少源码或工程配置 · "+names+(kinds.count>3 ? "等":"")+"。"+(locked>0 ? "\(locked) 份已锁定。":"")+"恢复后可能无法运行，请保留原项目。"
    }
    static func privatePath(_ p:String)->Bool{
        let name=(p as NSString).lastPathComponent.lowercased()
        let ext=(name as NSString).pathExtension
        if ["key","pem","cert","der","pfx","p12","sqlite","sqlite3","db","mobileprovision","cer","keychain","jks","keystore","env","kdbx","asc","ppk","rdp","csv","tsv","xls","xlsx","vcf","log","bak","tfstate"].contains(ext){return true}
        return p.lowercased().split(separator:"/").contains{part in
            privateNames.contains(String(part)) || part.hasPrefix(".env") || part.hasSuffix(".env") ||
            part.contains("secret") || part.contains("password") || part.contains("credential") ||
            part.contains(".local.") || part.contains("private_key") || part.contains("private-key") ||
            part.contains("access_token") || part.contains("apikey") || part.contains("api_key") || part.contains("access-key") || part.contains("auth_token") ||
            part.contains("密钥") || part.contains("私密") || part.contains("密码") || part.contains("个人资料") ||
            part.hasPrefix("env.") || part.hasPrefix("application-local") || part.hasPrefix("application-prod") || part.hasPrefix("id_rsa") ||
            part.hasPrefix("id_ed25519") || part.hasPrefix(".envrc") || part.hasPrefix("service-account")
        }
    }
    static func automation(_ path:String)->Bool{
        let p="/"+path.lowercased()
        return p.contains("/.github/workflows/") || p.contains("/.circleci/") ||
            ["/.gitlab-ci.yml","/azure-pipelines.yml","/bitbucket-pipelines.yml","/jenkinsfile"].contains(where:p.hasSuffix)
    }
    static func role(_ p:String,_ f:ArchiveID)->ArchiveRole{
        if automation(p){return .sensitive}
        let parts=p.lowercased().components(separatedBy:"/"),name=parts.last ?? ""
        let ext=(name as NSString).pathExtension
        if privatePath(p){return .sensitive}
        if parts.contains(where:generated.contains) && (["psd","blend","aep","prproj","fig","ai","kra","sketch","docx","pdf","wav","mov","mp4","zip"].contains(ext) || parts.contains("originals")) && f.size<=100*1024*1024{return .manual}
        if parts.contains(where:generated.contains) || ["o","pyc","class","dylib","tmp","pyo"].contains(ext){return .generated}
        if f.size>100*1024*1024{return .oversize}
        if f.size>20*1024*1024{return .large}
        if setup.contains(name){return .setup}
        if parts.contains(where:{$0.hasPrefix(".")}){return .manual}
        if name.hasPrefix("license") || name.hasPrefix("readme") || ["txt","adoc","rst","md","markdown"].contains(ext){return .notes}
        if ["csproj","xcodeproj","pbxproj","xcconfig","sln","vcxproj","fsproj"].contains(ext){return .setup}
        if code.contains(ext){return .code}
        if name.hasPrefix("config.") || name.hasPrefix("settings.") || name.hasPrefix("appsettings.") || name.hasPrefix("application."){return .manual}
        if resources.contains(ext) && !["personal","backup","users","data","private","logs","outputs","exports"].contains(where:parts.contains){return .asset}
        return .manual
    }
    static let sensitive=try! NSRegularExpression(pattern:#"(?i)(-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|(?:sk-|gh[pousr]_|github_pat_|AKIA|AIza|xox[baprs]-)[A-Za-z0-9_-]{12,}|(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|authorization|private[_-]?key)[\s"']{0,8}[:=][\s"']{0,8}[^\s"']{3,}|(?<![a-z])[a-z]+://[^/\s:@]+:[^@\s]+@|bearer\s+[a-z0-9._-]{8,})"#)
    static func mentionsHome(_ data:Data)->Bool{
        let prefix=Data((NSHomeDirectory()+"/").utf8)
        guard !data.isEmpty,prefix.count>2 else{return false}
        return data.range(of:prefix) != nil
    }
    static func inspect(_ data:Data)->ArchiveRole?{
        if data.starts(with:Data("version https://git-lfs.github.com/spec/".utf8)){return .pointer}
        if data.count>0 && data.prefix(8192).contains(0){
            if data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff]){return .sensitive}
            return nil
        }
        let text=String(decoding:data,as:UTF8.self)
        return sensitive.firstMatch(in:text,range:NSRange(text.startIndex...,in:text))==nil ? nil:.sensitive
    }
}

struct ArchiveScanner{
    let scope:ArchiveScope
    let stop:ArchiveStop
    func list(_ root:String,renamed:Bool=false)throws->ArchiveSnapshot{
        if !renamed{try scope.check(root)}
        let fd=try ArchiveFS.fd(root);defer{close(fd)}
        let rootID=try ArchiveID.descriptor(fd),parent=try ArchiveID.read((root as NSString).deletingLastPathComponent)
        var nodes=["":rootID],entries=[ArchiveEntry](),blocks=Set<String>(),disk:Int64=0,empty=0
        var keys=Set<String>()
        func walk(_ dir:Int32,_ rel:String,_ depth:Int,_ hidden:ArchiveRole?)throws{
            try stop.check()
            guard depth<100 else{throw ArchiveIssue.unsafe}
            let names=try ArchiveFS.children(dir)
            if names.isEmpty && hidden==nil && !rel.isEmpty{empty+=1}
            let embedded = !rel.isEmpty && names.contains{ArchiveFS.key($0)==".git"} && hidden != .metadata
            if embedded{blocks.insert("包含嵌套仓库或子模块，请分别归档。")}
            if names.contains("HEAD") && names.contains("objects") && names.contains("refs") && hidden != .metadata{
                blocks.insert("项目内有独立的 Git 对象库，不能整目录移除。")
                if rel.isEmpty{throw ArchiveIssue("这是裸仓库。请选择包含实际工程文件的项目。")}
            }
            for name in names{
                try stop.check()
                let path=rel.isEmpty ? name:rel+"/"+name
                guard path.utf8.count<950,nodes.count<400000,keys.insert(ArchiveFS.key(path)).inserted else{
                    throw ArchiveIssue("目录过大、路径过长或文件名冲突，无法完整核对。请选择更小的独立项目。")
                }
                let id=try ArchiveID.at(dir,name)
                guard id.dev==rootID.dev,id.flags & 0x40000000==0 else{throw ArchiveIssue("遇到挂载目录或尚未下载的云端文件，未继续。")}
                nodes[path]=id
                let low=path.lowercased()
                if id.dir && name.lowercased()==".local"{throw ArchiveIssue("项目含本机私有目录，未读取。请选择可独立归档的其他项目。")}
                if id.owner != getuid() || id.flags & 0x00060006 != 0 || (id.dir && id.mode & 0o300 != 0o300){blocks.insert("项目含其他用户的文件或锁定项目。")}
                if id.regular && id.links != 1{blocks.insert("有硬链接，不能确定外部文件是否依赖此目录。")}
                if low==".git" && !id.dir{throw ArchiveIssue("这是链接的工作树或子模块。请选择它所属的独立仓库。")}
                if low==".git/worktrees" || low==".git/commondir" || low==".git/objects/info/alternates" || low==".git/modules" || low==".gitmodules"{
                    blocks.insert("项目关联其他工作树、对象库或子模块，需先解除依赖。")
                }
                if low==".git/index.lock" || low==".git/head.lock" || low==".git/merge_head" || low==".git/rebase-merge" || low==".git/rebase-apply"{
                    blocks.insert("Git 操作尚未结束，请完成后重新检查。")
                }
                let policy:ArchiveRole?=hidden ?? (embedded ? .nested:low==".git" ? .metadata:nil)
                if id.dir{
                    let next=openat(dir,name,ArchiveFS.folder)
                    guard next>=0 else{throw ArchiveIssue("部分目录没有读取权限，未继续。")}
                    defer{close(next)}
                    guard try ArchiveID.descriptor(next)==id else{throw ArchiveIssue.changed}
                    try walk(next,path,depth+1,policy)
                    guard try ArchiveID.descriptor(next)==id else{throw ArchiveIssue.changed}
                }else{
                    if !id.regular && !id.link{blocks.insert("含运行中的套接字或设备文件。")}
                    if id.link && policy == .metadata{blocks.insert("Git 记录含外部链接。")}
                    if id.regular && id.links==1{disk+=ArchiveFS.exclusive(root+"/"+path,id) ?? 0}
                    let role:ArchiveRole
                    if let policy{role=policy}
                    else if !id.regular || id.links != 1 || id.owner != getuid(){role = .link}
                    else {role=ArchivePolicy.role(path,id)}
                    entries.append(.init(path:path,file:id,role:role))
                }
            }
        }
        try walk(fd,"",0,nil)
        guard try ArchiveID.descriptor(fd)==rootID,try ArchiveID.read(root)==rootID else{throw ArchiveIssue.changed}
        guard !entries.isEmpty else{throw ArchiveIssue("文件夹是空的。请选择有源码或作品的项目。")}
        try scope.validateHolds(entries)
        return ArchiveSnapshot(root:root,parent:parent,nodes:nodes,entries:entries,repo:ArchiveRepo(),blockers:blocks.sorted(),disk:disk,emptyFolders:empty)
    }
    func plan(_ root:String,coreOnly:Bool=false)throws->ArchiveSnapshot{
        let raw=try list(root)
        var files=raw.entries,repo=ArchiveRepo(),blocks=raw.blockers,meta=ArchiveGitIndex()
        if raw.nodes[".git"] != nil{
            if coreOnly{throw ArchiveIssue("这里有独立的 Git 历史。请单独查看未推送记录、分支和暂存栈。")}
            repo.git=true
            if raw.nodes[".git/config"]?.regular==true && raw.nodes[".git/HEAD"]?.regular==true &&
               !raw.entries.contains(where:{$0.role == .metadata && $0.file.link}){
                do{meta=try ArchiveGitIndex.inspect(root,entries:files,stop:stop);repo=meta.repo}
                catch{try stop.check();throw ArchiveIssue("原仓库状态无法完整核对，请先检查 Git 配置、未完成的合并或索引。")}
            }else{throw ArchiveIssue("Git 记录异常，未读取仓库。")}
        }
        if repo.submodules{blocks.append("有子模块，请单独保留依赖的仓库。")}
        var remaining:Int64=4*1024*1024*1024
        // Spend the inspection budget on the smallest source/manifest
        // entries before any media. Preserve canonical receipt order.
        let ranks=files.map{ArchiveCorePolicy.wanted($0) ? 0:1}
        let order=files.indices.sorted{a,b in
            if ranks[a] != ranks[b]{return ranks[a]<ranks[b]}
            if files[a].file.size != files[b].file.size{return files[a].file.size<files[b].file.size}
            return a<b
        }
        var members=0
        for i in order {
            try stop.check()
            let f=files[i],path=f.path
            if coreOnly && ranks[i] != 0{continue}
            if coreOnly && members>=80000{files[i].role = .oversize;continue}
            if f.role == .metadata || f.role == .link || f.role == .nested || f.role == .sensitive{continue}
            if f.role == .generated && meta.index[path]==nil{continue}
            if f.role == .generated{files[i].role = .manual}
            if f.file.size>100*1024*1024 || f.file.size>remaining{files[i].role = .oversize;continue}
            remaining-=f.file.size
            let data=try ArchiveFS.data(root:root,path:path,id:f.file)
            if coreOnly && (ArchiveCorePolicy.risk(data) || ArchivePolicy.mentionsHome(data)){
                files[i].role = .sensitive
                continue
            }
            if let category=ArchivePolicy.inspect(data){
                files[i].role=category
                if category == .pointer{blocks.append("存在 LFS 指针，原始大文件尚未核实。")}
                continue
            }
            if coreOnly{members+=1}
            files[i].hasHomePath=ArchivePolicy.mentionsHome(data)
            files[i].hash=ArchiveFS.digest(data)
            if repo.git{
                if meta.ignored.contains(path){files[i].role = .ignored;files[i].status="已忽略";repo.ignored+=1}
                else if let indexed=meta.index[path]{
                    let input=Data("blob \(data.count)\0".utf8)+data
                    let hash=indexed.count==40 ? ArchiveFS.hex(Insecure.SHA1.hash(data:input)):ArchiveFS.digest(input)
                    if indexed != hash || meta.executables.contains(path) != f.file.executable{
                        files[i].status="工作区有改动";repo.dirty+=1
                    }else if meta.staged.contains(path){files[i].status="已暂存"}
                }else{files[i].status="未跟踪";repo.untracked+=1}
            }
        }
        let result=ArchiveSnapshot(root:root,parent:raw.parent,nodes:raw.nodes,entries:files,repo:repo,blockers:Array(Set(blocks)).sorted(),disk:raw.disk,emptyFolders:raw.emptyFolders)
        guard try result.matches(list(root)) else{throw ArchiveIssue.changed}
        return result
    }
}

