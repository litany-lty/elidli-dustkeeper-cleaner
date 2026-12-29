import Foundation
import Darwin

/// The bulk path offers a portable source snapshot. Large media, generated
/// pages and private configuration are never swept into a core by size alone.
enum ArchiveCorePolicy{
    static let scripts:Set<String>=["py","js","ts","jsx","tsx","mjs","cjs","swift","c","h","go","rs","kt","kts","java","cpp","cc","hpp","cs","vue","css","scss","gd","glsl","metal","dart","lua","sh","zsh","bash","html","htm","svelte","php","rb","r","shader","wgsl","mm","m","groovy","gradle","tscn","pbxproj","xcconfig","csproj","fsproj","sln","toml"]
    static let essential:Set<String>=["package.json","package-lock.json","yarn.lock","pnpm-lock.yaml","tsconfig.json","requirements.txt","requirements-dev.txt","cmakelists.txt","pyproject.toml","cargo.lock","cargo.toml","uv.lock","go.mod","go.sum","makefile","pom.xml","pubspec.yaml","package.swift","package.resolved","podfile","project.godot","dockerfile","gradle-wrapper.properties","libs.versions.toml","androidmanifest.xml","gemfile","bun.lock","composer.json","poetry.lock"]
    static let prohibited=["/users/","/home/","c:\\users\\","file:///","private key","x-api-key","x-auth-token","api_secret","aws_secret","-----begin ","github_pat_","ghp_","sk-proj-","eyjhbgcio","authorization:","access_token=","cookie:","data:application/zip","data:image/",";base64,","localhost:","127.0.0.1:","http://","https://","/volumes/","/tmp/","/var/","/private/var/","/private/tmp/"]
    static let contact=try! NSRegularExpression(pattern:#"(?i)((?<![a-z0-9._%+-])[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}|\b1[3-9][0-9]{9}\b|https?://[^/ \t\r\n@]+@)"#)
    static func allowedName(_ p:String)->Bool{
        let pieces=p.lowercased().components(separatedBy:"/"),n=pieces.last ?? ""
        guard !pieces.contains(where:{$0.hasPrefix(".") || ["local","private","secrets","session","sessions","history","logs","cache","node_modules","vendor","temp","scratch","sandbox","keys","data","models","backup","android-sdk","sdk","recordings","record","config","configs","profiles","user","account","accounts"].contains($0)}),
              !ArchivePolicy.privatePath(p),!ArchivePolicy.automation(p),
              !["config.","application.","settings.","application-","config-","env-","credential","profile.","auth.","secrets.","auth_","secret_","google-services.","account.","connection.","server.local","database."].contains(where:n.hasPrefix)
        else{return false}
        return true
    }
    static func wanted(_ entry:ArchiveEntry)->Bool{
        let leaf=(entry.path as NSString).lastPathComponent.lowercased()
        let ext=(leaf as NSString).pathExtension
        guard entry.file.regular,entry.file.links==1,entry.file.owner==getuid(),
              ![.metadata,.link,.nested,.generated,.oversize,.sensitive,.ignored,.pointer].contains(entry.role),
              allowedName(entry.path),entry.file.size<=8*1024*1024 else{return false}
        if essential.contains(leaf) || ["readme.md","license","licence","license.md","license.txt","copying"].contains(leaf){return true}
        return scripts.contains(ext) && entry.file.size<=2*1024*1024
    }
    static func risk(_ data:Data)->Bool{
        guard !data.contains(0),let text=String(data:data,encoding:.utf8) else{return true}
        let low=text.lowercased()
        let bytes=Data(low.utf8)
        return prohibited.contains{bytes.range(of:Data($0.utf8)) != nil} || contact.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)) != nil
    }
}

struct ArchiveBatchItem:Equatable{
    let root:String
    let seal:String
    let parts:[ArchivePart]
    let disk:Int64
    let omitted:Int
    let generated:Int
    let locked:Int
    let omittedCode:Int
    let tooLarge:Int
    let media:Int
    let models:Int
    let images:Int
    let links:Int
    let blockers:[String]
    var name:String{(root as NSString).lastPathComponent}
    var upload:Int64{parts.reduce(0){$0+$1.size}}
    var allowed:Bool{(1...80000).contains(parts.count) && blockers.isEmpty}
    var removable:Bool{allowed && links==0}
    var complete:Bool{removable && omitted==0}
    var notice:String{
        if let b=blockers.first{return b}
        if parts.isEmpty{return "没有可打包的核心文件，保留原项目。"}
        if omittedCode>0{return "\(omittedCode) 份源码或工程配置未选入，恢复后可能无法运行。"}
        if locked>0{return "\(locked) 份隐私或本机资料不上传，先保留原目录。"}
        if links>0{return "含 \(links) 个链接，外部资源不会跟随恢复。"}
        if tooLarge>0{return "有 \(tooLarge) 份文件超过单文件上限。"}
        if models>0{return "另有 \(models) 份工程或模型，恢复核心不能代替原素材。"}
        if media+images>0{return "\(media+images) 份图片或音视频留在本机。旧剪辑可能需要它们。"}
        if omitted>generated{return "有 \(omitted-generated) 份其他文件不会恢复。"}
        return generated>0 ? "只留下源码与清单，构建依赖需重新安装。":"当前普通文件都能纳入归档。"
    }
    init(_ p:ArchiveSnapshot,items:[ArchiveEntry],omittedItems:[ArchiveEntry])throws{
        guard !p.repo.git,items.allSatisfy({ArchiveCorePolicy.wanted($0) && !$0.hasHomePath}) else{throw ArchiveIssue.changed}
        root=p.root;seal=try ArchiveService.sourceSeal(p);parts=items.map(ArchivePart.init);disk=p.disk;omitted=omittedItems.count
        generated=omittedItems.filter{$0.role == .generated}.count
        locked=omittedItems.filter{$0.role == .sensitive}.count
        omittedCode=ArchivePolicy.missingSources(omittedItems).count
        tooLarge=omittedItems.filter{$0.file.size>100*1024*1024}.count
        links=omittedItems.filter{$0.file.link}.count
        let ext=omittedItems.map{($0.path as NSString).pathExtension.lowercased()}
        images=ext.filter{["png","jpg","jpeg","webp","tif","tiff","exr","svg","avif"].contains($0)}.count
        media=ext.filter{["wav","mp3","aif","flac","mov","mp4","webm","hevc","mkv","h264"].contains($0)}.count
        models=ext.filter{["blend","psd","aep","glb","gltf","fbx","obj","usdz","ai","prproj","pt","safetensors"].contains($0)}.count
        let dangerous=omittedItems.contains { f in
            let ext=(f.path as NSString).pathExtension.lowercased()
            if ["key","pem","jks","sqlite","sqlite3","kdbx","pfx","p12","keystore","mobileprovision","db"].contains(ext){return true}
            return (ArchivePolicy.privatePath(f.path) && !["csv","log","tsv"].contains(ext)) ||
                f.path.split(separator:"/").contains(where:{$0.hasPrefix(".") && $0 != ".DS_Store" && !ArchivePolicy.generated.contains($0.lowercased())}) ||
                f.path.lowercased().contains("application-local")
        }
        blockers=p.blockers+(dangerous ? ["包含本机私有资料或隐藏目录，请保留项目。"]:[])
    }
}
