import Foundation
import Darwin

/// A pointer in a task record is only a lead. Inspect an ordinary local
/// container without following links, launching a player, or using a network.
struct ArchiveOutsideMovie:Equatable {
    let path:String
    let node:ArchiveID
    static func read(_ path:String,home:String,excluding:[String])->Self?{
        guard path.hasPrefix(home+"/"),ArchiveFS.absolute(path),!ArchivePolicy.privatePath(String(path.dropFirst(home.count+1))),
              !excluding.contains(where:{ArchiveFS.intersects($0,path)}),
              ["mp4","mov","m4v"].contains((path as NSString).pathExtension.lowercased()),
              !path.dropFirst(home.count+1).split(separator:"/").contains(where:{$0.hasPrefix(".") || ["library","dropbox","onedrive","icloud","mobile documents","cloudstorage"].contains($0.lowercased())}),
              let spec=try? ArchiveID.read(path),spec.regular,spec.owner==getuid(),spec.flags & 0x40000000==0,spec.size>=1024 else{return nil}
        let fd=open(path,O_NOFOLLOW_ANY|O_NONBLOCK|O_CLOEXEC|O_RDONLY)
        guard fd>=0 else{return nil}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer{try? file.close()}
        guard (try? ArchiveID.descriptor(fd))==spec,let data=try? file.read(upToCount:32),
              data.count>=12,data[4..<8]==Data("ftyp".utf8),(try? ArchiveID.descriptor(fd))==spec else{return nil}
        return Self(path:path,node:spec)
    }
    func unchanged(_ home:String,_ roots:[String])->Bool{
        Self.read(path,home:home,excluding:roots)==self
    }
}

/// Only summarise the current selection. No estimate grants permission.
struct CleanupImpact:Equatable{
    let kept:String
    let loss:String
    var text:String{[kept,loss].filter{!$0.isEmpty}.joined(separator:" ")}
    static func files(_ files:[ReviewFile])->Self{
        let kinds=Set(files.compactMap(\.kind))
        guard !files.isEmpty,!kinds.isEmpty else{return Self(kept:"还没选择文件。",loss:"")}
        var loss=[String]()
        if kinds.contains(.image){loss.append("旧网页可能缺图，剪辑可能缺帧，成片不能无损还原原图。")}
        if kinds.contains(.stream){loss.append("未剪入成片的镜头可能再也找不回。")}
        if kinds.contains(.cargo){loss.append("下次构建要重新编译，可能需要联网。")}
        if kinds.contains(.trialPackage){loss.append("删掉的旧测试版将不能直接重装。工程还在，重新构建未必能得到相同的包。")}
        if kinds.contains(.android){loss.append("相关模拟器可能无法启动，旧版可能已下架。")}
        let keep=kinds == [.image] ? "只动选中的图片，模型、视频和脚本留在原处。":
            (kinds == [.cargo] ? "保留工程和依赖清单。":"只处理勾选的文件，其他内容保留。")
        return Self(kept:keep,loss:loss.joined(separator:""))
    }
    static func project(_ jobs:[ArchiveDecision])->Self{
        guard !jobs.isEmpty else{return Self(kept:"先勾选要保存的项目。",loss:"")}
        let cores=jobs.reduce(0){$0+$1.review.item.parts.count}
        let full=jobs.filter{$0.local == .remove}
        let trim=jobs.filter{$0.local == .trim}
        let clips=trim.reduce(0){$0+$1.review.clips.count}
        var yes=["Git 将存 \(cores) 份核心文件。"],no=[String]()
        if full.isEmpty && clips==0{
            let omitted=jobs.reduce(0){$0+$1.review.item.omitted}
            return Self(kept:"存 \(cores) 份核心，本机原件全部保留。",loss:omitted==0 ? "": "另有 \(omitted) 份不进 Git。")
        }
        let extra=jobs.count-full.count-trim.count
        if extra>0{yes.append("\(extra) 个项目原样保留。")}
        if clips>0{
            yes.append("只清视频的项目保留其余文件。")
            no.append("删掉 \(clips) 段视频后，旧剪辑可能缺镜头。")
        }
        if !full.isEmpty{
            let distinct=Set(full.flatMap{$0.review.outside.map(\.node.ino)})
            let unknown=full.filter{$0.review.outside.isEmpty}.count
            if !distinct.isEmpty{yes.append("目录外有 \(distinct.count) 段同批视频，未必是同一版。")}
            let single=jobs.count==1
            let warning=single && unknown>0 && full[0].review.item.media>0 ? "没能确认有独立成片，":""
            if !single && unknown>0{yes.append("\(unknown) 个项目没确认有独立成片。")}
            let misses=full.reduce(0){$0+$1.review.item.omittedCode}
            let omitted=full.reduce(0){$0+$1.review.item.omitted}
            let names=full.flatMap{$0.review.omittedPaths}
            let kinds=Set(names.map{($0 as NSString).pathExtension.lowercased()})
            var lost=[String]()
            if misses>0{lost.append("\(misses) 份源码或配置")}
            let master=names.contains{path in
                let n=(path as NSString).lastPathComponent.lowercased()
                return ["master","uncaptioned","clean.","无印","无字","净版","母版","无水印"].contains(where:n.contains)
            }
            let video = !kinds.isDisjoint(with:["mp4","mov","m4v","mkv","webm","hevc","h264"])
            let audio = !kinds.isDisjoint(with:["wav","mp3","aiff","m4a","aac","flac","f32le"])
            let assets=full.contains{$0.review.item.models>0} || !kinds.isDisjoint(with:["npz","npy","vertices","gltf","geo","mesh","blend1","obj","prproj","indd","fig"])
            let pictures=full.reduce(0){$0+$1.review.item.images}
            if master{lost.append("疑似母版或净版")}
            if video && (!master || !single){lost.append("视频素材")}
            if audio{lost.append("音轨")}
            if assets{lost.append("模型或可编辑数据")}
            if pictures>0{lost.append("\(pictures) 张图片")}
            if !kinds.isDisjoint(with:["zip","7z","tar","gz","rar"]){lost.append("打包文件")}
            if omitted>0{
                let kinds=lost.joined(separator:"、")
                let cost=single ? warning+(kinds.isEmpty ? "\(omitted) 份未存文件":kinds)+"会丢失":
                    "整删 \(full.count) 个目录会失去 \(omitted) 份文件"+(kinds.isEmpty ? "":"，包括 "+kinds)
                no.append(cost+"。")
                if video || master || audio{no[no.count-1]=String(no.last!.dropLast())+"，可能无法原样重剪。"}
                else if assets{no.append("可能无法继续修改或重新渲染。")}
                else if pictures>0{no.append("旧页面可能缺图。")}
                if misses>0 && !video{no.append("恢复后可能无法运行。")}
            }else{no.append("整删 \(full.count) 个目录后，旧路径会失效。")}
        }
        return Self(kept:yes.joined(),loss:no.joined())
    }
}
