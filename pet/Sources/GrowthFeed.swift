import CoreServices
import Foundation
import Darwin

enum GrowthKind:String,Codable,CaseIterable {
    case cache="应用缓存",tools="开发缓存",output="渲染与媒体",build="编译产物",work="项目文件"
    case downloads="下载",temporary="临时工作",models="模型",archive="归档与安装包",swap="系统交换"
    var consequence:String {
        switch self{
        case .cache,.tools:return "可尝试重新生成。只复核已知缓存，清理后可能重新下载或编译。"
        case .build:return "有些产物能重建，也可能夹着安装包和交付件。先核对构建用途。"
        case .output:return "可能是唯一画面、母版或音轨。误删会让剪辑缺素材。"
        case .temporary:return "任务可能还在写。先看任务是否结束，再检查可重建的副本。"
        case .work:return "可能还有原稿和未提交的修改，先保留工程。"
        case .downloads,.archive:return "可能是离线包或回退版本。确认还有来源再取舍。"
        case .models:return "可能是本机唯一的权重或模型。先确认能否重新获取。"
        case .swap:return "系统会自行调节交换空间。不要删除交换文件，可先检查内存压力。"
        }
    }
}
struct GrowthZone:Hashable,Codable{
    let kind:GrowthKind
    let label:String
    var name:String{label==kind.rawValue ? label:label+" · "+kind.rawValue}
    static let swap=GrowthZone(kind:.swap,label:"系统交换")
}
struct GrowthLocations {
    let home:String
    let temporary:String
    let audit:String?
    init(home:String=NSHomeDirectory(),temporary:String=NSTemporaryDirectory(),audit:String?=nil){
        self.home=home
        if let canonical=realpath(temporary,nil){self.temporary=String(cString:canonical);free(canonical)}
        else{self.temporary=temporary}
        self.audit=audit
    }
    var roots:[String]{
        let relative=["Documents","Desktop","Downloads","WorkBuddy","IdeaProjects","Developer","Projects","work","Workspace","Studio","AndroidStudioProjects","src","code","Movies","Pictures","Library/Caches","Library/Developer","Library/Application Support","Library/Logs",".codex/visualizations",".gradle/caches",".cargo/registry",".npm/_cacache",".cache"]
        return relative.map{home+"/"+$0}+Array(Set([temporary,"/private/tmp"]))
    }
    static let banned=Set(".local .git .env .ssh .config .aws .gnupg .secrets keychains keychain .docker .kube messages mail sessions chats history conversations private secrets chat accounts cookies passwords auth credentials wallet certificates personal".split(separator:" ").map(String.init))
    static let development=Set("deriveddata build target .build .next node_modules .gradle intermediates dist .venv .swiftpm modules".split(separator:" ").map(String.init))
    static let cache=Set(["cache","caches","code cache","gpucache","cacheddata","cache_data","mediacache","media cache","shadercache","cache storage","cachestorage","cachedextensions"])
    static let film=Set("jpeg jpg png webp mp4 mov hevc h264 m4v exr wav mp3 tif tiff webm mkv frames".split(separator:" ").map(String.init))
    static let package=Set("apk ipa jar zip rar gz bz2 tar xz 7z dmg pkg aab aar".split(separator:" ").map(String.init))
    static let model=Set("safetensors gguf pt ckpt onnx pth blend fbx gltf glb".split(separator:" ").map(String.init))
    static func display(_ raw:String,default fallback:String)->String{
        guard (2...48).contains(raw.count),!raw.contains("@"),!raw.hasPrefix("."),!raw.contains("/"),
              !raw.unicodeScalars.contains(where:{$0.properties.generalCategory == .control || $0.properties.generalCategory == .format}),
              raw.range(of:#"[a-fA-F0-9]{12,}|[0-9]{8,}|(?i:token|password|credential|\.local|secret|api[_-]?key|密钥|隐私)"#,options:.regularExpression)==nil else{return fallback}
        return raw
    }
    func zone(_ path:String)->GrowthZone?{
        guard path.utf8.count<2048,!path.contains("/../"),!path.contains("/./") else{return nil}
        let rel:String
        var kind:GrowthKind = .work
        var label="工作目录"
        if path.hasPrefix(home+"/"){rel=String(path.dropFirst(home.count+1))}
        else if path.hasPrefix(temporary+"/") || path.hasPrefix("/private/tmp/"){rel="__temp/"+String(path.dropFirst(path.hasPrefix(temporary+"/") ? temporary.count+1:13))}
        else{return nil}
        let parts=rel.split(separator:"/").map(String.init)
        guard parts.count>=2 else{return nil}
        let low=parts.map{$0.lowercased()}
        guard !low.dropLast().contains("x"),!low.contains(where: {Self.banned.contains($0) || $0.hasPrefix(".env") || $0.hasPrefix("application-local") ||
            $0.hasPrefix("id_rsa") || $0.hasSuffix(".key") || $0.hasSuffix(".pem") || $0.hasSuffix(".sqlite") || $0.hasSuffix(".db") ||
            $0.contains("credential") || $0.contains("secret") || $0.contains("password") || $0.contains("keychain") ||
            $0.contains("密钥") || $0.contains("私密") || $0.contains("聊天记录") || $0.hasSuffix(".photoslibrary") || $0.hasSuffix(".app") && low[0]=="library" && low.count<4 }) else{return nil}
        if let audit,path.hasPrefix(audit+"/"){return GrowthZone(kind:.build,label:"本轮隔离验证")}
        let ext=((low.last ?? "") as NSString).pathExtension
        let partial=["part","crdownload","download","aria2","partial"].contains(ext)
        if low[0]=="library"{
            guard low.count>=4 else{return nil}
            if low[1]=="application support"{
                guard low.dropFirst(3).dropLast().contains(where:Self.cache.contains) else{return nil}
                kind = .cache
            }else if low[1]=="caches"{kind = .cache}
            else if low[1]=="developer"{kind = .tools}
            else if low[1]=="logs"{kind = .temporary}
            else{return nil}
            label=Self.display(parts[2],default:kind.rawValue)
        }else if low[0]=="__temp"{
            kind = .temporary
            let top=low[1]
            if top.hasPrefix("go-build") || top.hasPrefix("swift-"){label="编译工具"}
            else if top.hasPrefix("whale-"){label="鲸鱼娘验证"}
            else if top.hasPrefix("com.apple"){label="macOS"}
            else{label=kind.rawValue}
        }else if low[0]==".codex" && low[1]=="visualizations"{
            kind = .temporary;label="Codex"
        }else if [".gradle",".npm",".cargo",".cache"].contains(low[0]){
            guard low[0]==".cache" || [".gradle/caches",".npm/_cacache",".cargo/registry"].contains(low[0]+"/"+low[1]) else{return nil}
            kind = .tools;label=low[0]==".cache" ? (parts.count>2 ? Self.display(parts[1],default:"工具"):"工具"):String(low[0].dropFirst())
        }else{
            guard ["documents","desktop","downloads","workbuddy","ideaprojects","developer","projects","work","workspace","studio","androidstudioprojects","src","code","movies","pictures"].contains(low[0]) else{return nil}
            if partial{kind = .downloads}
            else if low.dropLast().contains(where:Self.development.contains){kind = .build}
            else if Self.film.contains(ext){kind = .output}
            else if Self.model.contains(ext){kind = .models}
            else if Self.package.contains(ext){kind = .archive}
            else if low[0]=="downloads"{kind = .downloads}
            let idx=low.lastIndex(where:{["work","projects","outputs","workspace"].contains($0)}).map{$0+1} ?? (low[1]=="chatgpt" ? 2:1)
            label=idx<parts.count-1 ? Self.display(parts[idx],default:parts[0]):parts[0]
        }
        return GrowthZone(kind:partial ? .downloads:kind,label:label)
    }
}

/// Serial delivery, no database or filenames written by the event source.
final class GrowthEvents {
    typealias Handler=(String,UInt32,UInt64)->Void
    private var stream:FSEventStreamRef?
    private final class Box{
        let handler:Handler
        init(_ value:@escaping Handler){handler=value}
    }
    private let box:Box
    init(handler:@escaping Handler){box=Box(handler)}
    func start(roots:[String],queue:DispatchQueue,device:dev_t?=nil,since:UInt64=UInt64.max)->Bool{
        let roots=roots.filter{FileManager.default.fileExists(atPath:$0)}
        guard stream==nil,!roots.isEmpty else{return false}
        var context=FSEventStreamContext(version:0,info:Unmanaged.passUnretained(box).toOpaque(),retain:{p in
            if let p{_=Unmanaged<Box>.fromOpaque(p).retain()};return p
        },release:{p in if let p{Unmanaged<Box>.fromOpaque(p).release()}},copyDescription:nil)
        let cb:FSEventStreamCallback={_,raw,count,paths,flags,ids in
            guard let raw else{return}
            let me=Unmanaged<Box>.fromOpaque(raw).takeUnretainedValue()
            let names=paths.assumingMemoryBound(to:UnsafeMutablePointer<CChar>.self)
            for i in 0..<count{if let p=String(validatingUTF8:names[i]){me.handler(p,flags[i],ids[i])}}
        }
        let flags=FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf)
        if let device{
            stream=FSEventStreamCreateRelativeToDevice(nil,cb,&context,device,roots.map{String($0.dropFirst())} as CFArray,since,2,flags)
        }else{stream=FSEventStreamCreate(nil,cb,&context,roots as CFArray,since,1.5,flags)}
        guard let stream else{return false}
        FSEventStreamSetDispatchQueue(stream,queue)
        guard FSEventStreamStart(stream) else{stop();return false}
        return true
    }
    func stop(){
        if let s=stream{FSEventStreamStop(s);FSEventStreamInvalidate(s);FSEventStreamRelease(s);stream=nil}
    }
    deinit{stop()}
}
