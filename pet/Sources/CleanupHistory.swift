import Foundation
import Darwin

/// Never infer a completed deletion from an observation, a move into storage,
/// an enabled switch or a change in the volume's available bytes.
enum CleanupHistory {
    private struct Row: Decodable {
        let at, event:String
        let bytes:Int64?
        let automatic:Bool?
        let operation_id,origin:String?
        let completed,partial,skipped,stopped,staged:Int?
        let exclusive_bytes:Int64?
        var mode:Bool? {
            switch event {
            case "archive_cache","renew_compiler":return true
            case "clear_compiler":return false
            default:return automatic
            }
        }
        var deletion:Bool {["archive_cache","renew_compiler","clear_compiler","digest","web_cache","profile_scripts"].contains(event)}
    }
    static func read(_ question:String, now:Date)->String {
        guard let (data,truncated)=load() else{return "本机清理日志暂时无法核实。不能根据可用空间推算清理量。"}
        return summary(data,question:question,now:now,truncated:truncated)
    }
    private static func load()->(Data,Bool)? {
        let url=PetConfig.url.deletingLastPathComponent().appendingPathComponent("log.jsonl")
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.path else {return nil}
        let fd=Darwin.open(url.path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {return nil}
        let fh=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? fh.close() }
        var info=stat()
        let limit=1024*1024
        guard fstat(fd,&info)==0,(info.st_mode & S_IFMT)==S_IFREG,info.st_uid==getuid(),info.st_nlink==1 else {return nil}
        let truncated=info.st_size>limit
        if truncated {
            guard (try? fh.seek(toOffset:UInt64(info.st_size-Int64(limit)))) != nil else {return nil}
        }
        guard var data=try? fh.read(upToCount:limit) else {return nil}
        if truncated {
            guard let end=data.firstIndex(of:10) else {return nil}
            data.removeSubrange(...end)
        }
        return (data,truncated)
    }

    struct Totals {
        var manual:Int64=0,automatic:Int64=0,shared:Int64=0,unknown:Int64=0
        var incomplete=false
        var deleted:Int64 {manual+automatic+unknown}
    }
    static func week(at now:Date)->Totals? {
        guard let (data,short)=load() else{return nil}
        return totals(data,at:now,truncated:short)
    }
    static func totals(_ data:Data,at now:Date,truncated:Bool=false)->Totals {
        let decoder=JSONDecoder(),format=ISO8601DateFormatter()
        var t=Totals(incomplete:truncated)
        let start=Calendar.current.date(byAdding:.day,value:-6,to:Calendar.current.startOfDay(for:now)) ?? now
        for record in data.split(separator:10) {
            guard let row=try? decoder.decode(Row.self,from:Data(record)),let at=format.date(from:row.at)
            else {t.incomplete=true;continue}
            guard at>=start,at<=now else{continue}
            if row.event=="goal_shared" {
                if let n=row.exclusive_bytes,n>=0,n<=Int64.max-t.shared{t.shared+=n}else{t.incomplete=true}
            }else if row.deletion {
                guard let n=row.bytes,n>0,n<=Int64.max-t.deleted else{t.incomplete=true;continue}
                if row.mode==true{t.automatic+=n}
                else if row.mode==false{t.manual+=n}
                else{t.unknown+=n}
            }
        }
        return t
    }
    static func summary(_ data:Data,question q:String,now:Date,truncated:Bool=false)->String {
        var cal=Calendar.current
        cal.firstWeekday=2
        let today=cal.startOfDay(for:now)
        func day(_ offset:Int)->Date { cal.date(byAdding:.day,value:offset,to:today) ?? today }
        var start=day(-6), end=now, period="近 7 天"
        let last=q.contains("上次") || q.contains("刚才")
        if q.contains("昨") || q.contains("前天") {
            let prev=q.contains("前天") ? -2 : -1
            start=day(prev);end=day(prev+1).addingTimeInterval(-0.001)
            period=prev == -1 ? "昨天" : "前天"
        } else if q.contains("今天") || q.contains("今日") {start=today;period="今天"}
        else if ["上周","上星期","上个星期","上个礼拜","上个月","上月"].contains(where:q.contains) {
            let month=q.contains("月")
            let component:Calendar.Component=month ? .month : .weekOfYear
            guard let boundary=cal.dateInterval(of:component,for:now)?.start,
                  let earlier=cal.date(byAdding:component,value:-1,to:boundary) else {return "这次没能核对日期范围。"}
            start=earlier
            end=boundary.addingTimeInterval(-0.001)
            period=month ? "上月" : "上周"
        }
        else if q.contains("本月") || q.contains("这个月") {
            start=cal.dateInterval(of:.month,for:now)?.start ?? today;period="本月"
        } else if q.contains("本周") || q.contains("这周") {
            start=cal.dateInterval(of:.weekOfYear,for:now)?.start ?? today;period="本周"
        } else if last || ["累计","总共","总计","一共"].contains(where:q.contains) {
            start=Date.distantPast;period=last ? "最近一条" : "现有"
        } else if let r=q.range(of:#"[零一二两三四五六七八九十百〇\d.]+(?=\s*天)"#,options:.regularExpression) {
            let number=String(q[r]).replacingOccurrences(of:"两",with:"二")
            let f=NumberFormatter()
            f.locale=Locale(identifier:"zh_CN")
            f.numberStyle = .spellOut
            let spoken=f.number(from:number)
            let parsed=Int(number) ?? spoken.flatMap {f.string(from:$0)==number ? $0.intValue : nil}
            guard let n=parsed,(1...365).contains(n),!q[..<r.lowerBound].hasSuffix("-") else {
                return "按天查询支持 1 到 365 天，例如「最近三天自动清了多少」。"
            }
            start=day(1-n);period="近 \(n) 天"
        }
        let manual=q.contains("手动") || q.contains("手工")
        let auto=q.contains("自动")
        if auto && manual {return "想查哪一类？可以分别问「本周自动清了多少」和「本周手动清了多少」。"}
        let tool=q.localizedCaseInsensitiveContains("AI") || q.contains("工具") || q.contains("命令行")
        let subject=auto ? "自动清理" : tool ? "命令行清理" : manual ? "手动清理" : "清理"
        var bytes:Int64=0,count=0,uncertain=truncated
        let decoder=JSONDecoder(),date=ISO8601DateFormatter()
        var batch:String?,origin:String?,legacy=false,receipt:Row?
        var receipts=[String:Row]()
        for record in data.split(separator:10).reversed(){
            guard let row=try? decoder.decode(Row.self,from:Data(record)),let at=date.date(from:row.at)
            else {uncertain=true;continue}
            guard at>=start,at<=end else{continue}
            if row.event=="care_receipt",let key=row.operation_id,!key.isEmpty{
                receipts[key]=row
                continue
            }
            guard row.deletion, !tool || row.origin=="cli" else{continue}
            if (auto || manual) && row.mode==nil{uncertain=true;continue}
            if (auto && row.mode != true) || (manual && row.mode != false){continue}
            guard let n=row.bytes,n>0,n<=Int64.max-bytes else{uncertain=true;continue}
            if last{
                if count==0{
                    origin=row.origin
                    batch=row.operation_id
                    legacy=batch?.isEmpty != false
                    if let batch{receipt=receipts[batch]}
                }else if row.operation_id != batch || row.origin != origin{continue}
            }
            bytes+=n
            count+=1
            if last && legacy{break}
        }
        if let receipt,receipt.bytes != bytes{uncertain=true}
        let note=(uncertain ? "部分记录无法核实，未计入。" : "")+(tool ? "命令行记录无法区分是人还是 AI 调用。" : "")
        if count==0{return "\(period)没有可确认的\(subject)记录。"+note+"暂存和观察不计入清理量。"}
        if last{
            let source=["desktop":"桌面手动","cli":"命令行","automatic":"自动策略"][origin ?? ""] ?? ""
            let title=legacy ? "最近一条\(subject)记录" : "最近一次\(source)清理（\(count) 条）"
            var text=title+"处理了 "+Fmt.bytes(bytes)+"。"
            if let r=receipt,r.bytes==bytes{
                text+="完成 \(r.completed ?? 0) 组，部分完成 \(r.partial ?? 0) 组，跳过 \(r.skipped ?? 0) 组，未开始 \(r.stopped ?? 0) 组。"
                if let n=r.staged,n>0{text+="\(n) 组留在胃里。"}
            }
            if legacy{text+="旧记录缺少批次编号，无法合计整轮。"}
            return text+note+"文件处理量和全盘净变化可能不同。"
        }
        let amount=" \(count) 条，"
        return "\(period)可确认的\(subject)记录\(amount)处理了 \(Fmt.bytes(bytes))。"+note+"这是文件大小，实际腾出的空间可能更少。"
    }
}

