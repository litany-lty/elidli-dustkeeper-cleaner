import AppKit
import Combine
import SwiftUI

struct VolumeMapSheet:View {
    @ObservedObject var model:AppModel
    @ObservedObject var state:GoalWorkspace
    @ObservedObject var scan:VolumeInspection
    let goal:SpaceGoal?
    let ink:Color
    let close:()->Void
    @State private var scope=VolumeInventory.Scope.first
    @State private var days=0
    @State private var recentHours=1
    @State private var wholeOnly=false
    @State private var term=""
    @State private var backupMode=false
    @State private var byRole=false
    @State private var copyFilter="all"
    @State private var shown=6
    @State private var selected=Set<String>()
    @State private var expanded:String?
    @State private var missing=false
    @State private var info=false
    @State private var reading:DiskReading?

    private func sample(){
        scan.refresh(model)
        reading=DiskReading.current()
    }

    private var shade:Color{ink.opacity(0.08)}
    private var mayCompare:Bool{!state.pausesUnattended}
    private func size(_ n:Int64)->String{GoalMath.space(n)}
    private func clearTrial(){selected.removeAll();expanded=nil;missing=false}
    private func start(_ compare:Bool){
        clearTrial();scope = .first;term="";days=0;wholeOnly=false;backupMode=false;byRole=false;copyFilter="all"
        scan.start(model,compare:compare)
    }
    private func locate(_ p:String,_ area:String="home",file:Bool=false){
        scan.refresh(model)
        let url=VolumeInventory.location(p,area:area)
        missing = scan.report == nil || state.denyFiles([url.path]) || !VolumeInventory.reveal(p,area:area,file:file)
    }
    private func eligible(_ row:VolumeInventory.Row,_ report:VolumeInventory)->Bool{
        scope != .recent && report.activity_known && !report.limited && row.canEstimate &&
            !state.denyFiles([VolumeInventory.location(row.folder,area:row.area).path])
    }
    private var availableHeight:CGFloat{min(560,max(392,(NSScreen.main?.visibleFrame.height ?? 768)-106))}
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            HStack(spacing:12){
                Image(systemName:"internaldrive").font(.title2).foregroundStyle(ink)
                Text("全盘找空间").font(.title2.bold())
                if let r=scan.report{
                    Text(r.finished_at,style:.time).foregroundStyle(.secondary)
                    Button("范围与限制"){info.toggle()}.buttonStyle(.link)
                        .popover(isPresented:$info,arrowEdge:.bottom){coverage(r)}
                }
                Spacer()
                if scan.busy{
                    Button(scan.stopping ? "正在停止…":"停止盘点"){scan.cancel()}.keyboardShortcut(.cancelAction).disabled(scan.stopping)
                }else{
                    if scan.report != nil{
                        Button("重新盘点"){scan.clear();clearTrial()}
                    }
                    Button("完成",action:close).keyboardShortcut(.cancelAction)
                }
            }
            if scan.busy{running}
            else if let r=scan.report{content(r)}
            else{welcome}
        }
        .padding(.horizontal,22).padding(.vertical,17).frame(width:714,height:scan.report == nil ? min(426,availableHeight):availableHeight,alignment:.topLeading)
        .tint(ink).interactiveDismissDisabled(scan.busy)
        .onChange(of:state.protectFiles){_ in scan.refresh(model)}
        .onChange(of:state.held){_ in scan.clear("本轮保留已变化，请重新盘点。");clearTrial()}
        .onChange(of:model.safetyGeneration){_ in scan.refresh(model)}
        // The sheet redraws often during a scan. Keep one task for its full
        // lifetime, and also resample immediately on a result or selection.
        .onChange(of:scan.report?.finished_at){_ in sample()}
        .onChange(of:selected){_ in sample()}
        .task { @MainActor in
            while !Task.isCancelled {
                sample()
                do {try await Task.sleep(nanoseconds:3_000_000_000)} catch {return}
            }
        }
    }

    @ViewBuilder private var welcome:some View{
        ScrollView{
            VStack(alignment:.leading,spacing:15){
                if let d=reading{
                    HStack(spacing:22){
                        PetPortrait(pose:"glasses").frame(width:64,height:64)
                        VStack(alignment:.leading,spacing:5){
                            Text("当前可用 "+size(d.free)).font(.title2.bold()).monospacedDigit()
                            if let trend=GoalOutlook(d,goal,ceiling:0),trend.gap>0{
                                Text("距磁盘目标还差 "+size(trend.gap)+"。先看看空间都花在了哪里。")
                            }else{
                                Text("从项目、工具和历史记录里找出大户，按使用迹象筛选。")
                            }
                        }
                        Spacer()
                    }.padding(15).background(shade,in:RoundedRectangle(cornerRadius:14))
                }
                if let note=scan.problem{Text(note).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)}
                option("folder.badge.questionmark","盘点目录","查看独占空间、文件类型和时间记录，找出缓存、构建和历史版本。只查目录与文件属性。","开始盘点",false)
                Divider()
                option("doc.on.doc","盘点并核实内容","额外比对工作文件、回退包与备份应用、更新和依赖版本。会读取部分文件内容，可能刷新最近访问时间。","深入核实",true)
                if !mayCompare{Text("本轮有保留项，仅开放目录盘点。").font(.callout)}
                Divider()
                Text("只在本机检查，通常需要几分钟，可随时停止。跳过桌面、音乐、图片、系统隐私目录与保护项。不会移动或删除文件，也不会关闭应用。").fixedSize(horizontal:false,vertical:true).reviewNote()
            }.padding(.trailing,6).padding(.bottom,5)
        }
    }
    private func option(_ icon:String,_ title:String,_ text:String,_ button:String,_ compare:Bool)->some View{
        AgentResult(title:title,detail:text,icon:icon,size:36,ink:ink){
            Button(button){start(compare)}.controlSize(.large).disabled(!model.canAct || (compare && !mayCompare))
        }.padding(.vertical,5)
    }
    private var running:some View{
        VStack(spacing:16){
            Spacer()
            PetPortrait(pose:"glasses").frame(width:85,height:85)
            Text(scan.stopping ? "等待本次检查退出":scan.stage.label).font(.title3.bold())
            if let progress=scan.stage.portion{ProgressView(value:progress).frame(width:330)}
            else{ProgressView().progressViewStyle(.linear).frame(width:330)}
            Text(scan.stage.count ?? "只读检查中").monospacedDigit().foregroundStyle(.secondary)
            Text("可以继续使用电脑。停止只会结束这次盘点。").reviewNote()
            Spacer()
        }.frame(maxWidth:.infinity)
    }
    private func metric(_ label:String,_ n:Int64)->some View{
        ReviewLabel(Text(label).reviewNote(),
            Text(size(n)).font(.title3.weight(.semibold)).monospacedDigit(), spacing: 3).frame(maxWidth:.infinity,alignment:.leading)
    }
    private func amount(_ row:VolumeInventory.Row)->Int64{
        row.size(in:scope,days:days,recentHours:recentHours)
    }
    private func recentChange(_ r:VolumeInventory)->String{
        let change=r.free-r.start_free
        let delta=change == 0 ? "扫描期间全盘余量不变":"扫描期间全盘余量"+(change<0 ? "减少 ":"增加 ")+size(abs(change))
        if recentHours==0{return delta+"。这里只看打开的大文件，新增分配不等于可清理量。"}
        return delta+"。统计盘点开始前新建的文件，包含复制和重建。"
    }
    @ViewBuilder private func content(_ r:VolumeInventory)->some View{
        let showingRoles=byRole && scope == .creation && days>0
        let rows=r.listing(scope,days:days,query:showingRoles ? "":term,wholeOnly:wholeOnly,recentHours:recentHours).filter{!wholeOnly || eligible($0,r)}
        let backups=r.backups
        let showBackups=scope == .copies && backupMode && !backups.isEmpty
        let found=backups.filter{$0.matches(term)}
        let catalog=scope == .copies && !showBackups ? r.matches.filter{$0.fits(term.trimmingCharacters(in:.whitespacesAndNewlines),"all")}:[]
        let pairs=copyFilter=="all" ? catalog:catalog.filter{($0.reason ?? "unknown")==copyFilter}
        let roles=showingRoles
        let filtering=roles && !term.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let safeRows=roles ? rows.filter{eligible($0,r)}:[]
        let groups=roles ? VolumeInventory.rollup(safeRows,days:days,query:term):[]
        let sourceCount=filtering ? Set(groups.flatMap{$0.rows.map(\.id)}).count:safeRows.count
        HStack(spacing:14){
            if roles{
                metric("\(days) 天未见读写 · \(sourceCount) 处",groups.reduce(Int64(0)){$0+$1.bytes})
                Divider()
                if filtering{
                    metric("其中 90 天未见读写",groups.reduce(Int64(0)){$0+$1.olderBytes})
                }else if r.compared{metric("其中内容相同的额外占用",safeRows.reduce(Int64(0)){$0+($1.repeated?.size(days) ?? 0)})}
                else{metric("其中 90 天未见读写",safeRows.reduce(Int64(0)){$0+$1.quarter})}
                Divider()
                metric("本机当前可用",reading?.free ?? r.free)
            }else if scope == .copies && !showBackups{
                metric("核实 \(r.match_groups.formatted()) 组 · 额外占用",r.overlap)
                Divider()
                metric("筛选后 \(pairs.count.formatted()) 组",pairs.reduce(Int64(0)){$0+$1.overlap})
                Divider()
                metric("本机当前可用",reading?.free ?? r.free)
            }else{
            metric(r.limited ? "部分目录 · 已核实独占":"已核实独占",r.private_bytes)
            Divider()
            metric("其中 30 天未见读写",r.month)
            Divider()
            if showBackups{metric("匹配的回退包 · ZIP 独占",found.reduce(Int64(0)){$0+$1.pair.private_bytes})}
            else if r.compared {metric(r.compare_limited ? "相同内容 · 已核实额外占用":"相同文件 · 保留一份后上限",r.overlap)}
            else {metric("其中 90 天未见读写",r.quarter)}
            }
        }.padding(.horizontal,15).frame(height:66).background(shade,in:RoundedRectangle(cornerRadius:12))
        HStack(spacing:10){
            let scopes=VolumeInventory.Scope.allCases.filter{$0 != .copies || r.compared}
            AgentTabs("盘点范围",$scope,scopes.map{($0,$0.rawValue)}).frame(maxWidth:.infinity)
            Spacer(minLength:0)
            TextField(scope == .copies ? "搜索文件名或路径":"搜索目录或用途",text:$term).textFieldStyle(.roundedBorder).frame(width:147)
        }.onChange(of:scope){next in
                clearTrial();term="";if next != .copies{backupMode=false;copyFilter="all"}
                if next != .creation{byRole=false}
                recentHours=next == .recent ? r.recentWindow:1
                let preview=next == .creation && r.activity_known && !r.limited
                days=preview ? 7:0
                wholeOnly=preview && !byRole
            }
            .onChange(of:term){_ in clearTrial()}
        if scope == .copies{
            HStack(spacing:14){
                if !backups.isEmpty {
                    AgentTabs("比对对象",$backupMode,[(false,"相同文件"),(true,"回退包 \(backups.count)")]).frame(width:199)
                        .onChange(of:backupMode){_ in clearTrial();term="";copyFilter="all"}
                }
                if showBackups{
                    Text("同目录的备份与包内文件逐份相同。只算 ZIP。").reviewNote()
                }else{
                    reasonMenu(r,catalog)
                }
                Spacer(minLength:0)
            }
        }else if scope == .recent{
            HStack{
                Picker("观察范围",selection:$recentHours){
                    if r.activity_known && !r.limited{Text("扫描中").tag(0)}
                    Text("近 1 小时").tag(1);Text("近 24 小时").tag(24)
                }.pickerStyle(.segmented).frame(width:334).onChange(of:recentHours){_ in clearTrial()}
                Spacer()
                Text("\(rows.count) 处 · "+(recentHours==0 ? "新增分配 ":"新建文件 ")+size(rows.reduce(Int64(0)){$0+amount($1)})).monospacedDigit().foregroundStyle(.secondary)
            }
        }else{
            HStack(spacing:8){
                Picker("未见读写",selection:$days){
                    Text("不限时间").tag(0);Text("7 天").tag(7);Text("30 天").tag(30);Text("90 天").tag(90)
                }.pickerStyle(.segmented).frame(width:327).onChange(of:days){n in clearTrial();if n==0{wholeOnly=false;byRole=false}}
                if days>0 && (scope == .creation || scope == .all) && r.activity_known && !r.limited{
                    if scope == .creation{
                        Button(byRole ? "看目录":"看用途"){clearTrial();wholeOnly=false;byRole.toggle()}.buttonStyle(.link).fixedSize()
                    }
                    if !byRole{Toggle("仅整目录",isOn:$wholeOnly).toggleStyle(.checkbox).fixedSize()
                        .help("必须完整核实所有子项，无活动、保护或分列的内容。只用于归档试算。")
                        .onChange(of:wholeOnly){_ in clearTrial()}}
                }
                Spacer()
                if roles{Text("\(groups.count) 类用途").foregroundStyle(.secondary)}
                else if scope != .creation || !wholeOnly{Text("\(rows.count) 处 · "+size(rows.reduce(0){$0+$1.size(days:days)})).monospacedDigit().foregroundStyle(.secondary)}
                else{Text("\(rows.count) 处").foregroundStyle(.secondary)}
            }
        }
        AgentPreview(trailing:8){
            if scope == .first,days==0,term.isEmpty,let lead=r.growthLeader{
                growth(lead,r)
            }
            if roles{
                if groups.isEmpty{empty(r)}
                ForEach(groups){item in role(item);Divider()}
            }else if showBackups{
                if found.isEmpty{empty(r)}
                ForEach(found){item in recovery(item);Divider()}
            }else if scope == .copies{
                if pairs.isEmpty{empty(r)}
                ForEach(pairs){item in pair(item);Divider()}
            }else{
                if scope == .creation && wholeOnly && !rows.isEmpty && selected.isEmpty{
                    wholeTrial(r,rows)
                }
                if rows.isEmpty{empty(r)}
                ForEach(rows){row in line(row,r);Divider()}
            }
        }.id(scope.rawValue+String(days)+String(wholeOnly)+String(recentHours)+String(showBackups)+String(roles)+copyFilter+term).frame(maxWidth:.infinity,maxHeight:.infinity)
        if missing {Text("该位置已变化或受保护，无法定位。请重新盘点。").font(.callout).foregroundStyle(ink)}
        footer(r,rows)
    }
    private func reasonMenu(_ report:VolumeInventory,_ catalog:[VolumeInventory.Match])->some View {
        let groups=VolumeInventory.reasons(catalog)
        let current=VolumeInventory.cautions[copyFilter]?.label ?? "全部原因"
        return HStack(spacing:9){
            Menu {
                Button("全部原因"){copyFilter="all"}
                Divider()
                ForEach(groups){group in Button(group.summary){copyFilter=group.id}}
            } label: {
                Text(current).lineLimit(1)
            }.frame(width:168).accessibilityLabel("按原因查看相同文件").onChange(of:copyFilter){_ in clearTrial()}
            if copyFilter=="all",let lead=groups.first{
                Button {
                    copyFilter=lead.id
                } label: {
                    Text(lead.summary).lineLimit(1).minimumScaleFactor(0.88).monospacedDigit()
                }.buttonStyle(.link).help("查看额外占用最多的一类")
            }else if copyFilter != "all"{
                Button("查看全部原因"){copyFilter="all"}.buttonStyle(.link)
            }
            Spacer(minLength:0)
            if report.location_limit==true || report.compare_limited {
                Text(report.location_limit==true ? "部分位置未列出":"部分文件未比对")
                    .reviewNote().fixedSize()
            }
        }
    }
    private func growth(_ row:VolumeInventory.Row,_ r:VolumeInventory)->some View{
        HStack(alignment:.center,spacing:12){
            Image(systemName:"chart.line.uptrend.xyaxis").font(.title3).foregroundStyle(ink)
            VStack(alignment:.leading,spacing:4){
                Text("近 1 小时新建 "+size(r.new_hour)).fontWeight(.semibold).monospacedDigit()
                Text(verbatim:row.path+" 占 "+size(row.new_hour)+(row.active ? "，盘点时正在使用。":"。"))
                    .lineLimit(2).truncationMode(.middle).help(row.path)
                let mix=row.growthBreakdown(1)
                if !mix.isEmpty{Text(mix).font(.callout).monospacedDigit().foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)}
                Text("新建量含复制和重建，实际余量看全盘复测。").reviewNote()
            }
            Spacer(minLength:4)
            Button("查看新增"){
                clearTrial();days=0;wholeOnly=false;byRole=false;recentHours=1;scope = .recent
            }.fixedSize()
        }.padding(12).background(shade,in:RoundedRectangle(cornerRadius:12)).padding(.bottom,8)
    }
    private func wholeTrial(_ report:VolumeInventory,_ rows:[VolumeInventory.Row])->some View{
        let reviewed=report.listing(.creation,days:days,query:term).filter{eligible($0,report)}
        let partial=reviewed.reduce(Int64(0)){$0+$1.size(days:days)}
        let total=rows.reduce(Int64(0)){$0+$1.private_bytes}
        return VStack(alignment:.leading,spacing:5){
            Text("\(days) 天未见变动 "+size(partial)+"，其中整目录 "+size(total)).fontWeight(.semibold)
            Text("假设把这些整目录迁到其他磁盘").reviewNote()
            Text(VolumeTrial.summary(reading,goal,amount:total)).foregroundStyle(ink).fixedSize(horizontal:false,vertical:true)
        }.monospacedDigit().frame(maxWidth:.infinity,alignment:.leading)
            .padding(12).background(shade,in:RoundedRectangle(cornerRadius:12)).padding(.bottom,8)
    }
    private func empty(_ report:VolumeInventory)->some View{
        Text(wholeOnly ? "没有整目录符合条件。取消「仅整目录」可看目录中符合时间的部分。":scope == .first && term.isEmpty ? "当前没有优先核对项，可切换到全部占用。":"在本次已核实的范围内，没有符合筛选的项目。")
            .foregroundStyle(.secondary).padding(.vertical,22)
    }
    private func expandable(_ id:String,_ icon:String,_ title:String,_ subtitle:String,_ amount:Int64)->some View{
        AgentDisclosure(title,subtitle,amount:size(amount),open:expanded==id,icon:icon,ink:ink){
            expanded=expanded==id ? nil:id
            missing=false
            shown=6
        }.help(title+" · "+subtitle)
    }
    @ViewBuilder private func line(_ row:VolumeInventory.Row,_ report:VolumeInventory)->some View{
        let allowed=eligible(row,report)
        let flagged = row.open_images>0 ? "磁盘映像使用中 · " : scope == .recent && recentHours==0 ? "有变化 · " : wholeOnly ? "整目录 "+String(row.quiet_days)+" 天 · ":row.active ? "使用中 · ":row.partial ? "部分核实 · ":""
        let subtitle=flagged+row.category+"  ·  "+row.path
        let headline = row.evidence=="swiftModules" ? "发现编译缓存":row.evidence=="indexedParts" ? "旧下载分片":row.evidence=="matchesInstallation" ? "已装版本的更新副本":""
        let name=headline.isEmpty ? row.name:headline+" · "+row.name
        VStack(alignment:.leading,spacing:9){
            HStack(spacing:12){
                expandable(row.id,row.symbol,name,subtitle,scope == .first && row.evidence=="swiftModules" ? (row.idle?["modules"]?.week ?? 0):amount(row))
                if allowed && !(scope == .first && row.evidence=="swiftModules"){
                    Toggle("试算",isOn:Binding(get:{selected.contains(row.id)},set:{on in
                        if on{selected.insert(row.id)}else{selected.remove(row.id)}
                    })).toggleStyle(.checkbox).fixedSize().help("假设这部分迁到另一块磁盘，只计算对目标的影响")
                }else{
                    Text(row.active ? "使用中":"仅查看").reviewNote().frame(width:52,alignment:.trailing)
                }
            }
            if expanded==row.id{
                VStack(alignment:.leading,spacing:7){
                    Text(row.path).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    if row.observed{Text(row.activityNote).fontWeight(.medium).fixedSize(horizontal:false,vertical:true)}
                    if scope == .recent && recentHours != 0{
                        Text("新建文件   1 小时内 "+size(row.new_hour)+"   ·   24 小时内 "+size(row.new_day)).fontWeight(.medium)
                    }
                    if scope == .recent && !row.growthBreakdown(recentHours).isEmpty {
                        Text("近 "+String(recentHours)+" 小时新建   "+row.growthBreakdown(recentHours)).monospacedDigit().fixedSize(horizontal:false,vertical:true)
                    }
                    if let used=row.recently_read,used>0{
                        Text(size(used)+" 一周没改，但最近读过，已排除在闲置量之外。").fixedSize(horizontal:false,vertical:true).fontWeight(.medium)
                    }
                    Text(row.reason).fixedSize(horizontal:false,vertical:true).foregroundStyle(ink)
                    Text("全组 \(row.files.formatted()) 个文件，共 "+size(row.private_bytes)+"。"+(row.mix.count==1 && row.mix["other"] != nil ? "":row.breakdown))
                        .fixedSize(horizontal:false,vertical:true)
                    HStack{
                        Text("未见读写   7 天 "+size(row.week)+"   ·   30 天 "+size(row.month)+"   ·   90 天 "+size(row.quarter))
                            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        Spacer()
                        if !row.folder.isEmpty{
                            Button("在访达中显示"){locate(row.folder,row.area)}.buttonStyle(.link)
                        }
                    }
                }.font(.callout).padding(11).frame(maxWidth:.infinity,alignment:.leading).background(shade,in:RoundedRectangle(cornerRadius:10))
            }
        }.padding(.vertical,9)
    }
    @ViewBuilder private func recovery(_ item:VolumeInventory.BackupLocation)->some View{
        VStack(alignment:.leading,spacing:8){
            expandable(item.id,"archivebox",item.pair.archive,
                       "\(item.pair.files) 个文件一致  ·  "+item.pair.bundle,item.pair.private_bytes)
            if expanded==item.id{
                VStack(alignment:.leading,spacing:8){
                    ForEach([item.id,item.bundle],id:\.self){path in
                        ReviewRow(Text("~/"+path).textSelection(.enabled).fixedSize(horizontal:false,vertical:true),
                            Button("定位"){locate(path,file:path==item.id)}.buttonStyle(.link))
                    }
                    Text("未核实扩展属性、签名有效性和能否恢复。请先保留可用回退版本，并验证异盘备份。")
                        .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
                }.font(.callout).padding(11).frame(maxWidth:.infinity,alignment:.leading).background(shade,in:RoundedRectangle(cornerRadius:10))
            }
        }.padding(.vertical,10)
    }
    @ViewBuilder private func role(_ item:VolumeInventory.RoleSlice)->some View{
        let key="role/"+item.id
        VStack(alignment:.leading,spacing:8){
            expandable(key,item.info.symbol,item.info.label,item.info.reason,item.bytes)
            if expanded==key{
                Text(item.info.reason).fixedSize(horizontal:false,vertical:true).foregroundStyle(ink)
                ForEach(item.rows.prefix(shown)){row in
                    ReviewRow(Text(row.path).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)) {
                        Text(size(row.idle?[item.id]?.size(days) ?? 0)).monospacedDigit().fixedSize()
                        Button("定位"){locate(row.folder,row.area)}.buttonStyle(.link)
                    }.font(.callout).padding(.leading,18)
                    if item.id=="modules"{Text(row.reason).font(.callout).fixedSize(horizontal:false,vertical:true).padding(.leading,18)}
                }
                if item.rows.count>shown{Button("再看 \(min(12,item.rows.count-shown)) 处"){shown+=12}.buttonStyle(.link).padding(.leading,18)}
            }
        }.padding(.vertical,9)
    }
    @ViewBuilder private func pair(_ item:VolumeInventory.Match)->some View{
        let title=String(item.id.split(separator:"/").last ?? "")
        let note=item.caution
        VStack(alignment:.leading,spacing:8){
            expandable(item.id,note.symbol,title,note.label+" · \(item.count) 份相同 · 每份 "+size(item.bytes),item.overlap)
            if expanded==item.id{
                Text(note.reason).fixedSize(horizontal:false,vertical:true).foregroundStyle(ink).padding(.leading,18)
                ForEach(item.allPaths.prefix(shown),id:\.self){path in
                    ReviewRow(Text("~/"+path).font(.callout).textSelection(.enabled).fixedSize(horizontal:false,vertical:true),
                        Button("定位"){locate(path,file:true)}.buttonStyle(.link)).padding(.leading,18)
                }
                if item.allPaths.count>shown{Button("再看 \(min(12,item.allPaths.count-shown)) 处"){shown+=12}.buttonStyle(.link).padding(.leading,18)}
                else if item.count>item.allPaths.count{Text("仅列出其中 \(item.allPaths.count) 个位置。").font(.caption)}
            }
        }.padding(.vertical,10)
    }
    @ViewBuilder private func footer(_ r:VolumeInventory,_ rows:[VolumeInventory.Row])->some View{
        let eligibleRows=rows.filter{eligible($0,r) && !(scope == .first && $0.evidence=="swiftModules")}
        let considered=eligibleRows.filter{selected.contains($0.id)}
        let total=considered.reduce(Int64(0)){$0+$1.size(days:days)}
        HStack(spacing:8){
            if total>0{
                ReviewLabel(Text(VolumeTrial.summary(reading,goal,amount:total)).foregroundStyle(ink).monospacedDigit(),
                    Text("试算 \(considered.count) 处，共 "+size(total)+"。未移动文件。").foregroundStyle(.secondary), spacing: 3)
                Spacer()
                Button("清空试算"){clearTrial()}.buttonStyle(.link)
            }else{
                let note = byRole ? (term.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? "只统计已核实且未发现活动的目录。相同内容已含在各项中，不能相加。":"只统计匹配的用途或路径。文件可能仍被工程引用。") : scope == .recent ? recentChange(r) : wholeOnly ? "已排除有活动、未查全和拆分统计的目录。仍需核对工程依赖和备份。":
                    scope == .first && term.isEmpty ? "按证据优先列出，展开看依据。":
                    scope == .copies && backupMode ? "同盘副本不能替代异盘备份。回退包只供查看，不参与清理。":
                    scope == .copies ? "相同内容可能被不同工程引用。这里只能查看，不能删除。" :
                    !r.activity_known || r.limited ? "部分范围或使用情况未核实，已暂停试算。":
                    days==0 ? "占用不等于可清理。可试算迁出未见占用的项目，也包含近期工作。":"仅统计这段时间未见读写的部分。访问记录可能缺失，不能证明文件没用。"
                Text(note).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Spacer()
                if scope == .first && term.isEmpty {
                    if !r.backups.isEmpty{
                        Button("看回退包"){backupMode=true;scope = .copies}.buttonStyle(.link).fixedSize()
                    }
                    if r.activity_known && !r.limited {
                        Button("看闲置组成"){byRole=true;scope = .creation}.buttonStyle(.link).fixedSize()
                    }
                    Button("看归档试算"){byRole=false;scope = .creation}.buttonStyle(.link).fixedSize()
                }else if byRole {
                    if r.compared{Button("看相同内容"){scope = .copies}.buttonStyle(.link).fixedSize()}
                }else if !eligibleRows.isEmpty{
                    Button("试算这 \(eligibleRows.count) 处"){selected=Set(eligibleRows.map(\.id))}.buttonStyle(.link).fixedSize()
                        .help("只按当前筛选比较迁往其他磁盘的上限，不会选中清理项或移动文件")
                }
            }
        }.font(.callout).fixedSize(horizontal:false,vertical:true)
    }
    private func coverage(_ r:VolumeInventory)->some View{
        VStack(alignment:.leading,spacing:10){
            Text("这次查到了哪里").font(.headline)
            Text("本机用户目录、应用程序、共享资源库与 /opt。跳过桌面、音乐、图片、其他用户、系统私有区、云盘、通信容器、密钥、暂存区和保护项。")
            Text("共查看 \(r.visited.formatted()) 个条目。跳过 \(r.excluded.formatted()) 项，\(r.unreadable.formatted()) 项未能完整读取，\(r.uncertain.formatted()) 项无法核实独占空间。")
            Text("按独占量列出较大的 \(r.rows.count) 处，其余 "+size(r.omitted)+" 只计入总量。目录分别归类，父项不重复计算子项。")
            Text("时间按创建、内容修改、属性变更和最近访问中最晚的一项估算。系统可能不记录访问，内容核实也可能刷新记录。")
            if scope == .recent && recentHours==0{
                Text("抽查盘点开始时已打开且不小于 1 MiB 的文件，最多 4,096 个。按同一文件两次读取之间增加的分配空间排序。含变化为零的已打开映像，未抵消缩小的文件。")
            }else if scope == .recent{Text("按创建时间统计。近 1 小时 "+size(r.new_hour)+"，近 24 小时 "+size(r.new_day)+"，两者有重叠。未计旧文件续写和盘点开始后新建的文件。")}
            if r.compared{Text("抽查 1 MiB 至 4 GiB 的工作与交付文件。部分工作区内满 7 天的图片从 256 KiB 起。普通文稿项目需同时有 work 和 outputs，两边部分图片从 512 KiB 起。全文校验一致后，同组留一份，估算额外独占量。最多列 4,096 组，每组 256 处，受总长度限制。工作副本另查任务、近期活动和链接，最多复核 4,096 个路径。这里仅供对照。工作副本需另行核实，部分图片从 512 KiB 起可手动勾选。")}
            Text("盘点结束时可用 "+size(r.free)+"。实际余量随其他工作变化。")
        }.font(.callout).fixedSize(horizontal:false,vertical:true).padding(18).frame(width:379)
    }
}
