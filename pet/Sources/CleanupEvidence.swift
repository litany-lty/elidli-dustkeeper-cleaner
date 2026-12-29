import Foundation

/// Evidence for navigation. No command, option or deletion ID can be derived
/// from a cluster. All amounts are observations, never added to the target.
struct WorkEvidence: Decodable {
    struct Sample: Decodable, Equatable {
        let file: String
        let peer: String?
        let bytes: Int64
    }
    struct Row: Decodable, Identifiable, Equatable {
        enum Kind: String,Decodable { case copies, series, package }
        let kind: Kind
        let label, folder: String
        let private_bytes, recent: Int64
        let files, days, unchanged, numbered: Int
        let examples: [Sample]
        var id:String {kind.rawValue+":"+ReserveItem.fileKey(path)}
        var path:String { VolumeInventory.location(folder,area:"home").path }
        static func safe(_ name:String,file:Bool=false) -> Bool {
            guard !name.isEmpty,!name.contains("\\"),VolumeInventory.safe(name,area:"home",file:file) else{return false}
            let pieces=name.split(separator:"/")
            for (i,part) in pieces.enumerated() {
                if part.hasPrefix(".") {
                    guard i==0,[".codex/visualizations/",".minimax/",".workbuddy/workspace/"].contains(where:name.hasPrefix) else{return false}
                }
                if ["library","applications","public","private","secrets","credentials","keys","auth","sessions","chats","profiles","keychains","databases"].contains(part.lowercased()) {return false}
            }
            return true
        }
        var valid:Bool {
            guard Self.safe(folder),WorkStudy.labelOK(label),label.utf8.count<=1024,
                  (1...60000).contains(files),(0...files).contains(numbered),
                  (0...100000).contains(days),(days...100000).contains(unchanged),
                  private_bytes>0,private_bytes<=Int64(files)*(5<<30),recent>=0,recent<=private_bytes,
                  examples.count==min(files,3),Set(examples.map(\.file)).count==examples.count else{return false}
            switch kind {
            case .series: guard files>=8,numbered==files,private_bytes>=8<<20 else{return false}
            case .package: guard files>=2,numbered==0,private_bytes>=8<<20 else{return false}
            case .copies: break
            }
            var remaining=private_bytes
            for sample in examples {
                guard sample.bytes>0,sample.bytes<=remaining,sample.file.hasPrefix(folder+"/"),
                      Self.safe(sample.file,file:true) else{return false}
                remaining -= sample.bytes
                if kind == .copies {
                    guard let ref=sample.peer,Self.safe(ref,file:true),ref != sample.file else{return false}
                } else if sample.peer != nil {return false}
            }
            return files==examples.count ? remaining==0 : remaining>0
        }
        var fact:CleanupQuestion.Fact {
            let group:CleanupQuestion.Kind
            switch kind {case .copies:group = .copies;case .series:group = .series;case .package:group = .package}
            return .init(group,bytes:private_bytes,files:files,unchanged:unchanged,quiet:days,numbered:numbered>0,recent:recent>0)
        }
        var title:String {
            switch kind {
            case .copies:return "\(files.formatted()) 份文件有相同副本"
            case .series:return "\(files.formatted()) 张编号画面"
            case .package:return "\(files.formatted()) 个安装包"
            }
        }
        var cost:String {
            switch kind {
            case .copies where numbered>0: return "其中 \(numbered.formatted()) 对涉及编号画面。即使内容相同，去掉一帧也可能影响使用。"
            case .copies:return "已完整比对内容。工程可能还在使用原来的路径，先核对用途。"
            case .series:return "重剪可能还要用原帧，成片无法保证能逐帧还原。"
            case .package:return "安装包可能用于发布或回退。请核对版本和签名，先留好正在用的版本。"
            }
        }
        var ageLine:String {
            if recent>0 {return "近一天新建或修改了 "+Fmt.bytes(recent)}
            if unchanged==0 {return "最近一天有改动"}
            return "\(unchanged) 天未见改写" + (days==0 ? "，近期有读取或状态变动" : "")
        }
        var dish:WhaleDish { switch kind {case .copies:return .twins;case .series:return .pancakes;case .package:return .croissant} }
    }
    let read_only,activity_known,limited:Bool
    let started,finished:Int64
    let visited,compared:Int
    let groups:[Row]
    func valid(_ now:Date,under folder:String?) -> Bool {
        let stamp=now.timeIntervalSince1970
        guard read_only,activity_known,started>=1_000_000_000,started<=9_999_999_999,finished>=started,finished-started<=153,
              Double(finished)<=stamp+1,stamp-Double(finished)<900,
              (0...1_500_000).contains(visited),(0...min(visited,60000)).contains(compared),
              groups.count<=80,Set(groups.map(\.id)).count==groups.count,groups.allSatisfy(\.valid),
              groups.reduce(0,{$0+$1.files})<=min(visited,60000),
              groups.filter({$0.kind == .copies}).reduce(0,{$0+$1.files})<=compared else{return false}
        var samples=Set<String>(),references=Set<String>()
        for row in groups {
            if let folder, row.folder != folder && !row.folder.hasPrefix(folder+"/") {return false}
            for item in row.examples {
                guard samples.insert(item.file).inserted else{return false}
                if let peer=item.peer {
                    if let folder,!peer.hasPrefix(folder+"/"){return false}
                    references.insert(peer)
                }
            }
        }
        return references.isDisjoint(with:samples)
    }
}

