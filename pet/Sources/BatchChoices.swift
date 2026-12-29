import Foundation

struct BatchGroup:Identifiable{
    let root:String
    let kind:ReviewFile.Kind
    let items:[ReviewFile]
    let recommended:Bool
    var id:String{root+"/"+kind.rawValue}
    var project:String{(root as NSString).lastPathComponent}
    var parent:String{((root as NSString).deletingLastPathComponent as NSString).lastPathComponent}
    var bytes:Int64{items.reduce(0){$0+$1.exclusive}}
    var title:String{
        switch kind{
        case .trialPackage:return project+" · 旧测试包"
        case .android:return root.hasSuffix("/emulator") ? "安卓模拟器组件":"安卓系统镜像 · "+project
        case .cargo:return project+" · 编译依赖"
        case .image:return project+" · 渲染和对照图"
        case .stream:return project+" · 视频裸流"
        }
    }
    var reason:String{
        switch kind{
        case .cargo:return recommended ? "依赖清单还在，可重新编译，可能需要联网。":"构建较新或含特殊文件，清掉后可能需要重新配置。"
        case .image:return "可能是唯一画面，移走后剪辑或网页可能缺图。"
        case .stream:return "可能含未剪入成片的镜头，清掉后未必能补回。"
        case .trialPackage:return "失去本地重装和比对旧版的能力，确认已有替代版本再选。"
        case .android:return "影响这套测试环境，重新安装可能找不到原版。"
        }
    }
    var icon:String{
        switch kind{case .trialPackage:return "shippingbox";case .cargo:return "hammer.fill";case .image:return "photo.on.rectangle.angled";case .stream:return "film";case .android:return "desktopcomputer"}
    }
    static func projectRoot(_ file:ReviewFile)->String{
        if let root=file.component ?? file.cargoRoot{return root}
        let parts=file.dir.components(separatedBy:"/")
        if parts.count<=1{return file.dir}
        let markers=["film","render","frames","verification","test","trial","reference","review","image","checks","compare","comparison","draft","preview","outputs","proof","对比","渲染","测试","验收","试印","序列","旧版","截图"]
        for i in 2..<parts.count where markers.contains(where:parts[i].lowercased().hasPrefix){
            return parts.prefix(i).joined(separator:"/")
        }
        if let j=parts.lastIndex(where:{$0=="work" || $0=="projects" || $0=="workspace"}),j+1<parts.count{
            return parts.prefix(j+2).joined(separator:"/")
        }
        return file.dir
    }
    static func make(_ input:[ReviewFile],titles:[String:String]=[:],now:Date=Date())->[Self]{
        var table=[String:[ReviewFile]](),names=[String:String]()
        for file in input{
            guard let kind=file.kind else{continue}
            let root=titles[file.path] ?? projectRoot(file)
            let id=root+"/"+kind.rawValue
            table[id,default:[]].append(file);names[id]=root
        }
        let cutoff=Int64((now.timeIntervalSince1970-7*86400)*1_000_000_000)
        return table.compactMap{(id,files)->Self? in
            guard let first=files.first,let k=first.kind,let root=names[id] else{return nil}
            let recommended=k == .cargo && files.allSatisfy{$0.modified<cutoff && $0.changed<cutoff && ["rlib","rmeta","o","d","pcm"].contains(($0.name as NSString).pathExtension)}
            return Self(root:root,kind:k,items:files,recommended:recommended)
        }.sorted{$0.bytes==$1.bytes ? $0.id<$1.id:$0.bytes>$1.bytes}
    }
    func filtering(_ query:String,only selected:Set<UInt64>?)->Self?{
        let key=query.trimmingCharacters(in:.whitespacesAndNewlines)
        let whole=key.isEmpty || title.localizedCaseInsensitiveContains(key) || root.localizedCaseInsensitiveContains(key)
        if selected==nil && whole{return self}
        let subset=items.filter{(selected?.contains($0.inode) ?? true) && (whole || $0.path.localizedCaseInsensitiveContains(key))}
        guard !subset.isEmpty else{return nil}
        return Self(root:root,kind:kind,items:subset,recommended:recommended)
    }
}

struct BatchPresentation{
    let shown:[BatchGroup]
    let selected:[ReviewFile]
    let hidden:Int
    var bytes:Int64{selected.reduce(0){$0+$1.exclusive}}
    init(_ groups:[BatchGroup],selection:Set<UInt64>,query:String,filter:Int,confirm:Bool){
        var included=Set<UInt64>()
        selected=groups.flatMap{$0.items.filter{selection.contains($0.inode) && included.insert($0.inode).inserted}}
        shown=groups.compactMap{g in
            if !confirm && filter==1 && !g.recommended{return nil}
            return g.filtering(confirm ? "":query,only:confirm || filter==2 ? selection:nil)
        }
        let visible=shown.reduce(0){$0+$1.items.reduce(0){$0+(selection.contains($1.inode) ? 1:0)}}
        hidden=max(0,selection.count-visible)
    }
    func choose(recommended:Bool)->Set<UInt64>{
        Set(shown.filter{!recommended || $0.recommended}.flatMap{$0.items.map(\.inode)})
    }
}
