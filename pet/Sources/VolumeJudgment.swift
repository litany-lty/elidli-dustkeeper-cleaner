import Foundation

extension VolumeInventory {
    struct Span:Decodable{
        let week,month,quarter:Int64
        var ordered:Bool{quarter>=0 && quarter<=month && month<=week}
        func size(_ days:Int)->Int64{
            switch days{case 7:return week;case 30:return month;case 90:return quarter;default:return 0}
        }
    }
    struct Explanation {
        let label,symbol,reason:String
        init(_ label:String,_ symbol:String,_ reason:String){
            self.label=label;self.symbol=symbol;self.reason=reason
        }
    }
    static let roles:[String:Explanation]=[
        "modules":.init("可重编的模块","hammer","模块签名与缓存结构吻合。先验证当前工具链可重编，只核对缓存子目录。"),
        "compiled":.init("编译文件","hammer","缺少完整缓存结构或重建依据。先核实编译环境。"),
        "delivery":.init("交付与发布","shippingbox","可能包含唯一成片、安装包或定稿。优先备份。"),
        "download":.init("下载资料","arrow.down.circle","先核对安装状态和来源，保留未解压的唯一资料。"),
        "frames":.init("逐帧素材","film","保留剪辑引用和独有画面。成片无法还原原帧。"),
        "internal":.init("隐藏目录与记录","lock","可能包含项目历史、设置或恢复数据，保留原位。"),
        "original":.init("源素材与备份","archivebox","可能是唯一原件、版本记录或回退副本。保留原位。"),
        "array":.init("数值数据","square.grid.3x3","可能保存计算结果。只有通过格式、同名、完整内容和活动复核的工作副本才可共享。"),
        "raw":.init("原始音画数据","waveform","缩略图和压缩成片通常无法还原原始数据。保留原件。"),
        "web":.init("离线页面与脚本","globe","区分源代码和打包预览。可深查两份完全相同的工作副本。"),
        "partial":.init("未完成的下载","arrow.down.to.line","要先核实下载任务和完成件，防止丢失断点。"),
        "source":.init("工程、模型与数据","cube","依赖或训练成本尚不明确。优先整项目备份。"),
        "package":.init("压缩包与安装包","archivebox","核对版本、包内内容和回退用途，先保留唯一安装源。"),
        "image":.init("图片","photo","可能是原图、贴图或独有画面。同名和缩略图都不足以判断。"),
        "media":.init("音频与视频","play.rectangle","可能是剪辑源或成片。先核实清晰度和时间线引用。"),
        "record":.init("配置、记录与数据表","tablecells","项目索引、编辑记录或数据表可能是唯一副本。保留与项目的相对位置。"),
        "geometry":.init("网格与地形数据","cube.transparent","顶点、索引和地形可能分开存放。归档时应连同工程与贴图一起验证。"),
        "binary":.init("二进制数据","square.grid.2x2","可能保存模型参数或计算结果。尚未确认由什么生成，保留原件。"),
        "scene":.init("场景与动画资源","cube","场景、动作和材质可能由资源编号关联，先随工程保留。"),
        "code":.init("源代码与脚本","chevron.left.forwardslash.chevron.right","可能有尚未提交的修改。先确认版本记录和外部依赖。"),
        "program":.init("程序与组件","gearshape","可能是运行必需的程序、库或插件。先核对安装来源。"),
        "font":.init("字体","textformat","项目可能按字体名排版，保留原字体和许可信息。"),
        "document":.init("文档","doc.text","可能包含原稿、设计说明或记录。检查内容和版本后再考虑归档。"),
        "log":.init("日志与诊断","list.bullet.rectangle","可能用于排障和恢复操作。日志名本身不足以判断能否移除。"),
        "other":.init("用途待核实","questionmark.folder","现有证据无法判定能否重建，暂时保留。")
    ]
    static let cautions:[String:Explanation]=[
        "busy":.init("任务有活动","clock","扫描时发现文件或所在目录有活动。收工后重查。"),
        "history":.init("备份与历史","archivebox","至少一份位于备份或版本目录。保留可独立恢复的副本。"),
        "runtime":.init("程序与工作环境","gearshape","可能由运行中的工具、构建或 AI 任务管理。保留原位。"),
        "sequence":.init("逐帧引用","film","内容相同的帧仍可能占据不同时间点。保留每一帧。"),
        "source":.init("源文件与模型","cube","可能依赖原文件标识、版本或项目结构。保留原件。"),
        "release":.init("发行与安装","shippingbox","先核对更新渠道、版本回退和安装来源。"),
        "project":.init("工程与下载","folder","可能独立用于其他项目。未核清依赖前保留两处。"),
        "delivery":.init("交付件","checkmark.seal","交付位置各有用途，保留所有交付路径。"),
        "recent":.init("近期或时间不明","clock","尚未确认每一份都满 7 天未见读写或变更。"),
        "raw":.init("原始音画","waveform","可能是剪辑或渲染所需的中间数据，缺少可还原的证据。保留每个路径。"),
        "small":.init("小文件","photo","未达到对应格式的工作副本复核下限。部分图片可从 512 KiB 起手动复核。"),
        "reference":.init("已有链接指向","link","有链接指向文件或所在目录，替换可能影响其他工作。原位保留。"),
        "task":.init("工程依赖或未查全","folder.badge.questionmark","发现工程标记、受保护内容或无法核实的子目录。先保留。"),
        "role":.init("用途或位置不同","folder","所在项目、路径、文件属性或角色不满足共享条件。保留各处文件。"),
        "format":.init("格式证据不足","doc.badge.ellipsis","未通过数值数据或离线页面的结构检查，保留文件。"),
        "context":.init("未完成用途核实","questionmark.folder","未能核清任务和引用情况，本轮不建议处理。"),
        "work":.init("可复核的工作副本","doc.on.doc","任务与用途检查通过。如需共享数据块，目标模式会重新核实并征求确认。"),
        "unknown":.init("用途待核实","questionmark.folder","内容一致，仍缺少活动或用途证据，保留所有路径。")
    ]
    // Only visible, byte-verified groups. Count each extra byte once regardless
    // of how many file paths have been displayed or matched the search.
    struct CopyReason:Identifiable {
        let id:String
        let label:String
        var count:Int
        var bytes:Int64
        var summary:String {label+" · "+count.formatted()+" 组 · "+GoalMath.space(bytes)}
    }
    static func reasons(_ matches:[Match])->[CopyReason]{
        var totals=[String:CopyReason]()
        for m in matches {
            let id=m.reason ?? "unknown"
            guard let info=cautions[id],m.overlap>0 else{return []}
            var key=totals[id] ?? CopyReason(id:id,label:info.label,count:0,bytes:0)
            guard m.overlap <= Int64.max-key.bytes else{return []}
            key.count+=1
            key.bytes+=m.overlap
            totals[id]=key
        }
        return totals.values.sorted{a,b in a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes}
    }
    // A click from the one-hour card must keep its time window even if
    // we saw a growing VM image during the scan.
    var recentWindow:Int{
        if rows.contains(where:{$0.new_hour>0}){return 1}
        if activity_known && !limited && rows.contains(where:{$0.observed}){return 0}
        return rows.contains(where:{$0.new_day>0}) ? 24:1
    }
    struct RoleSlice:Identifiable{
        let id:String
        let info:Explanation
        let bytes:Int64
        let rows:[Row]
        var olderBytes:Int64{
            rows.reduce(Int64(0)) {total,r in total+(r.idle?[id]?.quarter ?? 0)}
        }
    }
    static func rollup(_ rows:[Row],days:Int,query:String="")->[RoleSlice]{
        let term=query.trimmingCharacters(in:.whitespacesAndNewlines)
        var result=[RoleSlice]()
        for (id,info) in roles{
            var sources=[Row](), total:Int64=0
            for r in rows where r.canEstimate{
                guard term.isEmpty || info.label.localizedCaseInsensitiveContains(term) || r.path.localizedCaseInsensitiveContains(term) else{continue}
                guard let n=r.idle?[id]?.size(days),n>0,n<=Int64.max-total else{continue}
                sources.append(r);total+=n
            }
            if total>0{
                sources.sort{a,b in
                    let l=a.idle?[id]?.size(days) ?? 0,r=b.idle?[id]?.size(days) ?? 0
                    return l==r ? a.id<b.id:l>r
                }
                result.append(RoleSlice(id:id,info:info,bytes:total,rows:sources))
            }
        }
        return result.sorted{a,b in
            if (a.id=="modules") != (b.id=="modules"){return a.id=="modules"}
            return a.bytes==b.bytes ? a.id<b.id:a.bytes>b.bytes
        }
    }
}