extension LocalSpaceReview {
    /// The capacity refers to verified contents, which may be a subset of a group.
    func matchingCopies(_ question:String)->[StoredAssessment] {
        var rows=depthItems.filter{$0.depth?.kind=="duplicate" && $0.kind=="verified_copy"}
        if question.contains("视频") {
            let extensions:Set<String>=["mp4","mov","m4v","mkv","webm","avi","mxf"]
            rows=rows.filter{extensions.contains(($0.path as NSString).pathExtension.lowercased()) || $0.depth?.note.contains("视频")==true}
        }
        if let amount=QuotedSize(question),!amount.matches(rows.reduce(Int64(0)){$0+($1.depth?.bytes ?? 0)}) {
            rows=rows.filter{amount.matches($0.depth?.bytes ?? 0)}
        }
        return rows
    }
}

/// Accept rounded and abbreviated decimal amounts only for read-only explanations.
struct QuotedSize {
    let value,scale,step:Double
    init?(_ source:String) {
        let q=source.lowercased().replacingOccurrences(of:" ",with:"").replacingOccurrences(of:"个",with:"")
        guard let r=q.range(of:#"[0-9]+(?:\.[0-9]+)?[kmgt]"#,options:.regularExpression),
              let n=Double(q[r].dropLast()),n.isFinite,n>0,let unit=q[r].last else {return nil}
        let units:[Character:Int]=["k":1,"m":2,"g":3,"t":4]
        guard let power=units[unit] else {return nil}
        value=n
        scale=pow(q[r.upperBound...].hasPrefix("ib") ? 1024.0 : 1000.0,Double(power))
        let precision=String(q[r].dropLast()).split(separator:".")
        step=precision.count==2 ? pow(10.0,-Double(precision[1].count)) : 1
    }
    func matches(_ bytes:Int64)->Bool {
        let v=Double(bytes)/scale
        return bytes>0 && v>=value-step/2 && v<value+step
    }
}