/// Only a fresh local preview supplies IDs. No call to Flash receives this
/// type or sees the ledger, filenames, policy flags, time or session nonce.
struct TwinPreview: Decodable {
    struct Hold: Decodable {
        let reason:String
        let count:Int
        var text:String? {
            switch reason {
            case "protected":return "已保护或要求保留"
            case "metadata":return "附加信息无法安全核对"
            case "reused":return "同一原路径对应多次暂存或其他保留件"
            case "history":return "过去曾恢复或保留"
            case "age":return "暂存未满 7 天或时间不明"
            case "proof":return "之前的核对记录不完整"
            case "keeper":return "原位置的保留件缺失或变化"
            case "volume":return "无法复核所在磁盘"
            case "allocation":return "占用已共享或无法确认"
            case "busy":return "可能还在使用"
            case "changed":return "位置或内容有变化"
            case "scope":return "不属于同一目录的重复下载"
            default:return nil
            }
        }
    }
    struct Group: Decodable, Identifiable, Equatable {
        let id,keep:String
        let originals:[String]
        let bytes:Int64
        let days:Int
        let reverified:Bool
        var paths:[String] {([keep]+originals).map{VolumeInventory.location($0,area:"home").path}}
        var name:String {(keep as NSString).lastPathComponent}
        var directory:String {(keep as NSString).deletingLastPathComponent}
        func valid(_ started:Int64)->Bool {
            guard id.utf8.count==112,id.hasPrefix("tw1.\(started)."),
                  id.range(of:#"^tw1\.[1-9][0-9]{9}\.[a-f0-9]{32}\.[a-f0-9]{64}$"#,options:.regularExpression) != nil,
                  bytes>0, bytes<=1<<50,(7...100000).contains(days),(1...32).contains(originals.count),
                  ["Desktop","Downloads"].contains(directory) else{return false}
            return ([keep]+originals).allSatisfy{ path in
                WorkEvidence.Row.safe(path,file:true) && (path as NSString).deletingLastPathComponent==directory
            }
        }
    }
    let held:[Hold]
    let read_only,limited:Bool
    let started,expires:Int64
    let choices:[Group]
    func valid(_ now:Date)->Bool {
        let at=now.timeIntervalSince1970
        guard read_only,started>=1_000_000_000,started<=9_999_999_999,expires==started+900,
              at>=Double(started),at<Double(expires),held.count<=12,held.allSatisfy({$0.text != nil && (1...1_000_000).contains($0.count)}),
              Set(held.map(\.reason)).count==held.count,choices.count<=128,
              Set(choices.map(\.id)).count==choices.count,Set(choices.map{$0.id.prefix(48)}).count<=1,
              choices.allSatisfy({$0.valid(started)}) else{return false}
        // A retained file may back multiple different downloads. It can
        // never be an original location of a staged copy in this round.
        var staged=Set<String>()
        let keepers=Set(choices.map{ReserveItem.fileKey($0.keep)})
        for row in choices {
            for path in row.originals {
                let key=ReserveItem.fileKey(path)
                guard !keepers.contains(key),staged.insert(key).inserted else{return false}
            }
        }
        return true
    }
    func chosen(_ ids:Set<String>,now:Date,allowed:([String])->Bool)->[Group] {
        guard !ids.isEmpty,valid(now) else{return []}
        let result=choices.filter{ids.contains($0.id)}
        guard result.count==ids.count,result.allSatisfy({allowed($0.paths)}) else{return []}
        return result
    }
    static let consent="permanently-delete-staged-duplicates-keep-original"
}

struct TwinOutcome:Decodable {
    let groups,files,skipped:Int
    let bytes:Int64
    let free_change:Int64?
    let reason:String
    func summary(for rows:[TwinPreview.Group])->String? {
        guard !rows.isEmpty,groups>=0,groups<=rows.count,skipped==rows.count-groups,
              files>=groups,files<=rows.reduce(0,{$0+$1.originals.count}),bytes>=0,bytes<=rows.reduce(0,{$0+$1.bytes}),
              (bytes==0)==(files==0),free_change != .min else{return nil}
        if groups==rows.count {
            guard files==rows.reduce(0,{$0+$1.originals.count}),bytes==rows.reduce(0,{$0+$1.bytes}) else{return nil}
        }
        var text="本次处理了 \(files) 份暂存副本（"+Fmt.bytes(bytes)+"），未操作原件。"
        if skipped>0 {text+="\(skipped) 组未全部处理。"}
        if !reason.isEmpty,WorkStudy.labelOK(reason),!reason.contains("/") {text+=reason}
        if let change=free_change {
            text+=" 整盘可用空间"+(change==0 ? "无净变化。":(change>0 ? "净增 ":"净减 ")+Fmt.bytes(abs(change))+"，含其他程序的变化。")
        }
        return text
    }
}