extension VolumeInventory.Match {
    var allPaths:[String]{paths+(more ?? [])}
    var caution:VolumeInventory.Explanation{VolumeInventory.cautions[reason ?? "unknown"] ?? VolumeInventory.cautions["unknown"]!}
    func fits(_ term:String,_ filter:String)->Bool{
        guard filter=="all" || (reason ?? "unknown")==filter else{return false}
        return term.isEmpty || caution.label.localizedCaseInsensitiveContains(term) ||
            allPaths.contains{$0.localizedCaseInsensitiveContains(term)}
    }
}

extension VolumeInventory.Row {
    func validAge(compared:Bool,complete:Bool)->Bool{
        if let r=repeated {
            guard r.ordered,r.week<=overlap,r.week<=week,r.month<=month,r.quarter<=quarter,
                r.month-r.quarter<=month-quarter,r.week-r.month<=week-month,
                r.week==0 || compared else{return false}
        }
        if evidence=="swiftModules"{
            guard complete,compared,kind=="work",area=="home",!active,!partial,let n=idle?["modules"],
                  n.week>0,n.week<=(mix["compiled"] ?? 0),!detail.isEmpty else{return false}
        }else if idle?["modules"] != nil{return false}
        guard let idle else{return true}
        guard area=="home",["work","delivery","deliveries","downloads","frames","project"].contains(kind),
              !idle.isEmpty,idle.count<=VolumeInventory.roles.count else{return false}
        var w=week,m=month,q=quarter
        for (key,r) in idle{
            guard VolumeInventory.roles[key] != nil,r.ordered,r.week>0,r.week<=w,r.month<=m,r.quarter<=q else{return false}
            w-=r.week;m-=r.month;q-=r.quarter
        }
        return w==0 && m==0 && q==0
    }
}
